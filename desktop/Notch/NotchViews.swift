import SwiftUI

/// The hub's dark palette (DesignSystem.swift's dark values).
enum NotchStyle {
    static let raised = Color(hex: 0x2C2928)
    static let secondary = Color(hex: 0xE6E1DE).opacity(0.62)
    static let separator = Color(hex: 0x433D39)
    static let track = Color(hex: 0x393330)
    static let action = Color(hex: 0x75B8FF)
    static let positive = Color(hex: 0x7FC990)
    static let warning = Color(hex: 0xFFB75C)
    static let danger = Color(hex: 0xFF8288)
    /// Claude's orange.
    static let claude = Color(hex: 0xD97757)
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.82)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

// MARK: Root

struct NotchRoot: View {
    @ObservedObject var model: NotchModel
    let controller: NotchController

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if model.isOpen {
                    OpenNotch(model: model, controller: controller)
                        .padding(.horizontal, model.topRadius)
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)).animation(.easeOut(duration: 0.18)))
                } else if let notice = model.peeking {
                    NotchPeek(notice: notice, model: model)
                        .padding(.horizontal, model.topRadius)
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                } else {
                    ClosedNotch(model: model)
                        .padding(.horizontal, model.topRadius)
                        .transition(.opacity.animation(.easeOut(duration: 0.12)))
                }
            }
            .frame(width: model.size.width, height: model.size.height, alignment: .top)
            .background(Color.black)
            .clipShape(NotchShape(topRadius: model.topRadius, bottomRadius: model.bottomRadius))
            .shadow(color: .black.opacity(model.isOpen || model.peeking != nil ? 0.45 : 0), radius: 14, y: 6)
            Spacer(minLength: 0)
        }
        .frame(width: NotchController.canvas.width, height: NotchController.canvas.height, alignment: .top)
        .animation(NotchStyle.spring, value: model.isOpen)
        .animation(NotchStyle.spring, value: model.live)
        .animation(NotchStyle.spring, value: model.peeking)
        .animation(NotchStyle.spring, value: model.tab)
        .preferredColorScheme(.dark)
    }
}

/// Flares out where it meets the top edge, like the camera housing, and rounds at the bottom.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let t = topRadius, b = min(bottomRadius, rect.height / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + t, y: rect.minY + t), control: CGPoint(x: rect.minX + t, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + t, y: rect.maxY - b))
        p.addQuadCurve(to: CGPoint(x: rect.minX + t + b, y: rect.maxY), control: CGPoint(x: rect.minX + t, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - t - b, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - t, y: rect.maxY - b), control: CGPoint(x: rect.maxX - t, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY + t))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.maxX - t, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: Closed

/// Beside the camera: the album art and a level meter while the stereo plays, or Jarvis's
/// next timer counting down.
struct ClosedNotch: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        let h = model.notchSize.height
        HStack(spacing: 0) {
            switch model.live {
            case .music:
                Artwork(url: model.playing?.image, size: h - 10, radius: 5)
                    .frame(width: h + 14, alignment: .center)
                Spacer(minLength: model.notchSize.width)
                LevelBars(playing: true, color: NotchStyle.positive)
                    .frame(width: 18, height: h * 0.42)
                    .overlay(alignment: .topTrailing) {
                        // A Claude Code session finished and is waiting for your next message.
                        if !model.claude.isEmpty {
                            Circle().fill(NotchStyle.claude).frame(width: 6, height: 6).offset(x: 8, y: -4)
                        }
                    }
                    .frame(width: h + 14)
            case .timer:
                Image(systemName: model.nextTimer?.kind == "timer" ? "timer" : "bell.fill")
                    .font(.system(size: h * 0.42, weight: .semibold))
                    .foregroundStyle(NotchStyle.warning)
                    .frame(width: h + 14)
                Spacer(minLength: model.notchSize.width)
                Text(countdown)
                    .font(.system(size: h * 0.38, weight: .semibold).monospacedDigit())
                    .foregroundStyle(NotchStyle.warning)
                    .minimumScaleFactor(0.6)
                    .frame(width: h + 14)
            case .claude:
                ClaudeMark(pulsing: model.claude.first?.state == .needsYou)
                    .frame(width: h * 0.5, height: h * 0.5)
                    .frame(width: h + 14)
                Spacer(minLength: model.notchSize.width)
                Text("\(model.claude.count)")
                    .font(.system(size: h * 0.4, weight: .bold).monospacedDigit())
                    .foregroundStyle(NotchStyle.claude)
                    .frame(width: h + 14)
            case .agent:
                if let first = model.notices.first {
                    Orb(agent: first.agent, size: h * 0.5).frame(width: h + 14)
                    Spacer(minLength: model.notchSize.width)
                    Text("\(model.notices.reduce(0) { $0 + $1.count })")
                        .font(.system(size: h * 0.4, weight: .bold).monospacedDigit())
                        .frame(width: h + 14)
                }
            case .none:
                Color.clear
            }
        }
        .frame(height: h)
    }

    private var countdown: String {
        guard let at = model.nextTimer?.at else { return "" }
        let left = max(0, Int(at.timeIntervalSince(model.now).rounded()))
        return left >= 3600 ? "\(left / 3600)h" : String(format: "%d:%02d", left / 60, left % 60)
    }
}

// MARK: Open

struct OpenNotch: View {
    @ObservedObject var model: NotchModel
    let controller: NotchController

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch model.tab {
                case .home: HomeTab(model: model)
                case .lights: LightsTab(model: model)
                case .tv: TVTab(model: model)
                case .music: MusicTab(model: model)
                case .jarvis: JarvisTab(model: model, controller: controller)
                case .settings: SettingsTab(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .foregroundStyle(.white)
    }

    /// Level with the camera: tabs to its left, status and settings to its right.
    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 2) {
                TabButton(symbol: "house.fill", title: "Home", selected: model.tab == .home) { model.tab = .home }
                TabButton(symbol: "square.stack.fill", title: "Playlists", selected: model.tab == .music) {
                    model.tab = .music
                    model.pinned = false
                    Task { await model.loadPlaylists() }
                }
                TabButton(symbol: "lightbulb.fill", title: "Lights", selected: model.tab == .lights) {
                    model.tab = .lights
                    model.pinned = false
                    Task { await model.loadLights() }
                }
                TabButton(symbol: "tv.fill", title: "TV", selected: model.tab == .tv) {
                    model.tab = .tv
                    model.pinned = false
                    Task { await model.loadTV() }
                }
                TabButton(symbol: "waveform", title: "Jarvis", selected: model.tab == .jarvis) {
                    model.tab = .jarvis
                    model.pinned = true
                    controller.focusForTyping()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: model.notchSize.width + 12)
            HStack(spacing: 10) {
                if let w = model.weather {
                    HStack(spacing: 4) {
                        Image(systemName: w.symbol).symbolRenderingMode(.multicolor).font(.system(size: 12))
                        Text("\(w.temp)°").font(.system(size: 12, weight: .semibold).monospacedDigit())
                    }
                    .help("\(w.label), feels like \(w.feelsLike)°" + (w.high.map { " · high \($0)°" } ?? "") + (w.low.map { ", low \($0)°" } ?? "") + (w.rain.map { " · \($0)% rain" } ?? ""))
                }
                Text(model.now, format: .dateTime.hour().minute())
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(NotchStyle.secondary)
                Circle().fill(statusColor).frame(width: 7, height: 7).help(statusHelp)
                Button { model.tab = model.tab == .settings ? .home : .settings } label: {
                    Image(systemName: "gearshape.fill").font(.system(size: 13))
                        .foregroundStyle(model.tab == .settings ? .white : NotchStyle.secondary)
                }
                .buttonStyle(.plain)
                .help("Notch settings")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: max(model.notchSize.height, 30))
    }

    private var statusColor: Color {
        switch model.hubStatus {
        case .ok: NotchStyle.positive
        case .connecting: NotchStyle.warning
        case .failed: NotchStyle.danger
        }
    }

    private var statusHelp: String {
        switch model.hubStatus {
        case .ok: "Connected to the hub"
        case .connecting: "Connecting to the hub…"
        case .failed(let why): "Can't reach the hub: \(why)"
        }
    }
}

/// A tab opens as soon as the pointer is on it. Icons only, at fixed spots, so opening one
/// never slides another under the pointer.
struct TabButton: View {
    let symbol: String
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 30, height: 26)
            .background(Capsule().fill(selected ? Color.white.opacity(0.16) : .clear))
            .foregroundStyle(selected ? .white : NotchStyle.secondary)
            .contentShape(Capsule())
            .onHover { if $0 && !selected { action() } }
            .onTapGesture { if !selected { action() } }
            .help(title)
    }
}

// MARK: Home

struct HomeTab: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if model.musicIdle { IdleHome(model: model) } else { NowPlayingCard(model: model) }
            }
            .frame(maxWidth: .infinity)
            .transition(.opacity)
            Rectangle().fill(NotchStyle.separator).frame(width: 1).padding(.vertical, 6)
            AgendaCard(model: model)
                .frame(width: 210)
        }
        .padding(.top, 6)
    }
}

/// Home when the stereo is quiet: the weather, a tap for each light, and the music to pick back up.
struct IdleHome: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                if let w = model.weather {
                    Image(systemName: w.symbol).symbolRenderingMode(.multicolor).font(.system(size: 30))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(w.temp)° \(w.label)").font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        Text(weatherLine(w)).font(.system(size: 11)).foregroundStyle(NotchStyle.secondary).lineLimit(1)
                    }
                } else {
                    Text(greeting).font(.system(size: 15, weight: .semibold))
                }
                Spacer(minLength: 6)
                resume
            }
            .frame(height: 38)

            // One tap per light.
            if model.lights.isEmpty {
                Text(model.lightsError ?? "Loading the lights…").font(.system(size: 11)).foregroundStyle(NotchStyle.secondary)
            } else {
                HStack(spacing: 6) {
                    ForEach(model.lights) { LightPill(light: $0) { model.toggle($0) } }
                }
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder private var resume: some View {
        if let p = model.playing {
            Button { model.control("play") } label: {
                HStack(spacing: 7) {
                    Artwork(url: p.image, size: 26, radius: 6)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Resume").font(.system(size: 10, weight: .semibold)).foregroundStyle(NotchStyle.secondary)
                        Text(p.title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    }
                    .frame(maxWidth: 110, alignment: .leading)
                    Image(systemName: "play.fill").font(.system(size: 11))
                }
                .padding(.leading, 5).padding(.trailing, 10).frame(height: 36)
                .background(Capsule().fill(Color.white.opacity(0.1)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        } else if model.spotifyStatus == "connected" {
            Button { model.control("play") } label: {
                Label("Music", systemImage: "play.fill").font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .help("Pick up where Spotify left off on the stereo")
        }
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: model.now)
        return h < 12 ? "Good morning" : h < 18 ? "Good afternoon" : "Good evening"
    }

    private func weatherLine(_ w: WeatherNow) -> String {
        var parts = ["Feels \(w.feelsLike)°"]
        if let hi = w.high, let lo = w.low { parts.append("\(hi)° / \(lo)°") }
        if let r = w.rain, r >= 20 { parts.append("\(r)% rain") }
        return parts.joined(separator: " · ")
    }
}

/// A light as a pill: lit in its own color when on, a tap flips it.
struct LightPill: View {
    let light: Light
    let toggle: (Light) -> Void

    var body: some View {
        Button { toggle(light) } label: {
            HStack(spacing: 6) {
                Image(systemName: light.dimmable ? (light.on ? "lightbulb.fill" : "lightbulb") : (light.on ? "poweroutlet.type.b.fill" : "poweroutlet.type.b"))
                    .font(.system(size: 12, weight: .semibold))
                Text(shortName).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(light.on ? .white : NotchStyle.secondary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(light.on ? light.glow.opacity(0.3) : NotchStyle.raised.opacity(0.7)))
            .contentShape(RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
        .help(light.on ? "Turn off \(light.name)" : "Turn on \(light.name)")
        .animation(.easeOut(duration: 0.15), value: light.on)
    }

    /// Nicknames: the pills are narrow. Anything else gets its first word.
    private var shortName: String {
        let n = light.name.lowercased()
        if n.hasPrefix("copper") { return "Copp" }
        if n.hasPrefix("living") { return "Livin" }
        if n.hasPrefix("william") { return "Will" }
        return light.name.split(separator: " ").first.map(String.init) ?? light.name
    }
}

struct NowPlayingCard: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        if let p = model.playing {
            HStack(alignment: .center, spacing: 14) {
                Artwork(url: p.image, size: 96, radius: 14)
                    .scaleEffect(p.isPlaying ? 1 : 0.94)
                    .opacity(p.isPlaying ? 1 : 0.7)
                    .animation(NotchStyle.spring, value: p.isPlaying)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(p.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        LevelBars(playing: p.isPlaying, color: NotchStyle.positive).frame(width: 14, height: 12)
                    }
                    Text(p.subtitle).font(.system(size: 12)).foregroundStyle(NotchStyle.secondary).lineLimit(1)
                    Scrubber(position: p.position(at: model.now), duration: p.durationMs)
                        .padding(.top, 4)
                    HStack(spacing: 0) {
                        Transport(symbol: "speaker.wave.1.fill", size: 11) { model.nudgeVolume(-10) }
                        Spacer()
                        Transport(symbol: "backward.fill", size: 15) { model.control("previous") }
                        Spacer()
                        Transport(symbol: p.isPlaying ? "pause.fill" : "play.fill", size: 22) { model.control("toggle") }
                        Spacer()
                        Transport(symbol: "forward.fill", size: 15) { model.control("next") }
                        Spacer()
                        Transport(symbol: "speaker.wave.3.fill", size: 11) { model.nudgeVolume(10) }
                    }
                    .padding(.top, 2)
                }
            }
        } else {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 14).fill(NotchStyle.raised).frame(width: 96, height: 96)
                    .overlay(Image(systemName: "hifispeaker.fill").font(.system(size: 28)).foregroundStyle(NotchStyle.secondary))
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.spotifyStatus == "connected" ? "Nothing playing" : "Spotify isn't connected")
                        .font(.system(size: 14, weight: .semibold))
                    Text(model.spotifyStatus == "connected" ? "Ask Jarvis to put something on the stereo." : "Connect it from the Hub app on your phone.")
                        .font(.system(size: 12)).foregroundStyle(NotchStyle.secondary)
                    if model.spotifyStatus == "connected" {
                        Button { model.control("play") } label: {
                            Label("Resume", systemImage: "play.fill").font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}

struct Scrubber: View {
    let position: Double
    let duration: Double

    var body: some View {
        VStack(spacing: 3) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(NotchStyle.track)
                    Capsule().fill(.white).frame(width: geo.size.width * (duration > 0 ? min(1, position / duration) : 0))
                }
            }
            .frame(height: 4)
            HStack {
                Text(time(position))
                Spacer()
                Text("-" + time(max(0, duration - position)))
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(NotchStyle.secondary)
        }
    }

    private func time(_ ms: Double) -> String {
        let s = Int(ms / 1000)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct Transport: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: 30, height: 28)
                .background(Circle().fill(Color.white.opacity(hover ? 0.12 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Jarvis's timers and reminders, then the next few events from this Mac's calendars.
struct AgendaCard: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.now, format: .dateTime.weekday(.wide)).font(.system(size: 13, weight: .semibold))
                Text(model.now, format: .dateTime.month(.abbreviated).day()).font(.system(size: 13)).foregroundStyle(NotchStyle.secondary)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(model.notices) { n in NoticeRow(notice: n) { model.openAgent?(n.agent) } }
                    ForEach(model.claude.prefix(3)) { session in
                        ClaudeRow(session: session, now: model.now, open: model.openClaude) { model.dismiss(session) }
                    }
                    ForEach(model.timers.prefix(3)) { item in
                        TimerRow(item: item, now: model.now) { model.cancel(item) }
                    }
                    if !model.calendarAccess {
                        Button("Let the notch read your calendar", action: model.openCalendarPrivacy)
                            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(NotchStyle.action)
                    } else if model.events.isEmpty && model.timers.isEmpty && model.claude.isEmpty && model.notices.isEmpty {
                        Text("Nothing else today.").font(.system(size: 12)).foregroundStyle(NotchStyle.secondary)
                    }
                    ForEach(model.events) { EventRow(event: $0, now: model.now) }
                }
            }
        }
    }
}

/// Claude's asterisk, breathing while a session needs you.
struct ClaudeMark: View {
    let pulsing: Bool
    @State private var on = false

    var body: some View {
        Image(systemName: "asterisk")
            .resizable().aspectRatio(contentMode: .fit)
            .fontWeight(.black)
            .foregroundStyle(NotchStyle.claude)
            .opacity(pulsing && on ? 0.45 : 1)
            .rotationEffect(.degrees(pulsing && on ? 45 : 0))
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true } }
    }
}

/// A Claude Code session waiting on you: click to go to Claude, × to hide it until it changes.
struct ClaudeRow: View {
    let session: ClaudeSession
    let now: Date
    let open: () -> Void
    let dismiss: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 7) {
            ClaudeMark(pulsing: session.state == .needsYou).frame(width: 10, height: 10).frame(width: 12)
            VStack(alignment: .leading, spacing: 0) {
                Text(session.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(status).font(.system(size: 10.5)).foregroundStyle(session.state == .needsYou ? NotchStyle.claude : NotchStyle.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hover {
                Button(action: dismiss) { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                    .buttonStyle(.plain).foregroundStyle(NotchStyle.secondary).help("Hide until it changes")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hover = $0 }
        .help("Open Claude")
    }

    private var status: String {
        let mins = max(0, Int(now.timeIntervalSince(session.since) / 60))
        let ago = mins < 1 ? "just now" : mins < 60 ? "\(mins)m ago" : "\(mins / 60)h ago"
        return (session.state == .needsYou ? "Needs you · " : "Your turn · ") + session.project + " · " + ago
    }
}

struct TimerRow: View {
    let item: ScheduleItem
    let now: Date
    let cancel: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: item.kind == "timer" ? "timer" : item.kind == "reminder" ? "bell.fill" : "bolt.fill")
                .font(.system(size: 10, weight: .bold)).foregroundStyle(NotchStyle.warning).frame(width: 12)
            Text(item.label.isEmpty ? item.kind.capitalized : item.label).font(.system(size: 12)).lineLimit(1)
            Spacer(minLength: 4)
            if hover {
                Button(action: cancel) { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                    .buttonStyle(.plain).foregroundStyle(NotchStyle.secondary).help("Cancel")
            } else {
                Text(when).font(.system(size: 11).monospacedDigit()).foregroundStyle(NotchStyle.warning)
            }
        }
        .onHover { hover = $0 }
    }

    private var when: String {
        let left = item.at.timeIntervalSince(now)
        if left < 3600 {
            let s = max(0, Int(left))
            return String(format: "%d:%02d", s / 60, s % 60)
        }
        return item.at.formatted(date: Calendar.current.isDateInToday(item.at) ? .omitted : .abbreviated, time: .shortened)
    }
}

struct EventRow: View {
    let event: CalendarEvent
    let now: Date

    var body: some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 1.5).fill(event.color).frame(width: 3, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(when).font(.system(size: 10.5)).foregroundStyle(happening ? NotchStyle.positive : NotchStyle.secondary)
            }
        }
    }

    private var happening: Bool { event.start <= now && event.end > now }

    private var when: String {
        if event.allDay { return Calendar.current.isDateInToday(event.start) ? "All day" : "Tomorrow, all day" }
        if happening { return "Now, until \(event.end.formatted(date: .omitted, time: .shortened))" }
        let time = event.start.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(event.start) {
            let mins = Int(event.start.timeIntervalSince(now) / 60)
            return mins < 60 ? "In \(mins) min · \(time)" : time
        }
        return "Tomorrow · \(time)"
    }
}

// MARK: TV

struct TVTab: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                LatestCard(model: model)
                if let d = model.downloads.first(where: \.active) {
                    // What's coming next, in one line.
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill").font(.system(size: 10)).foregroundStyle(NotchStyle.action)
                        Text(d.title).font(.system(size: 11)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(d.progress.map { "\($0)%" } ?? d.stage.capitalized).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(NotchStyle.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // The TV itself: on or off, play/pause and volume, big enough to hit without looking.
            VStack(spacing: 8) {
                Button { model.tvPower(!model.tvOn) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "power").font(.system(size: 17, weight: .bold))
                        Text(model.tvName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(stateText).font(.system(size: 12, weight: .medium)).foregroundStyle(NotchStyle.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(model.tvOn ? NotchStyle.positive.opacity(0.22) : NotchStyle.raised.opacity(0.8)))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .help(model.tvOn ? "Turn the TV off" : "Turn the TV on")
                HStack(spacing: 8) {
                    BigKey(symbol: "speaker.minus.fill") { model.press("volume_down") }
                    BigKey(symbol: "playpause.fill") { model.press("play_pause") }
                    BigKey(symbol: "speaker.plus.fill") { model.press("volume_up") }
                }
                if let e = model.tvError { Text(e).font(.system(size: 10)).foregroundStyle(NotchStyle.danger).lineLimit(1) }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

    private var stateText: String {
        switch model.tvState {
        case nil: "…"
        case "playing": "Playing"
        case "paused": "Paused"
        case "off", "standby", "unavailable": "Off"
        default: "On"
        }
    }
}

struct BigKey: View {
    let symbol: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(hover ? 0.18 : 0.09)))
                .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// The newest movie or show to land in the library, with a button to put it on.
struct LatestCard: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        if let l = model.latest {
            HStack(alignment: .top, spacing: 12) {
                AsyncImage(url: l.poster) { phase in
                    if let image = phase.image { image.resizable().aspectRatio(contentMode: .fill) } else { NotchStyle.raised }
                }
                .frame(width: 70, height: 104)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Just added").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(NotchStyle.secondary)
                    Text(l.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Text(details(l)).font(.system(size: 11)).foregroundStyle(NotchStyle.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    Button(action: model.playLatest) {
                        Label("Play on TV", systemImage: "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(Capsule().fill(.white))
                    }
                    .buttonStyle(.plain)
                    if let status = model.latestStatus {
                        Text(status).font(.system(size: 10)).foregroundStyle(NotchStyle.secondary).lineLimit(1)
                    }
                }
                .frame(height: 104, alignment: .topLeading)
            }
        } else {
            Text(model.downloads.isEmpty ? "Loading the library…" : "Nothing new in the library.")
                .font(.system(size: 12)).foregroundStyle(NotchStyle.secondary).padding(.top, 6)
        }
    }

    private func details(_ l: LatestTitle) -> String {
        var parts: [String] = []
        if let y = l.year { parts.append(y) }
        if let r = l.runtime, r > 0 { parts.append("\(r / 60)h \(r % 60)m") }
        if let g = l.genres.first { parts.append(g) }
        return parts.joined(separator: " · ")
    }
}

// MARK: Lights

struct LightsTab: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.lights.isEmpty {
                Text(model.lightsError ?? "Loading the lights…")
                    .font(.system(size: 12)).foregroundStyle(model.lightsError == nil ? NotchStyle.secondary : NotchStyle.danger)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(model.lights) { LightTile(light: $0, model: model) }
                }
                if let error = model.lightsError {
                    Text(error).font(.system(size: 11)).foregroundStyle(NotchStyle.danger).lineLimit(1)
                }
            }
        }
        .padding(.top, 4)
    }
}

/// The whole card is the light: its fill is the brightness, dragging across it dims, and a
/// click turns it on or off.
struct LightTile: View {
    let light: Light
    @ObservedObject var model: NotchModel
    @State private var dragPct: Double?

    private var pct: Double { dragPct ?? Double(light.on ? (light.brightnessPct ?? 100) : 0) }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(NotchStyle.raised.opacity(0.7))
                Rectangle()
                    .fill(light.glow.opacity(light.on || dragPct != nil ? 0.34 : 0))
                    .frame(width: geo.size.width * (light.dimmable ? pct / 100 : (light.on ? 1 : 0)))
                HStack(spacing: 8) {
                    Image(systemName: light.dimmable ? (light.on ? "lightbulb.fill" : "lightbulb") : (light.on ? "poweroutlet.type.b.fill" : "poweroutlet.type.b"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(light.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Text(status).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(NotchStyle.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    // A few points of movement makes it a drag; less is a click.
                    guard light.dimmable, dragPct != nil || abs(v.translation.width) > 4 else { return }
                    dragPct = min(100, max(1, Double(v.location.x / geo.size.width) * 100))
                }
                .onEnded { _ in
                    if let p = dragPct {
                        model.setBrightness(light, Int(p.rounded()))
                        dragPct = nil
                    } else {
                        model.toggle(light)
                    }
                })
        }
        .frame(height: 52)
        .animation(.easeOut(duration: 0.15), value: light.on)
        .help(light.dimmable ? "Click to turn \(light.on ? "off" : "on"), drag to dim" : "Click to turn \(light.on ? "off" : "on")")
    }

    private var status: String {
        if dragPct == nil && !light.on { return "Off" }
        if !light.dimmable { return "On" }
        return "\(Int(pct.rounded()))%"
    }
}

// MARK: Jarvis

struct JarvisTab: View {
    @ObservedObject var model: NotchModel
    let controller: NotchController
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        if model.chat.isEmpty {
                            Text("Ask Jarvis to play something, dim the lights, set a timer or put a show on the TV.")
                                .font(.system(size: 13)).foregroundStyle(NotchStyle.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                        }
                        ForEach(model.chat) { line in
                            ChatBubble(line: line, thinking: model.thinking && line.id == model.chat.last?.id, activity: model.activity)
                                .id(line.id)
                        }
                    }
                    .padding(.top, 4)
                }
                .onChange(of: model.chat) { _, chat in
                    if let last = chat.last { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "waveform").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.thinking ? NotchStyle.action : NotchStyle.secondary)
                    .symbolEffect(.variableColor.iterative, isActive: model.thinking)
                TextField("Ask Jarvis…", text: $model.draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused)
                    .onSubmit { model.ask() }
                if model.thinking {
                    Button(action: model.stopAsking) { Image(systemName: "stop.circle.fill").font(.system(size: 15)) }
                        .buttonStyle(.plain).foregroundStyle(NotchStyle.secondary).help("Stop")
                } else if !model.chat.isEmpty {
                    Button(action: model.clearChat) { Image(systemName: "trash").font(.system(size: 11)) }
                        .buttonStyle(.plain).foregroundStyle(NotchStyle.secondary).help("Clear")
                }
                Text("⌥ Space").font(.system(size: 10, weight: .medium)).foregroundStyle(NotchStyle.secondary.opacity(0.7))
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 12).fill(NotchStyle.raised))
            .onTapGesture { controller.focusForTyping(); focused = true }
        }
        .onAppear {
            controller.focusForTyping()
            focused = true
        }
    }
}

struct ChatBubble: View {
    let line: ChatLine
    let thinking: Bool
    let activity: String?

    var body: some View {
        switch line.role {
        case .you:
            Text(line.text)
                .font(.system(size: 13))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 11).fill(NotchStyle.action.opacity(0.28)))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .textSelection(.enabled)
        case .jarvis:
            VStack(alignment: .leading, spacing: 3) {
                if line.text.isEmpty && thinking {
                    Text(activity ?? "Thinking…").font(.system(size: 13)).foregroundStyle(NotchStyle.secondary)
                } else {
                    // Jarvis sometimes italicizes a title: render it rather than show the asterisks.
                    Text(LocalizedStringKey(line.text)).font(.system(size: 13))
                        .foregroundStyle(line.failed ? NotchStyle.danger : .white)
                        .textSelection(.enabled)
                    if thinking, let activity {
                        Text(activity).font(.system(size: 11)).foregroundStyle(NotchStyle.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: Settings

struct SettingsTab: View {
    @ObservedObject var model: NotchModel
    @State private var url = HubClient.shared.baseURL.absoluteString

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Hub").font(.system(size: 12, weight: .semibold)).foregroundStyle(NotchStyle.secondary)
            HStack(spacing: 8) {
                TextField("armstrong-raspberry-pi.your-tailnet.ts.net:9443", text: $url)
                    .textFieldStyle(.plain).font(.system(size: 13, design: .monospaced))
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 9).fill(NotchStyle.raised))
                    .onSubmit(save)
                Button("Connect", action: save).buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.14)))
            }
            Group {
                switch model.hubStatus {
                case .ok: Label("Paired with the hub. This Mac uses its own device key.", systemImage: "checkmark.circle.fill").foregroundStyle(NotchStyle.positive)
                case .connecting: Label("Connecting…", systemImage: "circle.dotted").foregroundStyle(NotchStyle.warning)
                case .failed(let why): Label("Can't reach the hub: \(why) Is Tailscale on?", systemImage: "exclamationmark.triangle.fill").foregroundStyle(NotchStyle.danger)
                }
            }
            .font(.system(size: 11))
            Text("Hover the notch to open it, move away to close. ⌥ Space opens Jarvis from anywhere; Esc closes.")
                .font(.system(size: 11)).foregroundStyle(NotchStyle.secondary)
        }
        .padding(.top, 4)
    }

    private func save() {
        HubClient.shared.setBaseURL(url)
        url = HubClient.shared.baseURL.absoluteString
        model.hubStatus = .connecting
        Task { await model.refreshHub() }
    }
}

// MARK: Pieces

struct Artwork: View {
    let url: URL?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                NotchStyle.raised.overlay(Image(systemName: "music.note").font(.system(size: size * 0.4)).foregroundStyle(NotchStyle.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// A small level meter that dances while music plays.
struct LevelBars: View {
    let playing: Bool
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 12, paused: !playing)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                HStack(alignment: .bottom, spacing: geo.size.width * 0.12) {
                    ForEach(0..<4, id: \.self) { i in
                        let wave = playing ? (sin(t * (5.1 + Double(i) * 1.7) + Double(i) * 1.3) + 1) / 2 : 0
                        Capsule().fill(color)
                            .frame(height: geo.size.height * (0.25 + 0.75 * wave))
                    }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .animation(.easeOut(duration: 0.08), value: t)
            }
        }
    }
}
