import SwiftUI

/// Pick an agent, type or speak, send. On a page it's the bar at the bottom and the conversation opens above it;
/// at home it's under the agents, who do the picking, and the conversation opens below.
struct ChatDock: View {
    var home = false
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var muse: MuseModel
    @EnvironmentObject private var instinct: TextAgentModel
    @EnvironmentObject private var dictation: Dictation
    /// Its tasks show under the bar.
    @EnvironmentObject private var board: BoardModel
    @FocusState private var typing: Bool

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 12) {
                if home { bar; trouble; conversation } else { conversation; trouble; bar }
            }
        }
        .frame(maxWidth: 740)
        .onChange(of: desk.focusChat) { typing = true }
        .onChange(of: desk.chatOpen) { if desk.chatOpen { desk.looked() } }
        .onChange(of: typing) { if typing, !desk.thread.lines.isEmpty { withAnimation(Glass.open) { desk.chatOpen = true } } }
    }

    @ViewBuilder private var conversation: some View {
        let grow = AnyTransition.scale(scale: 0.94, anchor: home ? .top : .bottom).combined(with: .opacity)
        if home, desk.chatOpen, desk.agent == .team, !desk.openTasks.isEmpty {
            OpenTasks().transition(grow)
        } else if desk.chatOpen, desk.needsSetup(desk.agent) {
            Group { if desk.agent == .muse { MuseSetup() } else { TextAgentSetup(agent: instinct) } }.transition(grow)
        } else if desk.chatOpen, !desk.thread.lines.isEmpty {
            AgentConversation(home: home).transition(grow)
        }
    }

    @ViewBuilder private var trouble: some View {
        if let problem = dictation.problem {
            HStack(spacing: 10) {
                Image(systemName: "mic.slash").foregroundStyle(Glass.warn)
                Text(problem).lineLimit(2)
                if dictation.blocked { Button("Open System Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) }.buttonStyle(.glass) }
                Button { dictation.dismissProblem() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).padding(5).contentShape(.rect) }.buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            .font(.system(size: 13)).padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 8).glassEffect(.regular, in: .capsule)
        }
    }

    private var microphone: some View {
        Button { desk.toggleSpeaking(); typing = true } label: {
            Image(systemName: dictation.on ? "waveform" : "mic").font(.system(size: 15, weight: .medium))
                .foregroundStyle(dictation.on ? .white : .primary).frame(width: 36, height: 36)
                .background(Circle().fill(dictation.on ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary.opacity(0.08))))
                // Swells with your voice.
                .background(Circle().fill(Glass.accent.opacity(0.25)).scaleEffect(1 + dictation.level * 0.55).animation(.easeOut(duration: 0.12), value: dictation.level).opacity(dictation.on ? 1 : 0))
                .contentShape(.circle)
        }
        .buttonStyle(.plain).disabled(dictation.state == .finishing)
        .help(dictation.on ? "Stop listening" : "Speak instead of typing (⌘D)").accessibilityLabel(dictation.on ? "Stop listening" : "Speak instead of typing")
    }

    @ViewBuilder private var picker: some View {
        if home, let to = desk.chosen {
            HStack(spacing: 8) {
                SpotFace(spot: to, working: desk.thread.busy, size: 30)
                Text(to.name).font(.system(size: 14, weight: .semibold))
            }
            .accessibilityElement(children: .combine)
        } else {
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
        }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            picker
            TextField(dictation.state == .starting ? "Getting ready to listen…" : dictation.on ? "Listening…" : prompt, text: $desk.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...5).focused($typing)
                .onSubmit { desk.send(); typing = true }
                .accessibilityLabel("Message \(desk.agent.name)")

            if !(home && desk.agent == .team) { target }
            microphone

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

/// What a text agent is on, with its answer, so a new task never waits behind a finished one without you knowing.
private struct OpenTasks: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel

    var body: some View {
        let tasks = desk.openTasks, name = desk.taskAgent?.name ?? ""
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(name)'s tasks").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { withAnimation(Glass.open) { desk.chatOpen = false } } label: { Image(systemName: "chevron.up").font(.system(size: 12.5, weight: .medium)).padding(4).contentShape(.rect) }
                    .buttonStyle(.plain).accessibilityLabel("Hide the tasks")
            }
            .padding(.bottom, 10)
            ForEach(Array(tasks.prefix(3).enumerated()), id: \.element.id) { i, t in
                if i > 0 { Rectangle().fill(.primary.opacity(0.08)).frame(height: 1).padding(.vertical, 12) }
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.goal).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        if let last = t.steps.last {
                            let said = board.text(last)
                            Text(said.isEmpty ? note(t, last, name) : said).font(.system(size: 14)).lineSpacing(3).lineLimit(8)
                                .foregroundStyle(said.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)).textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 8) {
                        Button(board.column(t) == .you ? "Reply" : "Open") { desk.openTask(t.id) }.buttonStyle(.glass)
                        if t.steps.last?.state == .sent { Button("Done") { board.setDone(t.id, true) }.buttonStyle(.glassProminent).tint(Glass.accent) }
                    }
                }
            }
            if tasks.count > 3 { Caption("\(tasks.count - 3) more on the board").padding(.top, 12) }
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        .shadow(color: .black.opacity(0.14), radius: 26, y: 12)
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

private struct AgentConversation: View {
    var home = false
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
                Button { withAnimation(Glass.open) { desk.chatOpen = false } } label: { Image(systemName: home ? "chevron.up" : "chevron.down").padding(4).contentShape(.rect) }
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
