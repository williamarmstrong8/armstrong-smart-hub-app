import SwiftUI

/// The wall at night: screen black and at zero brightness, and "Hey Jarvis" ignored. It wakes by
/// itself 10 minutes before the alarm (6:50 AM with no alarm), or on a tap; waking puts the
/// brightness back and the wake word with it.
/// (An app can't switch the iPad off; this is the nearest thing.)
@MainActor
@Observable
final class WallSleep {
    private(set) var asleep = false
    /// Sleep as soon as the conversation that asked for it ends.
    var pending = false
    private var brightness: CGFloat = 0.5
    /// The timer that brings the wall back by itself. The screen stays "on" (black, brightness 0)
    /// until then, because a locked iPad suspends the app and the timer would never fire.
    private var wakeTask: Task<Void, Never>?
    private var holding = false

    private var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }

    /// Where the night ends: 10 minutes before the alarm, or 6:50 AM when there isn't one.
    static func morning(alarm: Date?, now: Date = .now) -> Date {
        if let alarm, alarm > now { return max(alarm.addingTimeInterval(-600), now) }
        let cal = Calendar.current
        return cal.nextDate(after: now, matching: DateComponents(hour: 6, minute: 50), matchingPolicy: .nextTime) ?? now.addingTimeInterval(8 * 3600)
    }

    func sleep(until wakeAt: Date? = nil) {
        pending = false
        guard !asleep else { dim(); return }
        asleep = true
        if let screen {
            brightness = screen.brightness
            screen.brightness = 0
        }
        wakeTask?.cancel()
        if let wakeAt {
            // Stay awake (dark) so the timer can run; wake() lets go.
            holding = true
            wakeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(wakeAt.timeIntervalSinceNow, 1)))
                guard !Task.isCancelled else { return }
                self?.wake()
            }
        } else {
            KeepAwake.release()
        }
    }

    /// "Hey Jarvis" in the night: the screen stays black, but bright enough to see Jarvis on it.
    func summon() {
        guard asleep else { return }
        screen?.brightness = max(brightness, 0.2)
    }

    /// Jarvis is done: back to a dark screen.
    func dim() {
        guard asleep else { return }
        screen?.brightness = 0
    }

    func wake() {
        pending = false
        wakeTask?.cancel()
        wakeTask = nil
        guard asleep else { return }
        asleep = false
        screen?.brightness = max(brightness, 0.2)
        if holding { holding = false } else { KeepAwake.hold() }
    }
}

/// Keeps the screen on while the dashboard is showing.
@MainActor
enum KeepAwake {
    private static var holders = 0
    static func hold() { holders += 1; UIApplication.shared.isIdleTimerDisabled = true }
    static func release() {
        holders = max(holders - 1, 0)
        if holders == 0 { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

/// The iPad's always-on hub on the wall, in the iPhone app's look: the time and how you're
/// doing, a glance at the weather, your fitness and the Pi, then the house, new transactions
/// and the next three days, with today's habits down the side.
struct DashboardTab: View {
    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase
    @State private var home = HomeStore()
    @State private var habits = HabitsStore()
    @State private var weather = WeatherStore()
    @State private var pi = PiStore()
    @State private var fitness = FitnessStore()
    @State private var calendar: CalendarResponse? = DiskCache.read(calendarCacheName)
    @State private var wake = WakeAlarm()
    @State private var schedule = JarvisSchedule()
    @State private var voice = VoiceAgent()
    @State private var link = HubLink.shared
    @State private var sleep = WallSleep()
    @State private var music = NowPlayingStore()
    @State private var commute = CommuteStore()

    var body: some View {
        DashboardView(home: home, habits: habits, weather: weather, pi: pi, fitness: fitness,
                      calendar: calendar, wake: wake, schedule: schedule, voice: voice, sleep: sleep, music: music, commute: commute) { await refreshSlow() }
            // Bedtime: once Jarvis has said goodnight, the wall goes dark. Jarvis waking up (or
            // the iPad being unlocked in the morning) brings it back.
            .onChange(of: voice.presented) { _, up in
                if up { sleep.summon() }
                else if sleep.pending { sleep.sleep(until: WallSleep.morning(alarm: wake.scheduled)) }
                else { sleep.dim() }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { sleep.wake() } }
            // The alarm rings on the wall itself, over everything, until it's tapped. Jarvis is
            // off the whole time (its mic took the audio from the alarm before, and "stop" must
            // not be something it can do), and comes back once the alarm is tapped off.
            .overlay {
                if wake.ringing != nil {
                    AlarmRingingView { wake.stopRinging() }
                        .transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.4), value: wake.ringing)
            .task(id: wake.scheduled) { await wake.watch() }
            .onChange(of: wake.ringing != nil) { _, ringing in
                if ringing {
                    voice.stop()
                    sleep.wake()
                } else {
                    Task { await voice.start(api: session.api) }
                }
            }
            // Asleep after bedtime, "Hey Jarvis" does nothing until the wall wakes in the morning.
            .onChange(of: sleep.asleep) { _, asleep in voice.sleeping = asleep }
            // Home polls on its own; restarted whenever the app comes back to the front.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                voice.resume()
                await home.poll(api: session.api)
            }
            // What Spotify is playing, every few seconds while the wall is up.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await music.run(api: session.api)
            }
            .task {
                // "Hey Jarvis": when it changes something, refresh that part of the dashboard.
                voice.onAction = { kind in
                    switch kind {
                    case .lights, .movie: Task { await home.refresh(api: session.api) }
                    case .habits: Task { await habits.load(api: session.api) }
                    case .calendar: Task { await refreshSlow() }
                    case .pi: Task { await pi.load(api: session.api) }
                    case .finance, .weather, .fitness, .alarm, .todos, .appChange: break
                    }
                }
                // "Open the record player": the wall becomes the song until told to close.
                voice.onPlayer = { shown in music.setPlayer(shown) }
                voice.onMusicVolume = { command in await musicVolume(command).problem }
                voice.onStartPlayer = {
                    music.setPlayer(true)
                    guard music.playing?.isPlaying != true else { return }
                    Task {
                        let toast = Toast()
                        await music.control("play", api: session.api, toast: toast)
                        if toast.isError, let message = toast.message { voice.musicNotice = message }
                    }
                }
                voice.onLights = { command in Task { await lights(command) } }
                // "Close that": Jarvis closes its own card; this closes what's under it.
                voice.onDismiss = { what in
                    switch what {
                    case "player": music.setPlayer(false)
                    case "popup": closePopup()
                    default: if music.playerShown { music.setPlayer(false) } else { closePopup() }
                    }
                }
                // What's on the wall and in the house, for Jarvis to see.
                voice.wallContext = { wallContext() }
                // A timer, reminder or plan set or cancelled: show it, and set its alarm here.
                voice.onToolRan = { name in
                    if JarvisSchedule.tools.contains(name) { Task { await schedule.load(api: session.api) } }
                }
                // "Wake me at 6:30": the alarm is this iPad's, so Jarvis sets it here.
                voice.localTool = { name, arguments in
                    switch name {
                    case "bedtime": return await bedtime()
                    case "setWakeAlarm": return await setAlarm(arguments)
                    case "showWakeAlarm":
                        wake.expireIfPast()
                        guard let date = wake.scheduled else {
                            return (["set": false], .alarm(AlarmCardData(time: nil, secondAlarm: false)))
                        }
                        return (["set": true, "alarm": date.formatted(date: .omitted, time: .shortened),
                                 "secondAlarm": wake.followUpScheduled],
                                .alarm(AlarmCardData(time: date, secondAlarm: wake.followUpScheduled)))
                    case "setMusicVolume":
                        return await setMusicVolume(arguments)
                    case "cancelWakeAlarm":
                        // Only a tap stops a ringing alarm.
                        if wake.ringing != nil { return (["error": "The alarm is ringing; only a tap on the screen stops it."], nil) }
                        await wake.cancel(home: home, api: session.api, toast: Toast())
                        return (["ok": wake.scheduled == nil], .alarm(AlarmCardData(time: nil, secondAlarm: false)))
                    default: return nil
                    }
                }
                await voice.start(api: session.api)
            }
            .task(id: scenePhase) {
                // The rest changes slowly: every few minutes, and at once when the app comes
                // back to the front or the hub answers again after being out of reach.
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await refreshSlow()
                    await link.wait(300)
                }
            }
            .task(id: scenePhase) {
                // Jarvis's timers and reminders, including ones set from the phone, so their
                // alarms are on this iPad in time.
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await schedule.load(api: session.api)
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .task(id: scenePhase) {
                // The Pi's temperature and services, more often than the rest.
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await pi.load(api: session.api)
                    try? await Task.sleep(for: .seconds(60))
                }
            }
    }

    /// The song's cover pop-up first, then the wall's own popup (a service down, a birthday).
    private func closePopup() {
        if music.popup != nil { music.dismissPopup() } else { voice.wallPopup?.close() }
    }

    /// One "- " line per thing Jarvis might be asked about: the screen first, then the house,
    /// the weather hour by hour, the day ahead, timers and the alarm.
    private func wallContext(now: Date = .now) -> String {
        var lines: [String] = []
        func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

        // The screen, under Jarvis.
        if sleep.asleep { lines.append("- The wall is asleep (dark) for the night.") }
        if music.playerShown {
            if let p = music.playing {
                lines.append("- The full-screen record player is open: \(p.title) by \(p.subtitle), \(p.isPlaying ? "playing" : "paused").")
            } else {
                lines.append("- The full-screen record player is open, with nothing playing.")
            }
        }
        if let p = music.popup { lines.append("- A pop-up shows the song that just started: \(p.title).") }
        if let popup = voice.wallPopup { lines.append("- A popup is up: \(popup.text).") }
        if !music.playerShown, !sleep.asleep {
            lines.append("- The wall: the time, weather, fitness, the Pi, \(Commute.isCommuteTime(now) ? "the commute (in place of the lights)" : "the lights"), the next event, recent money and today's habits.")
        }

        // Music.
        if let p = music.playing {
            let album = p.album.map { ", from \($0)" } ?? ""
            let device = p.device.map { " on \($0)" } ?? ""
            lines.append("- Music: \(p.title) by \(p.subtitle)\(album), \(p.isPlaying ? "playing" : "paused")\(device).")
        } else if music.isConnected {
            lines.append("- No music playing.")
        }

        // Lights.
        let lights = home.entities.filter { $0.control == .light || ($0.id.hasPrefix("switch.") && $0.name.lowercased().contains("light")) }
        if !lights.isEmpty {
            let list = lights.map { e in
                guard e.isOn else { return "\(e.name) off" }
                return e.brightness.map { "\(e.name) on \(Int(($0 / 255 * 100).rounded()))%" } ?? "\(e.name) on"
            }
            lines.append("- Lights: \(list.joined(separator: "; ")).")
        }

        // Weather, hour by hour.
        if let w = weather.weather {
            var line = "- Weather in \(w.place): \(w.current.temp)°, \(w.current.label.lowercased()), feels like \(w.current.feelsLike)°"
            if let today = w.days.first { line += "; today \(today.high)°/\(today.low)°" }
            if let sunset = w.sunset, let d = ISO.parse(sunset) ?? Self.localTime(sunset) { line += "; sunset \(clock(d))" }
            lines.append(line + ".")
            let hours = w.hours.prefix(24).map { h in
                "\(WeatherLook.hour(h.time, first: false)) \(h.temp)° \(LocalWeather.label(h.code).lowercased())\(h.precipChance.map { " \($0)%" } ?? "")"
            }
            if !hours.isEmpty { lines.append("- By the hour (temp, sky, chance of rain): \(hours.joined(separator: "; ")).") }
            let later = w.days.dropFirst().prefix(3).map { "\(Self.weekday($0.day)) \($0.high)°/\($0.low)°\($0.precipChance.map { " \($0)% rain" } ?? "")" }
            if !later.isEmpty { lines.append("- Next days: \(later.joined(separator: "; ")).") }
        }

        // The day ahead.
        if let calendar, let i = calendar.days.firstIndex(where: { $0.day == (calendar.today ?? "") }) {
            for (title, day) in zip(["Today", "Tomorrow"], calendar.days[i...].prefix(2)) {
                let events = day.events.filter { e in e.allDay || (ISO.parse(e.end) ?? .distantFuture) > now }
                let list = events.prefix(8).map { e in e.allDay ? "\(e.title) (all day)" : "\(e.startDate.map(clock) ?? "") \(e.title)" }
                lines.append("- \(title)'s calendar: \(list.isEmpty ? (title == "Today" ? "nothing left" : "nothing") : list.joined(separator: "; ")).")
            }
        }

        // Habits today.
        if !habits.habits.isEmpty {
            let today = habits.today
            let done = habits.habits.filter { habits.isDone($0.id, today) }.map(\.name)
            let open = habits.habits.filter { !habits.isDone($0.id, today) }.map(\.name)
            lines.append("- Habits today: done \(done.isEmpty ? "none" : done.joined(separator: ", ")); not yet \(open.isEmpty ? "none" : open.joined(separator: ", ")).")
        }

        // Timers, reminders, the alarm.
        let upcoming = schedule.items.compactMap { i in i.date.map { (i, $0) } }.filter { $0.1 > now }
        if !upcoming.isEmpty {
            lines.append("- Set for later: \(upcoming.prefix(6).map { "\($0.0.kind) \"\($0.0.label)\" at \(clock($0.1))" }.joined(separator: "; ")).")
        }
        if let alarm = wake.scheduled, alarm > now {
            lines.append("- Wake-up alarm: \(alarm.formatted(.dateTime.weekday(.wide).hour().minute())).")
        } else {
            lines.append("- No wake-up alarm set.")
        }
        return lines.joined(separator: "\n")
    }

    /// "2026-12-09" → "Wednesday".
    private static func weekday(_ day: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: day) else { return day }
        f.dateFormat = "EEEE"
        return f.string(from: d)
    }

    /// Open-Meteo's "2026-12-08T16:31", local time with no zone.
    private static func localTime(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return f.date(from: s)
    }

    /// "Turn the music down": the stereo's music level on the audio Pi (AirPlay and Spotify alike).
    private func setMusicVolume(_ arguments: String) async -> (output: [String: Any], view: VoiceView?) {
        struct Args: Decodable { let level: Double?; let change: String? }
        let args = try? JSONDecoder().decode(Args.self, from: Data(arguments.utf8))
        let command: String
        if let level = args?.level { command = "music=\(Int(level.rounded()))" }
        else if args?.change == "up" { command = "music+15" }
        else if args?.change == "down" { command = "music-15" }
        else { return (["error": "Say a level from 0 to 100, or up or down."], nil) }
        let result = await musicVolume(command)
        if let problem = result.problem { return (["error": problem], nil) }
        return (["ok": true, "level": result.level as Any], nil)
    }

    /// Changes the music's volume where it's playing. On the Stereo (Spotify or AirPlay) that's
    /// the audio Pi's music level, which Jarvis also ducks; Spotify on another device (the phone,
    /// the TV) gets its own Spotify volume moved instead, since the stereo's level can't reach it.
    private func musicVolume(_ command: String) async -> (level: Int?, problem: String?) {
        // The audio Pi's Spotify speaker is "Stereo" (being renamed "William's Room Speaker").
        let audioPi = ["stereo", "william's room speaker", "william’s room speaker"]
        if let p = music.playing, p.isPlaying, let device = p.device, !audioPi.contains(device.lowercased()) {
            struct Body: Encodable { let op = "volume"; let change: Int?; let percent: Int? }
            struct Reply: Decodable { let percent: Int? }
            let amount = Int(command.dropFirst(6)) ?? 0
            let body: Body = command.hasPrefix("music=")
                ? Body(change: nil, percent: amount)
                : Body(change: command.hasPrefix("music-") ? -abs(amount) : abs(amount), percent: nil)
            do {
                let reply: Reply = try await session.api.post("/api/mobile/spotify", body: body)
                return (reply.percent ?? (command.hasPrefix("music=") ? amount : nil), nil)
            } catch {
                return (nil, error.localizedDescription)
            }
        }
        guard let level = await StereoSpeaker.shared.music(command) else { return (nil, "Can't reach the stereo right now.") }
        return (level, nil)
    }

    private func setAlarm(_ arguments: String) async -> (output: [String: Any], view: VoiceView?) {
        struct Args: Decodable { let time: String; let secondAlarm: Bool? }
        let args = try? JSONDecoder().decode(Args.self, from: Data(arguments.utf8))
        let parts = args?.time.split(separator: ":").compactMap { Int($0) } ?? []
        guard let args, parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else {
            return (["error": "Give the time as HH:mm."], nil)
        }
        wake.hour = parts[0]
        wake.minute = parts[1]
        if let second = args.secondAlarm { wake.followUp = second }
        let toast = Toast()
        await wake.set(home: home, api: session.api, toast: toast)
        guard let date = wake.scheduled, Calendar.current.component(.hour, from: date) == parts[0] else {
            return (["error": toast.message ?? "Couldn't set the alarm. Alarms may be turned off for this app in Settings."], nil)
        }
        var output: [String: Any] = ["ok": true, "alarm": date.formatted(date: .omitted, time: .shortened), "secondAlarm": wake.followUpScheduled]
        return (output, .alarm(AlarmCardData(time: date, secondAlarm: wake.followUpScheduled)))
    }

    /// A plain light command from Jarvis's ear: done here, with no model and nothing said.
    private func lights(_ command: LightCommand) async {
        let api = session.api
        let toast = Toast()
        // On and off are set outright (plugs too), so they go at once from what's on screen.
        // Brighter/dimmer works from the current level, so those ask Home Assistant first.
        switch command.action {
        case .down, .up: await home.refresh(api: api)
        default: if home.entities.isEmpty { await home.refresh(api: api) }
        }
        let lamp = home.entity(WakeAlarm.lampEntity)
        let living = home.entity("light.living_room_lamp") ?? home.entities.first { $0.id.hasPrefix("light.") && $0.name.lowercased().contains("living room") }
        // The Copper Lights plug: by id, never by "copper", which also finds its indicator LED.
        let copper = home.entity("switch.a_c") ?? home.entities.first { $0.name.lowercased() == "copper lights" }
        let targets: [HAEntity] = switch command.room {
        case .williams: [lamp].compactMap { $0 }
        case .main: [copper, living].compactMap { $0 }
        case .all: [copper, living, lamp].compactMap { $0 }
        }
        // Nothing was said, so a failure has to show on the wall.
        defer {
            if targets.isEmpty { voice.musicNotice = home.loadError ?? "Can't see the lights right now." }
            else if toast.isError, let message = toast.message { voice.musicNotice = message }
        }
        for e in targets {
            switch command.action {
            // Set on or off outright, light or plug, so a wrong idea of its state can't flip it
            // the other way.
            case .off:
                await home.setLight(e, .init(on: false), api: api, toast: toast)
            case .on:
                await home.setLight(e, .init(on: true), api: api, toast: toast)
            case .down, .up:
                // Only real lights dim; the Copper Lights plug has no brightness.
                guard e.control == .light else { continue }
                let now = e.isOn ? Int(((e.brightness ?? 255) / 255 * 100).rounded()) : 0
                let next = min(max(now + (command.action == .up ? 25 : -25), 5), 100)
                await home.setLight(e, .init(on: true, brightnessPct: next), api: api, toast: toast)
            case .level(let pct):
                if e.control == .light { await home.setLight(e, .init(on: true, brightnessPct: pct), api: api, toast: toast) }
                else { await home.setLight(e, .init(on: true), api: api, toast: toast) }
            case .color(let rgb):
                if e.control == .light { await home.setLight(e, .init(on: true, rgb: rgb), api: api, toast: toast) }
                else { await home.setLight(e, .init(on: true), api: api, toast: toast) }
            case .kelvin(let k):
                if e.control == .light { await home.setLight(e, .init(on: true, kelvin: k), api: api, toast: toast) }
                else { await home.setLight(e, .init(on: true), api: api, toast: toast) }
            }
        }
    }

    /// "It's bedtime": William's room lamp off and the music paused, then the wall sleeps once
    /// Jarvis says goodnight.
    private func bedtime() async -> (output: [String: Any], view: VoiceView?) {
        var output: [String: Any] = ["ok": true]
        // Spotify, wherever it's playing (the Stereo speaker, or the iPad over AirPlay).
        struct Pause: Encodable { let op = "control"; let action = "pause" }
        let paused: Empty? = try? await session.api.post("/api/mobile/spotify", body: Pause())
        output["musicPaused"] = paused != nil
        if let lamp = home.entity(WakeAlarm.lampEntity) {
            if lamp.isOn { await home.toggle(lamp, api: session.api, toast: Toast()) }
            output["lampOff"] = true
        } else {
            output["lampOff"] = false
            output["note"] = "William's room lamp isn't among the lights the wall can see."
        }
        wake.expireIfPast()
        output["alarm"] = wake.scheduled.map { $0.formatted(date: .omitted, time: .shortened) as Any } ?? NSNull()
        sleep.pending = true
        voice.finishAfterReply()
        return (output, nil)
    }

    private func refreshSlow() async {
        habits.rollDay()
        let api = session.api
        async let h: Void = habits.load(api: api)
        async let w: Void = weather.load(api: api)
        async let fit: Void = fitness.load(api: api)
        async let c: Data? = try? api.data(api.request("/api/mobile/calendar"))
        _ = await (h, w, fit)
        if let raw = await c, let cal = try? APIClient.decoder.decode(CalendarResponse.self, from: raw) {
            calendar = cal
            DiskCache.write(raw, calendarCacheName)
        }
    }
}

private let deviceGroups: [(title: String, kinds: Set<ControlKind>)] = [
    ("Lights", [.light]),
    ("Climate", [.climate]),
    ("Locks", [.lock]),
]

struct DashboardView: View {
    let home: HomeStore
    let habits: HabitsStore
    let weather: WeatherStore
    let pi: PiStore
    let fitness: FitnessStore
    let calendar: CalendarResponse?
    let wake: WakeAlarm
    /// Jarvis's timers and reminders, for the strip under the next event.
    let schedule: JarvisSchedule
    let voice: VoiceAgent
    let sleep: WallSleep
    let music: NowPlayingStore
    let commute: CommuteStore
    let refresh: () async -> Void

    @Environment(AppSession.self) private var session
    @State private var toast = Toast()
    @State private var light: HAEntity?
    @State private var remote: HAEntity?
    @State private var settings = false
    @State private var alerts = WallAlertsStore()

    var body: some View {
        // The whole screen, edge to edge (the status bar is hidden and the home bar fades), with
        // no scrolling: the two rows split the height so the margin is the same top and bottom.
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: Self.spacing) {
                glance
                homeSection
            }
            .padding(Self.edge)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .environment(\.wallCardHeight, cardHeight(screen: geo.size.height))
        }
        .ignoresSafeArea()
        // Popups (a service down, tomorrow's wake-up, a birthday), one at a time, under Jarvis.
        .overlay { popups }
        // A new song: its cover, big, for a few seconds.
        .overlay {
            if let song = music.popup {
                NowPlayingPopup(song: song) { music.dismissPopup() }
            }
        }
        // The full-screen player, over the whole wall (Jarvis still comes up on top of it).
        .overlay {
            if music.playerShown {
                MusicPlayerView(store: music) { action in
                    Task { await music.control(action, api: session.api, toast: toast) }
                } onClose: { music.setPlayer(false) }
            }
        }
        // Jarvis takes the stage once it has a card: frosted glass comes down over the wall. While
        // it's only the corner orb, the wall stays as it is. (Not .blur/.scaleEffect on the wall
        // itself: the wall draws past the safe area, and blurring it rendered it in a layer offset
        // by those insets, so the grid shifted and snapped back as the blur went away.)
        .overlay {
            if voice.takingOver {
                Rectangle().fill(.thinMaterial)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(!voice.takingOver)
        .animation(.smooth(duration: 0.5), value: voice.takingOver)
        .background(BrickLook.page.ignoresSafeArea())
        .foregroundStyle(BrickLook.ink)
        .tint(BrickLook.ink)
        // Asleep for the night: black, over the wall. A tap wakes it.
        .overlay {
            if sleep.asleep {
                Color.black.ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture { sleep.wake() }
                    .transition(.opacity)
            }
        }
        // Jarvis sits above the black, so "Hey Jarvis" at night shows the big orb and nothing else.
        .overlay { VoiceOverlay(agent: voice, asleep: sleep.asleep) }
        .animation(.easeInOut(duration: 1.2), value: sleep.asleep)
        .persistentSystemOverlays(.hidden)
        .onAppear { KeepAwake.hold() }
        .onDisappear { KeepAwake.release() }
        .sheet(item: $light) { e in
            LightSheet(entityID: e.id, store: home, toast: toast).presentationDetents([.medium, .large])
        }
        .sheet(item: $remote) { e in RemoteSheet(entity: home.entity(e.id) ?? e) }
        // Holding the weather card: the wall's settings, the card demo and the account.
        .sheet(isPresented: $settings) {
            WallSettingsSheet(onAddressChange: { Task { await commute.load() } }) {
                WallCardDemo(home: home, weather: weather, fitness: fitness, music: music, commute: commute,
                             calendar: calendar) { e in
                    Task { await home.toggle(e, api: session.api, toast: toast) }
                }
            }
        }
        // A spoken music command that didn't work ("pause" with nothing playing): say why.
        .onChange(of: voice.musicNotice) { _, message in
            guard let message else { return }
            toast.show(message)
            voice.musicNotice = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in habits.rollDay() }
        .toast(toast)
    }

    // MARK: Clock and status

    /// One gap between every card and row on the wall, and one margin at the screen's edges.
    static let spacing: CGFloat = 20
    private static let edge: CGFloat = 24
    private static let pillRow: CGFloat = 44

    /// The card height that makes the glance row and the lights row (the lights stacked in one
    /// card's height, the next event beside them) fill the screen exactly.
    private func cardHeight(screen: CGFloat) -> CGFloat {
        var fixed: CGFloat = Self.edge * 2 + Self.spacing // padding, and the gap between the two sections
        let automations = (home.state?.automations).map { $0.scenes + $0.scripts } ?? []
        if !automations.isEmpty || music.offersConnect { fixed += Self.pillRow + Self.spacing }
        let height = (screen - fixed) / 2
        return max(height.rounded(.down), 180)
    }

    // MARK: Glance

    /// What the time of day calls for: the weather from 5 AM, readiness joining it at 8; from
    /// 10 PM, tomorrow's forecast and how the day went.
    private var glance: some View {
        TimelineView(.everyMinute) { context in
            let hour = Calendar.current.component(.hour, from: context.date)
            let night = hour >= 22 || hour < 5
            let readinessTime = hour >= 8 && hour < 22
            HStack(alignment: .top, spacing: Self.spacing) {
                Group {
                    if night {
                        ForecastTile(store: weather, now: context.date)
                    } else {
                        WeatherTile(store: weather)
                    }
                }
                // Holding the weather opens the wall's settings.
                .onLongPressGesture(minimumDuration: 1) { settings = true }
                // While music plays, the square album cover takes the fitness card's place.
                if music.showsCard {
                    NowPlayingTile(store: music) { action in
                        Task { await music.control(action, api: session.api, toast: toast) }
                    } onReconnect: {
                        Task { await music.connect(api: session.api, toast: toast) }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                } else if night {
                    DayEndTile(store: fitness).wallSquare()
                } else if readinessTime {
                    FitnessTile(store: fitness).wallSquare()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .animation(.smooth(duration: 0.5), value: music.showsCard)
            .animation(.smooth(duration: 0.6), value: readinessTime)
            .animation(.smooth(duration: 0.6), value: night)
        }
    }

    // MARK: Popups

    private var popups: some View {
        TimelineView(.everyMinute) { context in
            let queue = WallAlert.queue(now: context.date, pi: pi.status, alarm: wake, calendar: calendar,
                                        dismissed: alerts.dismissed, kept: alerts.kept)
            ZStack {
                if let alert = queue.first {
                    WallPopup(alert: alert, pi: pi, alarm: wake, home: home, toast: toast) {
                        alerts.keep(alert)
                    } onClose: {
                        withAnimation(.smooth(duration: 0.35)) { alerts.dismiss(alert) }
                    }
                    .id(alert.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.smooth(duration: 0.35), value: queue.first?.id)
            // Jarvis can see it, and close it ("close that", "dismiss the popup").
            .onChange(of: queue.first?.id, initial: true) {
                voice.wallPopup = queue.first.map { alert in
                    (Self.describe(alert), { withAnimation(.smooth(duration: 0.35)) { alerts.dismiss(alert) } })
                }
            }
        }
    }

    /// A popup in a few words, for Jarvis.
    private static func describe(_ alert: WallAlert) -> String {
        switch alert {
        case .pi(let stopped, _): "Pi service down: \(stopped.map(\.name).joined(separator: ", "))"
        case .wake: "tomorrow's wake-up alarm"
        case .birthday(let title, _, _): title
        }
    }

    // MARK: Home

    @ViewBuilder
    private var homeSection: some View {
        if let error = home.loadError ?? home.state?.errors.entities {
            ErrorBanner(message: home.entities.isEmpty ? error : "\(error) Showing the last known state.") {
                Task { await home.refresh(api: session.api) }
            }
        }
        let automations = (home.state?.automations).map { $0.scenes + $0.scripts } ?? []
        if !automations.isEmpty || music.offersConnect {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if music.offersConnect {
                        Button {
                            Task { await music.connect(api: session.api, toast: toast) }
                        } label: {
                            BrickPill(text: music.needsConnect ? "Connect Spotify" : "Reconnect Spotify", icon: "music.note")
                        }
                        .buttonStyle(CardPressStyle())
                    }
                    ForEach(automations) { item in
                        Button {
                            Task {
                                do {
                                    let _: Empty? = try await session.api.run("runAutomation", [.string(item.id)])
                                    toast.show("Ran \(item.name)")
                                } catch { toast.error(error) }
                            }
                        } label: {
                            BrickPill(text: item.name, icon: item.id.hasPrefix("scene.") ? "sparkles" : "play.circle")
                        }
                        .buttonStyle(CardPressStyle())
                    }
                }
            }
            .scrollClipDisabled()
        }
        // Lights stacked as wide rows on the left, the next event filling the right half beside
        // them. Weekday mornings from 7 to 9 the commute takes the lights' place.
        let lights = home.shownEntities.filter { $0.control == .light }
        HStack(alignment: .top, spacing: Self.spacing) {
            TimelineView(.everyMinute) { context in
                if Commute.isCommuteTime(context.date) {
                    CommuteTile(store: commute)
                        .frame(maxWidth: .infinity)
                        .transition(.opacity)
                } else if home.state == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 180)
                } else if !lights.isEmpty {
                    WallLightStack(lights: lights) { e in
                        Task { await home.toggle(e, api: session.api, toast: toast) }
                    } onAdjust: { e in
                        if e.hasLightControls { light = e }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            NextEventTile(calendar: calendar, alarm: wake.scheduled == nil && schedule.items.isEmpty ? nil
                          : AnyView(HStack(spacing: 22) {
                              if wake.scheduled != nil { WakeControl(alarm: wake, home: home, toast: toast) }
                              ScheduleStrip(schedule: schedule, api: session.api)
                          })) {
                Task {
                    do {
                        _ = try await GoogleSignIn.connect(api: session.api)
                        await refresh()
                    } catch {
                        if (error as NSError).domain != "com.apple.AuthenticationServices.WebAuthenticationSession" {
                            toast.error(error)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        if home.state != nil {
            let shown = home.shownEntities
            ForEach(deviceGroups, id: \.title) { group in
                let items = shown.filter { group.kinds.contains($0.control) }
                if !items.isEmpty {
                    if group.kinds.contains(.light) {
                        // Shown above, beside the next event.
                        EmptyView()
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            WallHeading(title: group.title, meta: summary(items))
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: Self.spacing)], spacing: Self.spacing) {
                                ForEach(items) { e in
                                    DeviceButton(entity: e, pending: home.pending.contains(e.id)) {
                                        if e.isTV { remote = e } else { Task { await home.toggle(e, api: session.api, toast: toast) } }
                                    } onAdjust: {
                                        if e.isTV { remote = e } else if e.hasLightControls { light = e }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func summary(_ items: [HAEntity]) -> String {
        let on = items.filter(\.isOn).count
        if items[0].control == .lock { return on > 0 ? "\(on) unlocked" : "All locked" }
        return on > 0 ? "\(on) of \(items.count) on" : "All off"
    }
}

/// A section's name on the wall: the iPhone's light title with a caps note beside it.
private struct WallHeading: View {
    let title: String
    var meta: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 26, weight: .regular))
            if let meta { BrickCaps(text: meta).foregroundStyle(BrickLook.soft).monospacedDigit() }
        }
    }
}

/// The whole card is the switch. Long press adjusts lights; TVs open the remote.
/// A device as a card that is itself the switch: tap toggles, hold adjusts.
/// Shared by the iPad dashboard and the iPhone's Home tab (compact).
struct DeviceButton: View {
    let entity: HAEntity
    let pending: Bool
    var compact = false
    /// The wall's lights: a bigger icon, name and card, readable from across the room.
    var large = false
    let onTap: () -> Void
    let onAdjust: () -> Void

    @GestureState private var pressed = false
    @State private var held = false

    var body: some View {
        let on = entity.isOn
        let tint = tintColor
        // Home's lamps are bare glyphs: the card's own tint already says on or off.
        let bareIcon = compact && entity.control == .light
        VStack(alignment: .leading, spacing: compact ? 10 : large ? 18 : 14) {
            HStack {
                Image(systemName: entity.symbol)
                    .font(compact ? .title3 : large ? .system(size: 30) : .title2)
                    .frame(width: compact ? 40 : large ? 64 : 48, height: compact ? 40 : large ? 64 : 48)
                    .foregroundStyle(bareIcon ? (on ? tint : .secondary) : (on ? .white : .secondary))
                    .background(bareIcon ? Color.clear : (on ? tint : Color(.tertiarySystemFill)), in: .circle)
                Spacer()
                if !compact, entity.hasLightControls || entity.isTV {
                    Image(systemName: entity.isTV ? "chevron.right" : "slider.horizontal.3")
                        .foregroundStyle(.tertiary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entity.name).font(compact ? .subheadline.weight(.semibold) : large ? .system(size: 22, weight: .semibold) : .headline)
                    .lineLimit(compact ? 1 : 2).multilineTextAlignment(.leading)
                Text(entity.stateLabel).font(compact ? .caption : large ? .system(size: 17) : .subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(compact ? 14 : large ? 20 : 16)
        .frame(maxWidth: .infinity, minHeight: compact ? 108 : large ? 184 : 140, alignment: .topLeading)
        .background(on ? tint.opacity(0.18) : Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(on ? tint.opacity(0.5) : .clear, lineWidth: 1.5))
        .contentShape(.rect(cornerRadius: 20))
        .scaleEffect(pressed ? 0.96 : 1)
        .animation(.spring(duration: 0.2), value: pressed)
        .opacity(entity.isUnavailable ? 0.5 : 1)
        // A quick tap toggles; holding adjusts instead, without also toggling.
        // Both run side by side so neither waits on the other; the release after a hold is swallowed.
        .onTapGesture {
            if held { held = false } else if !entity.isUnavailable { onTap() }
        }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4)
                .updating($pressed) { value, state, _ in state = value }
                .onEnded { _ in
                    held = true
                    if !entity.isUnavailable { onAdjust() }
                }
        )
        .onChange(of: pressed) { _, down in if down { held = false } }
        .sensoryFeedback(.impact(weight: .medium), trigger: on)
        .animation(.easeOut(duration: 0.2), value: on)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(entity.name), \(entity.stateLabel)")
        .accessibilityAction { onTap() }
        .accessibilityAction(named: "Adjust") { onAdjust() }
    }

    private var tintColor: Color {
        switch entity.control {
        case .light:
            if let rgb = entity.rgbColor { return Color(rgb: rgb) }
            return .orange
        case .lock: return .red
        case .climate: return .teal
        case .remote, .mediaPlayer: return .indigo
        default: return .accentColor
        }
    }
}

struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

/// Wraps chips onto as many lines as they need.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { y += row + spacing; x = 0; row = 0 }
            x += s.width + spacing
            row = max(row, s.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            row = max(row, s.height)
        }
    }
}

/// A habit as the dashboard's big circle: tap to fill it for today.
struct HabitButton: View {
    let habit: Habit
    let done: Bool
    let saving: Bool
    /// 0 to 1 for a habit done more than once a day: brushed once of twice fills half the circle.
    var progress: Double = 0
    /// "Morning done" for a part-full morning/night circle: read aloud, not shown under it.
    var detail: String? = nil
    var size: CGFloat = 110
    /// Off for the wall header's small circles, where the emoji says which habit it is.
    var showsName = true
    let onTap: () -> Void

    /// Set by a tap, so the ripple and haptic answer his tap and not a reload.
    @State private var armed = false
    @State private var pulse = 0
    @State private var finished = false

    private var level: Double { done ? 1 : progress }

    var body: some View {
        Button {
            armed = true
            onTap()
        } label: {
            VStack(spacing: size * 0.09) {
                // Untinted Liquid Glass: regular until it's done, then it fills in with clear glass.
                Circle()
                    .fill(done ? Color.white.opacity(0.22) : .clear)
                    .glassGlare(done ? .clear.interactive() : .regular.interactive(), in: .circle)
                    // Part done: liquid sits in the glass, its surface slowly rolling.
                    .overlay {
                        if !done, progress > 0 {
                            HabitLiquid(level: min(progress, 1), size: size)
                                .transition(.opacity)
                        }
                    }
                    .animation(.spring(duration: 0.9, bounce: 0.35), value: progress)
                    .overlay {
                        if done {
                            Image(systemName: "checkmark")
                                .font(.system(size: size * 0.4, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.35), radius: 6)
                                .transition(.scale.combined(with: .opacity))
                        } else if let icon = habit.icon {
                            Text(icon).font(.system(size: size * 0.36))
                        }
                    }
                    .animation(.spring(duration: 0.3, bounce: 0.2), value: done)
                    // A tap that adds: the glass bounces and a ring ripples out (two when it's done).
                    .keyframeAnimator(initialValue: 1.0, trigger: pulse) { content, scale in
                        content.scaleEffect(scale)
                    } keyframes: { _ in
                        MoveKeyframe(1.0)
                        SpringKeyframe(finished ? 1.12 : 1.06, duration: 0.14, spring: .snappy)
                        SpringKeyframe(1.0, duration: 0.5, spring: .bouncy)
                    }
                    .background { ripple(delay: 0) }
                    .background { if finished { ripple(delay: 0.14) } }
                .frame(width: size, height: size)
                if showsName {
                    Text(habit.name)
                        .font(size > 90 ? .headline : size > 60 ? .subheadline.weight(.semibold) : .caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(CardPressStyle())
        .disabled(saving)
        .accessibilityLabel(label)
        .onChange(of: level) { old, new in
            guard armed else { return }
            armed = false
            guard new > old else { return }
            finished = new >= 1
            pulse += 1
        }
        .sensoryFeedback(trigger: pulse) { _, _ in finished ? .success : .impact(flexibility: .soft, intensity: 0.8) }
    }

    private func ripple(delay: Double) -> some View {
        Circle()
            .strokeBorder(Color.white.opacity(finished ? 0.8 : 0.6), lineWidth: finished ? 3 : 2)
            .keyframeAnimator(initialValue: 1.0, trigger: pulse) { content, t in
                content
                    .scaleEffect(1 + (finished ? 0.5 : 0.3) * t)
                    .opacity(t >= 1 || t <= 0 ? 0 : 1 - t)
            } keyframes: { _ in
                MoveKeyframe(0.0)
                LinearKeyframe(0.0, duration: delay)
                CubicKeyframe(1.0, duration: finished ? 0.7 : 0.5)
            }
            .allowsHitTesting(false)
    }

    private var label: String {
        if habit.fromWorkouts { return done ? "\(habit.name), done from a workout" : "\(habit.name), ticks itself when you work out" }
        if done { return "\(habit.name), done. Tap to undo." }
        if let detail { return "\(habit.name), \(detail.lowercased()). Tap to log the next one." }
        if habit.target > 1 {
            let n = Int((progress * Double(habit.target)).rounded())
            return "\(habit.name), \(n) of \(habit.target). Tap to add one."
        }
        return "Mark \(habit.name) as done today"
    }
}
