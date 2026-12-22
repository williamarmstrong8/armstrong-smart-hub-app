import SwiftUI

struct RootView: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var messages: MessagesModel
    @EnvironmentObject private var board: BoardModel
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { geo in
            // With room, the page makes way for the sidebar; in a small window the sidebar floats over it.
            let side = desk.chatOpen && geo.size.width >= 1120 ? AgentSidebar.width + 14 : 0
            ZStack(alignment: .bottom) {
                Backdrop()
                content.padding(.trailing, side)
                if desk.barOpen, desk.page != nil {
                    // A click anywhere else puts the bar away.
                    Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { desk.closeBar() }.accessibilityHidden(true)
                }
                Group {
                    if desk.page == .messages, let c = messages.open { MessageBar(conversation: c).id(c.id) }
                    else if let t = task { BoardBar(task: t).id(t.id) }
                    else if desk.page == nil { GlanceStrip() }
                    else if desk.barOpen { ChatDock().transition(still ? .opacity : .move(edge: .bottom).combined(with: .opacity)) }
                }
                .padding(.bottom, 22).padding(.horizontal, Glass.gutter).padding(.trailing, side)
            }
            .overlay(alignment: .topTrailing) { if desk.page != nil { NoticeStack().padding(.trailing, side) } }
            .overlay(alignment: .top) { if desk.page == nil { NoticeToast().padding(.trailing, side) } }
            .overlay(alignment: .trailing) {
                if desk.chatOpen { AgentSidebar().padding(14).ignoresSafeArea().transition(still ? .opacity : .move(edge: .trailing).combined(with: .opacity)) }
            }
        }
        .coordinateSpace(.named("window"))
        .frame(minWidth: 720, minHeight: 620)
    }

    private var content: some View {
        ZStack {
            if desk.page == .messages, let c = messages.open {
                ThreadPage(conversation: c)
                    .transition(still ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
            } else if let t = task {
                BoardTaskPage(task: t)
                    .transition(still ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
            } else if let page = desk.page {
                PageView(page: page)
                    .transition(still ? .opacity : .scale(scale: 0.86, anchor: desk.origin).combined(with: .opacity))
            } else {
                DashboardView()
                    .transition(still ? .opacity : .scale(scale: 1.05, anchor: desk.origin).combined(with: .opacity))
            }
        }
    }

    private var task: BoardTask? { desk.page == .agents ? board.tasks.first { $0.id == board.open } : nil }
}

/// Home: your agents out in the open with the message bar under them, then what you pinned beside the day.
struct DashboardView: View {
    static let dock: CGFloat = 96
    @EnvironmentObject private var desk: DeskModel

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    Greeting().frame(height: 88)
                    Stage().padding(.top, 18)
                    if desk.chatOpen {
                        // The sidebar takes the day's place.
                        PinBoard().padding(.top, 32)
                    } else if geo.size.width >= 980 {
                        HStack(alignment: .top, spacing: 30) { PinBoard(); DayRail().frame(width: 320) }.padding(.top, 32)
                    } else {
                        VStack(spacing: 30) { PinBoard(); DayRail() }.padding(.top, 32)
                    }
                }
                .frame(maxWidth: 1320)
                .padding(.horizontal, Glass.gutter)
                .padding(.bottom, Self.dock)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                // A click on the photograph puts the bar away.
                .background { Color.clear.contentShape(.rect).onTapGesture { desk.closeBar() } }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.never)
            // What scrolls fades out above the strip instead of showing through it.
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 26)
                    Color.clear.frame(height: 70)
                }
                .ignoresSafeArea()
            }
        }
    }
}

private struct Greeting: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var notch: NotchModel
    private static let first = NSFullUserName().split(separator: " ").first.map(String.init)

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text([context.date.formatted(.dateTime.weekday(.wide).month(.wide).day()), desk.whereabouts.flatMap { $0.stale ? nil : $0.line }].compactMap { $0 }.joined(separator: "  ·  ")).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    Text(greeting(context.date)).font(.system(size: 36, weight: .light))
                }
                Spacer()
                if let w = notch.weather {
                    HStack(spacing: 10) {
                        WeatherIcon(weather: w, size: 24)
                        Text("\(w.temp)°").font(.system(size: 36, weight: .light)).monospacedDigit()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(w.temp) degrees, \(w.label)")
                    .help("\(w.label), feels like \(w.feelsLike)°")
                }
            }
            .padding(.horizontal, 6)
                        .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }

    private func greeting(_ now: Date) -> String {
        let hour = Calendar.current.component(.hour, from: now)
        let hello = hour < 5 ? "Good night" : hour < 12 ? "Good morning" : hour < 18 ? "Good afternoon" : "Good evening"
        return Self.first.map { "\(hello), \($0)" } ?? hello
    }
}

// MARK: The agents

struct SpotFace: View {
    let spot: DeskModel.Spot
    var working = false
    var size: CGFloat
    var body: some View {
        if let own = spot.own { Orb(agent: own, working: working, size: size) } else { AgentFace(agent: BoardAgent(id: spot.id, name: spot.name), size: size) }
    }
}

/// Every agent, what it's doing, and one bar to tell the chosen one something.
private struct Stage: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel
    @State private var adding = false

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(desk.spots) { AgentSpot(spot: $0) }
                Button { adding = true } label: {
                    VStack(spacing: 12) {
                        Image(systemName: "plus").font(.system(size: 20, weight: .light)).frame(width: 68, height: 68)
                            .background(Circle().strokeBorder(.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1.2, dash: [4, 4]))).contentShape(.circle)
                        Text("Add").font(.system(size: 15))
                    }
                    .foregroundStyle(.secondary).padding(.vertical, 8)
                }
                .buttonStyle(.plain).frame(maxWidth: 110).help("Add an agent you text").accessibilityLabel("Add an agent you text")
                .popover(isPresented: $adding, arrowEdge: .bottom) { AgentPicker() }
            }
            if desk.barOpen { ChatDock(home: true).transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity)) }
        }
    }
}

private struct AgentSpot: View {
    let spot: DeskModel.Spot
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel
    @EnvironmentObject private var dictation: Dictation
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var hovering = false
    @State private var target = false

    var body: some View {
        let chosen = desk.chosen?.id == spot.id, now = status, notice = desk.notices.first { $0.id == spot.id }, open = desk.barOpen || desk.chatOpen
        let listening = chosen && dictation.on
        Button { desk.tap(spot) } label: {
            VStack(spacing: 12) {
                SpotFace(spot: spot, working: now.working, size: 68)
                    .overlay(alignment: .topTrailing) {
                        if let notice {
                            Text("\(notice.count)").font(.system(size: 11.5, weight: .bold)).monospacedDigit().foregroundStyle(.white)
                                .padding(.horizontal, 6).frame(minWidth: 21, minHeight: 21).background(Glass.accent, in: .capsule).offset(x: 6, y: -4)
                                .accessibilityLabel("\(notice.count) new")
                                .transition(.scale.combined(with: .opacity))
                        } else if now.working {
                            Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).symbolEffect(.variableColor.iterative, isActive: !still)
                                .frame(width: 26, height: 22).background(.regularMaterial, in: .capsule).offset(x: 8, y: -4)
                                .accessibilityLabel("Working").transition(.scale.combined(with: .opacity))
                        }
                    }
                    .scaleEffect(target ? 1.14 : chosen && desk.barOpen ? 1.08 : hovering && !still ? 1.05 : 1)
                    .shadow(color: .black.opacity(0.14), radius: 12, y: 7)
                VStack(spacing: 3) {
                    Text(spot.name).font(.system(size: 15, weight: chosen && open ? .semibold : .medium)).lineLimit(1)
                    Text(now.text).font(.system(size: 12)).foregroundStyle(now.loud ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .lineLimit(2, reservesSpace: true).multilineTextAlignment(.center).frame(maxWidth: 168)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 8).frame(maxWidth: .infinity).contentShape(.rect)
            // While you're telling one something, the others step back.
            .opacity(desk.barOpen && !chosen && !hovering && !target ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) {
            if listening || hovering {
                Button { listening ? desk.toggleSpeaking() : desk.speak(to: spot) } label: {
                    Image(systemName: listening ? "waveform" : "mic.fill").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(listening ? .white : .primary).frame(width: 30, height: 30)
                        .background(listening ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.regularMaterial), in: .circle).contentShape(.circle)
                }
                .buttonStyle(.plain).offset(x: 30, y: 52)
                .help(listening ? "Stop listening" : "Speak to \(spot.name)").accessibilityLabel(listening ? "Stop listening" : "Speak to \(spot.name)")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: hovering)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: target)
        .onHover { hovering = $0 }
        // A pin, or any text from another app.
        .dropDestination(for: String.self) { items, _ in
            guard let text = items.first else { return false }
            return desk.hand(dropped: text, to: spot)
        } isTargeted: { target = $0 }
        .help(notice.map { String($0.preview.characters) } ?? "Tell \(spot.name) something")
        .contextMenu {
            Button("Message \(spot.name)") { desk.talk(to: spot) }
            Button("Speak to \(spot.name)") { desk.speak(to: spot) }
            if notice != nil { Button("Mark reply as seen") { desk.dismiss(spot.id) } }
            Divider()
            Button("Everything your agents are doing") { desk.open(.agents) }
        }
    }

    /// What it's doing right now, in a few words. Loud when there's something for you.
    private var status: (text: String, working: Bool, loud: Bool) {
        guard let own = spot.own else {
            if let n = desk.notices.first(where: { $0.id == spot.id }) { return (String(n.preview.characters), false, true) }
            let tasks = board.tasks.filter { !$0.done && $0.steps.last?.agent == spot.id }
            let waiting = tasks.count { $0.steps.last?.state == .queued }
            if waiting > 0, tasks.contains(where: { board.column($0) == .you }) { return ("\(waiting) waiting to send. Finish the last one first", false, true) }
            if let t = tasks.first(where: { board.column($0) == .you }) {
                return (t.steps.last.map { $0.state == .failed || board.undelivered.contains($0.id) } == true ? "Didn't get: \(t.goal)" : "Replied: \(t.goal)", false, true)
            }
            if let t = tasks.first(where: { board.column($0) == .working }) { return ("On: \(t.goal)", true, false) }
            return (spot.role, false, false)
        }
        let thread = desk.threads[own]
        if let n = desk.notices.first(where: { $0.id == own.rawValue }) { return (String(n.preview.characters), thread?.busy == true, true) }
        if thread?.busy == true { return (thread?.activity ?? "Thinking…", true, false) }
        if desk.needsSetup(own) { return ("Not connected", false, false) }
        switch own {
        case .claude:
            let all = desk.sessions ?? [], working = all.count { $0.state == .working }, waiting = desk.waitingSessions.count
            let parts = [working > 0 ? "\(working) working" : nil, waiting > 0 ? "\(waiting) waiting on you" : nil].compactMap { $0 }
            return (parts.isEmpty ? own.role : parts.joined(separator: ", "), working > 0, waiting > 0)
        case .builder:
            if let job = desk.jobs.first(where: { $0.status == "running" }) { return ("Building: \(job.request)", true, false) }
            if let job = desk.jobs.first(where: { $0.status == "queued" }) { return (desk.builderOnline ? "Next: \(job.request)" : "Offline. Waiting: \(job.request)", desk.builderOnline, false) }
            return (own.role, false, false)
        default: return (own.role, false, false)
        }
    }
}

// MARK: The day

/// One pane down the side: what's next, Claude when it wants you, your body, what you're building, the next automation.
private struct DayRail: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var notch: NotchModel
    @EnvironmentObject private var automations: AutomationsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section(.today) {
                let left = notch.events.filter { Calendar.current.isDateInToday($0.start) || $0.start < Date() }
                if !notch.calendarAccess { Caption("Allow calendar access in System Settings") }
                else if left.isEmpty { Text("Nothing left today").font(.system(size: 14)) }
                ForEach(Array(left.prefix(3).enumerated()), id: \.offset) { _, e in
                    HStack(spacing: 10) {
                        Capsule().fill(e.color).frame(width: 4, height: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Caption(e.allDay ? "All day" : e.start.formatted(date: .omitted, time: .shortened))
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect).contextMenu { PinItem(.init(event: e), e.title) }
                }
            }
            // The ones at work are already counted under Claude's name.
            let sessions = desk.waitingSessions.prefix(3)
            if !sessions.isEmpty { line; section(.agents, title: "Claude needs you") { ForEach(sessions) { SessionRow(session: $0) } } }
            line
            section(.fitness, note: desk.fitness?.staleDay) {
                if let f = desk.fitness { Vitals(fitness: f) } else { Caption(desk.fitnessError == nil ? "Loading fitness…" : "Fitness isn't available") }
            }
            line
            section(.projects) {
                if let projects = desk.projects {
                    if projects.isEmpty { Caption("No projects on this Mac yet") }
                    ForEach(projects.prefix(3)) { p in
                        Button { desk.open(.projects); desk.project = p } label: {
                            HStack(spacing: 12) {
                                ProjectIcon(project: p, size: 38)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                    HStack(alignment: .firstTextBaseline) {
                                        Caption(p.commits.first?.message ?? "No commits yet")
                                        Spacer(minLength: 8)
                                        Caption(p.last.ago).fixedSize()
                                    }
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain).help("Open \(p.name)").contextMenu { PinItem(.init(project: p), p.name) }
                    }
                } else { Caption("Loading projects…") }
            }
            // Only when there's something to know.
            let stopped = automations.all != nil && !automations.clockRunning, bad = automations.troubled
            if stopped || bad > 0 {
                line
                section(.house, title: "Automations") { Label(stopped ? "The Pi's clock isn't answering" : "\(bad) didn't run last time", systemImage: "exclamationmark.triangle.fill").font(.system(size: 14, weight: .medium)).foregroundStyle(Glass.warn).lineLimit(1) }
            } else if let next = automations.next, let at = next.next {
                line
                section(.house, title: "Automations") {
                    HStack {
                        Text(next.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 8)
                        Caption(Calendar.current.isDateInToday(at) ? at.formatted(date: .omitted, time: .shortened) : at.formatted(.dateTime.weekday(.abbreviated).hour().minute())).fixedSize()
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
    }

    /// Steps over the week, with last night's sleep and how ready you are.
    private struct Vitals: View {
        let fitness: Fitness
        var body: some View {
            let week = Array(fitness.steps.suffix(7)), sleep = fitness.nights.first.map { Int(($0.hours * 60).rounded()) }
            HStack(alignment: .bottom, spacing: 16) {
                fact(Int(week.last?.value ?? 0).formatted(), "steps", size: 34)
                Spacer(minLength: 0)
                VStack(spacing: 5) {
                    Bars(values: week.map(\.value), highlight: week.count - 1).frame(height: 40)
                    HStack(spacing: 0) {
                        ForEach(week) { Text($0.at.formatted(.dateTime.weekday(.narrow))).font(.system(size: 10)).foregroundStyle(.secondary).frame(maxWidth: .infinity) }
                    }
                }
                .frame(width: 118).accessibilityElement(children: .ignore).accessibilityLabel("Steps each day this week")
            }
            HStack(spacing: 0) {
                fact(sleep.map { "\($0 / 60)h \($0 % 60)m" } ?? "–", "asleep").frame(maxWidth: .infinity, alignment: .leading)
                fact(fitness.readiness.map(String.init) ?? "–", "readiness").frame(maxWidth: .infinity, alignment: .leading)
                fact(fitness.restingHeart.map(String.init) ?? "–", "resting heart").frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        private func fact(_ value: String, _ label: String, size: CGFloat = 19) -> some View {
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.system(size: size, weight: size > 20 ? .light : .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                Caption(label)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private struct SessionRow: View {
        let session: AgentSession
        @EnvironmentObject private var desk: DeskModel
        @State private var hovering = false
        var body: some View {
            HStack(spacing: 8) {
                Button { desk.openInClaude(session.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle().fill(Glass.warn).frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Text(session.detail ?? "Waiting for your answer").font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).help("Open in Claude")
                if hovering {
                    Button { desk.putAway(session) } label: { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(.circle) }
                        .buttonStyle(.plain).help("Done with this").accessibilityLabel("Done with this")
                }
            }
            .onHover { hovering = $0 }
            .contextMenu {
                PinItem(.init(session: session), session.title)
                Button("Done with this", systemImage: "checkmark") { desk.putAway(session) }
            }
        }
    }

    private var line: some View { Rectangle().fill(.primary.opacity(0.08)).frame(height: 1).padding(.horizontal, 20) }

    private var chevron: some View { Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary) }

    private func section(_ page: Page, title: String? = nil, note: String? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Opens(page) {
                HStack {
                    Text(title ?? page.title).font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    if let note { Text(note).font(.system(size: 12)) }
                    chevron
                }
                .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Open \(page.title)")
            content()
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }
}

// MARK: The small things

/// Money, house, texts, movies, music and the Pis, a few words each.
private struct GlanceStrip: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var notch: NotchModel
    @EnvironmentObject private var messages: MessagesModel
    @AppStorage("desk.hideMoney") private var hidden = false

    var body: some View {
        HStack(spacing: 0) {
            glance(.finance, "creditcard", desk.finances.map { $0.total.money(hidden: hidden) } ?? missing(desk.financeError))
            let on = notch.lights.count { $0.on }
            glance(.house, on > 0 ? "house.fill" : "house", on > 0 ? "Smart Home, \(on) on" : nil)
            let unread = (messages.conversations ?? []).count { messages.unread($0) > 0 }
            glance(.messages, "message", messages.problem == .denied ? "Connect" : messages.problem != nil ? "Not available" : unread > 0 ? "\(unread) new" : nil, loud: unread > 0)
            let unrated = (desk.cityEvents?.events ?? []).count { $0.pick == nil }
            glance(.events, "ticket", desk.cityEvents == nil ? missing(desk.eventsError) : unrated > 0 ? "\(unrated) to rate" : nil, loud: unrated > 0)
            let coming = (desk.titles ?? []).count { !$0.ready && $0.progress > 0 }
            glance(.watch, "film", desk.titles.map { t in coming > 0 ? "\(coming) downloading" : "\(t.count { $0.ready }) ready" } ?? missing(desk.watchError))
            HStack(spacing: 0) {
                glance(.music, "music.note", notch.playing?.title)
                if let p = notch.playing {
                    Button { notch.control("toggle") } label: { Image(systemName: p.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 12)).frame(width: 30, height: 34).contentShape(.rect) }
                        .buttonStyle(.plain).padding(.trailing, 6).accessibilityLabel(p.isPlaying ? "Pause" : "Play")
                }
            }
            let down = (desk.pis ?? []).flatMap(\.services).filter { !$0.up }
            glance(.servers, down.isEmpty ? "server.rack" : "exclamationmark.triangle.fill", desk.pis == nil ? missing(desk.piError) : down.isEmpty ? "All healthy" : down.count == 1 ? "\(down[0].name) is down" : "\(down.count) down", loud: !down.isEmpty)
            glance(.brain, "brain", nil)
        }
        .padding(.horizontal, 8).frame(height: 50)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.08), radius: 14, y: 6)
        .frame(maxWidth: 940)
    }

    private func missing(_ error: String?) -> String? { error == nil ? nil : "Not available" }

    private func glance(_ page: Page, _ symbol: String, _ value: String?, loud: Bool = false) -> some View {
        Opens(page) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(loud ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.secondary))
                Text(value ?? page.title).font(.system(size: 13, weight: loud ? .semibold : .regular)).monospacedDigit().lineLimit(1)
            }
            .padding(.horizontal, 6).frame(maxWidth: .infinity).frame(height: 38)
        }
        .help(page.title).accessibilityLabel("\(page.title)\(value.map { ": \($0)" } ?? "")")
    }
}

/// Opens a page, growing it out of what you clicked.
private struct Opens<Label: View>: View {
    let page: Page
    let label: Label
    @EnvironmentObject private var desk: DeskModel
    @State private var hovering = false
    @State private var origin = UnitPoint.center

    init(_ page: Page, @ViewBuilder label: () -> Label) { self.page = page; self.label = label() }

    var body: some View {
        Button { desk.open(page, from: origin) } label: { label.contentShape(.rect) }
            .buttonStyle(.plain)
            .opacity(hovering ? 0.6 : 1)
            .onHover { hovering = $0 }
            .onGeometryChange(for: UnitPoint.self) { g in
                let f = g.frame(in: .named("window")), w = g.bounds(of: .named("window"))?.size ?? CGSize(width: 1, height: 1)
                return UnitPoint(x: f.midX / max(1, w.width), y: f.midY / max(1, w.height))
            } action: { origin = $0 }
    }
}

struct StateLabel: View {
    let state: AgentSession.State
    let at: Date
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(state == .working ? Glass.good : state == .needsYou ? Glass.warn : .primary.opacity(0.25)).frame(width: 7, height: 7)
            Text(state == .working ? "Working" : state == .needsYou ? "Needs you" : at.ago).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// Hierarchical rather than multicolor: the system's white moon and clouds vanish against the snow.
struct WeatherIcon: View {
    let weather: WeatherNow
    let size: CGFloat
    var body: some View {
        Image(systemName: weather.symbol).symbolRenderingMode(.hierarchical).font(.system(size: size))
            .foregroundStyle(weather.symbol.hasPrefix("sun") ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary))
    }
}

/// Thin bars with no axis.
struct Bars: View {
    let values: [Double]
    var highlight: Int?
    var body: some View {
        GeometryReader { geo in
            let top = max(values.max() ?? 1, 1), step = geo.size.width / CGFloat(max(1, values.count))
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(Array(values.enumerated()), id: \.offset) { i, v in
                    UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3)
                        .fill(Glass.accent.opacity(highlight == nil || highlight == i ? 1 : 0.55))
                        .frame(width: min(10, max(2, step - 3)), height: max(2, geo.size.height * (v / top)))
                        .frame(width: step)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .accessibilityElement()
    }
}
