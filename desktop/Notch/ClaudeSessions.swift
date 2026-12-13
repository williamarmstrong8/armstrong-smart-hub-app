import Foundation

/// Claude Code sessions that are waiting on you, read from the transcripts Claude Code keeps in
/// ~/.claude/projects (nothing to install, no hooks). A session's turn is over when its last
/// main-thread message is Claude's with `end_turn`; it needs you now when Claude asked a question
/// (AskUserQuestion, ExitPlanMode) or a tool call has sat unanswered long enough to be a
/// permission prompt.
struct ClaudeSession: Identifiable, Equatable {
    enum State { case needsYou, yourTurn }
    let id: String
    let title: String
    let project: String
    let state: State
    let since: Date
}

final class ClaudeWatcher: @unchecked Sendable {
    /// A tool call unanswered this long is most likely waiting for permission.
    static let permissionAfter: TimeInterval = 45
    /// A finished turn counts as waiting for this long; after that it's just an old session.
    static let finishedFor: TimeInterval = 60 * 60
    static let lookBack: TimeInterval = 8 * 3600

    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    private var cache: [String: (mtime: Date, info: Info?)] = [:]
    private var titles: [String: String] = [:]

    /// What one transcript's tail says.
    private struct Info {
        enum Last { case finished, asked, toolPending, working }
        let last: Last
        let at: Date
        let title: String?
        let cwd: String?
    }

    func scan(dismissed: [String: Date]) -> [ClaudeSession] {
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        let now = Date()
        var out: [ClaudeSession] = []
        for dir in projects {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                guard let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      now.timeIntervalSince(mtime) < Self.lookBack else { continue }
                let info: Info?
                if let hit = cache[file.path], hit.mtime == mtime { info = hit.info } else {
                    info = read(file)
                    cache[file.path] = (mtime, info)
                }
                guard let info else { continue }
                let id = file.deletingPathExtension().lastPathComponent
                if let d = dismissed[id], d >= info.at { continue }
                let age = now.timeIntervalSince(info.at)
                let state: ClaudeSession.State?
                switch info.last {
                case .asked: state = .needsYou
                case .toolPending: state = age > Self.permissionAfter ? .needsYou : nil
                case .finished: state = age < Self.finishedFor ? .yourTurn : nil
                case .working: state = nil
                }
                guard let state else { continue }
                let project = info.cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? dir.lastPathComponent
                out.append(ClaudeSession(id: id, title: info.title ?? project, project: project, state: state, since: info.at))
            }
        }
        // What needs you first, then the newest.
        return out.sorted { ($0.state == .needsYou ? 0 : 1, -$0.since.timeIntervalSince1970) < ($1.state == .needsYou ? 0 : 1, -$1.since.timeIntervalSince1970) }
    }

    /// Reads the end of a transcript: the last main-thread message, and the session's title.
    private func read(_ file: URL) -> Info? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let chunk: UInt64 = 256 * 1024
        try? handle.seek(toOffset: size > chunk ? size - chunk : 0)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }

        var last: Info.Last?
        var at: Date?
        var title = titles[file.path]
        var cwd: String?
        // Walk backwards: the newest message decides.
        for line in text.split(separator: "\n").reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let type = obj["type"] as? String else { continue }
            if type == "custom-title", title == nil, let t = obj["customTitle"] as? String { title = t }
            if cwd == nil, let c = obj["cwd"] as? String { cwd = c }
            guard last == nil, type == "assistant" || type == "user", obj["isSidechain"] as? Bool != true, obj["isMeta"] as? Bool != true else {
                if last != nil, title != nil, cwd != nil { break }
                continue
            }
            at = (obj["timestamp"] as? String).flatMap(ISO8601.date)
            let message = obj["message"] as? [String: Any]
            if type == "user" {
                last = .working
            } else {
                let content = message?["content"] as? [[String: Any]] ?? []
                let tools = content.filter { $0["type"] as? String == "tool_use" }.compactMap { $0["name"] as? String }
                if !tools.isEmpty {
                    last = tools.contains(where: { $0 == "AskUserQuestion" || $0 == "ExitPlanMode" }) ? .asked : .toolPending
                } else if message?["stop_reason"] as? String == "end_turn" {
                    last = .finished
                } else {
                    last = .working
                }
            }
        }
        if let title { titles[file.path] = title }
        guard let last, let at else { return nil }
        return Info(last: last, at: at, title: title, cwd: cwd)
    }
}
