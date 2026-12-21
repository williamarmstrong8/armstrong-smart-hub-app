import SwiftUI

struct AgentFace: View {
    let agent: BoardAgent
    var size: CGFloat = 34
    @EnvironmentObject private var messages: MessagesModel
    var body: some View { FaceCircle(photo: messages.photo(agent.id), name: agent.name, size: size).help(agent.name) }
}

/// The board on the Agents page: who's on it, and every task by whose move it is.
struct BoardSection: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel
    @EnvironmentObject private var messages: MessagesModel
    @State private var choosing = false
    @State private var renaming: BoardAgent?
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("Board").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                Spacer()
                ForEach(board.agents) { a in
                    Menu {
                        Button("Give \(a.name) a task") { desk.newTask(for: a.id) }
                        Button("Rename…") { name = a.name; renaming = a }
                        Divider()
                        Button("Take off the board") { board.remove(a) }
                    } label: {
                        HStack(spacing: 7) { AgentFace(agent: a, size: 26); Text(a.name).font(.system(size: 13, weight: .medium)) }
                            .padding(.leading, 5).padding(.trailing, 12).padding(.vertical, 5).contentShape(.capsule)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                if !board.agents.isEmpty { RoundButton(symbol: "plus", label: "Add an agent you text", size: 36) { choosing = true }.popover(isPresented: $choosing) { AgentPicker() } }
            }
            .padding(.horizontal, 6)

            if let problem = board.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(Glass.warn).padding(.leading, 6) }

            if board.agents.isEmpty && board.tasks.isEmpty { empty }
            else {
                HStack(alignment: .top, spacing: Glass.gap) {
                    ForEach(BoardModel.Column.allCases) { column($0) }
                }
            }
        }
        .alert("Agent name", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Save") { if let a = renaming { board.rename(a.id, name) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Put your text agents on one board").font(.system(size: 24, weight: .light))
            Text("Give one a task, see its reply here, then pass the work to the next with everything found so far.").font(.system(size: 14)).foregroundStyle(.secondary)
            if messages.problem == .denied {
                Button("Connect Messages") { desk.open(.messages) }.buttonStyle(.glassProminent).tint(Glass.accent).controlSize(.large)
            } else {
                HStack(spacing: 10) {
                    ForEach(board.suggestions.prefix(5)) { c in Button("Add \(messages.name(c))") { withAnimation(Glass.open) { board.add(c) } }.buttonStyle(.glassProminent).tint(Glass.accent) }
                    Button("Choose from Messages") { choosing = true }.buttonStyle(.glass).popover(isPresented: $choosing) { AgentPicker() }
                }
                .controlSize(.large)
            }
        }
        .panel(26)
    }

    private func column(_ c: BoardModel.Column) -> some View {
        let all = board.tasks.filter { board.column($0) == c }, shown = c == .done ? Array(all.prefix(5)) : all
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(c.rawValue).font(.system(size: 14, weight: .medium))
                Text("\(all.count)").font(.system(size: 13)).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if c == .working, let first = board.agents.first {
                    Button { desk.newTask(for: first.id) } label: { Label("New task", systemImage: "plus").font(.system(size: 12.5, weight: .medium)).contentShape(.rect) }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            ForEach(shown) { t in
                Button { board.show(t.id) } label: { BoardTile(task: t, column: c) }.buttonStyle(.plain)
                    .contextMenu {
                        Button(t.done ? "Reopen" : "Mark done") { board.setDone(t.id, !t.done) }
                        Button("Remove from the board", role: .destructive) { board.delete(t.id) }
                    }
            }
            if all.isEmpty { Text(c == .working ? "Nothing out with an agent" : c == .you ? "Nothing needs you" : "Nothing finished yet").font(.system(size: 12.5)).foregroundStyle(.secondary).padding(.horizontal, 4) }
        }
        .frame(minHeight: 110, alignment: .top)
        .panel(16)
    }
}

private struct BoardTile: View {
    let task: BoardTask
    let column: BoardModel.Column
    @EnvironmentObject private var board: BoardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(task.goal).font(.system(size: 14, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
            if column == .you, let last = task.steps.last, !board.text(last).isEmpty {
                Text(board.text(last)).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.leading)
            }
            HStack(spacing: 7) {
                HStack(spacing: -6) { ForEach(Array(chain.enumerated()), id: \.offset) { _, a in AgentFace(agent: board.agent(a), size: 22) } }
                Text(status).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(.primary.opacity(0.055), in: .rect(cornerRadius: 18)).contentShape(.rect(cornerRadius: 18))
    }

    /// Everyone who has had it, in order.
    private var chain: [String] { task.steps.reduce(into: [String]()) { if !$0.contains($1.agent) { $0.append($1.agent) } } }

    private var status: String {
        guard let last = task.steps.last else { return "" }
        let name = board.agent(last.agent).name
        if column == .done { return "Finished with \(name)" }
        switch last.state {
        case .queued: return board.blocker(task).map { "Waits for \(name) to finish “\($0.goal)”" } ?? "Waiting to send"
        case .sending: return "Sending to \(name)…"
        case .failed: return "Didn't reach \(name)"
        case .sent: return board.undelivered.contains(last.id) ? "Not delivered to \(name)" : column == .you ? "\(name) replied" : "With \(name) since \(last.at.formatted(date: .omitted, time: .shortened))"
        }
    }
}

/// Adds an agent from the people and services you text one to one.
private struct AgentPicker: View {
    @EnvironmentObject private var board: BoardModel
    @EnvironmentObject private var messages: MessagesModel
    @State private var search = ""
    var body: some View {
        let first = board.suggestions, rest = board.candidates.filter { !first.contains($0) }
        let found = (first + rest).filter { search.isEmpty || messages.name($0).localizedStandardContains(search) || $0.id.contains(search) }
        VStack(alignment: .leading, spacing: 10) {
            TextField("Find an agent you text", text: $search).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(found) { c in
                        Button { withAnimation(Glass.open) { board.add(c) } } label: {
                            HStack(spacing: 10) {
                                Face(conversation: c, size: 30)
                                VStack(alignment: .leading, spacing: 1) { Text(messages.name(c)).font(.system(size: 13, weight: .medium)); Caption(c.preview) }
                                Spacer()
                                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 5).contentShape(.rect)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Add \(messages.name(c))")
                    }
                    if found.isEmpty { Caption(messages.conversations == nil ? "Messages isn't connected yet." : "Text the agent once first, then it shows up here.").padding(.vertical, 8) }
                }
            }
            .frame(height: 280)
        }
        .padding(16).frame(width: 330)
    }
}

// MARK: One task

struct BoardTaskPage: View {
    let task: BoardTask
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 16) {
                RoundButton(symbol: "chevron.left", label: "Back (Esc)", size: 42) { desk.back() }
                Text(task.goal).font(.system(size: 28, weight: .light)).lineLimit(2).minimumScaleFactor(0.7)
                Spacer()
                Button(task.done ? "Reopen" : "Mark done") { board.setDone(task.id, !task.done) }.buttonStyle(.glass).controlSize(.large)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 26) { ForEach(task.steps) { step($0) } }.padding(24).frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom).defaultScrollAnchor(.top, for: .alignment)
            .scrollIndicators(.never)
            .clipShape(.rect(cornerRadius: Glass.radius))
            .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        }
        .frame(maxWidth: 900)
        .padding(.horizontal, Glass.gutter).padding(.top, 52).padding(.bottom, DashboardView.dock)
        .frame(maxWidth: .infinity)
    }

    private func step(_ s: BoardStep) -> some View {
        let agent = board.agent(s.agent), replies = board.replies[s.id] ?? []
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .trailing, spacing: 5) {
                Text("To \(agent.name)").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                Text(s.text).lineSpacing(2).textSelection(.enabled).foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Glass.accent.opacity(s.state == .sent ? 1 : 0.6), in: .rect(cornerRadius: 19))
                if s.state == .failed {
                    Text(s.error ?? "It didn't go out.").font(.system(size: 11.5)).foregroundStyle(Glass.bad)
                    Button("Send again") { board.retry(task.id) }.buttonStyle(.glass).controlSize(.small)
                } else if board.undelivered.contains(s.id) {
                    Text("Not delivered").font(.system(size: 11.5)).foregroundStyle(Glass.bad)
                    if s.id == task.steps.last?.id, !task.done { Button("Send again") { board.drafts[task.id] = .init(agent: s.agent, text: s.text, suggested: ""); board.pass(task.id) }.buttonStyle(.glass).controlSize(.small) }
                }
            }
            .font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 120)
            HStack(alignment: .top, spacing: 12) {
                AgentFace(agent: agent, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(agent.name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).padding(.leading, 2)
                    ForEach(replies) { BubbleView(bubble: $0, sender: nil, note: nil) }
                    if replies.isEmpty { Text(waiting(s, agent.name)).font(.system(size: 13)).foregroundStyle(.secondary).padding(.leading, 2) }
                }
            }
        }
    }

    private func waiting(_ s: BoardStep, _ name: String) -> String {
        switch s.state {
        case .queued: board.blocker(task).map { "Goes out when \(name) is done with “\($0.goal)”." } ?? "Waiting to send."
        case .sending: "Sending…"
        case .failed: "Nothing sent yet."
        case .sent: s.until == nil && !task.done ? "No reply yet." : "Didn't reply."
        }
    }
}

/// The bar while a task is open: choose who gets the next message, check it, send it.
struct BoardBar: View {
    let task: BoardTask
    @EnvironmentObject private var board: BoardModel
    @FocusState private var typing: Bool

    var body: some View {
        let draft = board.drafts[task.id], chosen = draft?.agent ?? task.steps.last?.agent ?? ""
        let text = Binding(get: { board.drafts[task.id]?.text ?? "" }, set: { new in
            if board.drafts[task.id] == nil { board.drafts[task.id] = .init(agent: chosen, text: new, suggested: "") } else { board.drafts[task.id]?.text = new }
        })
        let busy = [.queued, .sending].contains(task.steps.last?.state ?? .sent)
        let ready = !busy && !text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(alignment: .bottom, spacing: 12) {
            Menu {
                ForEach(board.agents) { a in Button(a.id == task.steps.last?.agent ? "Reply to \(a.name)" : "Pass to \(a.name)") { board.choose(a.id, for: task.id); typing = true } }
            } label: {
                HStack(spacing: 8) {
                    AgentFace(agent: board.agent(chosen), size: 30)
                    Text(board.agent(chosen).name).font(.system(size: 14, weight: .semibold))
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                }
                .contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().padding(.bottom, 3)
            .accessibilityLabel("Send to \(board.agent(chosen).name)")
            TextField(busy ? "Waiting for the last message to go out" : "Reply, or pick another agent to pass it on", text: text, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...9).focused($typing).padding(.vertical, 8)
                .onSubmit { if ready { board.pass(task.id) } }
            Button { board.pass(task.id) } label: {
                Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold)).foregroundStyle(ready ? .white : .secondary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(ready ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary.opacity(0.08)))).contentShape(.circle)
            }
            .buttonStyle(.plain).disabled(!ready).accessibilityLabel("Send to \(board.agent(chosen).name)")
        }
        .padding(.leading, 14).padding(.trailing, 9).padding(.vertical, 9)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 27))
        .shadow(color: .black.opacity(0.1), radius: 18, y: 8)
        .frame(maxWidth: 740)
    }
}
