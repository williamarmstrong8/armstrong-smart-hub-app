import AppKit
import AVFoundation
import Speech

/// Speech to text for the message bar. Apple's transcriber runs on this Mac: no audio is saved or sent anywhere.
@MainActor
final class Dictation: ObservableObject {
    enum State { case off, starting, listening, finishing }
    @Published private(set) var state = State.off
    /// How loud you are, 0…1.
    @Published private(set) var level: CGFloat = 0
    @Published private(set) var problem: String?
    @Published private(set) var blocked = false
    /// What it last put in the field: anything else there means you typed.
    private(set) var written = ""
    var on: Bool { state != .off }

    private var base = "", settled = "", guess = ""
    private var write: (String) -> Void = { _ in }
    private var microphone: Microphone?
    private var analyzer: SpeechAnalyzer?
    private var results: Task<Void, Never>?
    private var quiet: Task<Void, Never>?
    /// Tells a session that was cancelled while starting that it's over.
    private var session = 0

    /// Adds what you say after `text`, calling `write` with the whole thing as the words come in.
    func start(after text: String, file: URL? = nil, write: @escaping (String) -> Void) {
        guard state == .off else { return }
        base = text; settled = ""; guess = ""; written = text
        self.write = write
        problem = nil; blocked = false
        state = .starting
        session += 1
        let session = session
        Task {
            do { try await listen(session, file) } catch {
                guard session == self.session else { return }
                problem = error.localizedDescription
                reset()
            }
        }
    }

    private func listen(_ session: Int, _ file: URL?) async throws {
        if file == nil, !(await AVCaptureDevice.requestAccess(for: .audio)) {
            blocked = session == self.session
            throw HubError(message: "Armstrong Hub can't use the microphone yet.")
        }
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw HubError(message: "This Mac can't turn speech into text.") }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        // The first time, macOS downloads the language.
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await install.downloadAndInstall() }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw HubError(message: "This Mac can't turn speech into text.") }
        guard session == self.session else { return }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        results = Task { [weak self] in
            do {
                for try await r in transcriber.results { self?.heard(String(r.text.characters), final: r.isFinal, session) }
            } catch { if let self, session == self.session, self.on { self.problem = error.localizedDescription; self.cancel() } }
        }
        try await analyzer.start(inputSequence: input)
        guard session == self.session else { feed.finish(); return await analyzer.cancelAndFinishNow() }
        self.analyzer = analyzer
        let microphone = Microphone(format: format, feed: feed) { [weak self] loud in
            Task { @MainActor in if let self, session == self.session { self.level = loud } }
        }
        self.microphone = microphone
        if let file { try microphone.play(file) } else { try microphone.start() }
        state = .listening
        wait()
    }

    private func heard(_ text: String, final: Bool, _ session: Int) {
        guard session == self.session, on else { return }
        if final { settled += text; guess = "" } else { guess = text }
        let said = (settled + guess).trimmingCharacters(in: .whitespacesAndNewlines)
        written = base.isEmpty || base.last?.isWhitespace == true || said.isEmpty ? base + said : base + " " + said
        write(written)
        if state == .listening { wait() }
    }

    /// Twenty seconds without a word and the microphone goes off by itself.
    private func wait() {
        quiet?.cancel()
        quiet = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { await self?.finish() }
        }
    }

    /// Stops listening and waits a moment for the last words to settle.
    func finish() async {
        guard state == .listening, let analyzer else { return cancel() }
        state = .finishing
        level = 0
        quiet?.cancel()
        microphone?.stop()
        let session = session, results = results
        let limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, let self, session == self.session { self.cancel() }
        }
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await results?.value
        limit.cancel()
        if session == self.session { reset() }
    }

    /// Stops right away and keeps the words that are already there.
    func cancel() {
        guard on else { return }
        let old = analyzer
        reset()
        Task { await old?.cancelAndFinishNow() }
    }

    func dismissProblem() { problem = nil }

    private func reset() {
        session += 1
        quiet?.cancel(); results?.cancel()
        microphone?.stop()
        microphone = nil; analyzer = nil; results = nil
        level = 0
        state = .off
    }
}

/// Feeds the microphone to the transcriber in the format it wants. Runs on the audio thread.
private final class Microphone: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let format: AVAudioFormat
    private let feed: AsyncStream<AnalyzerInput>.Continuation
    private let loudness: @Sendable (CGFloat) -> Void
    private var converter: AVAudioConverter?
    private var tapped = false

    init(format: AVAudioFormat, feed: AsyncStream<AnalyzerInput>.Continuation, loudness: @escaping @Sendable (CGFloat) -> Void) {
        self.format = format; self.feed = feed; self.loudness = loudness
    }

    func start() throws {
        let node = engine.inputNode, natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0 else { throw HubError(message: "No microphone is connected.") }
        converter = AVAudioConverter(from: natural, to: format)
        node.installTap(onBus: 0, bufferSize: 4096, format: natural) { [weak self] buffer, _ in self?.take(buffer) }
        tapped = true
        engine.prepare()
        try engine.start()
    }

    /// A recording instead of the microphone, for checks.
    func play(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        converter = AVAudioConverter(from: file.processingFormat, to: format)
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { break }
            try file.read(into: buffer)
            take(buffer)
        }
    }

    func stop() {
        if tapped { engine.inputNode.removeTap(onBus: 0); engine.stop(); tapped = false }
        feed.finish()
    }

    private func take(_ buffer: AVAudioPCMBuffer) {
        if let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
            let decibels = 10 * log10(max(sum / Float(buffer.frameLength), 1e-9))
            loudness(CGFloat(min(1, max(0, (decibels + 50) / 40))))
        }
        guard let converter else { return }
        let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { feed.yield(AnalyzerInput(buffer: out)) }
    }
}
