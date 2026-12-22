import Foundation

/// One Claude Code session, from the Claude app's own records plus what's running right now.
struct AgentSession: Identifiable, Equatable, Sendable {
    enum State: Int, Sendable { case working, needsYou, done }
    let id: String
    let title: String
    let project: String
    let detail: String?
    let state: State
    let at: Date
    let turns: Int?
}

final class SessionReader: @unchecked Sendable {
    private struct Saved { let id, title, cwd: String; let detail: String?; let blocked: Bool; let at, seen: Date; let turns: Int? }
    private var cache: [String: (Date, Saved?)] = [:]
    private let lock = NSLock()

    func scan(waiting: Set<String>) -> [AgentSession] {
        lock.lock(); defer { lock.unlock() }
        let running = live()
        var out: [AgentSession] = []
        for s in saved() {
            let live = running[s.id]
            // A question only waits while its session is running, and one you've opened since it stopped isn't news.
            let state: AgentSession.State = live != nil && waiting.contains(s.id) ? .needsYou : live?.busy == true ? .working : s.blocked && s.seen <= s.at ? .needsYou : .done
            out.append(AgentSession(id: s.id, title: live?.name ?? s.title, project: URL(fileURLWithPath: s.cwd).lastPathComponent,
                                    detail: s.detail, state: state, at: s.at, turns: s.turns))
        }
        let known = Set(out.map(\.id))
        for (id, l) in running where !known.contains(id) {
            out.append(AgentSession(id: id, title: l.name ?? "Claude in Terminal", project: URL(fileURLWithPath: l.cwd).lastPathComponent,
                                    detail: nil, state: waiting.contains(id) ? .needsYou : l.busy ? .working : .done, at: l.at, turns: nil))
        }
        return out.sorted { $0.at > $1.at }
    }

    /// Sessions with a process behind them.
    private func live() -> [String: (busy: Bool, name: String?, cwd: String, at: Date)] {
        let dir = Shell.home.appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var out: [String: (busy: Bool, name: String?, cwd: String, at: Date)] = [:]
        for file in files where file.pathExtension == "json" {
            guard let json = object(file), let id = json["sessionId"] as? String,
                  let pid = (json["pid"] as? NSNumber)?.int32Value, kill(pid, 0) == 0 else { continue }
            out[id] = (json["status"] as? String == "busy", json["name"] as? String, json["cwd"] as? String ?? "", date(json["updatedAt"]) ?? Date())
        }
        return out
    }

    /// The Claude app keeps one JSON file a session; the newest are enough, and unchanged ones aren't reread.
    private func saved() -> [Saved] {
        let root = Shell.home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var files: [(URL, Date)] = []
        for case let url as URL in walk where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("local_") {
            files.append((url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast))
        }
        return files.sorted { $0.1 > $1.1 }.prefix(36).compactMap { url, changed in
            if let hit = cache[url.path], hit.0 == changed { return hit.1 }
            let s = autoreleasepool { read(url) }
            cache[url.path] = (changed, s)
            return s
        }
    }

    private func read(_ url: URL) -> Saved? {
        guard let json = object(url), json["isArchived"] as? Bool != true, let id = json["cliSessionId"] as? String else { return nil }
        let summary = json["postTurnSummary"] as? [String: Any]
        let wrap = (json["turnWrapUp"] as? [String: Any])?["description"] as? String
        let ask = (summary?["needs_action"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Saved(id: id, title: json["title"] as? String ?? "Untitled", cwd: json["cwd"] as? String ?? "",
                     detail: ask ?? wrap ?? summary?["status_detail"] as? String, blocked: summary?["status_category"] as? String == "blocked",
                     at: date(json["lastActivityAt"]) ?? .distantPast, seen: date(json["lastFocusedAt"]) ?? .distantPast, turns: (json["completedTurns"] as? NSNumber)?.intValue)
    }

    private func object(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    private func date(_ ms: Any?) -> Date? { (ms as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }
}

/// A change you asked the builder for (the hub's dev jobs, coded by ~/dev-runner on this Mac).
struct BuildJob: Identifiable, Equatable, Sendable {
    let app, request, status: String
    let detail: String?
    let asked: Date
    var id: String { "\(asked.timeIntervalSince1970)\(request)" }

    init?(_ json: [String: Any]) {
        guard let request = json["request"] as? String else { return nil }
        self.request = request
        app = json["app"] as? String ?? "hub"
        status = json["status"] as? String ?? "queued"
        detail = json["error"] as? String ?? json["summary"] as? String
        asked = (json["asked"] as? String).flatMap(ISO8601.date) ?? Date()
    }
}

/// Sends a message to Claude Code in a project folder and streams the answer. It runs with your own
/// Claude Code permission settings: nothing here widens them.
enum ClaudeRunner {
    enum Event { case session(String), text(String), tool(String), done(error: String?, denied: Int) }

    static var tool: String? { Shell.find(["\(Shell.home.path)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]) }

    static func send(_ prompt: String, in folder: URL, resume: String?, on event: @escaping @Sendable (Event) -> Void) throws -> Process {
        guard let tool else { throw HubError(message: "Claude Code isn't installed on this Mac.") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages"] + (resume.map { ["--resume", $0] } ?? [])
        process.currentDirectoryURL = folder
        process.environment = Shell.environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // The prompt goes through stdin, so nothing you type can be read as an option.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
        try? input.fileHandleForWriting.close()

        Task.detached {
            var finished = false
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                    switch json["type"] as? String {
                    case "system":
                        if json["subtype"] as? String == "init", let id = json["session_id"] as? String { event(.session(id)) }
                    case "stream_event":
                        guard json["parent_tool_use_id"] as? String == nil, let e = json["event"] as? [String: Any] else { break }
                        if let d = e["delta"] as? [String: Any], d["type"] as? String == "text_delta", let t = d["text"] as? String { event(.text(t)) }
                        if let b = e["content_block"] as? [String: Any], b["type"] as? String == "tool_use" { event(.tool(b["name"] as? String ?? "")) }
                    case "result":
                        finished = true
                        let failed = json["is_error"] as? Bool == true
                        event(.done(error: failed ? (json["result"] as? String ?? "Claude hit an error.") : nil,
                                    denied: (json["permission_denials"] as? [Any])?.count ?? 0))
                    default: break
                    }
                }
            } catch {}
            if !finished { event(.done(error: "Claude stopped before it finished.", denied: 0)) }
        }
        return process
    }

    static func label(_ tool: String) -> String {
        switch tool {
        case "Read", "Grep", "Glob": "Reading the project…"
        case "Edit", "Write", "NotebookEdit": "Editing…"
        case "Bash": "Running a command…"
        case "WebSearch", "WebFetch": "Searching the web…"
        default: "Working…"
        }
    }
}
