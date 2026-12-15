import AVFoundation
import Speech
import SwiftUI

/// What a spoken sentence says was eaten: the foods, by name, and the
/// meal when it was said ("for breakfast I had…").
struct MealRead: Equatable {
    var slot: MealSlot
    var at: Date
    var names: [String]
}

/// Reads a meal from what he said, with a small, cheap model
/// (Gemma 4 31B through the Pi's AI Gateway relay, a fraction of a cent a meal). The model
/// is given the food guide's names so most foods come back already rated.
enum DietMealReader {
    static let model = "google/gemma-4-31b-it"

    enum Failure: LocalizedError {
        case unreachable, nothing, unreadable
        var errorDescription: String? {
            switch self {
            case .unreadable: "Couldn't read any text on that. Try a screenshot of the whole order."
            case .unreachable: "Couldn't reach the Pi to read it. Check that you're on the tailnet."
            case .nothing: "Couldn't make out any food in that. Try again, naming what you ate."
            }
        }
    }

    static func read(said: String, api: APIClient, at: Date = .now) async throws -> MealRead {
        let prompt = """
        You log meals for someone on a low-FODMAP diet. List the foods in what he said he ate so each can be rated on its own.

        \(rules)
        - meal: the meal only if he said which one; else "unsaid".
        - time: only if he said when ("yesterday", "last night", "Tuesday at 7", "this morning"), as \
        "yyyy-MM-dd HH:mm" (now is \(Self.now.string(from: at))), using the meal's usual time when he gave a day \
        but no time; else "".
        - If there's no food at all, return an empty list.

        He said: "\(said)"
        """
        return try await ask(prompt, api: api, at: at)
    }

    /// Reads a meal from a delivery receipt (a DoorDash order screenshot or emailed receipt),
    /// given the text read off it on the phone. The order time, when it shows, becomes the meal's time.
    static func read(receipt rows: [String], api: APIClient, at: Date = .now) async throws -> MealRead {
        let text = rows.joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.unreadable }
        let prompt = """
        You log meals for someone on a low-FODMAP diet. Below is the text read off a food delivery receipt \
        (DoorDash or similar), as rows top to bottom. List the foods he ate so each can be rated on its own.

        \(rules)
        - Only the ordered dishes and drinks count: skip the restaurant, address, prices, fees, tip, tax, totals, \
        quantities, promos and the Dasher. Use the dish's listed options and add-ons ("Sauce: garlic aioli", \
        "Add avocado") to say what's in it.
        - Well-known dishes: split them into their usual main ingredients when the receipt doesn't say \
        (a burrito bowl is rice, beans, chicken, salsa…), keeping garlic and onion only when they're typical of it.
        - meal: "unsaid" unless the receipt says which meal; the time decides it.
        - time: when the order was placed or delivered, as "yyyy-MM-dd HH:mm" in the receipt's local time, \
        if a date and time are shown; a time with no date is today (\(Self.day.string(from: at))). Else "".
        - If it isn't a food order, return an empty list.

        Receipt:
        \(text.prefix(6000))
        """
        return try await ask(prompt, api: api, at: at)
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// "Monday 2026-12-14 13:05", so "yesterday" and "Tuesday" can be worked out.
    private static let now: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEEE yyyy-MM-dd HH:mm"
        return f
    }()

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// How every reading names its foods, with the guide's names to pick from.
    private static var rules: String {
        let known = DietStore.shared.allFoods.map(\.name).joined(separator: ", ")
        return """
        - One entry per food or ingredient that matters for FODMAPs: "Chicken", "White rice", "Broccoli", "Soy sauce". \
        Split dishes into what's in them when you can tell; keep a dish whole ("Pad thai") when you can't.
        - Name sauces, dressings, garlic, onion and drinks when they're mentioned or clearly part of the dish; don't invent hidden ones.
        - Use a name from this list when one fits, spelled the same: \(known)
        - Otherwise a short, plain name with a capital first letter. At most 12 foods, no amounts.
        """
    }

    private static func ask(_ prompt: String, api: APIClient, at: Date) async throws -> MealRead {
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["meal", "time", "foods"],
            "properties": [
                "meal": ["type": "string", "enum": ["breakfast", "lunch", "dinner", "snack", "unsaid"]],
                "time": ["type": "string", "description": "yyyy-MM-dd HH:mm, or empty"],
                "foods": ["type": "array", "items": ["type": "string"], "description": "Food names, most prominent first"],
            ],
        ]
        let body: [String: Any] = [
            "model": model, "messages": [["role": "user", "content": prompt]], "output": schema,
            "tags": ["diet", "iphone"],
        ]
        let template = api.request("/api/mobile/llm", method: "POST", timeout: 90)
        guard let (data, http) = try? await LocalHub.forward(template, body: body, timeout: 90), http.statusCode == 200,
              let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["object"] as? [String: Any]
        else { throw Failure.unreachable }

        var seen = Set<String>()
        let names = (object["foods"] as? [String] ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .prefix(12)
        guard !names.isEmpty else { throw Failure.nothing }
        // A time from a receipt, if it's believable: not in the future and within the last two weeks.
        var when = at
        if let text = object["time"] as? String, let t = stamp.date(from: text.trimmingCharacters(in: .whitespaces)),
           t <= at.addingTimeInterval(15 * 60), t > at.addingTimeInterval(-14 * 86_400) {
            when = min(t, at)
        }
        let slot = (object["meal"] as? String).flatMap(MealSlot.init(rawValue:)) ?? .of(when)
        return MealRead(slot: slot, at: when, names: Array(names))
    }
}

// MARK: Listening

/// The mic and on-device speech recognition for saying a meal. Publishes a smoothed
/// level for the waveform and the words heard so far.
@Observable
final class MealListener {
    private(set) var level: Float = 0
    var text = ""
    private(set) var listening = false

    private let mic = MealMic()

    /// Asks for the mic and speech recognition the first time. Returns why it can't listen, or nil once it is.
    func start() async -> String? {
        text = ""
        level = 0
        let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else { return "Turn on Speech Recognition for the app in Settings to say a meal." }
        guard await AVAudioApplication.requestRecordPermission() else { return "Turn on the Microphone for the app in Settings to say a meal." }
        mic.onLevel = { [weak self] value in Task { @MainActor in self?.level = value } }
        mic.onText = { [weak self] value in Task { @MainActor in self?.text = value } }
        do {
            try mic.start()
        } catch {
            return "Couldn't start listening. Try again in a moment."
        }
        listening = true
        return nil
    }

    /// Stops and gives back what was heard.
    @discardableResult
    func stop() -> String {
        if listening { mic.stop() }
        listening = false
        level = 0
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The engine side, off the main actor: the tap runs on the audio thread.
nonisolated private final class MealMic: @unchecked Sendable {
    var onLevel: (@Sendable (Float) -> Void)?
    var onText: (@Sendable (String) -> Void)?

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()
    private var smoothed: Float = 0

    enum MicError: Error { case unavailable }

    func start() throws {
        guard let recognizer, recognizer.isAvailable else { throw MicError.unavailable }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        // Food words it might not expect.
        request.contextualStrings = ["FODMAP", "sourdough", "quinoa", "edamame", "kimchi", "tofu", "oat milk", "lactose-free"]
        self.request = request

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw MicError.unavailable }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            self?.measure(buffer)
        }
        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            if let said = result?.bestTranscription.formattedString { self?.onText?(said) }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        request?.endAudio()
        task?.finish()
        request = nil
        task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Loudness as 0...1 (-50 dB to -10 dB), rising fast and falling slowly.
    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<count { sum += samples[i] * samples[i] }
        let rms = (sum / Float(count)).squareRoot()
        let db = 20 * log10(max(rms, 0.000_01))
        let raw = min(1, max(0, (db + 50) / 40))
        let value: Float = lock.withLock {
            smoothed = raw > smoothed ? smoothed * 0.4 + raw * 0.6 : smoothed * 0.85 + raw * 0.15
            return smoothed
        }
        onLevel?(value)
    }
}

// MARK: Waveform

/// Three soft sine waves that swell with his voice and settle into a slow breath when he's quiet.
struct MealWaveform: View {
    var level: Float
    var tint: Color = Fit.action

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { canvas, size in
                let loud = CGFloat(level)
                let waves: [(amp: CGFloat, freq: CGFloat, speed: Double, width: CGFloat, alpha: Double)] = [
                    (1.0, 1.6, 2.6, 3, 0.95),
                    (0.7, 2.4, -3.4, 2, 0.6),
                    (0.45, 3.3, 4.3, 1.5, 0.4),
                ]
                let mid = size.height / 2
                for wave in waves {
                    let amplitude = mid * 0.9 * wave.amp * (0.08 + 0.92 * loud)
                    var path = Path()
                    var x: CGFloat = 0
                    while x <= size.width {
                        let p = x / size.width
                        // Pinned at both ends, fullest in the middle.
                        let envelope = pow(sin(.pi * p), 2)
                        let y = mid + amplitude * envelope * sin(2 * .pi * wave.freq * p + CGFloat(t * wave.speed))
                        if x == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        x += 2
                    }
                    canvas.stroke(path, with: .linearGradient(
                        Gradient(colors: [tint.opacity(0), tint.opacity(wave.alpha), Fit.positive.opacity(wave.alpha), tint.opacity(0)]),
                        startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                        style: StrokeStyle(lineWidth: wave.width, lineCap: .round))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
