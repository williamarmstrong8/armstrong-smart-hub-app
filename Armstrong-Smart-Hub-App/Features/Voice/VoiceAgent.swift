import AVFoundation
import Foundation
import Observation
import SwiftUI

/// "Hey Jarvis": the iPad's hands-free agent.
///
/// The wake word runs on-device. When it fires, the app opens a realtime
/// WebSocket straight to the AI Gateway (with a secret the hub minted ahead of
/// time), streams the mic up, and plays Jarvis's voice as it streams back.
/// Function calls go to the hub, whose replies carry the card to show. While
/// the model is still choosing a tool, Jev guesses the screen from the
/// transcript so the UI can morph early.
@MainActor
@Observable
final class VoiceAgent {
    enum Phase: Equatable { case idle, connecting, listening, thinking, speaking }

    private(set) var phase: Phase = .idle
    /// Whether the overlay is up. Stays true through the follow-up window.
    /// On the iPad it also ducks the stereo's music (the audio Pi) for as long as it's up.
    private(set) var presented = false {
        didSet {
            guard presented != oldValue, UIDevice.current.userInterfaceIdiom == .pad else { return }
            StereoSpeaker.shared.duck(presented)
        }
    }
    /// A card worth the whole screen. Lights aren't: the wall's own light cards already show the
    /// change, so Jarvis stays a small orb in the corner for them.
    var hasCard: Bool {
        guard let kind = view?.kind ?? hint else { return false }
        return kind != .lights
    }
    /// Jarvis has a card to show, so it takes the screen. Until then it's a small orb in the corner.
    var takingOver: Bool { presented && hasCard }
    /// The card on screen, if any.
    private(set) var view: VoiceView?
    /// Bumped whenever a new card lands, so the same kind still re-animates.
    private(set) var viewToken = 0
    /// A screen Jev expects but has no data for yet (movie, finance): shown as a placeholder.
    private(set) var hint: VoiceView.Kind?
    private(set) var heard = ""
    private(set) var reply = ""
    private(set) var notice: String?
    /// The wake word is loaded and the mic is delivering audio to it.
    private(set) var wakeReady = false
    /// Mic permission or the wake word model: needs a fix, not a retry.
    private(set) var setupError: String?
    /// The mic wouldn't start; retried every few seconds.
    private(set) var audioError: String?
    /// The hub couldn't mint a voice session; retried with backoff.
    private(set) var sessionError: String?

    enum Status: Equatable { case starting, ready, noMic(String), offline(String) }

    /// One line for the dashboard: can you say "Hey Jarvis" right now, and if not, why.
    var status: Status {
        if let setupError { return .noMic(setupError) }
        if let audioError { return .noMic(audioError) }
        if !wakeReady { return .starting }
        if let sessionError { return .offline(sessionError) }
        return .ready
    }

    /// Called after a tool changed something, so the dashboard can refresh that section.
    var onAction: ((VoiceView.Kind) -> Void)?
    /// The wall is asleep after bedtime: the wake word is ignored until it wakes in the morning.
    var sleeping = false {
        // No listening for the name all night; "Hey Jarvis" stays ignored the same way.
        didSet { if started, phase == .idle { spotter?.setEnabled(!sleeping) } }
    }
    /// Every tool the hub ran for Jarvis, by name, once it answered.
    var onToolRan: ((String) -> Void)?

    /// "Open the record player" (true) / "close the player" (false): the wall's full-screen player.
    var onPlayer: ((Bool) -> Void)?
    /// "Turn it up": "music+15", "music-15" or "music=40", applied to wherever the music is
    /// playing. Answers why it couldn't, or nil.
    var onMusicVolume: ((String) async -> String?)?
    /// "Start the record player": open it, and play the music if it's stopped.
    var onStartPlayer: (() -> Void)?
    /// A plain light command: the wall changes the lights itself, with no model and no answer.
    var onLights: ((LightCommand) -> Void)?
    /// "Close that" with no card of Jarvis's up: the wall closes what's in front of it.
    /// "player", "popup", or "top" for whichever is in front.
    var onDismiss: ((String) -> Void)?
    /// What's on the wall and in the house right now, one "- " line each. It's added to Jarvis's
    /// instructions when a conversation opens and again whenever it changes, so "close that",
    /// "what song is this" or "will it rain at six" make sense to it.
    var wallContext: (() -> String)?
    /// The wall's popup in front (a service down, tomorrow's wake-up, a birthday), and how to close it.
    @ObservationIgnored var wallPopup: (text: String, close: () -> Void)?

    /// Tools that run here on the iPad instead of on the hub (the wake-up alarm lives in
    /// AlarmKit on this device). Returns nil for a tool it doesn't handle.
    var localTool: ((_ name: String, _ arguments: String) async -> (output: [String: Any], view: VoiceView?)?)?

    private var api: APIClient?
    /// Replaced with a fresh one whenever the mic stops delivering audio.
    private var audio = VoiceAudio()
    private var restartingAudio = false
    private var health: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var detector: WakeWordDetector?
    /// Plain "Jarvis" (Apple's on-device speech recognition); nil without permission or a model.
    private var spotter: NameSpotter?
    private var client: RealtimeClient?
    private let pipe = StreamPipe()
    private var prefetched: VoiceSession?
    private var prefetchTask: Task<Void, Never>?
    private var followUp: Task<Void, Never>?
    private var events: Task<Void, Never>?
    private var started = false

    // Per-turn bookkeeping.
    private var turn = 0
    private var toolViewThisTurn = false
    private var pendingCalls = 0
    private var responseHadCalls = false
    private var responseFinished = false

    // Watchdog bookkeeping: a conversation that stalls ends itself, so the wake word comes back.
    private var activatedAt = Date.distantPast
    private var lastActivity = Date.distantPast
    private var socketOpen = false
    private var userSpeaking = false

    private var lastLogged = ""

    // The live context: the session's own instructions, and the "Right now" part last sent.
    private var baseInstructions = ""
    private var sentContext = ""
    private var contextSentAt = Date.distantPast
    /// The turn whose card (or placeholder) is only Jev's guess. If that turn ends without a tool
    /// confirming it, the guess goes away instead of staying up as the wrong card.
    private var guessedTurn: Int?
    /// This turn's final answer is done: a guess landing after it is too late to show.
    private var turnAnswered = false
    /// A tool that changes something ran in this conversation (a timer, an event, a to-do).
    private var actedThisConversation = false
    /// playMusic or playMyMusic was called in this turn.
    private var musicAskedThisTurn = false

    /// How long it keeps listening after Jarvis finishes speaking. Starting to talk in that
    /// window keeps the conversation going.
    private static let followUpSeconds: Double = 1
    /// End right after this reply instead of listening for a follow-up (bedtime).
    private var endAfterReply = false
    /// The wake clip that opened this conversation got its outcome (WakeRecorder).
    private var wakeLabelled = true

    /// Labels the clip that opened this conversation, once.
    private func labelWake(_ outcome: String, transcript: String? = nil) {
        guard !wakeLabelled else { return }
        wakeLabelled = true
        if detector?.recorder != nil { WakeRecorder.shared.outcome(outcome, transcript: transcript) }
    }

    /// Ends the conversation as soon as Jarvis finishes its current reply.
    func finishAfterReply() { endAfterReply = true }

    // Talking over Jarvis: the mic only sends loud sound while it speaks (VoiceAudio), so its own
    // echo and room noise never reach the service. Anything that does is you: Jarvis stops,
    // listens, and answers.
    private var gate: SocketGate?

    func levels() -> (mic: Float, output: Float) { audio.levels() }

    // MARK: Lifecycle

    func start(api: APIClient) async {
        self.api = api
        guard !started else { return }
        started = true
        setupError = nil

        guard await AVAudioApplication.requestRecordPermission() else {
            setupError = "Microphone access is off. Turn it on in Settings to use Hey Jarvis."
            return
        }

        // The phone stops and starts this with the app going to the background and back: the
        // wake word's models load once.
        if detector == nil {
            do {
                let detector = try WakeWordDetector()
                detector.onWake = { [weak self] score in self?.woke(score) }
                // The wall keeps its wake-word moments to train a model on your voice.
                if UIDevice.current.userInterfaceIdiom == .pad { detector.recorder = .shared }
                self.detector = detector
            } catch {
                setupError = error.localizedDescription
            }
        }

        // "Jarvis" on its own, next to "Hey Jarvis". A model trained on your voice covers both,
        // and the spotter (any speech that sounds like the name) was the main cause of false wakes.
        if spotter == nil, detector?.usesCustomModel != true, await NameSpotter.available() {
            let spotter = NameSpotter()
            spotter.onName = { [weak self] since in self?.heardName(since) }
            self.spotter = spotter
        }

        await startAudio()
        spotter?.setEnabled(!sleeping)
        prefetchSession()

        // Every few seconds: is the mic still feeding the wake word? An interruption, the app
        // going to the background, or a route change can leave it silent with no error.
        health?.cancel()
        health = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                await self?.checkHealth()
            }
        }
    }

    func stop() {
        end(immediately: true)
        spotter?.setEnabled(false)
        health?.cancel()
        audio.stop()
        prefetchTask?.cancel()
        started = false
        wakeReady = false
    }

    /// The app came back to the front: check the mic now and get a voice session if there isn't one.
    func resume() {
        guard started else { return }
        Task { await checkHealth() }
        if prefetched?.isFresh != true { prefetchSession() }
    }

    // MARK: Audio

    private func startAudio() async {
        let fresh = VoiceAudio()
        // On the iPad, Jarvis talks through the living-room stereo (audio Pi) when it's reachable.
        if UIDevice.current.userInterfaceIdiom == .pad {
            StereoSpeaker.shared.start()
            fresh.stereo = StereoSpeaker.shared
        }
        let detector = detector
        let spotter = spotter
        let pipe = pipe
        fresh.onWakeAudio = { samples in detector?.process(samples) }
        fresh.onMicBuffer = { buffer in spotter?.append(buffer) }
        fresh.onStreamAudio = { data in pipe.send(data) }
        do {
            // Activating the audio session blocks, so keep it off the main thread.
            try await Task.detached(priority: .userInitiated) { try fresh.start() }.value
            audio = fresh
            audioError = nil
            wakeReady = detector != nil
        } catch {
            audioError = "Couldn't start the microphone: \(error.localizedDescription)"
            wakeReady = false
        }
    }

    /// Tears the mic down and builds it again from scratch.
    private func restartAudio() async {
        guard !restartingAudio else { return }
        restartingAudio = true
        defer { restartingAudio = false }
        let old = audio
        await Task.detached(priority: .userInitiated) { old.stop() }.value
        await startAudio()
    }

    private func checkHealth() async {
        // Never swap the mic out from under a conversation.
        guard started, setupError == nil, phase == .idle, !presented else { return }
        if !audio.micIsFlowing {
            wakeReady = false
            await restartAudio()
        } else if !wakeReady, detector != nil {
            wakeReady = true
        }
    }

    /// Tap-to-talk, and dismissing by tapping away.
    func toggle() {
        if presented {
            end()
        } else {
            if phase == .idle, detector?.recorder != nil { WakeRecorder.shared.tapped() }
            activate()
        }
    }

    // MARK: Session tokens

    /// Keeps one single-use secret ready so the socket can open the moment the wake word fires.
    /// Failures retry quickly at first, backing off to a minute, and right away when the hub or
    /// the network comes back.
    private func prefetchSession() {
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            var backoff: Double = 5
            while !Task.isCancelled {
                guard let self, let api = self.api else { return }
                do {
                    let session: VoiceSession = try await api.post("/api/mobile/voice/session")
                    self.prefetched = session
                    self.sessionError = nil
                    backoff = 5
                    // Refresh a little before it expires.
                    let wait = max(30, session.expiresAt - Date().timeIntervalSince1970 - 90)
                    try await Task.sleep(for: .seconds(wait))
                } catch is CancellationError {
                    return
                } catch {
                    self.sessionError = error.localizedDescription
                    await HubLink.shared.wait(backoff)
                    backoff = min(backoff * 2, 60)
                }
            }
        }
    }

    private func takeSession() async throws -> VoiceSession {
        if let s = prefetched, s.isFresh {
            prefetched = nil
            prefetchSession()
            return s
        }
        guard let api else { throw APIError(message: "Not signed in.") }
        // One retry: the wake word often fires right as the tailnet wakes up.
        let s: VoiceSession
        do {
            s = try await api.post("/api/mobile/voice/session")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try await Task.sleep(for: .seconds(1))
            s = try await api.post("/api/mobile/voice/session")
        }
        sessionError = nil
        prefetchSession()
        return s
    }

    // MARK: Conversation

    /// The wake word fired (ignored while the wall sleeps after bedtime).
    private func woke(_ score: Float) {
        guard !sleeping, !WakeRecorder.shared.isEnrolling else { return }
        activate()
    }

    /// Plain "Jarvis", `since` seconds after it was said: what came after it is kept.
    private func heardName(_ since: Double) {
        guard !sleeping, !WakeRecorder.shared.isEnrolling else { return }
        if phase == .idle, detector?.recorder != nil { WakeRecorder.shared.heardName(since: since) }
        activate(since: since)
    }

    func activate(since: Double? = nil) {
        guard phase == .idle else { return }
        followUp?.cancel()
        followUp = nil
        notice = nil
        endAfterReply = false
        actedThisConversation = false
        wakeLabelled = false
        activatedAt = .now
        lastActivity = .now
        socketOpen = false
        userSpeaking = false
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.presented else { return }
                self.watch()
            }
        }
        heard = ""
        reply = ""
        hint = nil
        withAnimation(.spring(duration: 0.5, bounce: 0.2)) {
            presented = true
            phase = .connecting
            view = nil
        }
        detector?.setEnabled(false)
        spotter?.setEnabled(false)
        // Mic audio (from just before the wake word) buffers until the socket opens.
        pipe.reset()
        audio.beginStreaming(since: since)
        beginTurn()

        Task {
            do {
                let session = try await takeSession()
                guard phase != .idle, let url = URL(string: session.url) else { return }
                connect(url: url, session: session)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func connect(url: URL, session: VoiceSession) {
        let client = RealtimeClient()
        var config = session.config.value
        baseInstructions = config["instructions"] as? String ?? ""
        sentContext = currentContext()
        config["instructions"] = baseInstructions + sentContext
        let opening = JSONObject(config)
        let pipe = pipe
        client.onOpen = { [weak client, weak self] in
            client?.updateSession(opening.value)
            pipe.open(client)
            Task { @MainActor in self?.socketOpen = true }
        }
        // Events must be handled in the order they arrive (a tool call before its
        // response-done), so they go through one stream instead of a Task each.
        // Audio is queued right here on the socket's serial queue, in order and
        // without waiting on the main thread.
        let (stream, continuation) = AsyncStream.makeStream(of: RealtimeEvent.self)
        let audio = audio
        let gate = SocketGate()
        self.gate = gate
        client.onEvent = { event in
            switch event.type {
            case "response-created":
                gate.startResponse()
            case "audio-delta", "audio-chunk":
                if !gate.dropAudio, let delta = event.delta, let data = Data(base64Encoded: delta) {
                    audio.play(pcm16: data)
                }
            default:
                break
            }
            continuation.yield(event)
        }
        client.onClose = { reason in
            gate.closeReason = reason
            continuation.finish()
        }
        events?.cancel()
        events = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event)
            }
            self?.socketClosed(gate.closeReason)
        }
        self.client = client
        client.connect(url: url, token: session.token)
        withAnimation(.easeOut(duration: 0.3)) { phase = .listening }
    }

    private func beginTurn() {
        turn += 1
        turnAnswered = false
        musicAskedThisTurn = false
        toolViewThisTurn = false
        responseHadCalls = false
        responseFinished = false
    }

    private func handle(_ event: RealtimeEvent) {
        guard phase != .idle else { return }
        lastActivity = .now
        switch event.type {
        case "speech-started":
            // Whatever changed on the wall since, Jarvis sees before it answers.
            refreshContext()
            // Talking over Jarvis stops it mid-sentence; drop the rest of that reply.
            if audio.isPlaying || phase == .speaking {
                gate?.dropCurrent()
                audio.flushPlayback()
                client?.cancelResponse()
            }
            interrupted()

        case "speech-stopped":
            userSpeaking = false
            withAnimation(.easeOut(duration: 0.25)) { phase = .thinking }

        case "input-transcription-completed":
            let text = (event.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            // On silence or noise the transcriber can hand back its own hint list
            // ("Jarvis, the home hub. Names: …"): nobody spoke.
            if text.hasPrefix("Jarvis, the home hub.") {
                labelWake("silent")
                return
            }
            labelWake(DismissCommand.parse(text) != nil ? "dismissed" : "spoke", transcript: text)
            // "Close that", "cancel", "never mind": closes what's in front, with no answer.
            // Right after Jarvis did something, "cancel that" means undo it: that's the model's.
            if let dismiss = DismissCommand.parse(text), !(actedThisConversation && text.lowercased().contains("cancel")) {
                gate?.dropCurrent()
                audio.flushPlayback()
                client?.cancelResponse()
                let hadCard = view != nil
                end()
                if dismiss == .popup { onDismiss?("popup") } else if !hadCard { onDismiss?("top") }
                return
            }
            // Plain light commands: done by the wall, silently, with no model in the loop.
            if UIDevice.current.userInterfaceIdiom == .pad, let lights = LightCommand.parse(text), let onLights {
                gate?.dropCurrent()
                audio.flushPlayback()
                client?.cancelResponse()
                end()
                onLights(lights)
                return
            }
            // Plain music commands run right here: no model, no answer, the overlay just closes.
            if UIDevice.current.userInterfaceIdiom == .pad, let command = MusicCommand.parse(text) {
                gate?.dropCurrent()
                audio.flushPlayback()
                client?.cancelResponse()
                end()
                Task { await runMusic(command) }
                return
            }
            withAnimation(.easeOut(duration: 0.2)) { heard = text }
            route(text, turn: turn)

        case "response-created":
            // A reply is on its way: whatever countdown an earlier one started no longer applies.
            // The mic stays guarded until it's done, even through gaps in its audio.
            audio.setReplying(true)
            followUp?.cancel()
            followUp = nil
            responseHadCalls = false
            responseFinished = false
            reply = ""
    
        case "audio-delta", "audio-chunk":
            // Already queued for playback on the socket's queue.
            if phase != .speaking { withAnimation(.easeOut(duration: 0.2)) { phase = .speaking } }

        case "audio-transcript-delta", "text-delta":
            reply += event.delta ?? ""

        case "function-call-arguments-done":
            guard let callId = event.callId, let name = event.name else { return }
            call(name, callId: callId, arguments: event.arguments ?? "{}")

        case "response-done":
            audio.setReplying(false)
            // Cut off because you talked over it. Its "done" must not start the countdown that
            // closes the conversation, or Jarvis hangs up while answering what you just said.
            if event.status == "cancelled" { return }
            if responseHadCalls {
                responseFinished = true
                if pendingCalls == 0 { client?.createResponse() }
            } else {
                turnAnswered = true
                dropUnconfirmedGuess()
                remember(heard: heard, reply: reply)
                scheduleFollowUp()
            }

        case "error":
            let message = event.message ?? "Something went wrong."
            // Harmless races, e.g. cancelling a response that already finished.
            if event.code == "response_cancel_not_active" { return }
            // A refused context update only means Jarvis sees the older one: not worth showing.
            if Date.now.timeIntervalSince(contextSentAt) < 2 {
                #if DEBUG
                print("Realtime context update refused:", message)
                #endif
                return
            }
            notice = message

        default:
            break
        }
    }

    /// Calls that wait for the transcript first: if it was a plain command the wall runs itself
    /// ("open the record player", "pause"), the model's guess at it is dropped. playMusic is
    /// here because "start the record player" otherwise reached Spotify as a search.
    private static let musicTools: Set<String> = ["playMusic", "controlMusic", "setMusicVolume", "setLights", "openPlayer"]

    /// A plain music command, done straight away on the iPad: Spotify through the Pi's hub,
    /// the level through the stereo's socket.
    private func runMusic(_ command: MusicCommand) async {
        struct Control: Encodable { let op = "control"; let action: String }
        struct Reply: Decodable { let newSession: Bool? }
        func control(_ action: String) async {
            guard let api else { return }
            do {
                let reply: Reply = try await api.post("/api/mobile/spotify", body: Control(action: action))
                if reply.newSession == true { await startLevel() }
            } catch {
                musicNotice = error.localizedDescription
            }
        }
        // The wall knows where the music is playing (the stereo, or Spotify somewhere else).
        func level(_ c: String) async {
            if let onMusicVolume {
                if let problem = await onMusicVolume(c) { musicNotice = problem }
            } else if await StereoSpeaker.shared.music(c) == nil {
                musicNotice = "Can't reach the stereo right now."
            }
        }
        switch command {
        case .pause:
            // Stopping the music puts the record player away too.
            onPlayer?(false)
            await control("pause")
        case .play: await control("play")
        case .next: await control("next")
        case .previous: await control("previous")
        case .volumeUp: await level("music+15")
        case .volumeDown: await level("music-15")
        case .volume(let n): await level("music=\(n)")
        case .showPlayer: onPlayer?(true)
        case .hidePlayer: onPlayer?(false)
        case .startPlayer: onStartPlayer?()
        }
    }

    /// Music Jarvis starts from nothing (a new session on the stereo) always begins at 20%,
    /// whatever the level was left at last time.
    static let newSessionLevel = 20

    private func startLevel() async {
        if await StereoSpeaker.shared.music("music=\(Self.newSessionLevel)") == nil {
            musicNotice = "Can't reach the stereo to set the volume."
        }
    }

    /// Why a plain music command didn't work, for the wall to show. Nil after it's shown.
    var musicNotice: String?

    private func call(_ name: String, callId: String, arguments: String) {
        if name == "playMusic" || name == "playMyMusic" { musicAskedThisTurn = true }
        if !name.hasPrefix("show"), !["findTitle", "nowPlaying", "recall", "appChangeStatus", "closeScreen", "askHub"].contains(name) {
            actedThisConversation = true
        }
        responseHadCalls = true
        pendingCalls += 1
        if phase != .speaking { withAnimation { phase = .thinking } }

        Task {
            defer {
                pendingCalls -= 1
                if pendingCalls == 0, responseFinished { client?.createResponse() }
            }
            // The model can call a music tool before the transcript arrives. Wait briefly for it:
            // if it turns out to be a plain command, the iPad runs it itself (and the
            // conversation is closed), so the model's call mustn't run it a second time.
            if Self.musicTools.contains(name), UIDevice.current.userInterfaceIdiom == .pad {
                let started = Date.now
                while heard.isEmpty, phase != .idle, Date.now.timeIntervalSince(started) < 1.5 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if phase == .idle { return }
            }
            let output: String
            if let refusal = guardCall(name, arguments: arguments) {
                output = refusal
            } else if name == "closeScreen" {
                output = closeScreen(arguments)
            } else if name == "openPlayer" {
                // The record player is the wall's own: Jarvis asks, the wall opens it.
                struct Args: Decodable { let play: Bool? }
                let play = (try? JSONDecoder().decode(Args.self, from: Data(arguments.utf8)))?.play ?? false
                // With a song asked for this turn, that's what plays: no resuming the old one first.
                if play, !musicAskedThisTurn { onStartPlayer?() } else { onPlayer?(true) }
                output = JSONObject(["ok": true]).jsonString
            } else if let local = await localTool?(name, arguments) {
                if let v = local.view {
                    toolViewThisTurn = true
                    show(v)
                }
                output = JSONObject(local.output).jsonString
            } else {
                do {
                    guard let api else { return }
                    struct Body: Encodable { let name: String; let arguments: String }
                    let result: VoiceToolReply = try await api.send(
                        api.request("/api/mobile/voice/tool", method: "POST", body: Body(name: name, arguments: arguments), timeout: 60)
                    )
                    if let v = result.view {
                        toolViewThisTurn = true
                        show(v)
                        if !name.hasPrefix("show"), name != "findTitle" {
                            onAction?(v.kind)
                        }
                    }
                    output = result.output.jsonString
                    onToolRan?(name)
                    // Music started from nothing on the stereo: start it at 20%.
                    if result.output.value["newSession"] as? Bool == true { await startLevel() }
                    // Stopping the music puts the record player away too.
                    if name == "controlMusic", arguments.contains("pause"), result.output.value["error"] == nil {
                        onPlayer?(false)
                    }
                } catch {
                    output = JSONObject(["error": error.localizedDescription]).jsonString
                }
            }
            client?.sendToolOutput(callId: callId, name: name, output: output)
        }
    }

    /// Downloads only go through for the title whose poster is on screen awaiting a yes, and
    /// Pi services only change with the Pi on screen.
    private func guardCall(_ name: String, arguments: String) -> String? {
        if name == "controlPi" {
            if case .pi = view { return nil }
            return JSONObject(["error": "Not confirmed. Call showPi, ask, and only change a service after a clear yes."]).jsonString
        }
        guard name == "downloadTitle" else { return nil }
        struct Args: Decodable { let id: Int }
        let id = (try? JSONDecoder().decode(Args.self, from: Data(arguments.utf8)))?.id
        if case .movie(let movie, .confirm) = view, movie.id == id { return nil }
        return JSONObject(["error": "Not confirmed. Call findTitle to show the poster, ask, and only download after a clear yes."]).jsonString
    }

    /// Jev's head start: morph to the likely screen while the model picks a tool.
    private func route(_ transcript: String, turn: Int) {
        guard let api else { return }
        Task {
            struct Body: Encodable { let transcript: String }
            // Only a sure guess is worth showing: a wrong card is worse than the orb for a moment.
            guard let r: VoiceIntentReply = try? await api.post("/api/mobile/voice/intent", body: Body(transcript: transcript)),
                  turn == self.turn, !toolViewThisTurn, !turnAnswered, phase != .idle, r.probability >= Self.sureGuess else { return }
            if let v = r.view {
                // Don't swap a card that's mid-conversation (e.g. the movie awaiting a yes) for a guess.
                if view == nil || view?.kind != v.kind { show(v, guess: true) }
            } else if let kind = VoiceView.Kind(rawValue: r.screen), view?.kind != kind {
                guessedTurn = turn
                withAnimation(.spring(duration: 0.5, bounce: 0.15)) { hint = kind }
            }
        }
    }

    /// A tool's card, or (guess) Jev's head start that the turn's answer still has to back up.
    private func show(_ v: VoiceView, guess: Bool = false) {
        guessedTurn = guess ? turn : nil
        withAnimation(.spring(duration: 0.6, bounce: 0.18)) {
            hint = nil
            view = v
            viewToken += 1
        }
        refreshContext()
    }

    /// How sure Jev must be before its guess goes on screen.
    private static let sureGuess = 0.8

    /// The answer is done and no tool backed up Jev's guess: take the guessed card down.
    private func dropUnconfirmedGuess() {
        guard guessedTurn == turn, !toolViewThisTurn else { return }
        guessedTurn = nil
        withAnimation(.smooth(duration: 0.4)) {
            view = nil
            hint = nil
        }
        refreshContext()
    }

    /// The closeScreen tool: Jarvis's card first (the conversation carries on, so "close that and
    /// turn off the lamp" still works), otherwise the wall's player or popup.
    private func closeScreen(_ arguments: String) -> String {
        struct Args: Decodable { let what: String? }
        let what = (try? JSONDecoder().decode(Args.self, from: Data(arguments.utf8)))?.what ?? "top"
        let closed: String
        if what == "card" || (what == "top" && view != nil) {
            closed = view.map { $0.kind.rawValue } ?? "nothing"
            guessedTurn = nil
            withAnimation(.smooth(duration: 0.4)) {
                view = nil
                hint = nil
            }
        } else {
            onDismiss?(what)
            closed = what
        }
        refreshContext()
        return JSONObject(["ok": true, "closed": closed]).jsonString
    }

    // MARK: Live context

    /// The "Right now" part of the instructions: Jarvis's own card, then the wall's.
    private func currentContext() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "EEEE h:mm a"
        var lines: [String] = []
        if let view {
            lines.append("- Your card on the screen: \(view.summary)\(guessedTurn == turn ? " (only a guess so far)" : "").")
        } else if let hint {
            lines.append("- A \(hint.rawValue) placeholder is on the screen (only a guess so far).")
        } else {
            lines.append("- No card of yours on the screen.")
        }
        if let wall = wallContext?(), !wall.isEmpty { lines.append(wall) }
        return "\n\nRight now (\(f.string(from: .now))):\n" + lines.joined(separator: "\n")
    }

    /// Sends the "Right now" part again if it changed. The session takes it for its next answer.
    private func refreshContext() {
        guard socketOpen, let client, phase != .idle else { return }
        let context = currentContext()
        guard context != sentContext else { return }
        sentContext = context
        contextSentAt = .now
        // Instructions only: the voice can't change once Jarvis has spoken, and the rest stays as set.
        client.updateSession(["instructions": baseInstructions + context])
    }

    /// You started talking (for real): Jarvis stops and listens.
    private func interrupted() {
        followUp?.cancel()
        followUp = nil
        userSpeaking = true
        beginTurn()
        reply = ""
        withAnimation(.easeOut(duration: 0.25)) { phase = .listening }
    }

    /// Sends the finished exchange to the hub, which logs it and learns from it (its memory).
    private func remember(heard: String, reply: String) {
        // The transcript can land after the reply; never log the previous request twice.
        guard let api, !heard.isEmpty, heard != lastLogged else { return }
        lastLogged = heard
        Task {
            struct Body: Encodable { let heard: String; let reply: String }
            let _: Empty? = try? await api.post("/api/mobile/voice/log", body: Body(heard: heard, reply: reply))
        }
    }

    /// After Jarvis finishes speaking, keep listening briefly for a follow-up.
    private func scheduleFollowUp() {
        followUp?.cancel()
        followUp = Task {
            while audio.isPlaying {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
            if Task.isCancelled { return }
            if endAfterReply { return end() }
            withAnimation(.easeOut(duration: 0.3)) { phase = .listening }
            try? await Task.sleep(for: .seconds(Self.followUpSeconds))
            if Task.isCancelled { return }
            end()
        }
    }

    /// Once a second while the overlay is up: end a conversation that has stalled, so the
    /// overlay never hangs open with the wake word switched off.
    private func watch() {
        guard notice == nil else { return } // Already failing; it ends itself.
        let now = Date.now
        let quiet = now.timeIntervalSince(lastActivity)
        switch phase {
        case .idle:
            return
        case .connecting:
            if now.timeIntervalSince(activatedAt) > 12 { fail("Couldn't reach the voice service. Try again in a moment.") }
        case .listening:
            if !socketOpen {
                if now.timeIntervalSince(activatedAt) > 12 { fail("Couldn't reach the voice service. Try again in a moment.") }
            } else if followUp == nil, !audio.isPlaying, quiet > (userSpeaking ? 60 : 12) {
                // Woken by mistake, or nothing more to say.
                end()
            }
        case .thinking:
            if quiet > (pendingCalls > 0 ? 75 : 30) { fail("Jarvis stopped answering. Try again.") }
        case .speaking:
            if !audio.isPlaying, quiet > 15, followUp == nil { scheduleFollowUp() }
        }
    }

    private func socketClosed(_ reason: String?) {
        guard phase != .idle else { return }
        if view == nil, reply.isEmpty { notice = "Lost the connection to the voice service." }
        end()
    }

    private func fail(_ message: String) {
        notice = message
        followUp?.cancel()
        followUp = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { end() }
        }
    }

    /// Closes the overlay and cancels the conversation: the socket closes and anything Jarvis
    /// was still saying stops at once.
    func end(immediately: Bool = false) {
        // Closed before anything was said: a false wake, unless the service never answered.
        if presented { labelWake(notice != nil ? "error" : "silent") }
        audio.flushPlayback()
        followUp?.cancel()
        followUp = nil
        watchdog?.cancel()
        watchdog = nil
        gate = nil
        userSpeaking = false
        audio.endStreaming()
        pipe.reset()
        client?.close()
        client = nil
        events?.cancel()
        events = nil
        pendingCalls = 0
        detector?.setEnabled(true)
        if started, !sleeping { spotter?.setEnabled(true) }
        guessedTurn = nil
        guard presented || phase != .idle else { return }
        withAnimation(.smooth(duration: immediately ? 0.2 : 0.6)) {
            phase = .idle
            presented = false
        }
        Task {
            try? await Task.sleep(for: .seconds(0.7))
            if !presented {
                view = nil
                hint = nil
                heard = ""
                reply = ""
            }
        }
    }
}

extension VoiceView {
    /// A few words on what the card shows, for Jarvis's live context.
    var summary: String {
        switch self {
        case .lights: "the lights"
        case .movie(let movie, let stage): "\(movie.title)\(movie.year.map { " (\($0))" } ?? "") poster, \(stage.rawValue)"
        case .finance(let f): "money, \(f.title)"
        case .calendar(let c): "calendar, \(c.title)"
        case .habits: "today's habits"
        case .weather: "the weather"
        case .fitness(let f): "fitness, \(f.focus ?? "readiness")"
        case .pi: "the Pi's services"
        case .alarm(let a): a.time.map { "the wake-up alarm, \($0.formatted(date: .omitted, time: .shortened))" } ?? "the wake-up alarm, none set"
        case .todos: "the to-do list"
        case .appChange(let a): "an app change: \(a.request)"
        }
    }
}

/// State shared between the socket's queue (which plays audio as it arrives) and the main actor
/// (which decides what counts as an interruption).
nonisolated private final class SocketGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _dropAudio = false
    private var _closeReason: String?

    var dropAudio: Bool { lock.withLock { _dropAudio } }
    var closeReason: String? {
        get { lock.withLock { _closeReason } }
        set { lock.withLock { _closeReason = newValue } }
    }

    /// A new reply plays.
    func startResponse() { lock.withLock { _dropAudio = false } }

    /// A real interruption: drop what's left of the reply in flight.
    func dropCurrent() { lock.withLock { _dropAudio = true } }
}

/// Hands mic audio from the audio thread to the socket, holding it until the socket opens.
nonisolated private final class StreamPipe: @unchecked Sendable {
    private let lock = NSLock()
    private weak var client: RealtimeClient?
    private var buffered: [Data] = []

    // Sends happen under the lock so the backlog always goes out before live audio.
    func send(_ data: Data) {
        lock.withLock {
            if let client {
                client.appendAudio(data)
            } else {
                buffered.append(data)
                // Never hold more than ~10 s if the socket is slow to open.
                if buffered.count > 500 { buffered.removeFirst() }
            }
        }
    }

    func open(_ client: RealtimeClient?) {
        lock.withLock {
            self.client = client
            // Coalesce the backlog into a few larger frames.
            var chunk = Data()
            for d in buffered {
                chunk.append(d)
                if chunk.count >= 48_000 { client?.appendAudio(chunk); chunk = Data() }
            }
            if !chunk.isEmpty { client?.appendAudio(chunk) }
            buffered = []
        }
    }

    func reset() {
        lock.withLock {
            client = nil
            buffered = []
        }
    }
}
