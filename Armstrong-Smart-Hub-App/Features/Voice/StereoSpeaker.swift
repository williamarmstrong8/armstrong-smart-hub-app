import Foundation

/// Jarvis's voice on the living-room stereo instead of the iPad speaker.
///
/// A WebSocket to the audio Pi (Pi 4, `jarvis-stream` on :8091) that stays open while
/// the dashboard is up. Each 24 kHz PCM16 chunk of the reply is sent the moment it
/// arrives and goes straight into the Pi's sound card, so it's live, not AirPlay.
/// "flush" drops what the Pi still has queued when you talk over Jarvis.
///
/// If the Pi can't be reached, `isConnected` is false and VoiceAudio plays on the
/// iPad as before. It reconnects on its own.
nonisolated final class StereoSpeaker: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    static let shared = StereoSpeaker(url: URL(string: "ws://192.168.1.209:8091")!)

    private let url: URL
    private let lock = NSLock()
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var open = false
    private var started = false
    private var retryDelay: TimeInterval = 1

    init(url: URL) {
        self.url = url
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 4
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    var isConnected: Bool { lock.withLock { open } }

    /// Opens the socket if it isn't already. Safe to call often.
    func start() {
        let go: Bool = lock.withLock {
            if started { return false }
            started = true
            return true
        }
        if go { connect() }
    }

    /// Sends one chunk of the reply (24 kHz mono PCM16, little-endian).
    func send(pcm16 data: Data) {
        guard let task = lock.withLock({ open ? task : nil }) else { return }
        task.send(.data(data)) { [weak self] error in
            if error != nil { self?.dropped(task) }
        }
    }

    /// Drops whatever the Pi still has queued (you started talking over Jarvis).
    func flush() {
        guard let task = lock.withLock({ open ? task : nil }) else { return }
        task.send(.string("flush")) { _ in }
    }

    /// Lowers the stereo's music (AirPlay) while Jarvis is listening or talking; the Pi
    /// restores it on "unduck", if the socket drops, or after a minute of silence.
    func duck(_ on: Bool) {
        guard let task = lock.withLock({ open ? task : nil }) else { return }
        task.send(.string(on ? "duck" : "unduck")) { _ in }
    }

    private var musicWaiters: [CheckedContinuation<Int?, Never>] = []

    /// Sets the stereo's music level: "music=40", "music+15" or "music-15". Answers the new
    /// level (0-100), or nil if the Pi isn't reachable or doesn't answer within two seconds.
    func music(_ command: String) async -> Int? {
        guard let task = lock.withLock({ open ? task : nil }) else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<Int?, Never>) in
            lock.withLock { musicWaiters.append(c) }
            task.send(.string(command)) { [weak self] error in
                if error != nil { self?.answerMusic(nil) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in self?.answerMusic(nil) }
        }
    }

    private func answerMusic(_ level: Int?) {
        let waiters: [CheckedContinuation<Int?, Never>] = lock.withLock {
            let w = musicWaiters
            musicWaiters = []
            return w
        }
        waiters.forEach { $0.resume(returning: level) }
    }

    private func connect() {
        let t = session.webSocketTask(with: url)
        lock.withLock { task = t; open = false }
        t.resume()
        receive(on: t)
    }

    /// Reading keeps the socket's errors coming; the server only sends "pong".
    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.dropped(t)
                return
            case .success(.string(let text)) where text.hasPrefix("music="):
                self.answerMusic(Int(text.dropFirst(6)))
            default:
                break
            }
            self.receive(on: t)
        }
    }

    private func dropped(_ t: URLSessionWebSocketTask) {
        let delay: TimeInterval? = lock.withLock {
            guard task === t else { return nil }
            open = false
            task = nil
            let d = retryDelay
            retryDelay = min(retryDelay * 2, 30)
            return d
        }
        t.cancel(with: .goingAway, reason: nil)
        guard let delay else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.withLock {
            guard task === webSocketTask else { return }
            open = true
            retryDelay = 1
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        dropped(webSocketTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let ws = task as? URLSessionWebSocketTask { dropped(ws) }
    }
}
