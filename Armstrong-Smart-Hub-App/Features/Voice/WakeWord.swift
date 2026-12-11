import Accelerate
import Foundation
import OnnxRuntimeBindings

/// On-device "Hey Jarvis" detection with openWakeWord (github.com/dscripka/openWakeWord).
///
/// Three small ONNX models run every 80 ms of 16 kHz audio, mirroring the
/// Python reference implementation:
/// 1. melspectrogram: raw samples → 32-bin mel frames (10 ms hop), scaled x/10 + 2
/// 2. embedding_model: the last 76 mel frames → one 96-dim speech embedding
/// 3. hey_jarvis: the last 16 embeddings (~1.3 s) → a score from 0 to 1
///
/// Nothing leaves the device. Audio arrives on the audio thread and is
/// processed on a private serial queue.
nonisolated final class WakeWordDetector: @unchecked Sendable {
    /// One frame this sure is a wake. openWakeWord suggests 0.5, but across the room or over
    /// music a real "Hey Jarvis" often peaks at 0.25–0.45, and at 0.4 most were missed
    /// (2026-12-09). If false wakes start, raise `sustained` first.
    var threshold: Float = 0.3
    /// Or two frames in a row at least this sure: a real wake word scores for a few frames,
    /// where a noise that looks like it spikes for one.
    var sustained: Float = 0.15
    /// Called on the main actor with the score that crossed the threshold.
    var onWake: (@MainActor @Sendable (Float) -> Void)?
    /// Gets every chunk and its score, to save wake-word moments for training (iPad only).
    var recorder: WakeRecorder?

    private static let chunk = 1280 // 80 ms at 16 kHz
    private static let melContext = 160 * 3 // extra samples so each chunk yields 8 full frames
    private static let melBins = 32
    private static let embeddingWindow = 76
    private static let embeddingSize = 96
    private static let featureWindow = 16

    private let queue = DispatchQueue(label: "hub.wakeword", qos: .userInitiated)
    private let env: ORTEnv
    private let mel: Model
    private let embedding: Model
    private let wake: Model
    /// A head trained on William's voice (scripts/wake-train), used instead of `wake` when the
    /// iPad has one in Documents/WakeModel/jarvis.json. It covers plain "Jarvis" too.
    private let custom: CustomHead?
    var usesCustomModel: Bool { custom != nil }

    static let customModelURL = URL.documentsDirectory.appending(path: "WakeModel/jarvis.json")

    private var samples: [Float] = []
    private var pending = 0
    private var melFrames: [[Float]] = []
    private var features: [[Float]] = []
    private var cooldownUntil = Date.distantPast
    private var lastScore: Float = 0
    private var enabled = true

    private struct Model {
        let session: ORTSession
        let input: String
        let output: String
    }

    enum LoadError: LocalizedError {
        case missing(String)
        var errorDescription: String? {
            switch self { case .missing(let name): "The wake word model \(name) isn't in the app bundle." }
        }
    }

    init() throws {
        let env = try ORTEnv(loggingLevel: .warning)
        self.env = env
        let options = try ORTSessionOptions()
        try options.setIntraOpNumThreads(1)
        try options.setGraphOptimizationLevel(.all)

        // A closure over the local env, so it doesn't touch a half-initialized self.
        let load = { (name: String) throws -> Model in
            guard let url = Bundle.main.url(forResource: name, withExtension: "onnx") else { throw LoadError.missing(name) }
            let session = try ORTSession(env: env, modelPath: url.path, sessionOptions: options)
            guard let input = try session.inputNames().first, let output = try session.outputNames().first else {
                throw LoadError.missing(name)
            }
            return Model(session: session, input: input, output: output)
        }
        mel = try load("melspectrogram")
        embedding = try load("embedding_model")
        wake = try load("hey_jarvis_v0.1")

        // Make the folder, so it shows in Files for dropping a model in.
        try? FileManager.default.createDirectory(at: Self.customModelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        custom = CustomHead(url: Self.customModelURL)
        if let custom {
            threshold = custom.threshold
            sustained = custom.sustained
        }
    }

    /// Pauses detection (while a conversation is running) and drops buffered audio.
    func setEnabled(_ on: Bool) {
        queue.async {
            self.enabled = on
            if !on { self.reset() }
            self.recorder?.reset()
        }
    }

    /// Feeds 16 kHz mono samples (Int16 range, as floats).
    func process(_ input: [Float]) {
        queue.async { self.consume(input) }
    }

    private func reset() {
        samples.removeAll(keepingCapacity: true)
        pending = 0
        melFrames.removeAll(keepingCapacity: true)
        features.removeAll(keepingCapacity: true)
        lastScore = 0
    }

    private func consume(_ input: [Float]) {
        guard enabled else { return }
        samples.append(contentsOf: input)
        pending += input.count
        // Keep just enough history for every unprocessed chunk plus its mel context.
        let keep = pending + Self.chunk + Self.melContext
        if samples.count > keep { samples.removeFirst(samples.count - keep) }

        while pending >= Self.chunk {
            pending -= Self.chunk
            let end = samples.count - pending
            let start = max(0, end - Self.chunk - Self.melContext)
            guard end - start == Self.chunk + Self.melContext else { continue }
            do {
                let window = Array(samples[start..<end])
                let (score, fired) = try step(window)
                recorder?.feed(Array(window.suffix(Self.chunk)), score: score, fired: fired)
            } catch {
                #if DEBUG
                print("Wake word step failed:", error)
                #endif
            }
        }
    }

    /// Runs the models on one chunk: its wake score (nil until there's enough history) and
    /// whether that woke Jarvis.
    private func step(_ window: [Float]) throws -> (Float?, Bool) {
        // 1. Mel frames for this chunk.
        let melOut = try run(mel, window, shape: [1, window.count])
        let frameCount = melOut.count / Self.melBins
        for i in 0..<frameCount {
            let frame = melOut[(i * Self.melBins)..<((i + 1) * Self.melBins)].map { $0 / 10 + 2 }
            melFrames.append(frame)
        }
        if melFrames.count > 120 { melFrames.removeFirst(melFrames.count - 120) }
        guard melFrames.count >= Self.embeddingWindow else { return (nil, false) }

        // 2. One embedding from the latest 76 frames.
        let melWindow = melFrames.suffix(Self.embeddingWindow).flatMap { $0 }
        let emb = try run(embedding, melWindow, shape: [1, Self.embeddingWindow, Self.melBins, 1])
        guard emb.count >= Self.embeddingSize else { return (nil, false) }
        features.append(Array(emb.prefix(Self.embeddingSize)))
        if features.count > 32 { features.removeFirst(features.count - 32) }
        guard features.count >= Self.featureWindow else { return (nil, false) }

        // 3. Score the last 16 embeddings.
        let window = features.suffix(Self.featureWindow).flatMap { $0 }
        let score: Float
        if let custom, custom.gate == nil {
            score = custom.score(window)
        } else {
            let stock = try run(wake, window, shape: [1, Self.featureWindow, Self.embeddingSize]).first ?? 0
            // With a gate, the trained model only judges what the stock one already found
            // "Jarvis"-like: it tells his voice from the TV's, never wakes on room noise alone.
            if let custom, let gate = custom.gate {
                score = stock >= gate ? custom.score(window) : 0
            } else {
                score = stock
            }
        }
        let now = Date()
        let previous = lastScore
        lastScore = score
        if score >= threshold || (score >= sustained && previous >= sustained), now >= cooldownUntil {
            lastScore = 0
            cooldownUntil = now.addingTimeInterval(2)
            // Start the next detection from a clean slate.
            features.removeAll(keepingCapacity: true)
            let handler = onWake
            Task { @MainActor in handler?(score) }
            return (score, true)
        }
        return (score, false)
    }

    private func run(_ model: Model, _ values: [Float], shape: [Int]) throws -> [Float] {
        let data = values.withUnsafeBufferPointer { NSMutableData(bytes: $0.baseAddress, length: $0.count * MemoryLayout<Float>.size) }
        let tensor = try ORTValue(tensorData: data, elementType: .float, shape: shape.map { NSNumber(value: $0) })
        let outputs = try model.session.run(withInputs: [model.input: tensor], outputNames: [model.output], runOptions: nil)
        guard let out = try outputs[model.output]?.tensorData() else { return [] }
        let count = out.length / MemoryLayout<Float>.size
        return [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
            out.getBytes(buffer.baseAddress!, length: count * MemoryLayout<Float>.size)
            initialized = count
        }
    }
}

/// The trained wake-word head: 1536 → 64 → 64 → 1 (ReLU, ReLU, sigmoid), weights from the
/// JSON train_wake.py writes. Small enough to run by hand every 80 ms.
nonisolated struct CustomHead: Sendable {
    let threshold: Float
    let sustained: Float
    /// When set, the stock model's score must reach this before this head is asked.
    let gate: Float?
    private let layers: [(w: [Float], b: [Float], inputs: Int)]

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["version"] as? Int == 1,
              let shapes = json["shapes"] as? [String: [Int]] else { return nil }
        func floats(_ key: String) -> [Float]? { (json[key] as? [NSNumber])?.map(\.floatValue) }
        var layers: [(w: [Float], b: [Float], inputs: Int)] = []
        var inputs = 16 * 96
        for i in 1...3 {
            guard let w = floats("w\(i)"), let b = floats("b\(i)"), let shape = shapes["w\(i)"], shape.count == 2,
                  shape[1] == inputs, w.count == shape[0] * shape[1], b.count == shape[0] else { return nil }
            layers.append((w, b, inputs))
            inputs = shape[0]
        }
        guard inputs == 1 else { return nil }
        self.layers = layers
        threshold = (json["threshold"] as? NSNumber)?.floatValue ?? 0.5
        sustained = (json["sustained"] as? NSNumber)?.floatValue ?? threshold * 0.7
        gate = (json["gate"] as? NSNumber)?.floatValue
    }

    func score(_ input: [Float]) -> Float {
        var x = input
        for (i, layer) in layers.enumerated() {
            let outputs = layer.b.count
            var y = layer.b
            layer.w.withUnsafeBufferPointer { w in
                x.withUnsafeBufferPointer { xs in
                    for o in 0..<outputs {
                        var dot: Float = 0
                        vDSP_dotpr(w.baseAddress! + o * layer.inputs, 1, xs.baseAddress!, 1, &dot, vDSP_Length(layer.inputs))
                        y[o] += dot
                    }
                }
            }
            if i < layers.count - 1 { for o in 0..<outputs { y[o] = max(y[o], 0) } }
            x = y
        }
        return 1 / (1 + exp(-x[0]))
    }
}
