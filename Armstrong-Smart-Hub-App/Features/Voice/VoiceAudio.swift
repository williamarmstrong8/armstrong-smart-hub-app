import AVFoundation
import Foundation

/// The microphone and speaker for the voice agent, on one AVAudioEngine with
/// Apple's voice processing (echo cancellation) on, so Jarvis doesn't hear
/// itself and you can talk over it.
///
/// The mic is always open while the dashboard is up. Each buffer is converted
/// to 16 kHz for the wake word and, while a conversation is live, to 24 kHz
/// PCM16 for the realtime socket. Jarvis's reply arrives as 24 kHz PCM16
/// chunks and plays through a player node as it streams in.
nonisolated final class VoiceAudio: @unchecked Sendable {
    /// 16 kHz samples in Int16 range, for the wake word.
    var onWakeAudio: (@Sendable ([Float]) -> Void)?
    /// 24 kHz little-endian PCM16, for the socket. Only called while streaming.
    var onStreamAudio: (@Sendable (Data) -> Void)?

    /// Smoothed 0...1 levels for the orb.
    private(set) var micLevel: Float = 0
    private(set) var outputLevel: Float = 0

    static let streamRate: Double = 24_000

    /// When set and connected, Jarvis's reply plays on the stereo (the audio Pi) instead
    /// of this device's speaker. Set on the iPad only.
    var stereo: StereoSpeaker?
    /// The iPhone: listen for the wake word alongside the phone's own audio (music, podcasts)
    /// instead of interrupting it, and never switch AirPods into call mode. Set before start().
    var mixable = false
    /// The stereo's echo isn't cancelled by voice processing (it's not our speaker), so
    /// talking over Jarvis needs a louder voice, and the reply ends a little later
    /// (network + the Pi's buffer).
    private static let stereoBargeInLevel: Float = 0.85
    private static let stereoLead: CFAbsoluteTime = 0.2
    private var onStereo = false

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var wakeConverter: AVAudioConverter?
    private var streamConverter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private let wakeFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let streamFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: streamRate, channels: 1, interleaved: true)!
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: streamRate, channels: 1, interleaved: false)!

    private var streaming = false
    /// The last ~600 ms of 24 kHz audio not yet sent: before the wake word, or held back while
    /// Jarvis talks. Whenever sending starts it goes first, so your first word isn't clipped.
    private var preroll = Data()
    private static let prerollBytes = Int(streamRate * 0.6) * 2
    private static let wakePrerollBytes = Int(streamRate * 0.3) * 2
    private var queuedBuffers = 0

    /// When the mic last delivered a buffer.
    private var lastMicAt: CFAbsoluteTime = 0

    // Jarvis hearing itself. Echo cancellation leaves a trace of its own voice in the mic, and
    // the service took that for you talking over it. While it plays, only loud mic audio is
    // sent; the rest goes up as silence, keeping the stream's timing. The moment it stops,
    // the mic is live again: an answer said right away ("yes") is heard whole.
    //
    // Talking over it takes a raised voice (about -20 dB, was -28) held for a third of a
    // second, so a cough, a door, the TV or someone across the room doesn't cut it off. The
    // pre-roll (0.6 s) still sends the start of what you said once it opens.
    private static let bargeInLevel: Float = 0.75
    private static let bargeInNeeded: CFAbsoluteTime = 0.35
    /// How long the mic has been loud enough, while Jarvis talks. Quiet buffers drain it at
    /// half speed, so the gaps between syllables don't reset it.
    private var loudFor: CFAbsoluteTime = 0
    /// A reply is under way (from the service's response-created to its response-done). The
    /// mic stays guarded for all of it, not only while audio is queued: a gap in the stream
    /// mid-sentence used to open the mic fully and let any faint sound cut Jarvis off.
    private var replying = false
    private static let gateHold: CFAbsoluteTime = 0.7
    /// When the speech queued so far finishes, by the clock. Counting buffers back from their
    /// completion callbacks could stick (a route change drops buffers without calling back),
    /// leaving the app sure Jarvis was still talking and the mic muted for good.
    private var playUntil: CFAbsoluteTime = 0
    /// Output latency and the player's start, on top of the queued audio's own length.
    private static let playSlack: CFAbsoluteTime = 0.25
    private var gateOpenUntil: CFAbsoluteTime = 0

    func setReplying(_ on: Bool) {
        lock.withLock {
            replying = on
            if !on { loudFor = 0 }
        }
    }

    var isPlaying: Bool { lock.withLock { CFAbsoluteTimeGetCurrent() < playUntil + Self.playSlack } }
    var isRunning: Bool { engine.isRunning }
    /// The mic delivered audio in the last few seconds. False after an interruption (a call,
    /// Siri, the app going to the background) that left the engine stopped or the tap silent.
    var micIsFlowing: Bool { engine.isRunning && lock.withLock { CFAbsoluteTimeGetCurrent() - lastMicAt < 3 } }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        // voiceChat is the mode Apple's echo cancellation expects; it can't run in a mixable session.
        if mixable {
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        } else {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        }
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)

        let input = engine.inputNode
        // Echo cancellation, so Jarvis doesn't hear itself. Some routes (and the
        // simulator) can't do it and leave the mic with a 0 Hz format, so check
        // and fall back to the plain mic rather than crash installing the tap.
        var usable = false
        if (try? input.setVoiceProcessingEnabled(true)) != nil {
            // Keep other audio (the TV, music) at full volume instead of ducking it.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            usable = Self.isUsable(input.outputFormat(forBus: 0))
        }
        if !usable {
            try? input.setVoiceProcessingEnabled(false)
            usable = Self.isUsable(input.outputFormat(forBus: 0))
        }
        guard usable else { throw AudioError.noMicrophone }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        // Jarvis's voice was too loud on the speaker; this is its level (1 = full).
        player.volume = Self.replyVolume
        installMicTap()

        // Turning echo cancellation on (or a route change) reconfigures the engine,
        // which stops it. Start it again whenever that happens.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.restart()
        }

        // A call, Siri or another app's audio stops the engine; start again when it's over.
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: nil
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
            if type == .ended { self?.restart() }
        }

        engine.prepare()
        try engine.start()
        player.play()
        lock.withLock { lastMicAt = CFAbsoluteTimeGetCurrent() }
    }

    private var configObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    /// Taps the mic in whatever format it currently delivers (nil = the node's own),
    /// so a format change can never make the tap throw.
    private func installMicTap() {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        guard Self.isUsable(input.outputFormat(forBus: 0)) else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.handleMic(buffer)
        }
    }

    private func restart() {
        guard !engine.isRunning else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        installMicTap()
        engine.prepare()
        do {
            try engine.start()
            player.play()
        } catch {
            #if DEBUG
            print("Voice audio restart failed:", error)
            #endif
        }
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        configObserver = nil
        interruptionObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Starts forwarding mic audio to `onStreamAudio`, beginning with the pre-roll.
    func beginStreaming() {
        let head: Data = lock.withLock {
            streaming = true
            // Only the last 0.3 s after the wake word, as before: more would carry "Jarvis" in.
            let d = preroll.suffix(Self.wakePrerollBytes)
            preroll = Data()
            return Data(d)
        }
        if !head.isEmpty { onStreamAudio?(head) }
    }

    func endStreaming() {
        lock.withLock { streaming = false }
    }

    /// How loud Jarvis speaks (1 = full), on the phone and on the Stereo.
    private static let replyVolume: Float = 0.25

    /// PCM16 with every sample scaled by `gain`.
    private static func scaled(_ data: Data, by gain: Float) -> Data {
        var out = Data(count: data.count)
        out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self), d = dst.bindMemory(to: Int16.self)
                for i in 0..<src.count { d[i] = Int16(littleEndian: Int16(Float(Int16(littleEndian: src[i])) * gain)) }
            }
        }
        return out
    }

    /// Queues a chunk of Jarvis's reply (24 kHz PCM16).
    func play(pcm16 data: Data) {
        let frames = data.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let out = buffer.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        let level = Self.level(buffer)

        if let stereo, stereo.isConnected {
            stereo.send(pcm16: Self.scaled(data, by: Self.replyVolume))
            lock.withLock {
                onStereo = true
                outputLevel = outputLevel * 0.5 + level * 0.5
                let now = CFAbsoluteTimeGetCurrent()
                playUntil = max(playUntil, now + Self.stereoLead) + Double(frames) / Self.streamRate
            }
            return
        }

        lock.withLock {
            onStereo = false
            queuedBuffers += 1
            outputLevel = outputLevel * 0.5 + level * 0.5
            playUntil = max(playUntil, CFAbsoluteTimeGetCurrent()) + Double(frames) / Self.streamRate
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock {
                self.queuedBuffers = max(0, self.queuedBuffers - 1)
                if self.queuedBuffers == 0 { self.outputLevel = 0 }
            }
        }
        if !player.isPlaying { player.play() }
    }

    /// Drops whatever is still queued (you started talking over Jarvis).
    func flushPlayback() {
        stereo?.flush()
        player.stop()
        lock.withLock {
            queuedBuffers = 0
            outputLevel = 0
            // Cut off because you're talking: no echo to guard against, so let it all through.
            playUntil = 0
            gateOpenUntil = 0
            replying = false
            loudFor = 0
        }
        // Playing on a stopped engine (after an interruption) raises an exception.
        if engine.isRunning { player.play() }
    }

    /// Reads the smoothed levels; call from the UI's display loop.
    func levels() -> (mic: Float, output: Float) {
        lock.withLock { (micLevel, outputLevel) }
    }

    private var peakLevel: Float = 0
    /// How loud the last second or so was here, 0...1: the wall and the phone compare it to
    /// decide which of them was closer to "Hey Jarvis".
    func recentPeak() -> Float { lock.withLock { peakLevel } }

    enum AudioError: LocalizedError {
        case noMicrophone
        var errorDescription: String? { "No microphone is available." }
    }

    private static func isUsable(_ format: AVAudioFormat) -> Bool {
        format.sampleRate > 0 && format.channelCount > 0
    }

    // MARK: Mic

    private func handleMic(_ buffer: AVAudioPCMBuffer) {
        let level = Self.level(buffer)
        lock.withLock {
            micLevel = micLevel * 0.6 + level * 0.4
            // Falls by half in about a second: still holds "Hey Jarvis" when the wake word fires.
            peakLevel = max(level, peakLevel * 0.985)
            lastMicAt = CFAbsoluteTimeGetCurrent()
        }

        if converterInput != buffer.format {
            converterInput = buffer.format
            wakeConverter = AVAudioConverter(from: buffer.format, to: wakeFormat)
            streamConverter = AVAudioConverter(from: buffer.format, to: streamFormat)
        }

        if let wake = convert(buffer, with: wakeConverter, to: wakeFormat), let ch = wake.floatChannelData?[0] {
            let samples = (0..<Int(wake.frameLength)).map { ch[$0] * 32767 }
            onWakeAudio?(samples)
        }

        guard let stream = convert(buffer, with: streamConverter, to: streamFormat), let ch = stream.int16ChannelData?[0] else { return }
        let data = Data(bytes: ch, count: Int(stream.frameLength) * 2)
        let out: Data? = lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            let speaking = replying || now < playUntil + Self.playSlack
            let bargeIn = onStereo ? Self.stereoBargeInLevel : Self.bargeInLevel
            if streaming, speaking {
                let length = Double(buffer.frameLength) / buffer.format.sampleRate
                loudFor = level >= bargeIn ? loudFor + length : max(loudFor - length / 2, 0)
                if loudFor >= Self.bargeInNeeded { gateOpenUntil = now + Self.gateHold }
            } else {
                loudFor = 0
            }
            guard streaming, !speaking || now < gateOpenUntil else {
                preroll.append(data)
                if preroll.count > Self.prerollBytes { preroll.removeFirst(preroll.count - Self.prerollBytes) }
                return streaming ? Data(count: data.count) : nil
            }
            // Audio held back while Jarvis spoke is mostly its echo; only a barge-in sends it.
            let head = speaking ? preroll : Data()
            preroll = Data()
            return head + data
        }
        if let out { onStreamAudio?(out) }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter?, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    /// RMS of the first channel, mapped to a gentle 0...1 curve.
    private static func level(_ buffer: AVAudioPCMBuffer) -> Float {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        if let f = buffer.floatChannelData?[0] {
            for i in 0..<n { sum += f[i] * f[i] }
        } else if let s = buffer.int16ChannelData?[0] {
            for i in 0..<n { let v = Float(s[i]) / 32768; sum += v * v }
        }
        let rms = (sum / Float(n)).squareRoot()
        // About -50 dB → 0, -10 dB → 1.
        let db = 20 * log10(max(rms, 1e-6))
        return min(max((db + 50) / 40, 0), 1)
    }
}
