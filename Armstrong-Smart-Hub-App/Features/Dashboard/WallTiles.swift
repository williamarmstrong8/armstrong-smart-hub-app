import SwiftUI

/// Every card on the wall (weather, readiness, lights, the next event) is one height: what fills
/// the screen, set by the dashboard from the screen's height.
enum WallCard {
    static let height: CGFloat = 228
}

extension EnvironmentValues {
    @Entry var wallCardHeight: CGFloat = WallCard.height
}

/// A wall card as wide as it is tall (the weather, the album cover); the weather card beside it
/// takes what's left of the row.
private struct WallSquare: ViewModifier {
    @Environment(\.wallCardHeight) private var height
    func body(content: Content) -> some View { content.frame(width: height) }
}

extension View {
    func wallSquare() -> some View { modifier(WallSquare()) }
}

/// A soft card on the wall: an icon in the corner and one big answer along the bottom, all the
/// same height. Like StandBy, what's inside is sized off the card itself, so the answer fills
/// most of it and reads from across the room. A label only when the answer needs one.
struct GlanceTile<Content: View, Corner: View>: View {
    let title: String
    @ViewBuilder var corner: Corner
    @ViewBuilder var content: Content
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                if !title.isEmpty {
                    Text(title)
                        .font(.system(size: max(17, height * 0.075), weight: .medium))
                        .foregroundStyle(BrickLook.soft)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                corner
            }
            .frame(height: max(36, height * 0.13))
            Spacer(minLength: 8)
            content
        }
        .padding(.horizontal, height * 0.08)
        .padding(.top, height * 0.06)
        .padding(.bottom, height * 0.07)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: height)
        .background(BrickLook.card, in: RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
        .foregroundStyle(BrickLook.ink)
        .contentShape(RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
    }
}

/// One big light value, with at most one short note under it, readable across the room. Its size is a
/// share of the card's height: numbers take about 40% of it, words a little less over two lines.
struct BigValue: View {
    let value: String
    var note: String?
    var tint: Color = BrickLook.ink
    /// The value's font size as a share of the card's height.
    var scale: CGFloat = 0.4
    var lines: Int = 1
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value)
                .font(.system(size: height * scale, weight: .light).monospacedDigit())
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .lineLimit(lines)
                .minimumScaleFactor(0.35)
            if let note {
            Text(note)
                .font(.system(size: max(17, height * 0.075), weight: .medium))
                .foregroundStyle(BrickLook.soft)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The icon in a card's corner, sized off the card.
struct CornerIcon: View {
    let systemName: String
    var tint: Color = BrickLook.soft
    var multicolor = false
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        Image(systemName: systemName)
            .symbolRenderingMode(multicolor ? .multicolor : .monochrome)
            .font(.system(size: max(26, height * 0.13)))
            .foregroundStyle(tint)
    }
}

private struct Placeholder: View {
    let error: String?
    var body: some View {
        if let error {
            Text(error).font(.system(size: 14)).foregroundStyle(BrickLook.soft).lineLimit(3)
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 60)
        }
    }
}

// MARK: Lights

/// A light on the wall, styled like the weather and readiness cards: its name big, how bright it
/// is under it, and a bulb in its own color. Tap toggles; hold for brightness and color.
struct WallLightCard: View {
    let entity: HAEntity
    let onTap: () -> Void
    let onAdjust: () -> Void

    @State private var pressed = false

    var body: some View {
        let on = entity.isOn
        let tint = entity.rgbColor.map { Color(rgb: $0) } ?? .orange
        GlanceTile(title: "") {
            CornerIcon(systemName: on ? "lightbulb.fill" : "lightbulb", tint: on ? tint : BrickLook.soft)
                .contentTransition(.symbolEffect(.replace))
        } content: {
            BigValue(value: entity.name,
                     note: entity.isUnavailable ? "Unavailable" : on ? "\(entity.brightnessPct)%" : "Off",
                     tint: on ? BrickLook.ink : BrickLook.soft)
        }
        .scaleEffect(pressed ? 0.97 : 1)
        .animation(.spring(duration: 0.2), value: pressed)
        .animation(.easeOut(duration: 0.2), value: on)
        .opacity(entity.isUnavailable ? 0.5 : 1)
        .onTapGesture { if !entity.isUnavailable { onTap() } }
        .onLongPressGesture(minimumDuration: 0.4) {
            if !entity.isUnavailable { onAdjust() }
        } onPressingChanged: { pressed = $0 }
        .sensoryFeedback(.impact(weight: .medium), trigger: on)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(entity.name), \(entity.stateLabel)")
        .accessibilityAction { onTap() }
        .accessibilityAction(named: "Adjust") { onAdjust() }
    }
}

/// The wall's lights stacked as wide rows that together are one card tall, so any number of
/// lights sits beside the next event without adding a row to the grid.
struct WallLightStack: View {
    let lights: [HAEntity]
    let onTap: (HAEntity) -> Void
    let onAdjust: (HAEntity) -> Void
    @Environment(\.wallCardHeight) private var height

    private static let gap: CGFloat = DashboardView.spacing

    var body: some View {
        let n = CGFloat(max(lights.count, 1))
        let rowHeight = ((height - Self.gap * (n - 1)) / n).rounded(.down)
        VStack(spacing: Self.gap) {
            ForEach(lights) { e in
                WallLightRow(entity: e, height: rowHeight) { onTap(e) } onAdjust: { onAdjust(e) }
            }
        }
        .frame(height: height, alignment: .top)
    }
}

/// One light as a wide card: bulb, name, and brightness or Off on the right.
/// Tap toggles; hold for brightness and color.
struct WallLightRow: View {
    let entity: HAEntity
    let height: CGFloat
    let onTap: () -> Void
    let onAdjust: () -> Void

    @State private var pressed = false

    var body: some View {
        let on = entity.isOn
        let tint = entity.rgbColor.map { Color(rgb: $0) } ?? .orange
        // Sized off the row: one light gets one huge row, five share the card's height.
        let type = min(max(height * 0.36, 24), 84)
        HStack(spacing: type * 0.55) {
            Image(systemName: on ? "lightbulb.fill" : "lightbulb")
                .font(.system(size: type, weight: .regular))
                .foregroundStyle(on ? tint : BrickLook.soft)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: type * 1.3)
            Text(entity.name)
                .font(.system(size: type, weight: .regular))
                .foregroundStyle(on ? BrickLook.ink : BrickLook.soft)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, max(22, type * 0.7))
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(BrickLook.card, in: RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
        .scaleEffect(pressed ? 0.97 : 1)
        .animation(.spring(duration: 0.2), value: pressed)
        .animation(.easeOut(duration: 0.2), value: on)
        .opacity(entity.isUnavailable ? 0.5 : 1)
        .onTapGesture { if !entity.isUnavailable { onTap() } }
        .onLongPressGesture(minimumDuration: 0.4) {
            if !entity.isUnavailable { onAdjust() }
        } onPressingChanged: { pressed = $0 }
        .sensoryFeedback(.impact(weight: .medium), trigger: on)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(entity.name), \(entity.stateLabel)")
        .accessibilityAction { onTap() }
        .accessibilityAction(named: "Adjust") { onAdjust() }
    }
}

// MARK: Weather

/// The weather, in the square card: the temperature big with its icon, and today's low to high
/// as a colored bar along the bottom with a dot for now.
struct WeatherTile: View {
    let store: WeatherStore

    var body: some View {
        if let w = store.weather {
            WeatherSquare(temp: w.current.temp,
                          symbol: WeatherLook.symbol(w.current.code, isDay: w.current.isDay),
                          low: w.days.first?.low, high: w.days.first?.high, now: w.current.temp)
        } else {
            WallPlainCard { Placeholder(error: store.error) }
        }
    }
}

/// At night: the next day's high, its icon and its low-to-high bar, with the one word that says
/// it isn't now. Before 5 AM "next" is the day that just began.
struct ForecastTile: View {
    let store: WeatherStore
    let now: Date

    var body: some View {
        let early = Calendar.current.component(.hour, from: now) < 5
        if let day = store.weather.flatMap({ w in w.days.count > (early ? 0 : 1) ? w.days[early ? 0 : 1] : nil }) {
            WeatherSquare(temp: day.high, symbol: WeatherLook.symbol(day.code),
                          low: day.low, high: day.high, now: nil, label: early ? "Today" : "Tomorrow")
        } else {
            WallPlainCard { Placeholder(error: store.error) }
        }
    }
}

/// A plain wall card, one card tall, with its content laid out by the caller.
struct WallPlainCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        content
            .padding(height * 0.09)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(height: height)
            .background(BrickLook.card, in: RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
            .foregroundStyle(BrickLook.ink)
            .contentShape(RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
    }
}

private struct WeatherSquare: View {
    let temp: Int
    let symbol: String
    let low: Int?
    let high: Int?
    let now: Int?
    var label: String?
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        WallPlainCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("\(temp)°")
                            .font(.system(size: height * 0.4, weight: .light).monospacedDigit())
                            .contentTransition(.numericText())
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .padding(.top, -height * 0.04)
                        if let label {
                            Text(label)
                                .font(.system(size: height * 0.07, weight: .medium))
                                .foregroundStyle(BrickLook.soft)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: symbol)
                        .symbolRenderingMode(.multicolor)
                        .font(.system(size: height * 0.2))
                }
                Spacer(minLength: 0)
                if let low, let high {
                    TempRange(low: low, high: high, now: now)
                }
            }
        }
    }
}

/// A cool-to-warm bar from the low to the high, with a dot for now when there is one, and
/// "L 44°" and "H 58°" under its ends.
private struct TempRange: View {
    let low: Int
    let high: Int
    var now: Int?
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        let dot = height * 0.065
        VStack(spacing: height * 0.03) {
            GeometryReader { geo in
                let span = Double(max(high - low, 1))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: [.cyan, .green, .yellow, .orange], startPoint: .leading, endPoint: .trailing))
                        .frame(height: dot * 0.5)
                    if let now {
                        Circle()
                            .fill(BrickLook.ink)
                            .overlay(Circle().strokeBorder(BrickLook.card, lineWidth: 3))
                            .frame(width: dot, height: dot)
                            .offset(x: (geo.size.width - dot) * min(max(Double(now - low) / span, 0), 1))
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: dot)
            HStack {
                Text("L \(low)°")
                Spacer(minLength: 8)
                Text("H \(high)°")
            }
            .font(.system(size: height * 0.075).monospacedDigit())
            .foregroundStyle(BrickLook.soft)
        }
    }
}

// MARK: Clock

/// The time, StandBy style: one thin line as big as the wide card allows. The wake-up alarm and
/// Jarvis's timers, when there are any, sit quietly under it.
struct ClockTile: View {
    var below: AnyView?
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        TimelineView(.everyMinute) { context in
            WallPlainCard {
                VStack(spacing: height * 0.03) {
                    Text(context.date.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()))
                        .font(.system(size: height * (below == nil ? 0.58 : 0.5), weight: .light).monospacedDigit())
                        .contentTransition(.numericText())
                        .animation(.smooth, value: context.date)
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                        .accessibilityLabel(context.date.formatted(date: .omitted, time: .shortened))
                    if let below { below }
                }
                .padding(.horizontal, height * 0.01)
            }
        }
    }
}

// MARK: Calendar

/// Today, StandBy style: the weekday in red over the date, big, on the left; the next few events
/// on the right, each with its calendar's color. Fewer events get bigger type, so one event fills
/// the card as well as three do.
struct NextEventTile: View {
    let calendar: CalendarResponse?
    /// Opens Google's sign-in when the calendar isn't connected on this device.
    var onConnect: (() -> Void)?
    @Environment(\.wallCardHeight) private var height

    private var needsConnect: Bool { calendar != nil && calendar?.status != "connected" }
    private var zone: TimeZone { TimeZone(identifier: calendar?.timeZone ?? "") ?? .current }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = context.date
            let events = upcoming(after: now)
            WallPlainCard {
                HStack(alignment: .center, spacing: height * 0.1) {
                    dateBlock(now)
                    eventList(events, now: now)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
            .onTapGesture { if needsConnect { onConnect?() } }
        }
    }

    private func dateBlock(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(now.formatted(Date.FormatStyle(timeZone: zone).weekday(.wide)).uppercased())
                .font(.system(size: height * 0.065, weight: .semibold))
                .tracking(1)
                .foregroundStyle(.red)
            Text(now.formatted(Date.FormatStyle(timeZone: zone).day()))
                .font(.system(size: height * 0.44, weight: .light).monospacedDigit())
                .padding(.top, -height * 0.03)
        }
        .fixedSize()
    }

    @ViewBuilder
    private func eventList(_ events: [CalendarEvent], now: Date) -> some View {
        // Type for one, two or three events.
        let title = height * [0.13, 0.13, 0.1, 0.092][events.count]
        let time = min(max(title * 0.68, height * 0.065), height * 0.08)
        VStack(alignment: .leading, spacing: height * 0.07) {
            if events.isEmpty {
                Text(needsConnect ? "Connect Calendar" : calendar == nil ? " " : "Nothing planned")
                    .font(.system(size: height * 0.11, weight: .light))
                    .foregroundStyle(BrickLook.soft)
                    .lineLimit(2)
            }
            ForEach(events) { e in
                let color = Color(hexForWhiteText: e.color)
                let live = isLive(e, now)
                HStack(spacing: height * 0.045) {
                    Capsule().fill(color).frame(width: events.count == 1 ? 7 : 5)
                    VStack(alignment: .leading, spacing: height * 0.012) {
                        Text(e.title)
                            .font(.system(size: title, weight: events.count == 1 ? .regular : .medium))
                            .lineLimit([1, 3, 2, 1][events.count])
                            .minimumScaleFactor(0.8)
                        Text(when(e, now: now))
                            .font(.system(size: time).monospacedDigit())
                            .foregroundStyle(live ? color : BrickLook.soft)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Today's all-day events, then timed ones that haven't ended, soonest first; three at most.
    private func upcoming(after now: Date) -> [CalendarEvent] {
        guard let calendar else { return [] }
        let allDay = calendar.days.first { $0.day == calendar.today }?.events.filter(\.allDay) ?? []
        let timed = calendar.days.flatMap(\.events)
            .filter { !$0.allDay && (ISO.parse($0.end) ?? .distantPast) > now }
            .sorted { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
        return Array((allDay + timed).prefix(3))
    }

    private func isLive(_ e: CalendarEvent, _ now: Date) -> Bool {
        !e.allDay && (e.startDate ?? .distantFuture) <= now
    }

    /// "6:30 PM", "Until 7 PM" (its color says it's on now), "Tomorrow 9 AM", "Thursday 2 PM", "All day".
    private func when(_ e: CalendarEvent, now: Date) -> String {
        if e.allDay { return "All day" }
        guard let start = e.startDate else { return "" }
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.timeZone = zone
        if isLive(e, now), let end = ISO.parse(e.end) { return "Until \(end.formatted(style))" }
        var cal = Calendar.current
        cal.timeZone = zone
        if cal.isDate(start, inSameDayAs: now) { return start.formatted(style) }
        let day = cal.isDate(start, inSameDayAs: now.addingTimeInterval(86_400)) ? "Tomorrow"
            : start.formatted(Date.FormatStyle(timeZone: zone).weekday(.wide))
        return "\(day) \(start.formatted(style))"
    }
}

/// The Pi's page from the wall: its health, then every service with start, stop and restart.
struct PiPanel: View {
    let store: PiStore

    @Environment(AppSession.self) private var session
    @State private var toast = Toast()
    @State private var pending: (container: PiContainer, action: PiStore.Action)?

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            if let s = store.status, s.available {
                PiHeading(pi: s)
                PiStats(pi: s)
                if let error = s.dockerError { ErrorBanner(message: "Docker: \(error)") }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
                    ForEach(s.containers ?? []) { c in
                        ContainerRow(container: c, busy: store.busy == c.name) { action in
                            pending = (c, action)
                        }
                    }
                }
                Text("Rebooting the Pi itself needs sudo, so it isn't offered here.")
                    .font(.footnote).foregroundStyle(BrickLook.soft)
                if let a = s.audio {
                    Divider().padding(.vertical, 4)
                    PiHeading(pi: a)
                    if a.available {
                        PiStats(pi: a)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                            ForEach(a.services ?? []) { v in
                                HStack(spacing: 12) {
                                    Circle().fill(v.up ? Color.green : Color.red).frame(width: 10, height: 10)
                                    Text(v.name).font(.system(size: 17, weight: .medium)).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(v.up ? "Running" : "Stopped").font(.system(size: 13)).foregroundStyle(BrickLook.soft)
                                }
                                .padding(16)
                                .background(BrickLook.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            }
                        }
                    } else {
                        Text(a.reason ?? "Can't reach the Pi 4.").font(.callout).foregroundStyle(BrickLook.soft)
                    }
                }
            } else if let s = store.status {
                MessageView(title: "Can't see the Pi", systemImage: "server.rack", message: s.reason)
            } else if let error = store.error {
                MessageView(title: "Can't see the Pi", systemImage: "server.rack", message: error, actionTitle: "Try again") {
                    Task { await store.load(api: session.api) }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .task { await store.load(api: session.api) }
        .confirmationDialog(pending.map { "\($0.action.rawValue.capitalized) \($0.container.name)?" } ?? "",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            if let p = pending {
                Button(p.action.rawValue.capitalized, role: p.action == .start ? nil : .destructive) {
                    Task { await store.control(p.container, p.action, api: session.api, toast: toast) }
                }
            }
        } message: {
            if pending?.action == .stop { Text("It stays off until you start it again.") }
        }
        .toast(toast)
    }
}

/// The board's picture beside its name ("Pi 5 · Server") and model.
struct PiHeading: View {
    let pi: PiStatus

    var body: some View {
        HStack(spacing: 20) {
            Image(pi.boardImage).resizable().scaledToFit().frame(width: 150).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(pi.title).font(.system(size: 28, weight: .light))
                if let m = pi.model ?? pi.host { Text(m).font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }
}

/// Temperature, load, memory, disk and uptime, side by side.
struct PiStats: View {
    let pi: PiStatus

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 16)], alignment: .leading, spacing: 16) {
            if let t = pi.temperature { stat("Temperature", "\(Int(t.rounded()))°C", warn: t >= 75) }
            if let l = pi.load?.first { stat("Load", String(format: "%.2f", l), detail: pi.cores.map { "\($0) cores" }) }
            if let m = pi.memory { stat("Memory", "\(Int((m.fraction * 100).rounded()))%", detail: "\(gb(m.used / 1024)) of \(gb(m.total / 1024))", warn: m.fraction > 0.9) }
            if let d = pi.disk { stat("Disk", "\(Int((d.fraction * 100).rounded()))%", detail: "\(Int(d.total - d.used)) GB free", warn: d.fraction > 0.9) }
            if let u = pi.uptimeSeconds { stat("Up", Uptime.text(u), detail: pi.host) }
        }
    }

    private func gb(_ v: Double) -> String { String(format: "%.1f GB", v) }

    private func stat(_ label: String, _ value: String, detail: String? = nil, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.system(size: 34, weight: .light).monospacedDigit())
                .foregroundStyle(warn ? Color.orange : .primary)
                .lineLimit(1).minimumScaleFactor(0.6)
            if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

enum Uptime {
    /// "13d 11h", "5h 20m", "4m".
    static func text(_ seconds: Int) -> String {
        let d = seconds / 86_400, h = seconds % 86_400 / 3600, m = seconds % 3600 / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}

private struct ContainerRow: View {
    let container: PiContainer
    let busy: Bool
    let onAction: (PiStore.Action) -> Void

    var body: some View {
        HStack(spacing: 14) {
            Circle().fill(color).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(container.name).font(.system(size: 17, weight: .medium)).lineLimit(1)
                Text(container.status).font(.system(size: 13)).foregroundStyle(BrickLook.soft).lineLimit(1)
            }
            Spacer(minLength: 8)
            if busy {
                ProgressView()
            } else {
                Menu {
                    if container.running {
                        Button("Restart", systemImage: "arrow.clockwise") { onAction(.restart) }
                        Button("Stop", systemImage: "stop.fill", role: .destructive) { onAction(.stop) }
                    } else {
                        Button("Start", systemImage: "play.fill") { onAction(.start) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 18, weight: .medium))
                        .frame(width: 40, height: 40)
                        .background(BrickLook.pill, in: .circle)
                }
            }
        }
        .padding(16)
        .background(BrickLook.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var color: Color {
        if !container.running { return .red }
        switch container.health { case "unhealthy": return .orange; case "starting": return .yellow; default: return .green }
    }
}
