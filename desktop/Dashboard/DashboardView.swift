import SwiftUI

struct RootView: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var messages: MessagesModel
    @EnvironmentObject private var board: BoardModel
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        ZStack(alignment: .bottom) {
            Backdrop()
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
            if desk.chatOpen {
                // A click anywhere else puts the chat away.
                Color.black.opacity(0.001).ignoresSafeArea()
                    .onTapGesture { withAnimation(Glass.open) { desk.chatOpen = false } }
                    .accessibilityHidden(true)
            }
            Group {
                if desk.page == .messages, let c = messages.open { MessageBar(conversation: c).id(c.id) }
                else if let t = task { BoardBar(task: t).id(t.id) } else { ChatDock() }
            }
            .padding(.bottom, 22).padding(.horizontal, Glass.gutter)
        }
        .overlay(alignment: .topTrailing) { NoticeStack() }
        .coordinateSpace(.named("window"))
        .frame(minWidth: 720, minHeight: 620)
    }

    private var task: BoardTask? { desk.page == .agents ? board.tasks.first { $0.id == board.open } : nil }
}

struct DashboardView: View {
    static let dock: CGFloat = 96
    static let header: CGFloat = 118

    var body: some View {
        GeometryReader { geo in
            let columns = geo.size.width >= 1080 ? 4 : geo.size.width >= 800 ? 3 : 2
            let rows = CGFloat(columns == 4 ? 3 : columns == 3 ? 4 : 6)
            // Fills the window when it can, scrolls when it can't.
            let row = max(186, (geo.size.height - Self.header - Self.dock - (rows - 1) * Glass.gap) / rows)
            ScrollView {
                VStack(spacing: 0) {
                    Greeting().frame(height: Self.header)
                    GlassEffectContainer(spacing: 0) {
                        Bento(columns: columns, rowHeight: min(row, 300)) {
                            FinanceCard()
                            AgentsCard()
                            MessagesCard()
                            AutomationsCard()
                            FitnessCard()
                            HouseCard()
                            ProjectsCard()
                            TodayCard()
                            MusicCard()
                            WatchCard()
                            ServersCard()
                        }
                    }
                }
                .frame(maxWidth: Glass.maxWidth)
                .padding(.horizontal, Glass.gutter)
                .padding(.bottom, Self.dock)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.never)
        }
    }
}

private struct Greeting: View {
    @EnvironmentObject private var notch: NotchModel
    private static let first = NSFullUserName().split(separator: " ").first.map(String.init)

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(context.date.formatted(.dateTime.weekday(.wide).month(.wide).day())).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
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
            .padding(.bottom, 20)
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }

    private func greeting(_ now: Date) -> String {
        let hour = Calendar.current.component(.hour, from: now)
        let hello = hour < 5 ? "Good night" : hour < 12 ? "Good morning" : hour < 18 ? "Good afternoon" : "Good evening"
        return Self.first.map { "\(hello), \($0)" } ?? hello
    }
}

// MARK: Cards

private struct FinanceCard: View {
    @EnvironmentObject private var desk: DeskModel
    @AppStorage("desk.hideMoney") private var hidden = false

    var body: some View {
        Card(page: .finance) {
            if let f = desk.finances {
                VStack(alignment: .leading, spacing: 4) {
                    Spacer(minLength: 0)
                    Hero(text: f.total.money(hidden: hidden), size: 38)
                    Caption("\(f.thisMonth.money(hidden: hidden)) on cards this month")
                    Bars(values: f.daily().map(\.spent), highlight: 29).frame(maxHeight: 44).padding(.top, 6)
                        .accessibilityLabel("Card spending each day for 30 days")
                }
            } else { Quiet(error: desk.financeError) }
        }
    }
}

private struct AgentsCard: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var board: BoardModel

    var body: some View {
        Card(page: .agents, span: 2) {
            if let all = desk.sessions {
                let working = all.count { $0.state == .working }
                let waiting = all.count { $0.state == .needsYou && $0.at > Date().addingTimeInterval(-3 * 86400) }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) {
                        HStack(spacing: -8) {
                            ForEach(DeskModel.Agent.own) { a in Orb(agent: a, working: busy(a, working), size: 34) }
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(working > 0 ? "\(working) working" : waiting > 0 ? "\(waiting) waiting on you" : "All quiet").font(.system(size: 24, weight: .light))
                            if working > 0, waiting > 0 { Caption("\(waiting) waiting on you") }
                        }
                        Spacer(minLength: 0)
                        if board.waitingOnYou + board.working > 0 {
                            HStack(spacing: 6) {
                                Circle().fill(board.waitingOnYou > 0 ? Glass.accent : Glass.good).frame(width: 8, height: 8)
                                Text(board.waitingOnYou > 0 ? "\(board.waitingOnYou) on the board for you" : "\(board.working) out on the board").font(.system(size: 12.5, weight: .medium))
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7).background(.primary.opacity(0.055), in: .capsule)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 10) {
                        ForEach(all.prefix(3)) { SessionChip(session: $0) }
                    }
                }
                .padding(.top, 10)
            } else { Quiet(error: nil) }
        }
    }

    private func busy(_ agent: DeskModel.Agent, _ working: Int) -> Bool {
        switch agent {
        case .jarvis: desk.threads[.jarvis]?.busy == true
        case .claude: working > 0 || desk.threads[.claude]?.busy == true
        case .builder: desk.jobs.contains { $0.status == "running" }
        case .muse, .instinct: desk.threads[agent]?.busy == true
        case .team: false
        }
    }
}

private struct SessionChip: View {
    let session: AgentSession
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            StateLabel(state: session.state, at: session.at)
            Text(session.title).font(.system(size: 12.5, weight: .medium)).lineLimit(2, reservesSpace: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 16))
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

private struct FitnessCard: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        Card(page: .fitness) {
            if let f = desk.fitness {
                HStack(spacing: 18) {
                    Ring(value: Double(f.readiness ?? 0) / 100) {
                        VStack(spacing: 0) {
                            Text(f.readiness.map(String.init) ?? "–").font(.system(size: 30, weight: .light)).monospacedDigit()
                            Text(f.staleDay ?? "Ready").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: 112)
                    VStack(alignment: .leading, spacing: 12) {
                        Small(value: Int(f.steps.last?.value ?? 0).formatted(), label: f.staleDay.map { "Steps, \($0)" } ?? "Steps")
                        Small(value: f.nights.first.map { String(format: "%.1f h", $0.hours) } ?? "–", label: "Last sleep")
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 8)
            } else { Quiet(error: desk.fitnessError) }
        }
    }
}

private struct Small: View {
    let value: String, label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(size: 17, weight: .medium)).monospacedDigit().lineLimit(1)
            Caption(label)
        }
    }
}

private struct HouseCard: View {
    @EnvironmentObject private var notch: NotchModel
    var body: some View {
        Card(page: .house) {
            if notch.lights.isEmpty { Quiet(error: notch.lightsError) } else {
                let on = notch.lights.count { $0.on }
                VStack(alignment: .leading, spacing: 14) {
                    Spacer(minLength: 0)
                    HStack(spacing: 12) {
                        ForEach(notch.lights.prefix(4)) { light in
                            Button { notch.toggle(light) } label: {
                                Image(systemName: light.dimmable ? "lightbulb.fill" : "powerplug.fill").font(.system(size: 18))
                                    .foregroundStyle(light.on ? Color(hex: 0x3A2A12) : .secondary)
                                    .frame(width: 48, height: 48)
                                    .background(Circle().fill(light.on ? AnyShapeStyle(light.glow) : AnyShapeStyle(.primary.opacity(0.08))))
                                    .shadow(color: light.on ? light.glow.opacity(0.9) : .clear, radius: 12)
                                    .contentShape(.circle)
                            }
                            .buttonStyle(.plain)
                            .help("\(light.name): \(light.on ? "on" : "off")")
                            .accessibilityLabel(light.name).accessibilityValue(light.on ? "On" : "Off")
                        }
                    }
                    Text(on == 0 ? "Lights are off" : on == notch.lights.count ? "Every light is on" : "\(on) of \(notch.lights.count) on")
                        .font(.system(size: 20, weight: .light))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeOut(duration: 0.2), value: on)
            }
        }
    }
}

private struct ProjectsCard: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        Card(page: .projects) {
            if let all = desk.projects {
                let active = all.filter { $0.thisMonth > 0 }
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(all.prefix(3)) { p in
                            VStack(spacing: 9) {
                                ProjectIcon(project: p, size: 56)
                                Text(p.name).font(.system(size: 11.5, weight: .medium)).multilineTextAlignment(.center).lineLimit(2, reservesSpace: true)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    Spacer(minLength: 0)
                    Caption("\(active.count) active this month, \(active.reduce(0) { $0 + $1.thisMonth }) commits")
                }
            } else { Quiet(error: nil) }
        }
    }
}

private struct TodayCard: View {
    @EnvironmentObject private var notch: NotchModel
    var body: some View {
        Card(page: .today) {
            if !notch.calendarAccess {
                Quiet(error: "Allow calendar access in System Settings.")
            } else {
                let next = notch.events.first { !$0.allDay && Calendar.current.isDateInToday($0.start) }
                VStack(alignment: .leading, spacing: 6) {
                    Spacer(minLength: 0)
                    if let next {
                        Hero(text: next.start.formatted(date: .omitted, time: .shortened), size: 34)
                        HStack(spacing: 8) {
                            Capsule().fill(next.color).frame(width: 4, height: 32)
                            Text(next.title).font(.system(size: 13.5, weight: .medium)).lineLimit(2)
                        }
                    } else {
                        Hero(text: Date().formatted(.dateTime.day()), size: 54)
                        Caption(notch.events.first { $0.allDay && $0.start <= Date() }?.title ?? "Nothing left today")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct MusicCard: View {
    @EnvironmentObject private var notch: NotchModel
    var body: some View {
        Card(page: .music) {
            if let p = notch.playing {
                HStack(alignment: .bottom, spacing: 14) {
                    Artwork(url: p.image, size: 96, radius: 16).shadow(color: .black.opacity(0.25), radius: 10, y: 5)
                    VStack(alignment: .leading, spacing: 3) {
                        RoundButton(symbol: p.isPlaying ? "pause.fill" : "play.fill", label: p.isPlaying ? "Pause" : "Play", size: 36) { notch.control("toggle") }
                        Spacer(minLength: 0)
                        Text(p.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        Caption(p.subtitle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
                .frame(maxHeight: .infinity, alignment: .bottom)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Spacer(minLength: 0)
                    if !notch.playlists.isEmpty {
                        HStack(spacing: 9) {
                            ForEach(notch.playlists.prefix(3)) { list in
                                Artwork(url: list.image, size: 66, radius: 14).shadow(color: .black.opacity(0.16), radius: 6, y: 3)
                            }
                        }
                    }
                    Text(notch.spotifyStatus == "connected" ? "Nothing playing" : "Spotify is disconnected").font(.system(size: 20, weight: .light))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .task { await notch.loadPlaylists() }
            }
        }
    }
}

private struct WatchCard: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        Card(page: .watch) {
            if let titles = desk.titles, !titles.isEmpty {
                let coming = titles.count { !$0.ready && $0.progress > 0 }
                VStack(alignment: .leading, spacing: 0) {
                    ZStack {
                        ForEach(Array(titles.prefix(3).enumerated()).reversed(), id: \.element.id) { i, t in
                            Poster(url: t.poster, width: 68).rotationEffect(.degrees(Double(i - 1) * 9), anchor: .bottom).offset(x: CGFloat(i - 1) * 48, y: i == 1 ? -12 : -6)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Caption(coming > 0 ? "\(coming) downloading" : "\(titles.count { $0.ready }) ready to watch")
                }
            } else { Quiet(error: desk.watchError ?? (desk.titles == nil ? nil : "No movies or shows yet.")) }
        }
    }
}

private struct ServersCard: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        Card(page: .servers) {
            if let pis = desk.pis, let main = pis.first {
                let services = pis.flatMap(\.services), down = services.filter { !$0.up }
                ZStack(alignment: .topTrailing) {
                    Glass.image(main.board).resizable().scaledToFit().frame(width: 132)
                        .rotationEffect(.degrees(-8)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Spacer(minLength: 0)
                        HStack(spacing: 7) {
                            Image(systemName: down.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(down.isEmpty ? Glass.good : Glass.warn)
                            Text(down.isEmpty ? "All healthy" : down.count == 1 ? "\(down[0].name) is down" : "\(down.count) down").font(.system(size: 20, weight: .light)).lineLimit(1)
                        }
                        Caption("\(services.count) services, \(main.temperature.map { "\(Int($0))°C" } ?? "running")")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Quiet(error: desk.piError) }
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

/// Thin bars with no axis, for a card.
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
