import SwiftUI

/// What an agent said, down the side of the window. Opens from its notification, or by clicking an agent with news.
struct AgentSidebar: View {
    static let width: CGFloat = 400
    @EnvironmentObject private var desk: DeskModel
    /// Its tasks and their answers.
    @EnvironmentObject private var board: BoardModel

    var body: some View {
        VStack(spacing: 0) {
            header
            if desk.agent == .muse { MuseSignIn(live: desk.museLive) { answers } } else { answers }
        }
        .frame(width: Self.width)
        // It can float over cards, so it needs more body than plain glass.
        .background(.regularMaterial, in: .rect(cornerRadius: Glass.radius))
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        .shadow(color: .black.opacity(0.14), radius: 26, y: 10)
        .onChange(of: desk.chosen?.id) { desk.looked() }
        .accessibilityElement(children: .contain).accessibilityLabel("\(desk.chosen?.name ?? "Agent")'s answers")
    }

    private var answers: some View {
        VStack(spacing: 0) {
            ScrollView {
                Group { if desk.agent == .team { TaskList() } else { Lines() } }
                    .font(.system(size: 14)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 20)
            }
            .defaultScrollAnchor(.bottom).defaultScrollAnchor(.top, for: .alignment)
            .scrollIndicators(.never)
            VStack(spacing: 10) { DictationTrouble(); ComposeBar(place: .sidebar) }.padding(12)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let spot = desk.chosen {
                SpotFace(spot: spot, working: desk.thread.busy, size: 36)
                Text(spot.name).font(.system(size: 17, weight: .semibold))
            }
            Spacer(minLength: 0)
            Menu {
                if desk.agent == .claude, let session = desk.thread.session, !desk.thread.busy { Button("Continue in Claude") { desk.openInClaude(session) } }
                if desk.agent == .muse, desk.museLive.signedIn {
                    Button("Show Muse's page") { desk.museLive.showPage() }
                    if desk.muse.connected { Button(desk.museByEmail ? "Back to live chat" : "Use email instead") { desk.useEmail(!desk.museByEmail) } }
                }
                if desk.agent == .muse { Button("Email settings") { desk.muse.editing = true; desk.compose() } }
                if desk.agent == .instinct { Button("Change conversation") { desk.instinct.choosing = true; desk.compose() } }
                if desk.agent == .team { Button("Open the board") { desk.open(.agents) } } else if desk.agent != .muse || !desk.museIsLive { Button("New chat") { desk.newChat(); desk.compose() } }
            } label: { icon("ellipsis") }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
            Button { desk.closeChat() } label: { icon("xmark") }.buttonStyle(.plain).help("Close (Esc)").accessibilityLabel("Close")
        }
        .padding(.leading, 18).padding(.trailing, 12).padding(.vertical, 14)
    }
    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary).frame(width: 30, height: 30).contentShape(.circle)
    }
}

/// A conversation, yours on the right.
private struct Lines: View {
    @EnvironmentObject private var desk: DeskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if desk.thread.lines.isEmpty { Text("Nothing here yet.").foregroundStyle(.secondary) }
            ForEach(desk.thread.lines) { line in
                if line.role == .you {
                    Text(line.text).padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.primary.opacity(0.08), in: .rect(cornerRadius: 18))
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 50)
                } else {
                    let last = line.id == desk.thread.lines.last?.id
                    VStack(alignment: .leading, spacing: 6) {
                        if !line.text.isEmpty { Text(Self.markdown(line.text)).lineSpacing(3) }
                        if !line.choices.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(line.choices.enumerated()), id: \.offset) { _, c in Button(c) { desk.choose(c, under: line) }.buttonStyle(.glass) }
                            }
                            .disabled(desk.thread.activity == "Sending…")
                        }
                        if line.failed { Label("That didn't go through", systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(Glass.bad) }
                        if last, desk.thread.busy, line.text.isEmpty || desk.thread.activity != nil {
                            HStack(spacing: 8) { ProgressView().controlSize(.mini); Text(desk.thread.activity ?? "Thinking…").foregroundStyle(.secondary) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if last, !line.text.isEmpty, !line.failed, !desk.thread.busy, let spot = desk.chosen {
                        Button("Pin to home", systemImage: "pin") { desk.pins.add(.init(kind: .reply, id: spot.id), line.text) }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// Bold, italics, code and links, with the line breaks kept.
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// A text agent's unfinished tasks with its answers, so a new one never waits behind an answered one unnoticed.
private struct TaskList: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel

    var body: some View {
        let tasks = desk.openTasks, name = desk.taskAgent?.name ?? ""
        VStack(alignment: .leading, spacing: 0) {
            if tasks.isEmpty { Text("Nothing open with \(name).").foregroundStyle(.secondary) }
            ForEach(Array(tasks.enumerated()), id: \.element.id) { i, t in
                if i > 0 { Rectangle().fill(.primary.opacity(0.08)).frame(height: 1).padding(.vertical, 16) }
                VStack(alignment: .leading, spacing: 10) {
                    Text(t.goal).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).lineLimit(4)
                    if let last = t.steps.last {
                        let said = board.text(last)
                        Text(said.isEmpty ? note(t, last, name) : said).lineSpacing(3).foregroundStyle(said.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        HStack(spacing: 8) {
                            if last.state == .sent { Button("Mark done") { board.setDone(t.id, true) } }
                            if last.state == .failed { Button("Send again") { board.retry(t.id) } }
                            Button("Open on the board") { desk.openTask(t.id) }
                        }
                        .buttonStyle(.glass)
                    }
                }
            }
        }
    }

    private func note(_ t: BoardTask, _ s: BoardStep, _ name: String) -> String {
        switch s.state {
        case .queued: board.blocker(t).map { "Not sent yet. It goes out when “\($0.goal)” is done." } ?? "Waiting to send."
        case .sending: "Sending…"
        case .failed: s.error ?? "It didn't go out."
        case .sent: board.undelivered.contains(s.id) ? "The text wasn't delivered." : "\(name) hasn't answered yet."
        }
    }
}
