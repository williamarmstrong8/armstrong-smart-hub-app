import AppKit
import EventKit
import SwiftUI

/// Everything the notch shows: whether it's open and on which tab, what the stereo is
/// playing, Jarvis's next timer, today's calendar, and the Jarvis chat.
@MainActor
final class NotchModel: ObservableObject {
    enum Tab: String, CaseIterable { case home, music, lights, tv, jarvis, settings }

    // MARK: Shape

    @Published var isOpen = false
    @Published var tab: Tab = .home
    /// The hardware notch (or the one the notch draws on a screen without one).
    @Published var notchSize = CGSize(width: 185, height: 32)
    @Published var hasHardwareNotch = true
    /// While the Jarvis field has focus or text, moving the pointer away doesn't close the notch.
    @Published var pinned = false

    /// Open, sized to the tab.
    var openSize: CGSize {
        switch tab {
        case .home: CGSize(width: 620, height: 150)
        case .tv: CGSize(width: 620, height: 166)
        case .music: CGSize(width: 620, height: 212)
        case .lights: CGSize(width: 620, height: max(notchSize.height, 30) + 22 + CGFloat(max(1, (lights.count + 2) / 3)) * 60 - 8 + (lightsError == nil ? 0 : 18))
        case .jarvis: CGSize(width: 620, height: 214)
        case .settings: CGSize(width: 620, height: 168)
        }
    }
    /// The outward curve where the notch meets the top edge, and the rounding at its bottom.
    var topRadius: CGFloat { isOpen ? 18 : peeking != nil ? 12 : 6 }
    var bottomRadius: CGFloat { isOpen ? 26 : peeking != nil ? 24 : 12 }

    /// What the notch shows while closed, beside the camera.
    enum Live: Equatable { case none, music, timer, claude, agent }
    var live: Live {
        if let next = nextTimer, next.at.timeIntervalSinceNow < 3600, next.at.timeIntervalSinceNow > -60 { return .timer }
        if !notices.isEmpty { return .agent }
        // A session that needs you right now beats the music; a finished one only shows as a dot beside it.
        if claude.contains(where: { $0.state == .needsYou }) { return .claude }
        if playing?.isPlaying == true { return .music }
        if !claude.isEmpty { return .claude }
        return .none
    }

    /// The black shape's size, flares included.
    var size: CGSize {
        if isOpen { return openSize }
        if peeking != nil { return CGSize(width: max(420, notchSize.width + 200), height: notchSize.height + 72) }
        let wing: CGFloat = live == .none ? 0 : notchSize.height + 14
        return CGSize(width: notchSize.width + 2 * topRadius + 2 * wing, height: notchSize.height)
    }

    // MARK: Replies from agents

    @Published var notices: [AgentNotice] = []
    /// The one hanging out of the notch right now.
    @Published private(set) var peeking: AgentNotice?
    var openAgent: ((AgentNotice) -> Void)?
    private var peekEnd: Task<Void, Never>?

    func peek(_ notice: AgentNotice) {
        peeking = notice
        peekEnd?.cancel()
        // Long enough to read; after that the notch keeps a count.
        peekEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.peeking = nil }
        }
    }
    func endPeek() { peekEnd?.cancel(); peeking = nil }

    // MARK: Hub state

    @Published var hubStatus: HubStatus = .connecting
    enum HubStatus: Equatable { case connecting, ok, failed(String) }

    @Published var playing: Playing?
    @Published var spotifyStatus = "connected"
    @Published var nextTimer: ScheduleItem?
    @Published var timers: [ScheduleItem] = []
    @Published var events: [CalendarEvent] = []
    @Published var calendarAccess = true
    /// Ticks once a second so progress bars and countdowns move between polls.
    @Published var now = Date()

    private let hub = HubClient.shared
    private var pollTask: Task<Void, Never>?
    private var clock: Timer?
    private let store = EKEventStore()

    func start() {
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshHub()
                if self.isOpen && (self.tab == .lights || (self.tab == .home && self.musicIdle)) { await self.loadLights() }
                if self.isOpen && self.tab == .tv { await self.loadTV() }
                await self.loadSlowThings()
                // Quicker while open: what you're looking at should be current.
                try? await Task.sleep(for: .seconds(self.isOpen ? 4 : 10))
            }
        }
        Task { await loadCalendar() }
        claudeTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scanClaude() }
        }
        scanClaude()
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            Task { await self?.loadCalendar() }
        }
    }

    private func tick() {
        now = Date()
        // A timer that just rang drops off the next poll; nudge one sooner.
        if let next = nextTimer, next.at < now.addingTimeInterval(-2), next.at > now.addingTimeInterval(-3) {
            Task { await refreshHub() }
        }
    }

    func opened() {
        Task {
            if tab == .lights || (tab == .home && musicIdle) { await loadLights() }
            if tab == .tv { await loadTV() }
            if tab == .music { await loadPlaylists() }
            await refreshHub()
            await loadCalendar()
        }
    }

    func refreshHub() async {
        async let music: Void = loadMusic()
        async let schedule: Void = loadSchedule()
        _ = await (music, schedule)
    }

    func loadMusic() async {
        do {
            let json = try await hub.get("/api/mobile/spotify")
            spotifyStatus = json["status"] as? String ?? "connected"
            playing = (json["playing"] as? [String: Any]).flatMap(Playing.init)
            hubStatus = .ok
        } catch {
            hubStatus = .failed(error.localizedDescription)
        }
    }

    private func loadSchedule() async {
        guard let json = try? await hub.get("/api/mobile/schedule"), let items = json["items"] as? [[String: Any]] else { return }
        timers = items.compactMap(ScheduleItem.init)
        nextTimer = timers.first { $0.kind == "timer" } ?? timers.first { $0.at.timeIntervalSinceNow < 3600 && $0.kind != "action" }
    }

    func cancel(_ item: ScheduleItem) {
        timers.removeAll { $0.id == item.id }
        if nextTimer?.id == item.id { nextTimer = nil }
        Task {
            var c = URLComponents(string: "/api/mobile/schedule")!
            c.queryItems = [URLQueryItem(name: "id", value: item.id)]
            if let req = try? hub.request(c.string!, method: "DELETE") { _ = try? await URLSession.shared.data(for: req) }
            await loadSchedule()
        }
    }

    // MARK: Claude Code

    @Published var claude: [ClaudeSession] = []
    private var claudeTimer: Timer?
    private let claudeWatcher = ClaudeWatcher()
    private var claudeScanning = false
    private var dismissedClaude: [String: Date] = [:]

    func scanClaude() {
        guard !claudeScanning else { return }
        claudeScanning = true
        let watcher = claudeWatcher, dismissed = dismissedClaude
        Task.detached(priority: .utility) {
            let found = watcher.scan(dismissed: dismissed)
            await MainActor.run {
                if found != self.claude { self.claude = found }
                self.claudeScanning = false
            }
        }
    }

    /// Hides a session until it changes again.
    func dismiss(_ session: ClaudeSession) {
        dismissedClaude[session.id] = session.since
        claude.removeAll { $0.id == session.id }
    }

    func openClaude() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: Playlists (the shelf)

    @Published var playlists: [PlaylistCard] = []
    @Published var playlistsError: String?
    @Published var shelfStatus: String?
    private var playlistsAt = Date.distantPast

    func loadPlaylists() async {
        guard Date().timeIntervalSince(playlistsAt) > 600 || playlists.isEmpty else { return }
        do {
            let json = try await hub.post("/api/mobile/spotify", ["op": "playlists"])
            playlists = (json["playlists"] as? [[String: Any]] ?? []).compactMap(PlaylistCard.init)
            playlistsAt = Date()
            playlistsError = nil
        } catch {
            let said = error.localizedDescription
            playlistsError = said == "Unknown op." ? "Update the hub on the Pi to show your playlists here." : said
        }
    }

    func play(_ playlist: PlaylistCard) {
        shelfStatus = "Starting \(playlist.name)…"
        Task {
            do {
                _ = try await hub.post("/api/mobile/spotify", ["op": "playUri", "uri": playlist.uri], timeout: 60)
                shelfStatus = "Playing on the stereo"
                try? await Task.sleep(for: .milliseconds(800))
                await loadMusic()
            } catch {
                shelfStatus = error.localizedDescription
            }
        }
    }

    // MARK: Music

    /// Nothing on the stereo (or it's paused): Home shows the room instead of the player.
    var musicIdle: Bool { playing?.isPlaying != true }

    func control(_ action: String) {
        if var p = playing, action == "toggle" {
            // Flip right away; the hub's answer settles it.
            p.isPlaying.toggle()
            p.progressMs = p.position(at: now)
            p.at = now
            playing = p
        }
        Task {
            do {
                let json = try await hub.post("/api/mobile/spotify", ["op": "control", "action": action])
                if let p = json["playing"] as? [String: Any] { playing = Playing(p) }
                // Spotify takes a moment to report the new song after a skip.
                try? await Task.sleep(for: .milliseconds(900))
                await loadMusic()
            } catch {
                hubStatus = .failed(error.localizedDescription)
            }
        }
    }

    func nudgeVolume(_ change: Int) {
        Task { _ = try? await hub.post("/api/mobile/spotify", ["op": "volume", "change": change]) }
    }

    // MARK: Calendar (this Mac's calendars, through EventKit)

    func loadCalendar() async {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .notDetermined {
            calendarAccess = (try? await store.requestFullAccessToEvents()) ?? false
        } else {
            calendarAccess = status == .fullAccess
        }
        guard calendarAccess else { events = []; return }
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 2, to: start)!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        events = store.events(matching: predicate)
            .filter { $0.endDate > Date() }
            .sorted { $0.startDate < $1.startDate }
            .prefix(6)
            .map(CalendarEvent.init)
    }

    func openCalendarPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
    }

    // MARK: Weather (every ten minutes; it changes slowly)

    @Published var weather: WeatherNow?
    private var weatherAt = Date.distantPast

    func loadSlowThings() async {
        let now = Date()
        if now.timeIntervalSince(weatherAt) > 600 {
            if let json = try? await hub.post("/api/mobile/voice/tool", ["name": "showWeather", "arguments": [String: Any]()]),
               let w = ((json["view"] as? [String: Any])?["weather"] as? [String: Any]).flatMap(WeatherNow.init) {
                weather = w
                weatherAt = now
            }
        }
    }

    // MARK: TV (the Fire TV through Home Assistant, and Overseerr's downloads)

    static let tvEntity = "media_player.fire_tv"
    @Published var tvState: String?
    @Published var tvName = "Living Room TV"
    @Published var downloads: [Download] = []
    @Published var tvError: String?

    var tvOn: Bool { ["on", "idle", "playing", "paused", "buffering"].contains(tvState ?? "") }

    func loadTV() async {
        async let devices = try? hub.post("/api/mobile/agent/tool", ["name": "listDevices", "input": [String: Any]()])
        async let requests = try? hub.post("/api/mobile/agent/tool", ["name": "listDownloads", "input": [String: Any]()])
        let (d, r) = await (devices, requests)
        if let list = (d?["output"] as? [String: Any])?["devices"] as? [[String: Any]],
           let tv = list.first(where: { $0["id"] as? String == Self.tvEntity }) {
            tvState = tv["state"] as? String
            tvName = tv["name"] as? String ?? tvName
        }
        if let list = (r?["output"] as? [String: Any])?["requests"] as? [[String: Any]] {
            downloads = list.compactMap(Download.init)
            await loadLatest()
        }
    }

    /// The newest title that finished downloading, with its poster, to play on the TV.
    @Published var latest: LatestTitle?

    private func loadLatest() async {
        guard let newest = downloads.first(where: { $0.stage == "available" }) else { latest = nil; return }
        if latest?.title == newest.title { return }
        guard let json = try? await hub.post("/api/mobile/voice/tool", ["name": "findTitle", "arguments": ["query": newest.title, "type": newest.kind]]),
              let movie = (json["view"] as? [String: Any])?["movie"] as? [String: Any] else { return }
        latest = LatestTitle(movie)
    }

    func playLatest() {
        guard let l = latest else { return }
        latestStatus = "Starting…"
        Task {
            do {
                let json = try await hub.post("/api/mobile/voice/tool", ["name": "playTitle", "arguments": ["id": l.id, "type": l.kind]], timeout: 90)
                let error = (json["output"] as? [String: Any])?["error"] as? String
                latestStatus = error ?? "Playing on the TV"
            } catch {
                latestStatus = error.localizedDescription
            }
            await loadTV()
        }
    }

    @Published var latestStatus: String?

    func tvPower(_ on: Bool) {
        tvState = on ? "on" : "off"
        Task {
            if let json = try? await hub.post("/api/mobile/voice/tool", ["name": "tvPower", "arguments": ["on": on]]),
               let error = (json["output"] as? [String: Any])?["error"] as? String { tvError = error }
            try? await Task.sleep(for: .seconds(3))
            await loadTV()
        }
    }

    func press(_ command: String) {
        Task {
            if let json = try? await hub.post("/api/mobile/agent/tool", ["name": "pressTvButton", "input": ["entityId": Self.tvEntity, "command": command]]) {
                tvError = (json["output"] as? [String: Any])?["error"] as? String
            }
        }
    }

    // MARK: Lights (the hub's showLights / setLights, as on the wall)

    @Published var lights: [Light] = []
    @Published var lightsError: String?
    /// Lights with a change in flight: polls don't overwrite them until it lands.
    private var settling: [String: Date] = [:]

    func loadLights() async {
        do {
            let json = try await hub.post("/api/mobile/voice/tool", ["name": "showLights", "arguments": [String: Any]()])
            if let error = (json["output"] as? [String: Any])?["error"] as? String { lightsError = error; return }
            let fresh = ((json["view"] as? [String: Any])?["lights"] as? [[String: Any]] ?? []).compactMap(Light.init)
            let now = Date()
            lights = fresh.map { l in
                if let until = settling[l.id], until > now, let mine = lights.first(where: { $0.id == l.id }) { return mine }
                return l
            }
            lightsError = nil
        } catch {
            lightsError = error.localizedDescription
        }
    }

    func toggle(_ light: Light) {
        set(light, ["on": !light.on]) { $0.on.toggle() }
    }

    func setBrightness(_ light: Light, _ pct: Int) {
        set(light, ["on": true, "brightnessPct": max(1, min(100, pct))]) { $0.on = true; $0.brightnessPct = pct }
    }

    private func set(_ light: Light, _ args: [String: Any], optimistic: (inout Light) -> Void) {
        if let i = lights.firstIndex(where: { $0.id == light.id }) { optimistic(&lights[i]) }
        settling[light.id] = Date().addingTimeInterval(4)
        var a = args
        a["entityIds"] = [light.id]
        run(a)
    }

    private func run(_ args: [String: Any]) {
        Task {
            do {
                let json = try await hub.post("/api/mobile/voice/tool", ["name": "setLights", "arguments": args])
                if let error = (json["output"] as? [String: Any])?["error"] as? String { lightsError = error }
            } catch {
                lightsError = error.localizedDescription
            }
            // Home Assistant takes a moment to report the new state.
            try? await Task.sleep(for: .seconds(4.2))
            await loadLights()
        }
    }

    // MARK: Jarvis

    @Published var chat: [ChatLine] = []
    @Published var draft = ""
    @Published var thinking = false
    @Published var activity: String?
    private var chatTask: Task<Void, Never>?

    func ask() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !thinking else { return }
        draft = ""
        chat.append(ChatLine(role: .you, text: text))
        // Keep the last few exchanges: the notch is for quick asks, not long threads.
        if chat.count > 12 { chat.removeFirst(chat.count - 12) }
        let reply = ChatLine(role: .jarvis, text: "")
        chat.append(reply)
        thinking = true
        let history = chat.dropLast().map { ["role": $0.role == .you ? "user" : "assistant", "content": $0.text] }
        chatTask = Task {
            do {
                try await JarvisChat.shared.turn(history: Array(history)) { event in
                    Task { @MainActor in self.apply(event, to: reply.id) }
                }
            } catch is CancellationError {
            } catch {
                apply(.failed(error.localizedDescription), to: reply.id)
            }
            thinking = false
            activity = nil
            if let i = chat.firstIndex(where: { $0.id == reply.id }), chat[i].text.isEmpty {
                chat[i].text = "Done."
            }
            // Something Jarvis did may have changed the music or the timers.
            await refreshHub()
        }
    }

    func stopAsking() {
        chatTask?.cancel()
        thinking = false
        activity = nil
    }

    func clearChat() {
        stopAsking()
        chat = []
    }

    private func apply(_ event: JarvisChat.Event, to id: UUID) {
        guard let i = chat.firstIndex(where: { $0.id == id }) else { return }
        switch event {
        case .text(let piece):
            activity = nil
            chat[i].text += piece
        case .tool(let name):
            activity = JarvisChat.label(for: name)
        case .failed(let message):
            chat[i].text = message
            chat[i].failed = true
        }
    }
}

// MARK: Values

struct Playing: Equatable {
    var title: String
    var subtitle: String
    var image: URL?
    var durationMs: Double
    var progressMs: Double
    var isPlaying: Bool
    var device: String?
    var at: Date

    init?(_ json: [String: Any]) {
        guard let title = json["title"] as? String else { return nil }
        self.title = title
        subtitle = json["subtitle"] as? String ?? ""
        image = (json["image"] as? String).flatMap(URL.init(string:))
        durationMs = json["durationMs"] as? Double ?? 0
        progressMs = json["progressMs"] as? Double ?? 0
        isPlaying = json["isPlaying"] as? Bool ?? false
        device = json["device"] as? String
        at = (json["at"] as? String).flatMap(ISO8601.date) ?? Date()
    }

    /// Where the song is now, counting from when the hub read it.
    func position(at now: Date) -> Double {
        guard isPlaying else { return progressMs }
        return min(durationMs, progressMs + now.timeIntervalSince(at) * 1000)
    }
}

struct Light: Identifiable, Equatable {
    let id: String
    let name: String
    var on: Bool
    var brightnessPct: Int?
    var rgb: [Int]?
    var kelvin: Int?

    /// Plugs (switch.*) are only on or off.
    var dimmable: Bool { !id.hasPrefix("switch.") }

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String else { return nil }
        self.id = id
        name = json["name"] as? String ?? id
        on = json["on"] as? Bool ?? false
        brightnessPct = (json["brightnessPct"] as? NSNumber)?.intValue
        rgb = json["rgb"] as? [Int]
        kelvin = (json["kelvin"] as? NSNumber)?.intValue
    }

    /// Roughly the color it's glowing, for the tile.
    var glow: Color {
        if let rgb, rgb.count == 3 { return Color(.sRGB, red: Double(rgb[0]) / 255, green: Double(rgb[1]) / 255, blue: Double(rgb[2]) / 255) }
        if let kelvin { return LightSwatch.white(kelvin) }
        return Color(hex: 0xFFD08A)
    }
}

enum LightSwatch {
    /// A white of this color temperature, for the card.
    static func white(_ k: Int) -> Color {
        let t = Double(min(6500, max(2000, k)) - 2000) / 4500
        return Color(.sRGB, red: 1, green: 0.72 + 0.24 * t, blue: 0.42 + 0.56 * t)
    }
}

struct WeatherNow: Equatable {
    let temp: Int
    let feelsLike: Int
    let label: String
    let code: Int
    let isDay: Bool
    let high: Int?
    let low: Int?
    let rain: Int?

    init?(_ json: [String: Any]) {
        guard let c = json["current"] as? [String: Any], let temp = (c["temp"] as? NSNumber)?.intValue else { return nil }
        self.temp = temp
        feelsLike = (c["feelsLike"] as? NSNumber)?.intValue ?? temp
        label = c["label"] as? String ?? ""
        code = (c["code"] as? NSNumber)?.intValue ?? 0
        isDay = c["isDay"] as? Bool ?? true
        let today = (json["days"] as? [[String: Any]])?.first
        high = (today?["high"] as? NSNumber)?.intValue
        low = (today?["low"] as? NSNumber)?.intValue
        rain = (today?["precipChance"] as? NSNumber)?.intValue
    }

    /// The SF Symbol for a WMO weather code.
    var symbol: String {
        switch code {
        case 0: isDay ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2: isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51...57: "cloud.drizzle.fill"
        case 61...67, 80...82: "cloud.rain.fill"
        case 71...77, 85, 86: "cloud.snow.fill"
        case 95...99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }
}

struct PlaylistCard: Identifiable, Equatable {
    var id: String { uri }
    let uri: String
    let name: String
    let image: URL?
    let owner: String?
    let songs: Int?

    init?(_ json: [String: Any]) {
        guard let uri = json["uri"] as? String, let name = json["name"] as? String else { return nil }
        self.uri = uri
        self.name = name
        image = (json["image"] as? String).flatMap(URL.init(string:))
        owner = json["owner"] as? String
        songs = (json["songs"] as? NSNumber)?.intValue
    }
}

struct LatestTitle: Equatable {
    let id: Int
    let kind: String
    let title: String
    let year: String?
    let poster: URL?
    let genres: [String]
    let runtime: Int?

    init?(_ json: [String: Any]) {
        guard let id = (json["id"] as? NSNumber)?.intValue, let title = json["title"] as? String else { return nil }
        self.id = id
        self.title = title
        kind = json["mediaType"] as? String ?? "movie"
        year = json["year"] as? String
        poster = (json["posterURL"] as? String).flatMap(URL.init(string:))
        genres = json["genres"] as? [String] ?? []
        runtime = (json["runtimeMinutes"] as? NSNumber)?.intValue
    }
}

struct Download: Identifiable, Equatable {
    var id: String { title + stage }
    let title: String
    let kind: String
    let stage: String
    let progress: Int?
    let eta: Int?

    init?(_ json: [String: Any]) {
        guard let title = json["title"] as? String else { return nil }
        self.title = title
        kind = json["mediaType"] as? String ?? "movie"
        stage = json["stage"] as? String ?? "unknown"
        progress = (json["progressPct"] as? NSNumber)?.intValue
        eta = (json["etaMinutes"] as? NSNumber)?.intValue
    }

    var active: Bool { !["available", "declined", "unknown"].contains(stage) }
}

struct ScheduleItem: Identifiable, Equatable {
    let id: String
    let kind: String
    let label: String
    let at: Date

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, let at = (json["at"] as? String).flatMap(ISO8601.date) else { return nil }
        self.id = id
        self.at = at
        kind = json["kind"] as? String ?? "timer"
        label = json["label"] as? String ?? ""
    }
}

struct CalendarEvent: Identifiable, Equatable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let color: Color

    init(_ e: EKEvent) {
        id = e.eventIdentifier ?? UUID().uuidString
        title = e.title ?? "Untitled"
        start = e.startDate
        end = e.endDate
        allDay = e.isAllDay
        color = Color(nsColor: e.calendar?.color ?? .systemBlue)
    }
}

struct ChatLine: Identifiable, Equatable {
    enum Role { case you, jarvis }
    let id = UUID()
    let role: Role
    var text: String
    var failed = false
    /// Answers you can pick, under what Muse asked.
    var choices: [String] = []
}

enum ISO8601 {
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    static func date(_ s: String) -> Date? { fractional.date(from: s) ?? plain.date(from: s) }
}
