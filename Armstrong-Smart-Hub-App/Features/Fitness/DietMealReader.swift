import AVFoundation
import Speech
import SwiftUI
import UIKit

/// What a photo or a spoken sentence says was eaten: the foods, by name, and the
/// meal when it was said ("for breakfast I had…").
struct MealRead: Equatable {
    var slot: MealSlot
    var at: Date
    var names: [String]
}

/// Reads a meal from a photo or from what he said, with a small, cheap vision model
/// (Gemma 4 31B through the Pi's AI Gateway relay, well under a tenth of a cent a photo). The model
/// is given the food guide's names so most foods come back already rated.
enum DietMealReader {
    static let model = "google/gemma-4-31b-it"

    enum Failure: LocalizedError {
        case unreachable, nothing
        var errorDescription: String? {
            switch self {
            case .unreachable: "Couldn't reach the Pi to read it. Check that you're on the tailnet."
            case .nothing: "Couldn't make out a meal in that."
            }
        }
    }

    static func read(photo: UIImage? = nil, said: String? = nil, api: APIClient, at: Date = .now) async throws -> MealRead {
        let store = DietStore.shared
        let known = store.allFoods.map(\.name).joined(separator: ", ")
        let source = photo != nil ? "the photo of his meal" : "what he said he ate"
        var prompt = """
        You log meals for someone on a low-FODMAP diet. List the foods in \(source) so each can be rated on its own.

        - One entry per food or ingredient that matters for FODMAPs: "Chicken", "White rice", "Broccoli", "Soy sauce". \
        Split dishes into what's in them when you can tell; keep a dish whole ("Pad thai") when you can't.
        - Name sauces, dressings, garlic, onion and drinks when they're there or clearly part of the dish; don't invent hidden ones.
        - Use a name from this list when one fits, spelled the same: \(known)
        - Otherwise a short, plain name with a capital first letter. At most 12 foods, no amounts.
        - meal: the meal only if he said which one; else "unsaid".
        - If there's no food at all, return an empty list.
        """
        var content: [[String: Any]] = []
        if let photo, let jpeg = scaled(photo).jpegData(compressionQuality: 0.6) {
            content.append(["type": "file", "mediaType": "image/jpeg", "data": jpeg.base64EncodedString()])
        }
        if let said {
            prompt += "\n\nHe said: \"\(said)\""
        }
        content.append(["type": "text", "text": prompt])

        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["meal", "foods"],
            "properties": [
                "meal": ["type": "string", "enum": ["breakfast", "lunch", "dinner", "snack", "unsaid"]],
                "foods": ["type": "array", "items": ["type": "string"], "description": "Food names, most prominent first"],
            ],
        ]
        let body: [String: Any] = [
            "model": model, "messages": [["role": "user", "content": content]], "output": schema,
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
        let slot = (object["meal"] as? String).flatMap(MealSlot.init(rawValue:)) ?? .of(at)
        return MealRead(slot: slot, at: at, names: Array(names))
    }

    /// At most 1024 px on the long side: plenty to tell foods apart, and a small upload.
    private static func scaled(_ image: UIImage, longSide: CGFloat = 1024) -> UIImage {
        let size = image.size
        let scale = min(1, longSide / max(size.width, size.height))
        guard scale < 1 else { return image }
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
    }
}

// MARK: Listening

/// The mic and on-device speech recognition for saying a meal. Publishes a smoothed
/// level for the waveform and the words heard so far.
@Observable
final class MealListener {
    private(set) var level: Float = 0
    private(set) var text = ""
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

// MARK: Camera

/// The system camera, for a photo of a meal.
struct MealCamera: UIViewControllerRepresentable {
    var onPhoto: (UIImage) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: MealCamera
        init(_ parent: MealCamera) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onPhoto(image) } else { parent.onCancel() }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
    }
}
