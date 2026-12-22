import Foundation
import SwiftUI

/// An agent you text, as a chat like the others. The conversation is the one in Messages from the moment the
/// chat started; nothing is copied, and "New chat" only moves that starting point.
@MainActor
final class TextAgentModel: ObservableObject {
    private struct Saved: Codable {
        /// The number or email it's reached at.
        var handle: String?
        /// The chat is every message after this one.
        var after: Int64?
        var seen: Int64 = 0
        /// The message you stopped waiting on.
        var stopped: Int64 = 0
    }
    private struct Sending { let line: ChatLine; let after: Int64; let at = Date(); var error: String? }

    let agent: DeskModel.Agent
    var name: String { agent.name }
    var unread: Bool { !fresh.isEmpty }
    /// Shows the list of conversations to pick from.
    @Published var choosing = false
    @Published private var saved = Saved()

    var show: (([ChatLine], Bool, String?) -> Void)?
    var watching: () -> Bool = { false }
    /// What to notify about, nil when there's nothing new.
    var news: ((AgentNotice?) -> Void)?

    private let messages: MessagesModel
    private let board: BoardModel
    private let file: URL
    private var bubbles: [Bubble] = []
    private var outgoing: [Sending] = []
    private var lines: [Int64: ChatLine] = [:]
    private var problems: [Int64: ChatLine] = [:]
    private var newest: Int64 = 0
    /// Messages that didn't go out and that you know about.
    private var seenErrors: Set<UUID> = []

    init(agent: DeskModel.Agent, messages: MessagesModel, board: BoardModel) {
        self.agent = agent
        self.messages = messages
        self.board = board
        let file = "\(agent.rawValue)-chat.json"
        self.file = messages.testFile.map { URL(fileURLWithPath: "\($0).\(file)") } ?? URL.applicationSupportDirectory.appending(path: "Armstrong Hub/\(file)")
        if let data = try? Data(contentsOf: self.file), let s = try? JSONDecoder().decode(Saved.self, from: data) { saved = s }
    }

    // MARK: Which conversation

    /// The one you picked, else the only one with its name on the board or in Messages.
    var handle: String? {
        if let h = saved.handle { return h }
        func named(_ s: String) -> Bool { s.lowercased().split { !$0.isLetter }.contains { $0 == name.lowercased() } }
        let found = Set(board.agents.filter { named($0.name) }.map(\.id) + choices.filter { named(messages.name($0)) }.map(\.id))
        return found.count == 1 ? found.first : nil
    }
    /// One-to-one only: a group would put people in the chat.
    var choices: [Conversation] { (messages.conversations ?? []).filter { !$0.group } }
    var connected: Bool { messages.problem == nil && handle != nil }

    func choose(_ c: Conversation) {
        if c.id != handle { clear() }
        saved.handle = c.id
        save()
        withAnimation(Glass.open) { choosing = false }
        publish()
    }

    // MARK: Talking

    func send(_ text: String) {
        guard let handle else { return }
        Task {
            guard let mark = try? await messages.newest() else {
                outgoing.append(Sending(line: ChatLine(role: .you, text: text), after: .max, error: "Messages isn't readable right now, so nothing was sent."))
                return publish()
            }
            if saved.after == nil { saved.after = mark; save() }
            let out = Sending(line: ChatLine(role: .you, text: text), after: mark)
            outgoing.append(out)
            publish()
            if let error = await messages.post(text, to: handle), let i = outgoing.firstIndex(where: { $0.line.id == out.line.id }) { outgoing[i].error = error }
            await messages.refresh(force: true)
            await refresh()
        }
    }

    func stopWaiting() { saved.stopped = newest; save(); outgoing.removeAll { $0.error == nil && Date().timeIntervalSince($0.at) > 20 }; publish() }

    func newChat() {
        clear()
        publish()
        Task {
            // Without a starting point the next message sets one.
            if let mark = try? await messages.newest(), saved.after == nil, outgoing.isEmpty { saved.after = mark; save() }
        }
    }
    private func clear() {
        bubbles = []; outgoing = []; lines = [:]; problems = [:]; newest = 0
        saved.after = nil
        save()
    }

    func seen() {
        let bad = Set(outgoing.filter { $0.error != nil }.map(\.line.id)), more = !bad.isSubset(of: seenErrors)
        seenErrors.formUnion(bad)
        if saved.seen < newest { saved.seen = newest; save(); tell() } else if more { tell() }
    }

    /// What it has said since you last looked, or since you last wrote to it from anywhere.
    private var fresh: [Bubble] {
        let answered = bubbles.last { $0.mine && !$0.failed }?.id ?? 0
        return bubbles.filter { $0.id > max(saved.seen, answered) && (!$0.mine || $0.failed) }
    }
    private func tell() {
        if watching() { seenErrors.formUnion(outgoing.filter { $0.error != nil }.map(\.line.id)) }
        if let o = outgoing.last(where: { $0.error != nil && !seenErrors.contains($0.line.id) }), let e = o.error {
            news?(AgentNotice(agent: agent, text: e, count: 1, at: o.at, failed: true))
            return
        }
        let new = fresh
        news?(new.last.map { b in AgentNotice(agent: agent, text: b.mine ? "Your text wasn't delivered." : lines[b.id]?.text ?? b.text, count: new.count, at: b.at, failed: b.mine) })
    }

    // MARK: Showing

    func refresh() async {
        // Listening starts as soon as its conversation is known, not at your first message here.
        if saved.after == nil, outgoing.isEmpty, messages.problem == nil, handle != nil, let mark = try? await messages.newest(), saved.after == nil { saved.after = mark; save() }
        guard let handle, let after = saved.after, let found = try? await messages.bubbles(with: handle, after: after, until: nil), saved.after == after else { return }
        bubbles = found
        newest = found.map(\.id).max() ?? 0
        for b in found where lines[b.id] == nil {
            if b.mine, let i = outgoing.firstIndex(where: { $0.error == nil && b.id > $0.after && $0.line.text == b.text.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                // The real message takes over the one on its way.
                lines[b.id] = outgoing.remove(at: i).line
            } else {
                let files = b.files.isEmpty ? "" : "Sent \(b.files.map(\.name).joined(separator: ", ")). It's in Messages."
                let text = [b.text, files].filter { !$0.isEmpty }.joined(separator: "\n\n")
                lines[b.id] = ChatLine(role: b.mine ? .you : .jarvis, text: text.isEmpty ? "(An empty message)" : text)
            }
        }
        for i in outgoing.indices where outgoing[i].error == nil && Date().timeIntervalSince(outgoing[i].at) > 60 {
            outgoing[i].error = "This hasn't shown up in Messages, so it may not have gone out. Check there before you send it again."
        }
        if watching() { seen() }
        publish()
    }

    private func publish() {
        var out: [ChatLine] = []
        for b in bubbles {
            guard let line = lines[b.id] else { continue }
            out.append(line)
            if b.mine, b.failed { out.append(problem(b.id, "The text wasn't delivered.")) }
        }
        for (i, o) in outgoing.enumerated() {
            out.append(o.line)
            if let e = o.error { out.append(problem(Int64(-1 - i), e)) }
        }
        let sending = outgoing.contains { $0.error == nil }
        // Waiting while the last word is yours. Half an hour on, it's probably not coming.
        let last = bubbles.last
        let asked = last.map { $0.mine && !$0.failed && $0.reactions.isEmpty && $0.id > saved.stopped && Date().timeIntervalSince($0.at) < 1800 } ?? false
        let long = last.map { Date().timeIntervalSince($0.at) > 120 } ?? false
        show?(out, sending || asked, sending ? "Sending…" : asked ? (long ? "Still waiting. You can leave, the answer will be here." : "\(name) is on it…") : nil)
        tell()
    }
    private func problem(_ id: Int64, _ text: String) -> ChatLine {
        if let p = problems[id], p.text == text { return p }
        let line = ChatLine(role: .jarvis, text: text, failed: true)
        problems[id] = line
        return line
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Picks which of your conversations is the agent, when its name doesn't settle it.
struct TextAgentSetup: View {
    @ObservedObject var agent: TextAgentModel
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var messages: MessagesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Orb(agent: desk.agent, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Which one is \(agent.name)?").font(.system(size: 22, weight: .light))
                    Text(messages.problem == nil ? "Pick the conversation you text it in." : "Connect Messages first, so its answers can show up here.").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { withAnimation(Glass.open) { if agent.connected { agent.choosing = false } else { desk.barOpen = false } } } label: { Image(systemName: "chevron.down").padding(4).contentShape(.rect) }
                    .buttonStyle(.plain).accessibilityLabel("Close")
            }
            if messages.problem != nil {
                Button("Open Messages") { desk.open(.messages) }.buttonStyle(.glassProminent).tint(Glass.accent).controlSize(.large)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(agent.choices) { c in
                            Button { agent.choose(c) } label: {
                                HStack(spacing: 12) {
                                    FaceCircle(photo: messages.photo(c.id), name: messages.name(c), size: 32)
                                    Text(messages.name(c)).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                    Spacer()
                                    if c.id == agent.handle { Image(systemName: "checkmark").foregroundStyle(Glass.accent) }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8).contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(24)
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        .shadow(color: .black.opacity(0.14), radius: 26, y: 12)
    }
}
