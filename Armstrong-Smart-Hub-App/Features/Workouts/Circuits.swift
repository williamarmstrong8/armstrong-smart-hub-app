import AVFoundation
import Observation
import SwiftUI

// MARK: Saved circuits

/// A warm-up, core finisher or any other run of timed moves, saved to drop into a
/// workout as one group. Each move runs for its own time, then the next starts by itself.
struct Circuit: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var kind: Kind
    var items: [Item]
    /// How many times through the whole list.
    var rounds = 1
    /// A break between moves; 0 goes straight on.
    var restSeconds = 0
    /// A break between rounds, when there's more than one.
    var roundRestSeconds = 30

    enum Kind: String, Codable, CaseIterable, Identifiable {
        case warmup, core, circuit
        var id: String { rawValue }
        var name: String {
            switch self {
            case .warmup: "Warm-up"
            case .core: "Core"
            case .circuit: "Circuit"
            }
        }
        var symbol: String {
            switch self {
            case .warmup: "flame"
            case .core: "figure.core.training"
            case .circuit: "arrow.triangle.2.circlepath"
            }
        }
    }

    struct Item: Codable, Hashable, Identifiable {
        var id = UUID()
        var exerciseId: String
        var name: String
        var seconds: Int
    }

    /// Every second from the first move to the last, breaks included.
    var totalSeconds: Int {
        let work = items.reduce(0) { $0 + $1.seconds } * rounds
        let restsPerRound = max(0, items.count - 1) * restSeconds
        return work + restsPerRound * rounds + max(0, rounds - 1) * roundRestSeconds
    }

    /// "Arm circles, Leg swings, Hip openers · 2 rounds · 4:30".
    var summary: String {
        let names = items.map(\.name).joined(separator: ", ")
        var parts = [names.isEmpty ? "No exercises" : names]
        if rounds > 1 { parts.append("\(rounds) rounds") }
        parts.append(WorkoutFormat.clock(TimeInterval(totalSeconds)))
        return parts.joined(separator: " · ")
    }

    static let secondChoices = [10, 15, 20, 30, 40, 45, 60, 75, 90, 120, 180, 240, 300]
    static let restChoices = [0, 5, 10, 15, 20, 30, 45, 60, 90, 120]
}

/// Which circuit an exercise in a workout came from. Each time a circuit is added it gets
/// a new run id, so the same warm-up twice in one workout stays two groups.
struct CircuitTag: Codable, Hashable {
    var run: UUID
    var name: String
    var kind: Circuit.Kind
    var restSeconds: Int
    var roundRestSeconds: Int
}

/// The saved warm-ups and circuits. They live on the phone, in the workouts folder.
@MainActor
@Observable
final class CircuitLibrary {
    static let shared = CircuitLibrary()

    private(set) var circuits: [Circuit] = []

    private init() {
        if let data = try? Data(contentsOf: Self.url), let saved = try? JSONDecoder().decode([Circuit].self, from: data) {
            circuits = saved
        }
    }

    /// Warm-ups first, then core, then the rest, each by name.
    var sorted: [Circuit] {
        let order = Circuit.Kind.allCases
        return circuits.sorted {
            let a = order.firstIndex(of: $0.kind) ?? 0, b = order.firstIndex(of: $1.kind) ?? 0
            return a != b ? a < b : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func save(_ circuit: Circuit) {
        if let i = circuits.firstIndex(where: { $0.id == circuit.id }) { circuits[i] = circuit } else { circuits.append(circuit) }
        write()
    }

    func delete(_ id: Circuit.ID) {
        circuits.removeAll { $0.id == id }
        write()
    }

    private func write() {
        guard let data = try? JSONEncoder().encode(circuits) else { return }
        try? data.write(to: Self.url, options: .atomic)
    }

    private static var url: URL {
        let folder = URL.applicationSupportDirectory.appending(path: "Workouts", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "circuits.json")
    }
}

// MARK: Walking through one

/// Runs a circuit in the workout: a few seconds to get ready, then each move for its time,
/// the breaks between, round after round, logging each move's set as it ends. Time is
/// counted from dates, so a locked phone catches up (and logs what it missed) when it wakes.
@MainActor
@Observable
final class CircuitPlayer {
    struct Phase: Equatable {
        enum Kind { case ready, work, rest }
        var kind: Kind
        var seconds: Double
        var title: String
        var exerciseId: String?
        var exercise: DraftExercise.ID?
        var set: DraftSet.ID?
        /// 1-based.
        var round: Int
        var rounds: Int
    }

    let run: UUID
    let name: String
    let phases: [Phase]
    /// When the first phase started, moved later by pauses and earlier by skips.
    private var startedAt = Date.now
    private(set) var pausedAt: Date?
    private var logged: Set<Int> = []
    private var skipped: Set<Int> = []
    private var announced: Int?
    private var lastTick: Int?
    @ObservationIgnored private weak var store: WorkoutStore?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let voice = CircuitVoice()
    /// Moved each tick so the views redraw.
    private(set) var now = Date.now

    /// Spoken cues; on unless turned off in the player.
    var speaks = UserDefaults.standard.object(forKey: "circuits.voice") as? Bool ?? true {
        didSet { UserDefaults.standard.set(speaks, forKey: "circuits.voice"); if !speaks { voice.stop() } }
    }

    private let starts: [Double]

    init(run: UUID, name: String, phases: [Phase], store: WorkoutStore) {
        self.run = run
        self.name = name
        self.phases = phases
        self.store = store
        var t = 0.0
        starts = phases.map { phase in defer { t += phase.seconds }; return t }
        startLoop()
    }

    private func startLoop() {
        guard loop == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// The circuit's sets not yet checked off, as phases, starting with "Get ready".
    static func phases(_ run: UUID, in workout: ActiveWorkout) -> [Phase] {
        let moves = workout.exercises.filter { $0.circuit?.run == run }
        guard let tag = moves.first?.circuit else { return [] }
        let rounds = moves.map(\.sets.count).max() ?? 0
        var phases: [Phase] = []
        for round in 0..<rounds {
            let pending = moves.compactMap { move -> (DraftExercise, DraftSet)? in
                guard let set = move.sets[safe: round], set.completedAt == nil else { return nil }
                return (move, set)
            }
            for (index, (move, set)) in pending.enumerated() {
                if phases.last?.kind == .work {
                    let rest = index == 0 ? tag.roundRestSeconds : tag.restSeconds
                    if rest > 0 {
                        phases.append(Phase(kind: .rest, seconds: Double(rest), title: index == 0 ? "Round break" : "Rest",
                                            round: round + 1, rounds: rounds))
                    }
                }
                let seconds = WorkoutFormat.number(set.repsText) ?? WorkoutFormat.number(set.repsHint) ?? 30
                phases.append(Phase(kind: .work, seconds: max(1, seconds), title: move.name, exerciseId: move.exerciseId,
                                    exercise: move.id, set: set.id, round: round + 1, rounds: rounds))
            }
        }
        guard !phases.isEmpty else { return [] }
        return [Phase(kind: .ready, seconds: 5, title: "Get ready", round: phases[0].round, rounds: rounds)] + phases
    }

    // MARK: Where we are

    private var elapsed: Double { (pausedAt ?? now).timeIntervalSince(startedAt) }

    /// Nil once every phase has run.
    var index: Int? {
        let t = elapsed
        return starts.indices.last { starts[$0] <= t }.flatMap { t < starts[$0] + phases[$0].seconds ? $0 : nil }
    }

    var current: Phase? { index.map { phases[$0] } }
    var isFinished: Bool { elapsed >= (starts.last ?? 0) + (phases.last?.seconds ?? 0) }
    var isPaused: Bool { pausedAt != nil }

    /// Seconds left in the phase on screen.
    var remaining: Double {
        guard let i = index else { return 0 }
        return max(0, starts[i] + phases[i].seconds - elapsed)
    }

    /// 0 to 1 through the phase on screen.
    var progress: Double {
        guard let i = index, phases[i].seconds > 0 else { return 1 }
        return min(1, max(0, (elapsed - starts[i]) / phases[i].seconds))
    }

    /// The next move after the one on screen.
    var upNext: Phase? {
        let from = (index ?? phases.count) + 1
        return phases[min(from, phases.count)...].first { $0.kind == .work }
    }

    var totalLeft: Double { max(0, (starts.last ?? 0) + (phases.last?.seconds ?? 0) - elapsed) }

    var movesDone: Int { logged.count }
    var moveCount: Int { phases.filter { $0.kind == .work }.count }

    // MARK: Controls

    func togglePause() {
        if let pausedAt {
            startedAt = startedAt.addingTimeInterval(Date.now.timeIntervalSince(pausedAt))
            self.pausedAt = nil
        } else {
            pausedAt = .now
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tick()
    }

    /// Ends the phase on screen now. A move skipped this way isn't logged.
    func skip() {
        guard let i = index else { return }
        if phases[i].kind == .work { skipped.insert(i) }
        startedAt = startedAt.addingTimeInterval(-remaining)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tick()
    }

    /// Back to the start of this phase, or to the one before when it's only just begun.
    func back() {
        let i = index ?? phases.count - 1
        guard i >= 0 else { return }
        let into = elapsed - starts[i]
        let target = (into < 2 && i > 0) ? i - 1 : i
        startedAt = startedAt.addingTimeInterval(elapsed - starts[target])
        for j in target..<phases.count { logged.remove(j); skipped.remove(j) }
        announced = target - 1
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        startLoop()
        tick()
    }

    func stop() {
        loop?.cancel()
        loop = nil
        voice.stop()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: Ticking

    private func tick() {
        now = .now
        guard let store else { return }
        // Log every move whose time has run out, including any missed while the phone slept.
        let t = elapsed
        for i in phases.indices where phases[i].kind == .work && !logged.contains(i) && !skipped.contains(i) {
            guard t >= starts[i] + phases[i].seconds, let e = phases[i].exercise, let s = phases[i].set else { continue }
            logged.insert(i)
            store.completeTimed(e, s, seconds: Int(phases[i].seconds.rounded()))
        }
        if let i = index {
            if announced != i {
                announced = i
                lastTick = nil
                if i > 0 { UINotificationFeedbackGenerator().notificationOccurred(.success) }
                announce(i)
            }
            // A tap for each of the last three seconds.
            let left = Int(remaining.rounded(.up))
            if !isPaused, left <= 3, left > 0, lastTick != left {
                lastTick = left
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                if speaks, phases[i].kind != .work || phases[i].seconds >= 10 { voice.say("\(left)") }
            }
        } else if isFinished, announced != phases.count {
            announced = phases.count
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            if speaks { voice.say("\(name) done.") }
            UIApplication.shared.isIdleTimerDisabled = false
            loop?.cancel()
            loop = nil
        }
    }

    private func announce(_ i: Int) {
        guard speaks else { return }
        let phase = phases[i]
        let seconds = Int(phase.seconds.rounded())
        switch phase.kind {
        case .ready:
            voice.say("\(name). First up, \(upNext?.title ?? phase.title).")
        case .work:
            voice.say("\(phase.title), \(Self.spoken(seconds)).")
        case .rest:
            voice.say("\(phase.title), \(Self.spoken(seconds)). Next, \(upNext?.title ?? "").")
        }
    }

    /// "30 seconds", "1 minute 30".
    private static func spoken(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) seconds" }
        let m = seconds / 60, s = seconds % 60
        let minutes = m == 1 ? "1 minute" : "\(m) minutes"
        return s == 0 ? minutes : "\(minutes) \(s)"
    }
}

/// Says the cues over whatever's playing, ducking it only while speaking.
@MainActor
private final class CircuitVoice: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
    }

    func say(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? session.setActive(true)
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.52
        synth.speak(utterance)
    }

    func stop() { synth.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.synth.isSpeaking else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
