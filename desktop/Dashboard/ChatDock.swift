import SwiftUI

/// The bar at the bottom of every screen: pick an agent, type, send. The conversation opens above it.
struct ChatDock: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var muse: MuseModel
    @EnvironmentObject private var instinct: TextAgentModel
    @FocusState private var typing: Bool

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 12) {
                if desk.chatOpen, desk.needsSetup(desk.agent) {
                    Group { if desk.agent == .muse { MuseSetup() } else { TextAgentSetup(agent: instinct) } }.transition(.scale(scale: 0.94, anchor: .bottom).combined(with: .opacity))
                } else if desk.chatOpen, !desk.thread.lines.isEmpty {
                    AgentConversation().transition(.scale(scale: 0.94, anchor: .bottom).combined(with: .opacity))
                }
                bar
            }
        }
        .frame(maxWidth: 740)
        .onChange(of: desk.focusChat) { typing = true }
        .onChange(of: desk.chatOpen) { if desk.chatOpen { desk.looked() } }
        .onChange(of: typing) { if typing, !desk.thread.lines.isEmpty { withAnimation(Glass.open) { desk.chatOpen = true } } }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(DeskModel.Agent.allCases) { a in
                    Button("\(a.name): \(a.role.lowercased())") { desk.talk(to: a) }
                }
            } label: {
                HStack(spacing: 8) {
                    Orb(agent: desk.agent, working: desk.thread.busy, size: 30)
                    Text(desk.agent.name).font(.system(size: 14, weight: .semibold))
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                }
                .contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Agent: \(desk.agent.name)")

            TextField(prompt, text: $desk.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...5).focused($typing)
                .onSubmit { desk.send(); typing = true }
                .accessibilityLabel("Message \(desk.agent.name)")

            target

            let ready = !desk.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let stops = desk.thread.busy && !(desk.agent.takesMore && ready)
            Button { stops ? desk.stop() : desk.send() } label: {
                Image(systemName: stops ? "stop.fill" : "arrow.up").font(.system(size: 14, weight: .bold))
                    .foregroundStyle(ready || desk.thread.busy ? .white : .secondary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(ready || desk.thread.busy ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary.opacity(0.08))))
                    .contentShape(.circle)
            }
            .buttonStyle(.plain).disabled(!ready && !stops)
            .accessibilityLabel(stops ? "Stop" : "Send")
        }
        .padding(.leading, 14).padding(.trailing, 9).padding(.vertical, 9)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 27))
        .shadow(color: .black.opacity(0.1), radius: 18, y: 8)
    }

    private var prompt: String {
        switch desk.agent {
        case .jarvis: "Lights, music, timers, anything…"
        case .claude: "Ask about or change this project…"
        case .muse: "Ask Muse anything…"
        case .instinct: "Ask Instinct anything…"
        case .builder: "Describe a change to your app…"
        case .team: desk.taskAgent.map { "Give \($0.name) a task…" } ?? "Add an agent to the board first…"
        }
    }

    /// Where the message goes: a project for Claude, an app for the builder.
    @ViewBuilder private var target: some View {
        switch desk.agent {
        case .jarvis, .muse, .instinct: EmptyView()
        case .claude:
            Picker("Project", selection: Binding(get: { desk.target?.id }, set: { desk.claudeProject = $0 })) {
                ForEach(desk.projects ?? []) { Text($0.name).tag(Optional($0.id)) }
            }
            .labelsHidden().buttonStyle(.borderless).fixedSize().disabled(desk.thread.busy)
        case .builder:
            Picker("App", selection: $desk.builderApp) {
                ForEach(DeskModel.builderApps, id: \.0) { Text($0.1).tag($0.0) }
            }
            .labelsHidden().buttonStyle(.borderless).fixedSize().disabled(desk.thread.busy)
        case .team:
            if let first = desk.taskAgent {
                Picker("Agent", selection: Binding(get: { first.id }, set: { desk.boardAgent = $0 })) {
                    ForEach(desk.board.agents) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().buttonStyle(.borderless).fixedSize()
            }
        }
    }
}

private struct AgentConversation: View {
    @EnvironmentObject private var desk: DeskModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text(desk.agent.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if desk.agent == .claude, let session = desk.thread.session, !desk.thread.busy {
                    Button("Continue in Claude") { desk.openInClaude(session) }
                }
                if desk.agent == .muse { Button("Email settings") { withAnimation(Glass.open) { desk.muse.editing = true } } }
                if desk.agent == .instinct { Button("Change conversation") { withAnimation(Glass.open) { desk.instinct.choosing = true } } }
                Button("New chat") { withAnimation(Glass.open) { desk.newChat(); desk.chatOpen = false } }
                Button { withAnimation(Glass.open) { desk.chatOpen = false } } label: { Image(systemName: "chevron.down").padding(4).contentShape(.rect) }
                    .accessibilityLabel("Hide the conversation")
            }
            .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(desk.thread.lines) { line in
                        if line.role == .you {
                            Text(line.text).padding(.horizontal, 14).padding(.vertical, 9)
                                .background(.primary.opacity(0.08), in: .rect(cornerRadius: 18))
                                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 80)
                        } else {
                            let last = line.id == desk.thread.lines.last?.id
                            VStack(alignment: .leading, spacing: 6) {
                                if !line.text.isEmpty { Text(Self.markdown(line.text)).lineSpacing(3) }
                                if line.failed { Label("That didn't go through", systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(Glass.bad) }
                                if last, desk.thread.busy, line.text.isEmpty || desk.thread.activity != nil {
                                    HStack(spacing: 8) { ProgressView().controlSize(.mini); Text(desk.thread.activity ?? "Thinking…").foregroundStyle(.secondary) }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 40)
                        }
                    }
                }
                .font(.system(size: 14)).textSelection(.enabled)
                .padding(.horizontal, 22).padding(.bottom, 20)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: rows < 14)
        }
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        .shadow(color: .black.opacity(0.14), radius: 26, y: 12)
    }

    /// Roughly how many rows of text there are: a short conversation hugs its words, a long one scrolls.
    private var rows: Int {
        desk.thread.lines.reduce(0) { n, l in n + 1 + l.text.components(separatedBy: "\n").reduce(0) { $0 + 1 + $1.count / 85 } }
    }

    /// Bold, italics, code and links, with the line breaks kept.
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
