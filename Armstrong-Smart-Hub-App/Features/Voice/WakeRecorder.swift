import Foundation

/// Saves the wall's audio around wake-word moments, on this iPad only, to train a
/// "Jarvis" / "Hey Jarvis" model on William's own voice and room.
///
/// It keeps the last 12 seconds of the wake word's 16 kHz audio in memory and writes a
/// clip (16-bit mono WAV) when:
/// - `fire`: "Hey Jarvis" woke Jarvis (the 3 s before it).
/// - `near`: the wake word scored above `nearFloor` without waking: a real "Hey Jarvis"
///   it missed, or a sound that came close (TikTok, the TV). Hard examples both ways.
/// - `name`: Apple's spotter heard plain "Jarvis".
/// - `tap`: Jarvis was opened by hand: often right after saying the name went unheard.
/// - `ambient`: every 20 minutes, 10 s of whatever the room sounds like, if anything:
///   everyday sound that must never wake it.
///
/// Every clip gets a line in `events.jsonl`; when a conversation ends, the clip that
/// started it gets an `outcome` line (you spoke, dismissed it, or said nothing), which
/// labels most clips without anyone listening to them.
///
/// Files sit in the app's Documents/WakeClips, visible in Finder (iPad plugged in) and in
/// the Files app under On My iPad. Nothing is uploaded. Conversations themselves are never
/// recorded: the wake word, and so this, is off while one runs.
nonisolated final class WakeRecorder: @unchecked Sendable {
    static let shared = WakeRecorder()

    static let enabledKey = "wakeRecording"
    /// On unless turned off in Settings.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static let directory: URL = URL.documentsDirectory.appending(path: "WakeClips", directoryHint: .isDirectory)
    private static var log: URL { directory.appending(path: "events.jsonl") }

    private static let rate = 16_000
    private static let ringSeconds = 12
    /// A score this high, without waking, is worth keeping.
    private static let nearFloor: Float = 0.1
    /// Near-misses come in bursts (a whole TikTok); at most one every this many seconds.
    private static let nearGap: Double = 15
    private static let ambientEvery: Double = 20 * 60
    private static let ambientSeconds = 10
    /// RMS (Int16 range) under which the room counts as silent: about -50 dBFS.
    private static let quietRMS: Float = 100
    /// Oldest clips go once the folder passes this.
    private static let maxBytes: Int64 = 1_500_000_000

    private let queue = DispatchQueue(label: "hub.wakerecorder", qos: .utility)
    private var ring = [Int16](repeating: 0, count: rate * ringSeconds)
    private var head = 0
    /// Samples received since launch; the ring holds the last `ringSeconds` of them.
    private var total = 0
    /// Wake scores over the last few seconds, newest last: (sample position, score).
    private var scores: [(at: Int, score: Float)] = []
    private var loudChunks = 0
    private var chunksSinceAmbient = 0
    private var near: (startedAt: Int, peak: Float, quietChunks: Int)?
    private var lastNearAt = -Int.max / 2
    private var lastAmbientAt = 0
    /// The clip that started the current conversation, waiting for its outcome.
    private var pendingId: String?
    /// An enrolment clip being recorded: its kind, and the sample count it ends at.
    private var pendingEnroll: (kind: String, endsAt: Int, seconds: Double)?

    /// Main-thread view of enrolment and whether audio is arriving.
    private let stateLock = NSLock()
    private var _enrolling = false
    private var lastFeedAt = Date.distantPast
    /// "Teach Jarvis your voice" is open: wakes are ignored and every word is a training clip.
    var isEnrolling: Bool { stateLock.withLock { _enrolling } }
    /// The wake word's audio reached the recorder in the last second (the mic is on and idle).
    var isHearing: Bool { stateLock.withLock { Date().timeIntervalSince(lastFeedAt) < 1 } }
    private var savesSinceTrim = 0

    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() {}

    // MARK: Fed by the wake word detector (in order, from its queue)

    /// One 80 ms chunk of 16 kHz audio in Int16 range, and the wake score it produced
    /// (nil until the detector has enough history to score).
    func feed(_ chunk: [Float], score: Float?, fired: Bool) {
        let enrolling = stateLock.withLock {
            lastFeedAt = Date()
            return _enrolling
        }
        guard Self.isEnabled || enrolling else { return }
        queue.async { self.consume(chunk, score: score, fired: fired && !enrolling) }
    }

    func setEnrolling(_ on: Bool) {
        stateLock.withLock { _enrolling = on }
        if !on { queue.async { self.pendingEnroll = nil } }
    }

    /// Records the next `seconds` (plus 0.4 s before now) as one clip of you saying the wake word.
    /// `kind` is "enroll-jarvis" or "enroll-hey".
    func enroll(_ kind: String, seconds: Double = 2.6) {
        queue.async {
            self.pendingEnroll = (kind, self.total + Int(seconds * Double(Self.rate)), seconds + 0.4)
        }
    }

    /// Enrolment clips saved so far, by kind.
    static func enrolled() -> (jarvis: Int, hey: Int) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return (names.filter { $0.hasSuffix("_enroll-jarvis.wav") }.count, names.filter { $0.hasSuffix("_enroll-hey.wav") }.count)
    }

    /// The detector was paused (a conversation started) or resumed: whatever is buffered is stale.
    func reset() {
        queue.async {
            self.near = nil
            self.scores.removeAll()
        }
    }

    // MARK: Called by the voice agent (main actor)

    /// Plain "Jarvis" woke it; the name ended `since` seconds ago.
    func heardName(since: Double) {
        guard Self.isEnabled else { return }
        queue.async { self.save(kind: "name", seconds: min(3 + since, Double(Self.ringSeconds)), trigger: true) }
    }

    /// Jarvis was opened by hand.
    func tapped() {
        guard Self.isEnabled else { return }
        queue.async { self.save(kind: "tap", seconds: 6, trigger: true) }
    }

    /// How the conversation that the last fire/name/tap clip started went.
    /// - spoke: you said something to Jarvis (the transcript is kept).
    /// - dismissed: "never mind", "close that".
    /// - silent: nobody said anything: most likely a false wake.
    func outcome(_ outcome: String, transcript: String? = nil) {
        guard Self.isEnabled else { return }
        queue.async {
            guard let id = self.pendingId else { return }
            self.pendingId = nil
            var line: [String: Any] = ["type": "outcome", "id": id, "outcome": outcome]
            if let transcript, !transcript.isEmpty { line["transcript"] = String(transcript.prefix(300)) }
            self.append(line)
        }
    }

    /// Clip counts for Settings.
    static func summary() -> (clips: Int, megabytes: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let wavs = files.filter { $0.pathExtension == "wav" }
        let bytes = wavs.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return (wavs.count, bytes / 1_000_000)
    }

    // MARK: Private (on `queue`)

    private func consume(_ chunk: [Float], score: Float?, fired: Bool) {
        var sum: Float = 0
        for v in chunk {
            ring[head] = Int16(max(-32768, min(32767, v)))
            head = (head + 1) % ring.count
            sum += v * v
        }
        total += chunk.count
        let rms = chunk.isEmpty ? 0 : (sum / Float(chunk.count)).squareRoot()
        chunksSinceAmbient += 1
        if rms > Self.quietRMS { loudChunks += 1 }

        if let enroll = pendingEnroll, total >= enroll.endsAt {
            pendingEnroll = nil
            save(kind: enroll.kind, seconds: enroll.seconds, trigger: false)
        }
        if stateLock.withLock({ _enrolling }) { return }

        if let score {
            scores.append((total, score))
            let horizon = total - Self.rate * 6
            if let first = scores.firstIndex(where: { $0.at >= horizon }), first > 0 { scores.removeFirst(first) }
        }

        if fired {
            near = nil
            save(kind: "fire", seconds: 3, trigger: true)
            return
        }

        // A near-miss: open on the first score over the floor, keep it open while the
        // scores stay up, save once they've been low for a second (or after 4 s).
        if let score {
            if var n = near {
                n.peak = max(n.peak, score)
                n.quietChunks = score < Self.nearFloor ? n.quietChunks + 1 : 0
                near = n
                if n.quietChunks >= 12 || total - n.startedAt > Self.rate * 4 {
                    near = nil
                    if total - lastNearAt > Int(Double(Self.rate) * Self.nearGap) {
                        lastNearAt = total
                        let seconds = Double(total - n.startedAt) / Double(Self.rate) + 2
                        save(kind: "near", seconds: min(seconds, 6), trigger: false)
                    }
                }
            } else if score >= Self.nearFloor {
                near = (total, score, 0)
            }
        }

        // Everyday room sound: only if a fair share of the last 10 s wasn't silence.
        let ambientChunks = Self.ambientSeconds * Self.rate / 1280
        if Double(total - lastAmbientAt) >= Self.ambientEvery * Double(Self.rate), near == nil {
            if chunksSinceAmbient >= ambientChunks, loudChunks >= ambientChunks / 4 {
                lastAmbientAt = total
                save(kind: "ambient", seconds: Double(Self.ambientSeconds), trigger: false)
            }
            if chunksSinceAmbient >= ambientChunks {
                chunksSinceAmbient = 0
                loudChunks = 0
            }
        } else if chunksSinceAmbient >= ambientChunks {
            chunksSinceAmbient = 0
            loudChunks = 0
        }
    }

    /// Writes the last `seconds` of audio and logs it.
    private func save(kind: String, seconds: Double, trigger: Bool) {
        let count = min(Int(seconds * Double(Self.rate)), ring.count, total)
        guard count > Self.rate / 2 else { return }
        var samples = [Int16](repeating: 0, count: count)
        let start = (head - count + ring.count) % ring.count
        for i in 0..<count { samples[i] = ring[(start + i) % ring.count] }

        let now = Date()
        let stamp = iso.string(from: now).replacingOccurrences(of: ":", with: "-")
        let id = "\(stamp)_\(kind)"
        let from = total - count
        let window = scores.filter { $0.at >= from }
        let peak = window.map(\.score).max() ?? 0

        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try Self.wav(samples).write(to: Self.directory.appending(path: "\(id).wav"), options: .atomic)
        } catch {
            #if DEBUG
            print("Wake clip save failed:", error)
            #endif
            return
        }

        // A new trigger before the last one got an outcome: that one's unknown.
        if trigger {
            if let old = pendingId { append(["type": "outcome", "id": old, "outcome": "unknown"]) }
            pendingId = id
        }
        append([
            "type": "clip",
            "id": id,
            "file": "\(id).wav",
            "kind": kind,
            "at": iso.string(from: now),
            "seconds": Double(count) / Double(Self.rate),
            "peakScore": Double(peak),
            // Scores 80 ms apart, the last one at the clip's end.
            "scores": window.map { (Double($0.score) * 1000).rounded() / 1000 },
        ])

        savesSinceTrim += 1
        if savesSinceTrim >= 25 {
            savesSinceTrim = 0
            trim()
        }
    }

    private func append(_ line: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let url = Self.log
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try? data.write(to: url)
        }
    }

    /// Deletes the oldest clips once the folder is over `maxBytes`. The log keeps their lines.
    private func trim() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .creationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: Array(keys)) else { return }
        let wavs = files.filter { $0.pathExtension == "wav" }.compactMap { url -> (URL, Int64, Date)? in
            guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, Int64(v.fileSize ?? 0), v.creationDate ?? .distantPast)
        }
        var size = wavs.reduce(Int64(0)) { $0 + $1.1 }
        guard size > Self.maxBytes else { return }
        for (url, bytes, _) in wavs.sorted(by: { $0.2 < $1.2 }) {
            try? FileManager.default.removeItem(at: url)
            size -= bytes
            if size <= Self.maxBytes * 9 / 10 { break }
        }
    }

    /// 16-bit mono PCM WAV at 16 kHz.
    private static func wav(_ samples: [Int16]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        samples.withUnsafeBufferPointer { buf in
            for s in buf { withUnsafeBytes(of: s.littleEndian) { d.append(contentsOf: $0) } }
        }
        return d
    }
}
