import SwiftUI

/// The bar you tell an agent something in. It appears when you pick an agent and goes away once you've sent.
/// An agent that isn't connected yet gets its setup here too.
struct ChatDock: View {
    var home = false
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var muse: MuseModel
    @EnvironmentObject private var instinct: TextAgentModel

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 12) {
                if home { bar; DictationTrouble(); setup } else { setup; DictationTrouble(); bar }
            }
        }
        .frame(maxWidth: 740)
    }

    private var bar: some View { ComposeBar(place: home ? .home : .page).shadow(color: .black.opacity(0.1), radius: 18, y: 8) }

    @ViewBuilder private var setup: some View {
        if desk.needsSetup(desk.agent) {
            Group { if desk.agent == .muse { MuseSetup() } else { TextAgentSetup(agent: instinct) } }
                .transition(.scale(scale: 0.94, anchor: home ? .top : .bottom).combined(with: .opacity))
        }
    }
}

/// Why the microphone isn't working.
struct DictationTrouble: View {
    @EnvironmentObject private var dictation: Dictation
    var body: some View {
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
}

/// Pick, type or speak, send.
struct ComposeBar: View {
    enum Place { case home, page, sidebar }
    let place: Place
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var dictation: Dictation
    /// Whether it's a reply depends on its tasks.
    @EnvironmentObject private var board: BoardModel
    @FocusState private var typing: Bool

    var body: some View {
        if place == .sidebar { bar.background(.primary.opacity(0.06), in: .rect(cornerRadius: 24)) }
        else { bar.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 27)) }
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
        if place == .home, let to = desk.chosen {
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
            if place != .sidebar { picker }
            TextField(dictation.state == .starting ? "Getting ready to listen…" : dictation.on ? "Listening…" : prompt, text: $desk.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...5).focused($typing)
                .onSubmit { desk.send(); if place == .sidebar { typing = true } }
                .accessibilityLabel("Message \(desk.agent.name)")

            if place == .page || place == .home && desk.agent != .team { target }
            if place != .sidebar, desk.hasConversation {
                Button { desk.openChat() } label: { Image(systemName: "text.bubble").font(.system(size: 15, weight: .medium)).frame(width: 36, height: 36).contentShape(.circle) }
                    .buttonStyle(.plain).help("Show the conversation").accessibilityLabel("Show the conversation")
            }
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
        .padding(.leading, 14).padding(.trailing, 9).padding(.vertical, place == .sidebar ? 6 : 9)
        .onAppear { typing = true }
        .onChange(of: desk.focusChat) { typing = true }
    }

    private var prompt: String {
        switch desk.agent {
        case .jarvis: "Lights, music, timers, anything…"
        case .claude: "Ask about or change this project…"
        case .muse: "Ask Muse anything…"
        case .instinct: "Ask Instinct anything…"
        case .builder: "Describe a change to your app…"
        case .team: desk.answering != nil && place == .sidebar ? "Reply to \(desk.taskAgent?.name ?? "it")…" : desk.taskAgent.map { "Give \($0.name) a task…" } ?? "Add an agent to the board first…"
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
