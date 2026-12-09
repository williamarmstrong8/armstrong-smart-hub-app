import AVFoundation
import Foundation
import Speech

/// Plain "Jarvis" as a wake word, next to openWakeWord's "Hey Jarvis" (it has no model for the
/// name alone). Apple's speech recognition listens to the same mic, on the device only, and
/// fires when "Jarvis" turns up as a new word. With no on-device model it stays off: nothing
/// the wall hears is ever sent anywhere to spot the name.
///
/// A recognition task is restarted every minute or so, and whenever one ends by itself.
nonisolated final class NameSpotter: @unchecked Sendable {
    /// Called on the main actor with how many seconds ago the name ended, so the conversation
    /// can start its audio right after it ("Jarvis, turn off the lamp" loses nothing).
    var onName: (@MainActor @Sendable (Double) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    /// Recursive: a task's callback can arrive while a new one is being set up.
    private let lock = NSRecursiveLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var enabled = false
    /// Bumped per task, so a finished task's late callbacks are ignored.
    private var generation = 0
    /// Times the name was already counted in this task's transcript.
    private var counted = 0
    /// Seconds of audio given to this task, and when it started.
    private var fed: Double = 0
    private var startedAt = Date.distantPast

    private static let taskSeconds: TimeInterval = 55

    init() {
        // Results off the main thread; the wall's UI has enough to do.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        recognizer?.queue = queue
    }
    /// "Jarvis", and what the recognizer sometimes hears for it across the room.
    private static let name = try! NSRegularExpression(pattern: "\\b(jarvis|jarvas|jervis|jarvus|jarvi|jarvie|jarvy|jarvice|javis|jarbis|garvis|charvis|jar vis)\\b", options: .caseInsensitive)

    /// On-device recognition is there and allowed. Asks the first time.
    static func available() async -> Bool {
        let status = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard status == .authorized, let r = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else { return false }
        return r.supportsOnDeviceRecognition
    }

    /// Off while a conversation runs (and with the dashboard gone); on again after.
    func setEnabled(_ on: Bool) {
        lock.withLock {
            guard on != enabled else { return }
            enabled = on
            if on { begin() } else { cancel() }
        }
    }

    /// Mic audio in the mic's own format, straight from the tap.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard enabled, let request else { return }
            request.append(buffer)
            fed += Double(buffer.frameLength) / buffer.format.sampleRate
            if Date().timeIntervalSince(startedAt) > Self.taskSeconds { begin() }
        }
    }

    // MARK: Tasks (called with the lock held)

    private func begin() {
        cancel()
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = false
        request.contextualStrings = ["Jarvis", "Hey Jarvis", "OK Jarvis", "Jarvis,"]
        generation += 1
        let id = generation
        counted = 0
        fed = 0
        startedAt = Date()
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.handle(result, error: error, id: id)
        }
    }

    private func cancel() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func handle(_ result: SFSpeechRecognitionResult?, error: Error?, id: Int) {
        var heard: Double?
        lock.withLock {
            guard id == generation, enabled else { return }
            if let result {
                // The best guess, or any of the recognizer's other readings: across the room
                // "Jarvis" is often only the second guess, and was missed.
                let count = { (t: SFTranscription) in
                    Self.name.numberOfMatches(in: t.formattedString, range: NSRange(t.formattedString.startIndex..., in: t.formattedString))
                }
                let transcription = result.transcriptions.max { count($0) < count($1) } ?? result.bestTranscription
                let matches = count(transcription)
                // A partial result can take the name back ("Jarvis" revised to "service"); then the
                // next one has to count again, not wait to beat the old total.
                if matches < counted { counted = matches }
                if matches > counted {
                    counted = matches
                    // Where the name ended, from its segment's timing when the recognizer gives it.
                    let segment = transcription.segments.last { Self.name.firstMatch(in: $0.substring, range: NSRange($0.substring.startIndex..., in: $0.substring)) != nil }
                    let end = segment.map { $0.timestamp + $0.duration } ?? 0
                    heard = end > 0 ? max(fed - end, 0.1) : 1.0
                }
            }
            // A task that ended (final, or an error such as a long silence) starts again. One that
            // fails straight away waits a little, so a broken recognizer doesn't spin.
            if error != nil || result?.isFinal == true {
                if error != nil, Date().timeIntervalSince(startedAt) < 3 {
                    cancel()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
                        guard let self else { return }
                        self.lock.withLock { if self.enabled, self.task == nil, id == self.generation { self.begin() } }
                    }
                } else {
                    begin()
                }
            }
        }
        if let heard, let onName {
            Task { @MainActor in onName(heard) }
        }
    }
}
