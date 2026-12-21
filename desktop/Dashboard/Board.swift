import Foundation
import SwiftUI

// The agent board: tasks you hand to the agents you text, and pass from one to the next. Every message on it
// is one you sent. The agents' replies stay in Messages and are read from there each time.

struct BoardAgent: Codable, Identifiable, Equatable {
    /// The number or email of its conversation.
    let id: String
    var name: String
}

struct BoardStep: Codable, Identifiable, Equatable {
    enum State: String, Codable { case queued, sending, sent, failed }
    var id = UUID()
    let agent: String
    let text: String
    var state = State.queued
    var error: String?
    var at = Date()
    /// Replies are what the agent wrote after message `after`, up to `until` once the task moved on.
    var after: Int64 = 0
    var until: Int64?
}

struct BoardTask: Codable, Identifiable, Equatable {
    var id = UUID()
    let goal: String
    var steps: [BoardStep]
    var done = false
    var created = Date()
}

@MainActor
final class BoardModel: ObservableObject {
    enum Column: String, CaseIterable, Identifiable {
        case working = "Working", you = "Your turn", done = "Done"
        var id: String { rawValue }
    }
    struct Draft { var agent: String; var text: String; var suggested: String }
    private struct Saved: Codable { var agents: [BoardAgent] = []; var tasks: [BoardTask] = [] }

    @Published private(set) var agents: [BoardAgent] = []
    @Published private(set) var tasks: [BoardTask] = []
    @Published private(set) var open: UUID?
    @Published private(set) var replies: [UUID: [Bubble]] = [:]
    @Published private(set) var undelivered: Set<UUID> = []
    @Published var drafts: [UUID: Draft] = [:]
    @Published private(set) var problem: String?

    private let messages: MessagesModel
    private let file: URL

    init(messages: MessagesModel) {
        self.messages = messages
        file = messages.testFile.map { URL(fileURLWithPath: $0 + ".board.json") }
            ?? URL.applicationSupportDirectory.appending(path: "Armstrong Hub/board.json")
        load()
    }

    // MARK: Agents

    static let known = ["instinct", "poke", "fo"]

    /// Conversations named after an agent you already text, not on the board yet.
    var suggestions: [Conversation] {
        candidates.filter { c in !Set(messages.name(c).lowercased().split { !$0.isLetter }.map(String.init)).isDisjoint(with: Self.known) }
    }
    /// One-to-one conversations only: a group would put people on the board.
    var candidates: [Conversation] {
        let have = Set(agents.map(\.id))
        return (messages.conversations ?? []).filter { !$0.group && !have.contains($0.id) }
    }
    func agent(_ id: String) -> BoardAgent { agents.first { $0.id == id } ?? BoardAgent(id: id, name: People.pretty(id)) }

    func add(_ c: Conversation) {
        guard !c.group, !agents.contains(where: { $0.id == c.id }) else { return }
        agents.append(BoardAgent(id: c.id, name: messages.name(c)))
        save()
    }
    func rename(_ id: String, _ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = agents.firstIndex(where: { $0.id == id }) else { return }
        agents[i].name = name
        save()
    }
    func remove(_ agent: BoardAgent) { agents.removeAll { $0.id == agent.id }; save() }

    // MARK: Tasks

    func column(_ t: BoardTask) -> Column {
        guard !t.done, let last = t.steps.last else { return .done }
        switch last.state {
        case .queued, .sending: return .working
        case .failed: return .you
        case .sent: return last.until != nil || undelivered.contains(last.id) || replies[last.id]?.isEmpty == false ? .you : .working
        }
    }
    var waitingOnYou: Int { tasks.count { column($0) == .you } }
    var working: Int { tasks.count { column($0) == .working } }

    /// The task an agent is on. It has one text thread, so one task at a time keeps its replies with the right one.
    private func current(_ agent: String) -> BoardTask? {
        tasks.first { t in !t.done && t.steps.last.map { $0.agent == agent && $0.until == nil && ($0.state == .sent || $0.state == .sending) } == true }
    }
    /// What a queued step is waiting for.
    func blocker(_ t: BoardTask) -> BoardTask? {
        guard let last = t.steps.last, last.state == .queued else { return nil }
        return current(last.agent)
    }

    func start(_ goal: String, with agent: String) {
        tasks.insert(BoardTask(goal: goal, steps: [BoardStep(agent: agent, text: goal)]), at: 0)
        save()
        sendNext()
    }

    /// A follow-up to the same agent, or a hand-off to another one.
    func pass(_ id: UUID) {
        guard let draft = drafts[id], let t = tasks.first(where: { $0.id == id }), t.steps.last.map({ $0.state == .sent || $0.state == .failed }) == true else { return }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        drafts[id] = nil
        Task {
            guard await finishStep(id) else { drafts[id] = draft; return }
            guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
            // One that never went out is replaced, not kept as part of the story.
            if tasks[i].steps.last?.state == .failed { tasks[i].steps.removeLast() }
            tasks[i].done = false
            tasks[i].steps.append(BoardStep(agent: draft.agent, text: text))
            save()
            sendNext()
        }
    }

    func setDone(_ id: UUID, _ done: Bool) {
        Task {
            if done, !(await finishStep(id)) { return }
            guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
            // Something still waiting its turn must not go out after you called it done.
            if done, tasks[i].steps.last?.state == .queued, tasks[i].steps.count > 1 { tasks[i].steps.removeLast() }
            withAnimation(Glass.open) { tasks[i].done = done }
            save()
            sendNext()
        }
    }

    func delete(_ id: UUID) {
        if open == id { close() }
        withAnimation(Glass.open) { tasks.removeAll { $0.id == id } }
        drafts[id] = nil
        save()
        sendNext()
    }

    /// Marks where the agent's replies to this step end.
    private func finishStep(_ id: UUID) async -> Bool {
        guard let t = tasks.first(where: { $0.id == id }), let last = t.steps.last, last.state == .sent, last.until == nil else { return true }
        do {
            let mark = try await messages.newest()
            guard let i = tasks.firstIndex(where: { $0.id == id }), let s = tasks[i].steps.firstIndex(where: { $0.id == last.id }) else { return false }
            tasks[i].steps[s].until = mark
            problem = nil
            return true
        } catch { problem = "Messages isn't readable right now, so nothing was changed."; return false }
    }

    // MARK: Sending

    /// Sends whatever is queued for an agent that's free, oldest first.
    private func sendNext() {
        let queued = tasks.filter { !$0.done && $0.steps.last?.state == .queued }.sorted { $0.steps.last!.at < $1.steps.last!.at }
        for t in queued where current(t.steps.last!.agent) == nil {
            set(t.id, t.steps.last!.id) { $0.state = .sending }
            Task { await deliver(t.id, t.steps.last!) }
        }
        save()
    }

    private func deliver(_ task: UUID, _ step: BoardStep) async {
        guard let mark = try? await messages.newest() else {
            set(task, step.id) { $0.state = .failed; $0.error = "Connect Messages first, so the board can see the reply." }
            save()
            return sendNext()
        }
        let error = await messages.post(step.text, to: step.agent)
        set(task, step.id) { $0.state = error == nil ? .sent : .failed; $0.error = error; $0.after = mark; $0.at = Date() }
        save()
        if error != nil { sendNext() }
    }

    func retry(_ id: UUID) {
        guard let s = tasks.first(where: { $0.id == id })?.steps.last, s.state == .failed else { return }
        set(id, s.id) { $0.state = .queued; $0.error = nil; $0.at = Date() }
        sendNext()
    }

    private func set(_ task: UUID, _ step: UUID, _ change: (inout BoardStep) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.id == task }), let s = tasks[i].steps.firstIndex(where: { $0.id == step }) else { return }
        change(&tasks[i].steps[s])
    }

    // MARK: Replies

    /// Reads the replies for everything that's still going, and for the task you have open.
    func refresh() async {
        for t in tasks where !t.done || t.id == open {
            for s in t.steps where s.state == .sent {
                // A finished step can't change.
                if s.until != nil, replies[s.id] != nil { continue }
                guard let all = try? await messages.bubbles(with: s.agent, after: s.after, until: s.until) else { continue }
                let theirs = all.filter { !$0.mine }
                if theirs != replies[s.id] { withAnimation(Glass.open) { replies[s.id] = theirs } }
                if all.contains(where: { $0.mine && $0.failed && $0.text == s.text }) { undelivered.insert(s.id) } else if undelivered.contains(s.id) { undelivered.remove(s.id) }
            }
        }
        // Keep an untouched hand-off up to date with what has come in since.
        if let id = open, let d = drafts[id], d.text == d.suggested { choose(d.agent, for: id) }
    }

    func text(_ step: BoardStep) -> String {
        (replies[step.id] ?? []).map { b in b.text.isEmpty ? "(\(b.files.count == 1 ? "a file" : "\(b.files.count) files"))" : b.text }.joined(separator: "\n")
    }

    /// Picks who gets the next message, and drafts the hand-off with everything they haven't seen.
    func choose(_ agent: String, for id: UUID) {
        guard let t = tasks.first(where: { $0.id == id }) else { return }
        let old = drafts[id], seen = t.steps.lastIndex { $0.agent == agent && $0.state == .sent }
        let news = t.steps[(seen.map { $0 + 1 } ?? 0)...].filter { $0.agent != agent && !text($0).isEmpty }
        var suggested = ""
        if !news.isEmpty || seen == nil {
            suggested = ([seen == nil ? t.goal : "More on this: \(t.goal)"] + news.map { "From \(self.agent($0.agent).name):\n\(text($0))" } + (news.isEmpty ? [] : ["Can you take it from here?"])).joined(separator: "\n\n")
        }
        let untouched = old == nil || old!.text.isEmpty || old!.text == old!.suggested
        let next = Draft(agent: agent, text: untouched ? suggested : old!.text, suggested: suggested)
        if old?.agent != next.agent || old?.text != next.text || old?.suggested != next.suggested { drafts[id] = next }
    }

    func show(_ id: UUID) {
        withAnimation(Glass.open) { open = id }
        if drafts[id] == nil, let last = tasks.first(where: { $0.id == id })?.steps.last { drafts[id] = Draft(agent: last.agent, text: "", suggested: "") }
        Task { await refresh() }
    }
    func close() { open = nil }

    // MARK: Saving

    private func load() {
        guard let data = try? Data(contentsOf: file) else { return }
        guard var saved = try? JSONDecoder().decode(Saved.self, from: data) else {
            // Keep a file this version can't read instead of writing over it.
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
            return
        }
        for i in saved.tasks.indices {
            for s in saved.tasks[i].steps.indices where saved.tasks[i].steps[s].state == .sending {
                // It may or may not have gone out, and sending twice is worse than asking.
                saved.tasks[i].steps[s].state = .failed
                saved.tasks[i].steps[s].error = "The app closed while this was going out. Check Messages before you send it again."
            }
        }
        agents = saved.agents
        tasks = saved.tasks
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Saved(agents: agents, tasks: tasks)).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { problem = "The board couldn't be saved: \(error.localizedDescription)" }
    }
}
