import AVFoundation
import Foundation
import Observation
import Speech

/// Latin American Spanish throughout: the voice that reads cards and the recognizer that hears you.
nonisolated enum SpanishLocale {
    static let id = "es-MX"
}

// MARK: Voice

/// Reads cards aloud with the best Mexican Spanish voice on the device: a Premium or Enhanced one
/// if it's been downloaded (Settings › Accessibility › Spoken Content › Voices › Spanish), else the
/// built-in one. All on the device, no network.
@MainActor
final class SpanishVoice: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = SpanishVoice()

    private let synth = AVSpeechSynthesizer()
    /// What's being read, so tapping the same card again stops it.
    private(set) var speaking: String?

    override init() {
        super.init()
        synth.delegate = self
        // Its own audio session, so reading a card doesn't change how the app's other sound
        // (Jarvis on the wall, the alarm) is set up.
        synth.usesApplicationAudioSession = false
    }

    /// The best installed voice: Premium, then Enhanced, then default; es-MX first, then es-US, then any Spanish.
    static var voice: AVSpeechSynthesisVoice? {
        let all = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("es") }
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            let region = v.language == "es-MX" ? 20 : v.language == "es-US" ? 10 : 0
            let quality = v.quality == .premium ? 2 : v.quality == .enhanced ? 1 : 0
            return region + quality
        }
        return all.max { rank($0) < rank($1) } ?? AVSpeechSynthesisVoice(language: SpanishLocale.id)
    }

    /// Only a default-quality voice is installed: worth pointing at the free better one.
    static var hasOnlyBasicVoice: Bool { (voice?.quality ?? .default) == .default }

    func speak(_ text: String, slow: Bool = false) {
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
            if speaking == text && !slow { speaking = nil; return }
        }
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.voice
        u.rate = slow ? 0.33 : 0.47
        u.preUtteranceDelay = 0.05
        speaking = text
        synth.speak(u)
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
        speaking = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = nil }
    }
}

// MARK: Listening

/// Hears you say a card's sentence, with Apple's speech recognition set to Spanish (on the device
/// when its Spanish model is there, which it is once Spanish is a dictation language).
@MainActor
@Observable
final class SpanishListener {
    private(set) var level: Float = 0
    private(set) var heard = ""
    private(set) var listening = false

    private let mic = SpanishMic()

    /// Asks for the mic and speech recognition the first time. Returns why it can't listen, or nil once it is.
    func start(expecting sentence: String) async -> String? {
        heard = ""
        level = 0
        let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else { return "Turn on Speech Recognition for the app in Settings to practice speaking." }
        guard await AVAudioApplication.requestRecordPermission() else { return "Turn on the Microphone for the app in Settings to practice speaking." }
        SpanishVoice.shared.stop()
        mic.onLevel = { [weak self] value in Task { @MainActor in self?.level = value } }
        mic.onText = { [weak self] value in Task { @MainActor in self?.heard = value } }
        do {
            try mic.start(hints: SpanishMatch.words(sentence))
        } catch SpanishMic.MicError.noSpanish {
            return "Spanish speech recognition isn't available. Add Spanish under Settings › General › Keyboard › Dictation Languages."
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
        return heard.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The engine side, off the main actor: the tap runs on the audio thread.
nonisolated private final class SpanishMic: @unchecked Sendable {
    var onLevel: (@Sendable (Float) -> Void)?
    var onText: (@Sendable (String) -> Void)?

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: SpanishLocale.id))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()
    private var smoothed: Float = 0

    enum MicError: Error { case unavailable, noSpanish }

    func start(hints: [String]) throws {
        guard let recognizer, recognizer.isAvailable else { throw MicError.noSpanish }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        // The sentence's own words, so a beginner's accent still lands on them.
        request.contextualStrings = Array(hints.prefix(50))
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

// MARK: Matching

/// How close what you said was to the card: its words lined up in order against what the
/// recognizer heard. Accents and case don't count (the recognizer often drops them: "esta" for
/// "está"), nor does punctuation.
nonisolated enum SpanishMatch {
    nonisolated struct Word: Identifiable, Sendable {
        let id: Int
        /// As written on the card, punctuation and all.
        let text: String
        let matched: Bool
    }

    nonisolated struct Result: Sendable {
        let words: [Word]
        /// 0...1, the share of the card's words you said.
        let score: Double
        var allMatched: Bool { words.allSatisfy(\.matched) }
    }

    /// Lowercased, accents off, letters and digits only.
    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es"))
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    /// The sentence's words, folded, empties dropped.
    static func words(_ sentence: String) -> [String] {
        sentence.split(whereSeparator: { $0.isWhitespace }).map { fold(String($0)) }.filter { !$0.isEmpty }
    }

    static func compare(expected sentence: String, heard: String) -> Result {
        let shown = sentence.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let want = shown.map(fold)
        let got = words(heard)
        // Longest common subsequence, then mark the expected words on it.
        let n = want.count, m = got.count
        var table = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i][j] = !want[i].isEmpty && close(want[i], got[j])
                        ? table[i + 1][j + 1] + 1
                        : max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var matched = Array(repeating: false, count: n)
        var i = 0, j = 0
        while i < n && j < m {
            if !want[i].isEmpty && close(want[i], got[j]) {
                matched[i] = true; i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        // A word that's only punctuation ("¿", "—") counts as said.
        let words = shown.enumerated().map { Word(id: $0.offset, text: $0.element, matched: matched[$0.offset] || want[$0.offset].isEmpty) }
        let real = want.filter { !$0.isEmpty }.count
        let hits = zip(matched, want).filter { $0.0 && !$0.1.isEmpty }.count
        return Result(words: words, score: real == 0 ? 1 : Double(hits) / Double(real))
    }

    /// Equal, or one letter off for words of five letters or more, which forgives the recognizer's
    /// spelling slips ("despasio" for "despacio"). Short words must match exactly.
    private static func close(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.count >= 5, abs(a.count - b.count) <= 1 else { return false }
        return distance(Array(a), Array(b)) <= 1
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var cur = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, cb) in b.enumerated() {
                cur[j + 1] = min(prev[j + 1] + 1, cur[j] + 1, prev[j] + (ca == cb ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}
