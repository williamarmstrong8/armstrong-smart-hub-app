import Foundation

/// Typed Jarvis in the notch. It is the wall's Jarvis, typed: the hub hands over the same
/// instructions and tools it gives the iPad's voice agent (/api/mobile/voice/session), each
/// model step goes through the hub's /api/mobile/llm relay, and each tool runs on the hub
/// through /api/mobile/voice/tool. Tools that run against the iPhone's own data (money,
/// calendar, habits, fitness, to-dos, learned facts) stay on the phone, so the notch leaves them out.
/// Conversations are shared, though: each turn goes into the Pi's Jarvis log, the hub's instructions
/// carry what was said on the wall, the phone and by text, and recall searches all of it.
final class JarvisChat: @unchecked Sendable {
    static let shared = JarvisChat()

    enum Event { case text(String), tool(String), failed(String) }

    /// Quick enough to feel like the notch; the tools do the heavy lifting.
    static let model = "anthropic/claude-haiku-5.5"
    static let maxSteps = 6

    /// The iPhone-only tools, and the iPad's screen-only ones.
    private static let skipped: Set<String> = [
        "showFinance", "showCalendar", "addCalendarEvent", "editCalendarEvent", "deleteCalendarEvent", "showHabits", "setHabit",
        "showFitness", "remember", "forget", "showTodos", "addTodos", "checkTodo", "removeTodo", "clearDoneTodos",
        "closeScreen", "openPlayer", "askHub",
    ]

    private let hub = HubClient.shared
    private let lock = NSLock()
    private var setup: (system: String, tools: [String: Any], at: Date)?

    /// One turn of the conversation. `history` is plain text messages, oldest first.
    func turn(history: [[String: String]], on event: @escaping (Event) -> Void) async throws {
        let (system, tools) = try await context()
        var messages: [[String: Any]] = history.map { ["role": $0["role"] ?? "user", "content": $0["content"] ?? ""] }
        var answer = ""
        var finished = false
        // Only a turn that came to an end is shared; a failed or stopped one isn't.
        defer {
            if finished, let heard = history.last(where: { $0["role"] == "user" })?["content"] { share(heard: heard, reply: answer) }
        }

        for _ in 0..<Self.maxSteps {
            try Task.checkCancellation()
            let req = try hub.request("/api/mobile/llm", body: [
                "model": Self.model, "system": system, "messages": messages, "tools": tools, "tags": ["notch", "mac"],
            ])
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard http.statusCode == 200 else {
                var raw = Data()
                for try await b in bytes { raw.append(b) }
                throw HubError.from(raw, status: http.statusCode)
            }

            var text = ""
            var calls: [(id: String, name: String, input: Any)] = []
            for try await line in bytes.lines {
                guard let e = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let t = e["t"] as? String else { continue }
                switch t {
                case "text":
                    if let d = e["d"] as? String { text += d; event(.text(d)) }
                case "call":
                    calls.append((e["id"] as? String ?? UUID().uuidString, e["name"] as? String ?? "", e["input"] ?? [String: Any]()))
                case "error":
                    throw HubError(message: e["m"] as? String ?? "The model hit an error.")
                default: break
                }
            }
            answer = text
            if calls.isEmpty { finished = true; return }

            var content: [[String: Any]] = []
            if !text.isEmpty { content.append(["type": "text", "text": text]) }
            for c in calls { content.append(["type": "tool-call", "toolCallId": c.id, "toolName": c.name, "input": c.input]) }
            messages.append(["role": "assistant", "content": content])

            var results: [[String: Any]] = []
            for c in calls {
                try Task.checkCancellation()
                event(.tool(c.name))
                let output: Any
                do {
                    let json = try await hub.post("/api/mobile/voice/tool", ["name": c.name, "arguments": c.input], timeout: 90)
                    output = json["output"] ?? json
                } catch {
                    output = ["error": error.localizedDescription]
                }
                results.append(["type": "tool-result", "toolCallId": c.id, "toolName": c.name, "output": ["type": "json", "value": output]])
            }
            messages.append(["role": "tool", "content": results])
        }
    }

    /// The wall's instructions and tools, kept for a few minutes (they carry the time and the lights' state).
    private func context() async throws -> (String, [String: Any]) {
        let cached = lock.withLock { setup }
        if let cached, cached.at.timeIntervalSinceNow > -300 { return (cached.system, cached.tools) }

        let json = try await hub.post("/api/mobile/voice/session", ["surface": "mac"], timeout: 30)
        guard let config = json["config"] as? [String: Any], let instructions = config["instructions"] as? String else {
            throw HubError(message: "The hub didn't send Jarvis's instructions.")
        }
        var tools: [String: Any] = [:]
        for def in config["tools"] as? [[String: Any]] ?? [] {
            guard let name = def["name"] as? String, !Self.skipped.contains(name) else { continue }
            tools[name] = ["description": def["description"] ?? "", "parameters": def["parameters"] ?? ["type": "object", "properties": [String: Any]()]]
        }
        let system = instructions + """


        Right now you're not on the wall: William typed this into the notch on his Mac, and he reads your reply there.
        - Write, don't speak: one or two short sentences, plain text, no markdown, no lists.
        - There is no screen for cards here, so put the one fact that answers him in the sentence.
        - Money, his calendar, habits, fitness, to-dos and the facts you've learned about him live on his iPhone: for those, tell him to ask in the Hub app on his phone.
        - What he said to you on the wall, his phone or by text is shared with you here (see "Lately on his other devices", and recall for older).
        """
        lock.withLock { setup = (system, tools, Date()) }
        return (system, tools)
    }

    /// Adds the turn to the Pi's shared Jarvis log, in the background. A miss only means the other devices don't see it.
    private func share(heard: String, reply: String) {
        let hub = hub
        Task.detached(priority: .background) {
            _ = try? await hub.post("/api/mobile/jarvis/log", [
                "surface": "mac", "heard": String(heard.prefix(2000)), "reply": String(reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000)),
            ], timeout: 10)
        }
    }

    /// A few words for what Jarvis is doing, under his reply.
    static func label(for tool: String) -> String {
        switch tool {
        case "setLights", "showLights": return "Lights…"
        case "playMusic", "playMyMusic", "controlMusic", "nowPlaying", "setMusicVolume", "playFollowedArtists": return "Spotify…"
        case "likeSong", "addToPlaylist", "makePlaylist", "followArtist": return "Your library…"
        case "playPodcast", "podcastEpisodes": return "Podcasts…"
        case "setTimer", "setReminder", "scheduleAction", "showSchedule", "cancelScheduled": return "Timers…"
        case "setWakeAlarm", "showWakeAlarm", "cancelWakeAlarm", "bedtime": return "Alarm…"
        case "findTitle", "downloadTitle", "playTitle": return "Movies and shows…"
        case "tvPower": return "The TV…"
        case "showWeather": return "Weather…"
        case "showPi", "controlPi": return "The Pi…"
        case "askHub": return "Looking into it…"
        case "recall": return "Remembering…"
        case "shipAppChange", "appChangeStatus", "undoAppChange", "cancelAppChanges", "createApp", "installAppBuild": return "App changes…"
        default: return "Working…"
        }
    }
}
