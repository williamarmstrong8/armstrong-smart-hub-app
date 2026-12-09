import AlarmKit
import AVFoundation
import Foundation
import Observation
import SwiftUI

/// Tomorrow's wake-up, set from the iPad each evening: an alarm (plus an optional second one five
/// minutes later) that the wall rings itself, full screen, until it's tapped. The sound plays on
/// the living-room stereo (see AlarmSound). Jarvis is switched
/// off while it rings, so nothing but a finger on the glass can stop it.
///
/// AlarmKit alarms are scheduled at the same times as a backup, for a morning the app isn't
/// running. When the wall rings, it stops the AlarmKit one. (Before, the AlarmKit alarm rang for
/// a second and stopped: Jarvis's mic took the audio back from it.)
@MainActor
@Observable
final class WakeAlarm {
    static let lampEntity = "light.williamroomlamp"
    /// The lamp ramp that used to run before the alarm; only switched off now if one is left over.
    static let automationName = "Wake-up lamp"
    static let followUpMinutes = 5
    /// What the evening popup opens with.
    static let standardHour = 7
    static let standardMinute = 45

    /// The next alarm, or nil when none is set (or it has gone off).
    private(set) var scheduled: Date?
    private(set) var followUpScheduled = false
    private(set) var working = false
    /// The alarm that's ringing right now, until it's tapped.
    private(set) var ringing: Date?

    /// The time and toggle the picker shows.
    var hour = WakeAlarm.standardHour
    var minute = WakeAlarm.standardMinute
    var followUp: Bool

    private let defaults = UserDefaults.standard
    private let sound = AlarmSound()
    /// Alarm times already rung (or tapped off), so a restart doesn't ring them twice.
    private var rung: Set<Date> = []

    init() {
        followUp = defaults.object(forKey: "wake.followUp") as? Bool ?? true
        if let date = defaults.object(forKey: "wake.scheduled") as? Date,
           date.addingTimeInterval(Double(Self.followUpMinutes + 2) * 60) > .now {
            scheduled = date
            followUpScheduled = defaults.bool(forKey: "wake.followUpScheduled")
        }
    }

    /// Back to 7:45 (or the alarm that's set), for a fresh look at the picker.
    func resetPicker() {
        if let s = scheduled {
            let c = Calendar.current.dateComponents([.hour, .minute], from: s)
            hour = c.hour ?? Self.standardHour
            minute = c.minute ?? Self.standardMinute
        } else {
            hour = Self.standardHour
            minute = Self.standardMinute
        }
    }

    /// Drops an alarm that has already gone off. A couple of minutes' grace past the second one,
    /// so this can't beat it to its own minute.
    func expireIfPast() {
        guard ringing == nil, let s = scheduled else { return }
        if s.addingTimeInterval(Double(Self.followUpMinutes + 2) * 60) < .now { forget() }
    }

    /// The next time the clock reads hour:minute (tomorrow if that's already passed today).
    func nextDate(hour: Int, minute: Int, after now: Date = .now) -> Date {
        let cal = Calendar.current
        let today = cal.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now
        return today > now ? today : cal.date(byAdding: .day, value: 1, to: today) ?? today
    }

    func set(home: HomeStore, api: APIClient, toast: Toast) async {
        working = true
        defer { working = false }
        let date = nextDate(hour: hour, minute: minute)
        defaults.set(followUp, forKey: "wake.followUp")

        do {
            try await scheduleAlarms(at: date, followUp: followUp)
        } catch {
            toast.show(alarmMessage(error), error: true)
            return
        }
        scheduled = date
        followUpScheduled = followUp
        defaults.set(date, forKey: "wake.scheduled")
        defaults.set(followUp, forKey: "wake.followUpScheduled")
        toast.show("Alarm set for \(date.formatted(date: .omitted, time: .shortened))")
        await disableLamp(home: home, api: api)
    }

    func cancel(home: HomeStore, api: APIClient, toast: Toast) async {
        working = true
        defer { working = false }
        cancelAlarms()
        forget()
        await disableLamp(home: home, api: api)
        toast.show("Wake-up turned off")
    }

    // MARK: Ringing

    /// The times this alarm rings: the alarm, and the second one if it's on.
    private var ringTimes: [Date] {
        guard let s = scheduled else { return [] }
        return followUpScheduled ? [s, s.addingTimeInterval(Double(Self.followUpMinutes) * 60)] : [s]
    }

    /// Waits for each ring time and rings. Restarted whenever the alarm changes.
    func watch() async {
        for (index, time) in ringTimes.enumerated() where !rung.contains(time) {
            // A ring missed by more than a minute (the app wasn't running) is left to AlarmKit.
            guard time > .now.addingTimeInterval(-60) else { continue }
            while time > .now {
                // Short naps, so a clock change can't make it oversleep.
                do { try await Task.sleep(for: .seconds(min(time.timeIntervalSinceNow, 20))) } catch { return }
            }
            rung.insert(time)
            ring(time, index: index)
        }
    }

    private func ring(_ time: Date, index: Int) {
        // The backup goes quiet: the wall rings now, and only a tap stops it.
        let ids = alarmIDs
        if ids.indices.contains(index) {
            try? AlarmManager.shared.stop(id: ids[index])
            try? AlarmManager.shared.cancel(id: ids[index])
        }
        // Still ringing from the first alarm: it just keeps going.
        if ringing == nil { sound.start() }
        ringing = time
    }

    /// A tap on the ringing screen: the only way it stops.
    func stopRinging() {
        guard ringing != nil else { return }
        sound.stop()
        ringing = nil
        // Nothing left to ring: the alarm is done.
        if ringTimes.allSatisfy({ rung.contains($0) }) {
            cancelAlarms()
            forget()
        }
    }

    // MARK: AlarmKit (the backup)

    private struct Metadata: AlarmMetadata {}

    private var alarmIDs: [UUID] {
        get { (defaults.stringArray(forKey: "wake.alarmIDs") ?? []).compactMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue.map(\.uuidString), forKey: "wake.alarmIDs") }
    }

    private func scheduleAlarms(at date: Date, followUp: Bool) async throws {
        let manager = AlarmManager.shared
        if manager.authorizationState == .notDetermined {
            _ = try await manager.requestAuthorization()
        }
        guard manager.authorizationState == .authorized else { throw AlarmDenied() }

        cancelAlarms()
        var ids: [UUID] = []
        let times = followUp ? [date, date.addingTimeInterval(Double(Self.followUpMinutes) * 60)] : [date]
        for (i, time) in times.enumerated() {
            let attributes = AlarmAttributes<Metadata>(
                presentation: AlarmPresentation(alert: .init(title: i == 0 ? "Wake up" : "Wake up, second alarm")),
                tintColor: .orange
            )
            let id = UUID()
            _ = try await manager.schedule(id: id, configuration: .alarm(schedule: .fixed(time), attributes: attributes))
            ids.append(id)
        }
        alarmIDs = ids
    }

    private func cancelAlarms() {
        for id in alarmIDs { try? AlarmManager.shared.cancel(id: id) }
        alarmIDs = []
    }

    private func forget() {
        scheduled = nil
        followUpScheduled = false
        defaults.removeObject(forKey: "wake.scheduled")
        defaults.removeObject(forKey: "wake.followUpScheduled")
    }

    private struct AlarmDenied: Error {}

    private func alarmMessage(_ error: Error) -> String {
        error is AlarmDenied
            ? "Alarms aren't allowed. Turn them on in Settings › Apps › Armstrong Hub."
            : "Couldn't set the alarm: \(error.localizedDescription)"
    }

    // MARK: The old lamp ramp

    /// The lamp no longer comes on before the alarm: switch off a ramp an older version left set.
    private func disableLamp(home: HomeStore, api: APIClient) async {
        guard let automation = home.state?.automations?.automations.first(where: { $0.hubMade && $0.name == Self.automationName }),
              automation.state == "on" else { return }
        let _: Empty? = try? await api.run("setAutomationEnabled", [.string(automation.id), .bool(false)])
        await home.refresh(api: api)
    }
}

/// The alarm's sound: birdsong, then a slow piano coming in (WakeSound.m4a, made by
/// stereo-pi/alarm-sound/make_alarm.py), fading in from very soft over two minutes.
///
/// It plays on the living-room stereo (the audio Pi's speak.py, :8090), which fades it itself.
/// Every few seconds the wall checks the stereo is still ringing and starts it again if not (the
/// Pi restarted). If the stereo can't be reached, the same sound plays on the iPad instead, with
/// the same fade, and starts again if anything takes the audio from it.
@MainActor
final class AlarmSound {
    static let stereo = URL(string: "http://192.168.1.209:8090")!
    static let rampSeconds: TimeInterval = 120

    private var player: AVAudioPlayer?
    private var keeper: Task<Void, Never>?
    private var onStereo = false

    func start() {
        stop()
        keeper = Task { [weak self] in
            var misses = 0
            var first = true
            while !Task.isCancelled {
                guard let self else { return }
                if self.player == nil {
                    // On the stereo: start it (a no-op if it's already ringing).
                    if await Self.stereoCall("alarm/start") {
                        self.onStereo = true
                        misses = 0
                    } else {
                        misses += 1
                        // The first try gets one more chance; after that, the iPad rings.
                        if !first || misses >= 2 { self.playHere() }
                    }
                } else if !(self.player?.isPlaying ?? true) {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self.player?.play()
                }
                first = false
                try? await Task.sleep(for: .seconds(self.player == nil ? 5 : 1))
            }
        }
    }

    func stop() {
        keeper?.cancel()
        keeper = nil
        if onStereo {
            onStereo = false
            // A few tries: the tap must stop it.
            Task {
                for _ in 0..<5 {
                    if await Self.stereoCall("alarm/stop") { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
        guard let player else { return }
        player.stop()
        self.player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The iPad's own speaker, fading in like the stereo does.
    private func playHere() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        let made: AVAudioPlayer? = {
            if let url = Bundle.main.url(forResource: "WakeSound", withExtension: "m4a") {
                return try? AVAudioPlayer(contentsOf: url)
            }
            return try? AVAudioPlayer(data: Self.beeps)
        }()
        guard let made else { return }
        made.numberOfLoops = -1
        made.volume = 0.02
        made.play()
        made.setVolume(1, fadeDuration: Self.rampSeconds)
        player = made
    }

    /// POSTs to the audio Pi; true when it answered.
    private static func stereoCall(_ path: String) async -> Bool {
        var request = URLRequest(url: stereo.appending(path: path), timeoutInterval: 3)
        request.httpMethod = "POST"
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// The last resort, if the sound file is missing: four short 880 Hz beeps and a pause, as a
    /// 16-bit mono WAV.
    private static let beeps: Data = {
        let rate = 44_100
        var samples: [Int16] = []
        func tone(_ seconds: Double) {
            let n = Int(Double(rate) * seconds)
            let fade = rate / 200
            for i in 0..<n {
                let edge = min(Double(min(i, n - 1 - i)) / Double(fade), 1)
                let v = sin(2 * .pi * 880 * Double(i) / Double(rate)) * edge * 0.9
                samples.append(Int16(v * Double(Int16.max)))
            }
        }
        func silence(_ seconds: Double) { samples += Array(repeating: 0, count: Int(Double(rate) * seconds)) }
        for _ in 0..<4 { tone(0.1); silence(0.08) }
        silence(0.6)

        var data = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(bytes))
        for s in samples { put(s) }
        return data
    }()
}

/// The alarm going off: the time, huge, over everything. A tap anywhere is the only way to stop it.
struct AlarmRingingView: View {
    let onStop: () -> Void
    @State private var pulse = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Color.orange.opacity(pulse ? 0.28 : 0.08).ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: "alarm.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.orange)
                    .symbolEffect(.wiggle, options: .repeating)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(context.date.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()))
                        .font(.system(size: 300, weight: .light).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                }
                Text("Tap anywhere to stop")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .foregroundStyle(.white)
            .padding(40)
        }
        .contentShape(.rect)
        .onTapGesture(perform: onStop)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Stop the alarm")
    }
}

/// Next to the clock: the alarm time when one is set, a quiet "Set wake-up"
/// in the evening, and nothing otherwise.
struct WakeControl: View {
    let alarm: WakeAlarm
    let home: HomeStore
    let toast: Toast

    @Environment(AppSession.self) private var session
    @State private var editing = false

    /// Only a set alarm shows here, as quiet text (tap it to change or turn it off). Setting one
    /// happens in the wall's evening popup.
    var body: some View {
        TimelineView(.everyMinute) { context in
            Group {
                if let date = alarm.scheduled {
                    HStack(spacing: 8) {
                        Image(systemName: "alarm.fill").font(.system(size: 24))
                        Text(date.formatted(date: .omitted, time: .shortened)).monospacedDigit()
                        if alarm.followUpScheduled { Text("+\(WakeAlarm.followUpMinutes)").font(.system(size: 20)).foregroundStyle(.tertiary) }
                    }
                    .font(.system(size: 32, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(BrickLook.ink)
                    .contentShape(.rect)
                    .onTapGesture { editing = true }
                }
            }
            .onChange(of: context.date) { alarm.expireIfPast() }
        }
        .popover(isPresented: $editing, arrowEdge: .top) {
            WakeEditor(alarm: alarm, compact: true) {
                editing = false
                Task { await alarm.set(home: home, api: session.api, toast: toast) }
            } onOff: {
                editing = false
                Task { await alarm.cancel(home: home, api: session.api, toast: toast) }
            }
            .onAppear { alarm.resetPicker() }
        }
    }
}

/// Setting the alarm: the time as one big clock number, 7:45 to start. Tap the arrows (or drag a
/// number up or down) to change the hour, or the minutes in fives.
struct WakeEditor: View {
    @Bindable var alarm: WakeAlarm
    /// The popover next to the clock is small; the evening popup has the whole screen.
    var compact = false
    let onSet: () -> Void
    let onOff: () -> Void

    private var digits: CGFloat { compact ? 110 : 200 }

    var body: some View {
        VStack(spacing: compact ? 16 : 28) {
            HStack(alignment: .center, spacing: 0) {
                part(String(alarm.hour % 12 == 0 ? 12 : alarm.hour % 12), width: digits * 1.15) { step in
                    alarm.hour = (alarm.hour + step + 24) % 24
                }
                Text(":")
                    .font(.system(size: digits, weight: .ultraLight))
                    .offset(y: -digits * 0.06)
                part(String(format: "%02d", alarm.minute), width: digits * 1.2) { step in
                    alarm.minute = ((alarm.minute / 5) * 5 + step * 5 + 60) % 60
                }
                Text(alarm.hour < 12 ? "AM" : "PM")
                    .font(.system(size: digits * 0.22, weight: .medium))
                    .foregroundStyle(BrickLook.soft)
                    .contentShape(.rect)
                    .onTapGesture { alarm.hour = (alarm.hour + 12) % 24 }
                    .padding(.leading, 8)
            }
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()

            Toggle("Second alarm \(WakeAlarm.followUpMinutes) min later", isOn: $alarm.followUp)
                .font(.system(size: compact ? 17 : 22))
                .frame(maxWidth: compact ? 300 : 460)

            HStack(spacing: 12) {
                if alarm.scheduled != nil {
                    Button("Turn off", role: .destructive, action: onOff).buttonStyle(.bordered)
                }
                Button(action: onSet) {
                    Text(alarm.scheduled == nil ? "Set alarm" : "Change alarm").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .font(.system(size: compact ? 17 : 24, weight: .semibold))
            .controlSize(.large)
            .frame(maxWidth: compact ? 300 : 460)
            .disabled(alarm.working)
        }
        .padding(compact ? 20 : 36)
        .sensoryFeedback(.selection, trigger: alarm.hour * 60 + alarm.minute)
        // Its own tint: the wall's ink tint made the Set button and toggle white in dark mode.
        .tint(Fit.action)
    }

    private func part(_ text: String, width: CGFloat, step: @escaping (Int) -> Void) -> some View {
        ClockPart(text: text, size: digits, width: width, step: step)
    }
}

/// One number of the clock with an arrow above and below. Dragging it up or down steps it too:
/// one step for every third of its height.
private struct ClockPart: View {
    let text: String
    let size: CGFloat
    let width: CGFloat
    let step: (Int) -> Void

    @State private var stepped = 0

    var body: some View {
        VStack(spacing: 0) {
            arrow("chevron.up") { step(1) }
            Text(text)
                .font(.system(size: size, weight: .light))
                .frame(width: width)
                .contentTransition(.numericText())
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            let target = Int((-value.translation.height / (size * 0.3)).rounded(.towardZero))
                            while stepped < target { stepped += 1; step(1) }
                            while stepped > target { stepped -= 1; step(-1) }
                        }
                        .onEnded { _ in stepped = 0 }
                )
            arrow("chevron.down") { step(-1) }
        }
        .animation(.snappy(duration: 0.2), value: text)
    }

    private func arrow(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.22, weight: .medium))
                .foregroundStyle(BrickLook.soft)
                .frame(maxWidth: .infinity, minHeight: max(size * 0.3, 44))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
    }
}
