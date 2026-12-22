import Charts
import SwiftUI

/// A card's own page: a back button, its name, and more cards.
struct PageView: View {
    let page: Page
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var automations: AutomationsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 16) {
                    RoundButton(symbol: "chevron.left", label: "Back (Esc)", size: 42) { desk.back() }
                    Text(desk.project?.name ?? (page == .house ? automations.draft.map { $0.id == nil ? "New automation" : $0.name } : nil) ?? page.title).font(.system(size: 34, weight: .light)).lineLimit(1)
                    Spacer()
                    if page == .finance { HideMoney() }
                    if page == .messages { MessageSearch() }
                }
                switch page {
                case .finance: FinancePage()
                case .agents: AgentsPage()
                case .messages: MessagesPage()
                case .fitness: FitnessPage()
                case .house: HousePage()
                case .projects: if let p = desk.project { ProjectPage(project: p) } else { ProjectsPage() }
                case .today: WeekPage()
                case .music: MusicPage()
                case .watch: WatchPage()
                case .servers: ServersPage()
                case .brain: BrainPage()
                }
            }
            .frame(maxWidth: 1240, alignment: .leading)
            .padding(.horizontal, Glass.gutter)
            .padding(.top, 52)
            .padding(.bottom, DashboardView.dock + 20)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }
}

private struct Waiting: View {
    let error: String?
    var body: some View { Quiet(error: error).frame(height: 120).panel() }
}

private struct Heading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader) }
}

private func cards(_ width: CGFloat) -> [GridItem] { [GridItem(.adaptive(minimum: width), spacing: Glass.gap, alignment: .top)] }

/// One headline number on glass.
private struct Stat: View {
    let label: String, value: String
    var note: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Heading(label)
            Hero(text: value, size: 32)
            if let note { Caption(note) }
        }
        .panel(20)
    }
}

// MARK: Finance

private struct HideMoney: View {
    @AppStorage("desk.hideMoney") private var hidden = false
    var body: some View { RoundButton(symbol: hidden ? "eye.slash" : "eye", label: hidden ? "Show amounts" : "Hide amounts", size: 42) { hidden.toggle() } }
}

private struct FinancePage: View {
    @EnvironmentObject private var desk: DeskModel
    @AppStorage("desk.hideMoney") private var hidden = false
    @State private var picked: Date?

    var body: some View {
        if let f = desk.finances {
            VStack(alignment: .leading, spacing: Glass.gap) {
                HStack(alignment: .top, spacing: Glass.gap) {
                    VStack(alignment: .leading, spacing: 6) {
                        Heading("Everything")
                        Hero(text: f.total.money(hidden: hidden), size: 52)
                        if let at = f.asOf { Caption("Synced \(at.ago)") }
                        Spacer(minLength: 20)
                        ForEach([(Account.Kind.invested, "Invested"), (.cash, "Cash"), (.card, "Cards")], id: \.1) { kind, label in
                            HStack {
                                Text(label).foregroundStyle(.secondary)
                                Spacer()
                                Text(f.accounts.filter { $0.kind == kind }.reduce(0) { $0 + $1.balance }.money(hidden: hidden)).monospacedDigit()
                            }
                            .font(.system(size: 14)).padding(.vertical, 3)
                        }
                    }
                    .panel().frame(maxWidth: 380)
                    spending(f)
                }
                .frame(height: 330)

                ScrollView(.horizontal) {
                    HStack(spacing: Glass.gap) { ForEach(f.accounts.sorted { ($0.art == nil ? 1 : 0, -$0.balance) < ($1.art == nil ? 1 : 0, -$1.balance) }) { AccountTile(account: $0, hidden: hidden) } }
                        .padding(.vertical, 6)
                }
                .scrollIndicators(.never).scrollClipDisabled()

                HStack(alignment: .top, spacing: Glass.gap) {
                    merchants(f).panel()
                    recent(f).panel()
                }
            }
        } else { Waiting(error: desk.financeError) }
    }

    private func spending(_ f: Finances) -> some View {
        let days = f.daily()
        let day = picked.flatMap { p in days.first { Calendar.current.isDate($0.day, inSameDayAs: p) } }
        let change = f.thisMonth - f.lastMonthSoFar
        return VStack(alignment: .leading, spacing: 6) {
            Heading(day.map { $0.day.formatted(.dateTime.weekday(.wide).month().day()) } ?? "On cards this month")
            Hero(text: (day?.spent ?? f.thisMonth).money(hidden: hidden), size: 36)
            Caption(hidden || day != nil ? " " : "\(abs(change).money(hidden: false)) \(change > 0 ? "more" : "less") than this point last month")
            Chart(days) { d in
                BarMark(x: .value("Day", d.day, unit: .day), y: .value("Spent", d.spent), width: .fixed(12))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                    .foregroundStyle(Glass.accent.opacity(day == nil || day == d ? 1 : 0.35))
            }
            .chartXSelection(value: $picked)
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine().foregroundStyle(.primary.opacity(0.08))
                    AxisValueLabel { if !hidden, let n = v.as(Double.self) { Text(n.money(hidden: false)) } }
                }
            }
            .chartXAxis { AxisMarks(values: .stride(by: .day, count: 7)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated).day()) } }
            .padding(.top, 8)
        }
        .panel()
    }

    private func merchants(_ f: Finances) -> some View {
        let top = Array(f.topMerchants.prefix(7)), most = top.first?.spent ?? 1
        return VStack(alignment: .leading, spacing: 14) {
            Heading("Where it went this month")
            if top.isEmpty { Caption("No card charges yet this month.") }
            ForEach(top) { m in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(m.name).lineLimit(1)
                        Spacer()
                        Text(m.spent.money(hidden: hidden)).monospacedDigit()
                    }
                    .font(.system(size: 13.5))
                    GeometryReader { geo in
                        Capsule().fill(.primary.opacity(0.08))
                            .overlay(alignment: .leading) { Capsule().fill(Glass.accent).frame(width: max(4, geo.size.width * m.spent / most)) }
                    }
                    .frame(height: 5)
                }
                .help("\(m.visits) charge\(m.visits == 1 ? "" : "s")")
            }
        }
    }

    private func recent(_ f: Finances) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Heading("Latest")
            ForEach(f.transactions.prefix(9)) { t in
                HStack {
                    Text(t.payee).lineLimit(1)
                    if t.pending { Text("Pending").font(.system(size: 11)).foregroundStyle(.secondary) }
                    Spacer()
                    Text(t.posted.formatted(.dateTime.month(.abbreviated).day())).foregroundStyle(.secondary)
                    Text(t.amount.money(hidden: hidden, cents: true)).monospacedDigit().frame(minWidth: 84, alignment: .trailing)
                }
                .font(.system(size: 13.5))
            }
        }
    }
}

private struct AccountTile: View {
    let account: Account
    let hidden: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let art = account.art {
                Glass.image(art).resizable().scaledToFill().frame(width: 178, height: 112).clipShape(.rect(cornerRadius: 12)).shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            } else {
                Image(systemName: account.kind == .invested ? "chart.line.uptrend.xyaxis" : account.kind == .card ? "creditcard" : "building.columns")
                    .font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                    .frame(width: 178, height: 112).background(.primary.opacity(0.05), in: .rect(cornerRadius: 12))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(account.balance.money(hidden: hidden, cents: true)).font(.system(size: 18, weight: .medium)).monospacedDigit()
                Caption(account.name + (account.last4.map { " \($0)" } ?? "")).frame(width: 178, alignment: .leading)
            }
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius - 4))
        .help(account.institution)
    }
}

// MARK: Agents

private struct AgentsPage: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var muse: MuseModel
    @EnvironmentObject private var instinct: TextAgentModel
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: Glass.gap)], spacing: Glass.gap) {
                ForEach(DeskModel.Agent.own) { a in
                    Button { desk.talk(to: a) } label: {
                        HStack(spacing: 14) {
                            Orb(agent: a, working: busy(a), size: 56)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(a.name).font(.system(size: 22, weight: .light))
                                Caption(status(a))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(18).contentShape(.rect(cornerRadius: Glass.radius))
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Glass.radius))
                    }
                    .buttonStyle(.plain).help("Message \(a.name)")
                }
            }
            BoardSection()
            if let sessions = desk.sessions, !sessions.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Heading("Claude sessions").padding(.leading, 6)
                    LazyVGrid(columns: cards(270), spacing: Glass.gap) {
                        ForEach(sessions.sorted { ($0.state.rawValue, -$0.at.timeIntervalSince1970) < ($1.state.rawValue, -$1.at.timeIntervalSince1970) }.prefix(18)) { s in
                            Button { desk.openInClaude(s.id) } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    StateLabel(state: s.state, at: s.at)
                                    Text(s.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
                                    if let d = s.detail { Text(d).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(3) }
                                    Spacer(minLength: 0)
                                    Caption(s.project.replacingOccurrences(of: "-", with: " "))
                                }
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, minHeight: 142, maxHeight: 142, alignment: .topLeading)
                                .padding(18).contentShape(.rect(cornerRadius: 24))
                                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
                            }
                            .buttonStyle(.plain).help("Open in Claude").contextMenu { PinItem(.init(session: s), s.title) }
                        }
                    }
                }
            }
            if !desk.jobs.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Heading("Builder requests").padding(.leading, 6)
                    LazyVGrid(columns: cards(270), spacing: Glass.gap) {
                        ForEach(desk.jobs) { j in
                            VStack(alignment: .leading, spacing: 8) {
                                Label("\(j.status.capitalized), \(j.asked.ago)", systemImage: j.status == "done" ? "checkmark.circle.fill" : j.status == "failed" ? "xmark.circle.fill" : "clock.fill")
                                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                                Text(j.request).font(.system(size: 14, weight: .medium)).lineLimit(3)
                                if let d = j.detail { Text(d).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3) }
                            }
                            .frame(minHeight: 110, alignment: .top)
                            .panel(18)
                        }
                    }
                }
            }
        }
    }

    private func busy(_ a: DeskModel.Agent) -> Bool {
        if desk.threads[a]?.busy == true { return true }
        return a == .claude ? desk.sessions?.contains { $0.state == .working } == true : a == .builder && desk.jobs.contains { $0.status == "running" }
    }

    private func status(_ a: DeskModel.Agent) -> String {
        if a == .muse, !muse.connected { return "Not connected" }
        if a == .instinct, !instinct.connected { return "Not connected" }
        if a == .muse && muse.unread || a == .instinct && instinct.unread { return "New reply" }
        if busy(a) { return "Working" }
        return a == .builder && !desk.builderOnline ? "Offline" : a.role
    }
}

// MARK: Fitness

private struct FitnessPage: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        if let f = desk.fitness {
            VStack(alignment: .leading, spacing: Glass.gap) {
                HStack(spacing: Glass.gap) {
                    VStack(alignment: .leading, spacing: 14) {
                        Heading(f.staleDay.map { "Readiness, \($0)" } ?? "Readiness")
                        Ring(value: Double(f.readiness ?? 0) / 100, width: 15) {
                            VStack(spacing: 0) {
                                Hero(text: f.readiness.map(String.init) ?? "–", size: 56)
                                Text(f.readinessLevel?.capitalized ?? "").font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .panel().frame(width: 280)
                    Trend(title: "Heart rate", unit: "bpm", points: f.heart, floor: false)
                }
                .frame(height: 280)
                HStack(spacing: Glass.gap) {
                    Stat(label: "Resting heart", value: f.restingHeart.map { "\($0)" } ?? "–", note: "bpm")
                    Stat(label: "HRV", value: f.hrv.map { "\($0)" } ?? "–", note: "ms overnight")
                    Stat(label: "VO₂ max", value: f.vo2.map { String(format: "%.0f", $0) } ?? "–", note: "ml/kg/min")
                    Stat(label: "Body age", value: f.bodyAge.map { String(format: "%.0f", $0) } ?? "–", note: "years")
                }
                HStack(spacing: Glass.gap) {
                    Trend(title: "Body battery", unit: "%", points: f.batterySeries, floor: true)
                    DayBars(title: "Steps", bars: f.steps.map { ($0.at, $0.value) }, goal: Double(f.stepGoal)) { Int($0).formatted() }
                    DayBars(title: "Sleep", bars: f.nights.reversed().map { ($0.day, $0.hours) }, goal: nil) { String(format: "%.1f h", $0) }
                }
                .frame(height: 230)
                LazyVGrid(columns: cards(220), spacing: Glass.gap) {
                    ForEach(f.workouts) { w in
                        HStack(spacing: 14) {
                            Image(systemName: symbol(w.sport)).font(.system(size: 24, weight: .light)).foregroundStyle(Glass.accent).frame(width: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(w.sport.replacingOccurrences(of: "_", with: " ").capitalized).font(.system(size: 14.5, weight: .medium)).lineLimit(1)
                                Caption("\(w.minutes) min, \(w.at.formatted(.dateTime.month(.abbreviated).day()))")
                            }
                        }
                        .panel(18)
                    }
                }
                if let at = f.asOf { Caption("Shared by your iPhone, up to \(at.formatted(.dateTime.weekday(.wide).hour().minute()))").padding(.leading, 6) }
            }
        } else { Waiting(error: desk.fitnessError) }
    }

    private func symbol(_ sport: String) -> String {
        let s = sport.lowercased()
        if s.contains("run") { return "figure.run" }
        if s.contains("basketball") { return "figure.basketball" }
        if s.contains("walk") || s.contains("hik") { return "figure.walk" }
        if s.contains("cycl") || s.contains("bik") { return "figure.outdoor.cycle" }
        if s.contains("swim") { return "figure.pool.swim" }
        if s.contains("tennis") { return "figure.tennis" }
        if s.contains("train") || s.contains("strength") || s.contains("fitness") { return "figure.strengthtraining.traditional" }
        return "figure.mixed.cardio"
    }
}

/// A line over the day, with the value under the pointer.
private struct Trend: View {
    let title: String, unit: String
    let points: [Fitness.Point]
    let floor: Bool
    @State private var picked: Date?

    /// Points numbered by unbroken stretch: the line stops where the watch wasn't recording.
    private var stretches: [(Int, Fitness.Point)] {
        var n = 0
        return points.enumerated().map { i, p in
            if i > 0, p.at.timeIntervalSince(points[i - 1].at) > 45 * 60 { n += 1 }
            return (n, p)
        }
    }

    var body: some View {
        let near = picked.flatMap { p in points.min { abs($0.at.timeIntervalSince(p)) < abs($1.at.timeIntervalSince(p)) } }
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Heading(title)
                Spacer()
                if let near { Caption(near.at.formatted(date: .omitted, time: .shortened)) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Hero(text: (near ?? points.last).map { "\(Int($0.value))" } ?? "–", size: 30)
                Text(unit).font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            if points.isEmpty { Spacer() } else {
                Chart {
                    ForEach(stretches, id: \.1.id) { stretch, p in
                        LineMark(x: .value("Time", p.at), y: .value(title, p.value), series: .value("Stretch", stretch)).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round)).interpolationMethod(.monotone)
                    }
                    if let near {
                        RuleMark(x: .value("Time", near.at)).foregroundStyle(.primary.opacity(0.18)).lineStyle(StrokeStyle(lineWidth: 1))
                        PointMark(x: .value("Time", near.at), y: .value(title, near.value)).symbolSize(70)
                    }
                }
                .foregroundStyle(Glass.accent)
                .chartXSelection(value: $picked)
                .chartYScale(domain: .automatic(includesZero: floor))
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisValueLabel(format: .dateTime.hour()) } }
                .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in AxisGridLine().foregroundStyle(.primary.opacity(0.08)); AxisValueLabel() } }
            }
        }
        .panel()
    }
}

private struct DayBars: View {
    let title: String
    let bars: [(Date, Double)]
    let goal: Double?
    let format: (Double) -> String
    @State private var picked: Date?

    var body: some View {
        let shown = picked.flatMap { p in bars.first { Calendar.current.isDate($0.0, inSameDayAs: p) } }
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Heading(title)
                Spacer()
                if let day = (shown ?? bars.last)?.0 { Caption(day.formatted(.dateTime.month(.abbreviated).day())) }
            }
            Hero(text: (shown ?? bars.last).map { format($0.1) } ?? "–", size: 30)
            Chart {
                ForEach(bars, id: \.0) { b in
                    BarMark(x: .value("Day", b.0, unit: .day), y: .value(title, b.1), width: .fixed(9))
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                        .foregroundStyle(Glass.accent.opacity(shown == nil || shown?.0 == b.0 ? 1 : 0.35))
                }
                if let goal, goal > 0 {
                    RuleMark(y: .value("Goal", goal)).foregroundStyle(.primary.opacity(0.35)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                        .annotation(position: .top, alignment: .leading) { Text("Goal").font(.system(size: 10)).foregroundStyle(.secondary) }
                }
            }
            .chartXSelection(value: $picked)
            .chartYAxis(.hidden)
            .chartXAxis { AxisMarks(values: .stride(by: .day, count: 5)) { _ in AxisValueLabel(format: .dateTime.day()) } }
        }
        .panel()
    }
}

// MARK: House

/// The smart home in one place: lights, then everything that runs by itself, then the weather and timers.
private struct HousePage: View {
    @EnvironmentObject private var notch: NotchModel
    @EnvironmentObject private var automations: AutomationsModel
    var body: some View {
        // An automation being written has the page to itself.
        if automations.draft != nil { AutomationsList() } else { home }
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: Glass.gap) {
            if let e = notch.lightsError { Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(.secondary).padding(.leading, 6) }
            LazyVGrid(columns: cards(260), spacing: Glass.gap) {
                ForEach(notch.lights) { LightCard(light: $0) }
            }
            AutomationsList()
            HStack(alignment: .top, spacing: Glass.gap) {
                if let w = notch.weather {
                    VStack(alignment: .leading, spacing: 8) {
                        Heading("Outside")
                        HStack(spacing: 16) {
                            WeatherIcon(weather: w, size: 44)
                            Hero(text: "\(w.temp)°", size: 52)
                        }
                        Caption("\(w.label), feels like \(w.feelsLike)°")
                        if let h = w.high, let l = w.low { Caption("High \(h)°, low \(l)°\(w.rain.map { ", \($0)% rain" } ?? "")") }
                    }
                    .panel()
                }
                VStack(alignment: .leading, spacing: 12) {
                    Heading("Timers and reminders")
                    if notch.timers.isEmpty { Text("Nothing set").font(.system(size: 22, weight: .light)); Caption("Ask Jarvis to set one.") }
                    ForEach(notch.timers) { t in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(t.label.isEmpty ? t.kind.capitalized : t.label).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                Caption(t.at.formatted(date: Calendar.current.isDateInToday(t.at) ? .omitted : .abbreviated, time: .shortened))
                            }
                            Spacer()
                            RoundButton(symbol: "xmark", label: "Cancel \(t.label)", size: 30) { notch.cancel(t) }
                        }
                    }
                }
                .panel()
            }
            .frame(minHeight: 190)
        }
    }
}

private struct LightCard: View {
    let light: Light
    @EnvironmentObject private var notch: NotchModel
    @State private var level: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: light.dimmable ? "lightbulb.fill" : "powerplug.fill").font(.system(size: 26))
                    .foregroundStyle(light.on ? Color(hex: 0x3A2A12) : .secondary)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(light.on ? AnyShapeStyle(light.glow) : AnyShapeStyle(.primary.opacity(0.08))))
                    .shadow(color: light.on ? light.glow : .clear, radius: 20)
                Spacer()
                Toggle(light.name, isOn: Binding(get: { light.on }, set: { _ in notch.toggle(light) })).labelsHidden().toggleStyle(.switch).tint(Glass.accent)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(light.name).font(.system(size: 18, weight: .medium)).lineLimit(1)
                Caption(light.on ? (level.map { "\(Int($0))%" } ?? light.brightnessPct.map { "\($0)%" } ?? "On") : "Off")
            }
            if light.dimmable {
                Slider(value: Binding(get: { level ?? Double(light.on ? light.brightnessPct ?? 100 : 0) }, set: { level = $0 }), in: 0...100) { editing in
                    if !editing, let l = level { l < 1 ? (light.on ? notch.toggle(light) : ()) : notch.setBrightness(light, Int(l)); level = nil }
                }
                .tint(Glass.accent).accessibilityLabel("\(light.name) brightness")
            }
        }
        .panel()
        .animation(.easeOut(duration: 0.2), value: light.on)
    }
}

// MARK: Projects

private struct ProjectsPage: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        if let all = desk.projects {
            LazyVGrid(columns: cards(230), spacing: Glass.gap) {
                ForEach(all) { p in
                    Button { withAnimation(Glass.open) { desk.project = p } } label: {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .bottom) {
                                ProjectIcon(project: p, size: 60)
                                Spacer(minLength: 24)
                                if p.weeks.contains(where: { $0 > 0 }) {
                                    Bars(values: p.weeks.map(Double.init)).frame(height: 40).accessibilityLabel("Commits each week for 12 weeks")
                                }
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).font(.system(size: 16, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
                                Caption(p.last.ago)
                            }
                        }
                        .padding(20).contentShape(.rect(cornerRadius: Glass.radius))
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Glass.radius))
                    }
                    .buttonStyle(.plain).contextMenu { PinItem(.init(project: p), p.name) }
                }
            }
        } else { Waiting(error: nil) }
    }
}

private struct ProjectPage: View {
    let project: Project
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        VStack(alignment: .leading, spacing: Glass.gap) {
            HStack(alignment: .top, spacing: Glass.gap) {
                VStack(alignment: .leading, spacing: 18) {
                    ProjectIcon(project: project, size: 96)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.branch.isEmpty ? "No branch" : project.branch).font(.system(size: 15, weight: .medium)).lineLimit(1)
                        Caption(project.unsaved == 0 ? "Everything committed" : "\(project.unsaved) uncommitted file\(project.unsaved == 1 ? "" : "s")")
                    }
                    Spacer(minLength: 0)
                    Button { desk.talk(to: .claude, about: project) } label: { Text("Ask Claude").frame(maxWidth: .infinity) }
                        .buttonStyle(.glassProminent).tint(Glass.accent).controlSize(.large)
                    HStack {
                        Button { NSWorkspace.shared.open(project.path) } label: { Text("Finder").frame(maxWidth: .infinity) }
                        if let remote = project.remote { Button { NSWorkspace.shared.open(remote) } label: { Text("GitHub").frame(maxWidth: .infinity) } }
                    }
                    .buttonStyle(.glass).controlSize(.large)
                }
                .panel().frame(width: 280)
                VStack(alignment: .leading, spacing: 6) {
                    Heading("Commits this month")
                    Hero(text: "\(project.thisMonth)", size: 44)
                    Chart(Array(project.weeks.enumerated()), id: \.offset) { i, n in
                        BarMark(x: .value("Week", Date().addingTimeInterval(Double(i - 11) * 7 * 86400), unit: .weekOfYear), y: .value("Commits", n), width: .fixed(18))
                            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                            .foregroundStyle(Glass.accent)
                    }
                    .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in AxisGridLine().foregroundStyle(.primary.opacity(0.08)); AxisValueLabel() } }
                    .chartXAxis { AxisMarks(values: .stride(by: .month)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated)) } }
                    Caption("Each week for 12 weeks")
                }
                .panel()
            }
            .frame(height: 360)
            LazyVGrid(columns: cards(300), spacing: Glass.gap) {
                ForEach(project.commits.prefix(12)) { c in
                    VStack(alignment: .leading, spacing: 6) {
                        Caption(c.at.ago)
                        Text(c.message).font(.system(size: 13.5, weight: .medium)).lineLimit(2, reservesSpace: true)
                    }
                    .panel(16)
                }
            }
        }
    }
}

// MARK: Calendar

private struct WeekPage: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var notch: NotchModel
    var body: some View {
        if !notch.calendarAccess {
            VStack(alignment: .leading, spacing: 14) {
                Text("Your calendar isn't shared with this app").font(.system(size: 22, weight: .light))
                Button("Open System Settings") { notch.openCalendarPrivacy() }.buttonStyle(.glass).controlSize(.large)
            }
            .panel()
        } else if let week = desk.week {
            let today = Calendar.current.startOfDay(for: Date())
            LazyVGrid(columns: cards(230), spacing: Glass.gap) {
                ForEach(0..<7, id: \.self) { i in
                    let day = Calendar.current.date(byAdding: .day, value: i, to: today)!
                    let next = Calendar.current.date(byAdding: .day, value: 1, to: day)!
                    let events = week.filter { $0.start < next && $0.end > day }
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Hero(text: day.formatted(.dateTime.day()), size: 38).foregroundStyle(i == 0 ? Glass.accent : .primary)
                            Caption(i == 0 ? "Today" : day.formatted(.dateTime.weekday(.wide)))
                        }
                        if events.isEmpty { Caption("Free") }
                        ForEach(Array(events.prefix(5).enumerated()), id: \.offset) { _, e in
                            HStack(alignment: .top, spacing: 9) {
                                Capsule().fill(e.color).frame(width: 4, height: 32)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(e.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    Caption(e.allDay ? "All day" : e.start.formatted(date: .omitted, time: .shortened))
                                }
                            }
                            .contentShape(.rect).contextMenu { PinItem(.init(event: e), e.title) }
                        }
                        if events.count > 5 { Caption("\(events.count - 5) more") }
                    }
                    .frame(minHeight: 200, alignment: .top)
                    .panel(20)
                }
            }
        } else { Waiting(error: nil) }
        if let found = desk.cityEvents { CityEventsPanel(found: found) }
    }
}

// MARK: Music

private struct MusicPage: View {
    @EnvironmentObject private var notch: NotchModel
    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if let p = notch.playing {
                HStack(spacing: 30) {
                    Artwork(url: p.image, size: 230, radius: 22).shadow(color: .black.opacity(0.3), radius: 22, y: 12)
                    VStack(alignment: .leading, spacing: 8) {
                        if let d = p.device { Caption(d) }
                        Text(p.title).font(.system(size: 34, weight: .light)).lineLimit(2)
                        Text(p.subtitle).font(.system(size: 16)).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView(value: p.durationMs > 0 ? p.position(at: notch.now) / p.durationMs : 0).tint(Glass.accent).padding(.vertical, 14)
                        HStack(spacing: 14) {
                            RoundButton(symbol: "backward.fill", label: "Previous", size: 46) { notch.control("previous") }
                            RoundButton(symbol: p.isPlaying ? "pause.fill" : "play.fill", label: p.isPlaying ? "Pause" : "Play", size: 60) { notch.control("toggle") }
                            RoundButton(symbol: "forward.fill", label: "Next", size: 46) { notch.control("next") }
                            Spacer()
                            RoundButton(symbol: "speaker.minus.fill", label: "Quieter", size: 40) { notch.nudgeVolume(-10) }
                            RoundButton(symbol: "speaker.plus.fill", label: "Louder", size: 40) { notch.nudgeVolume(10) }
                        }
                    }
                }
                .panel(28)
            }
            if let s = notch.shelfStatus ?? notch.playlistsError { Text(s).font(.system(size: 13)).foregroundStyle(.secondary).padding(.leading, 6) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 18, alignment: .top)], spacing: 22) {
                ForEach(notch.playlists) { list in
                    Button { notch.play(list) } label: {
                        VStack(alignment: .leading, spacing: 9) {
                            Artwork(url: list.image, size: 160, radius: 20).shadow(color: .black.opacity(0.18), radius: 10, y: 5)
                            Text(list.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1).frame(width: 160, alignment: .leading)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain).help("Play on the stereo")
                }
            }
            .panel(26)
        }
        .task { await notch.loadPlaylists() }
    }
}

// MARK: Movies & TV

private struct WatchPage: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var notch: NotchModel
    var body: some View {
        VStack(alignment: .leading, spacing: Glass.gap) {
            HStack(spacing: 14) {
                Image(systemName: notch.tvOn ? "tv.fill" : "tv").font(.system(size: 24, weight: .light)).foregroundStyle(notch.tvOn ? Glass.accent : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(notch.tvName).font(.system(size: 16, weight: .medium))
                    Caption(desk.playStatus ?? notch.tvError ?? (notch.tvState == nil ? (desk.tvChecked ? "Not answering" : "Checking…") : notch.tvOn ? "On" : "Off"))
                }
                Spacer()
                RoundButton(symbol: "house.fill", label: "TV home", size: 40) { notch.press("home") }
                RoundButton(symbol: "playpause.fill", label: "Play or pause the TV", size: 40) { notch.press("play_pause") }
                RoundButton(symbol: "power", label: notch.tvOn ? "Turn the TV off" : "Turn the TV on", size: 40) { notch.tvPower(!notch.tvOn) }
            }
            .panel(18)
            if let titles = desk.titles {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 20, alignment: .top)], spacing: 24) {
                    ForEach(titles) { PosterTile(title: $0) }
                }
                .panel(26)
            } else { Waiting(error: desk.watchError) }
        }
    }
}

private struct PosterTile: View {
    let title: Title
    @EnvironmentObject private var desk: DeskModel
    @State private var hovering = false
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { desk.play(title) } label: {
                Poster(url: title.poster, width: 150)
                    .overlay {
                        if hovering, title.ready {
                            Image(systemName: "play.fill").font(.system(size: 22)).frame(width: 58, height: 58).glassEffect(.regular, in: .circle).transition(.opacity)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !title.ready, title.progress > 0 { ProgressView(value: min(1, title.progress)).tint(Glass.accent).padding(12) }
                    }
                    .opacity(title.ready ? 1 : 0.6)
            }
            .buttonStyle(.plain).disabled(!title.ready)
            .help(title.ready ? "Play \(title.name) on the TV" : title.stage.capitalized)
            .accessibilityLabel(title.ready ? "Play \(title.name) on the TV" : "\(title.name), \(title.stage)")
            Text(title.name).font(.system(size: 13, weight: .medium)).lineLimit(1).frame(width: 150, alignment: .leading)
            if !title.ready { Caption(title.stage.capitalized) }
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        .contextMenu { PinItem(.init(title: title), title.name) }
    }
}

// MARK: Servers

private struct ServersPage: View {
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        if let pis = desk.pis {
            LazyVGrid(columns: cards(440), spacing: Glass.gap) {
                ForEach(pis) { pi in
                    VStack(alignment: .leading, spacing: 24) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(pi.name).font(.system(size: 24, weight: .light))
                                Caption("Up \(Duration.seconds(pi.uptime).formatted(.units(allowed: [.days, .hours], width: .wide, maximumUnitCount: 1)))")
                            }
                            Spacer()
                            Glass.image(pi.board).resizable().scaledToFit().frame(width: 170).accessibilityHidden(true)
                        }
                        HStack(spacing: 14) {
                            // Throttling starts at 80°C, so the ring is full there.
                            Gauge(label: "Heat", value: (pi.temperature ?? 0) / 80, text: pi.temperature.map { "\(Int($0))°" } ?? "–")
                            Gauge(label: "Load", value: pi.load, text: "\(Int(pi.load * 100))%")
                            Gauge(label: "Memory", value: pi.memory, text: "\(Int(pi.memory * 100))%").help(pi.memoryText)
                            Gauge(label: "Disk", value: pi.disk, text: "\(Int(pi.disk * 100))%").help(pi.diskText)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), alignment: .leading)], alignment: .leading, spacing: 11) {
                            ForEach(pi.services) { s in
                                HStack(spacing: 7) {
                                    Image(systemName: s.up ? "checkmark.circle.fill" : "xmark.octagon.fill").font(.system(size: 11)).foregroundStyle(s.up ? Glass.good : Glass.bad)
                                    Text(s.name).font(.system(size: 13)).lineLimit(1)
                                }
                                .accessibilityElement(children: .ignore).accessibilityLabel("\(s.name), \(s.up ? "up" : "down")")
                            }
                        }
                    }
                    .panel(26)
                }
            }
        } else { Waiting(error: desk.piError) }
    }
}

private struct Gauge: View {
    let label: String
    let value: Double
    let text: String
    var body: some View {
        VStack(spacing: 8) {
            Ring(value: value, width: 7, color: value > 0.9 ? Glass.bad : value > 0.8 ? Glass.warn : Glass.accent) {
                Text(text).font(.system(size: 15, weight: .medium)).monospacedDigit()
            }
            .frame(width: 74, height: 74)
            Caption(label)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore).accessibilityLabel("\(label) \(text)")
    }
}
