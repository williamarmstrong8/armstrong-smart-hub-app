import Foundation
import ServiceManagement
import SwiftUI

// Work on a schedule. The hub on the Pi keeps the list and the clock, because it's always on, and runs
// reminders and Jarvis tasks itself. Texts to your agents and Claude's project work need this Mac: the hub
// holds each one until this app picks it up, once.

struct Automation: Codable, Identifiable, Equatable {
    struct When: Codable, Equatable {
        /// weekly (days, time), every (minutes, from) or once (at). Moments are epoch milliseconds.
        var type = "weekly"
        var days: [Int]? = [0, 1, 2, 3, 4, 5, 6]
        var time: String? = "08:00"
        var minutes: Int?
        var from: Double?
        var at: Double?
    }
    enum Runner: String, Codable { case notify, jarvis, agent, claude, muse }

    var id: String?
    var name = ""
    var prompt = ""
    var runner = Runner.notify
    var target: String?
    var targetName: String?
    var schedule = When()
    var timeZone = TimeZone.current.identifier
    /// Goes by the clock wherever you are: the hub moves `timeZone` along with you.
    var local: Bool?
    var tell = "push"
    var lateMinutes = 360
    var paused = false
    var nextAt: Double?

    var next: Date? { paused ? nil : nextAt.map { Date(timeIntervalSince1970: $0 / 1000) } }

    /// "Weekdays at 8:00 AM", "Every 2 hours", "Dec 24 at 9:00 AM".
    var when: String {
        switch schedule.type {
        case "every":
            let m = schedule.minutes ?? 60
            return m == 60 ? "Every hour" : m % 1440 == 0 ? (m == 1440 ? "Every 24 hours" : "Every \(m / 1440) days") : m % 60 == 0 ? "Every \(m / 60) hours" : "Every \(m) minutes"
        case "once": return schedule.at.map { Date(timeIntervalSince1970: $0 / 1000).formatted(.dateTime.month().day().hour().minute()) } ?? "Once"
        default:
            let days = Set(schedule.days ?? []), names = Calendar.current.shortWeekdaySymbols
            let which = days.count == 7 ? "Every day" : days == [1, 2, 3, 4, 5] ? "Weekdays" : days == [0, 6] ? "Weekends" : days.sorted().map { names[$0] }.joined(separator: ", ")
            let zone = TimeZone(identifier: timeZone), away = zone?.secondsFromGMT() != TimeZone.current.secondsFromGMT()
            return "\(which) at \(Self.clock(schedule.time ?? "08:00").formatted(date: .omitted, time: .shortened))" + (local == true ? ", wherever you are" : away ? " in \(Self.city(timeZone))" : "")
        }
    }
    static func city(_ zone: String) -> String { zone.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? zone }
    /// "HH:mm" as a time today, for a picker, and back.
    static func clock(_ time: String) -> Date {
        let p = time.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: p.first ?? 8, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
    }
    static func time(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 8, c.minute ?? 0)
    }
}

struct AutomationRun: Codable, Identifiable, Equatable {
    let id: String
    let automationId: String
    let name: String
    let prompt: String
    let runner: Automation.Runner
    let target: String?
    let due: Double
    let state: String
    let finishedAt: Double?
    let note: String?
    var at: Date { Date(timeIntervalSince1970: (finishedAt ?? due) / 1000) }
}

/// One that Home Assistant runs itself: buttons, sensors and simple light times. They keep working without the hub.
struct HouseAutomation: Identifiable, Equatable {
    let id: String
    let name: String
    var on: Bool
    let lastRan: Date?

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, let name = json["name"] as? String else { return nil }
        self.id = id
        self.name = name
        on = json["state"] as? String == "on"
        // Home Assistant sends microseconds, which the parser doesn't take.
        lastRan = (json["lastTriggered"] as? String).flatMap { ISO8601DateFormatter().date(from: $0.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)) }
    }
}

@MainActor
final class AutomationsModel: ObservableObject {
    private struct Overview: Codable { let automations: [Automation]; let runs: [AutomationRun]; let tickAt: Double; let now: Double }

    @Published private(set) var all: [Automation]?
    @Published private(set) var runs: [AutomationRun] = []
    @Published private(set) var error: String?
    /// Seconds since the Pi's clock last ticked.
    @Published private(set) var clockAge: Double?
    /// The one open in the editor; no id means it's new.
    @Published var draft: Automation?
    @Published private(set) var saving = false
    @Published private(set) var saveError: String?
    @Published private(set) var working = 0

    /// Asks Muse something and waits for the answer.
    var askMuse: ((String) async -> MuseChat.Answer)?

    private let hub = HubClient.shared
    private let messages: MessagesModel
    private let board: BoardModel
    private static let path = "/api/mobile/automations"

    init(messages: MessagesModel, board: BoardModel) { self.messages = messages; self.board = board }

    var clockRunning: Bool { error == nil && (clockAge ?? .infinity) < 90 }
    func runs(of id: String?) -> [AutomationRun] { runs.filter { $0.automationId == id } }
    var next: Automation? { all?.filter { $0.next != nil }.min { $0.nextAt! < $1.nextAt! } }
    /// Ones whose latest run didn't work.
    var troubled: Int { (all ?? []).count { a in ["failed", "missed"].contains(runs(of: a.id).first?.state) } }

    func refresh() async {
        do {
            let o: Overview = try decode(try await hub.get(Self.path))
            if o.automations != all { all = o.automations }
            if o.runs != runs { runs = o.runs }
            clockAge = o.tickAt == 0 ? nil : (o.now - o.tickAt) / 1000
            error = nil
        } catch { self.error = error is DecodingError ? "The hub on the Pi needs its automations update." : error.localizedDescription }
    }

    private func decode<T: Decodable>(_ json: [String: Any]) throws -> T { try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json)) }

    // MARK: Home Assistant's

    @Published private(set) var house: [HouseAutomation]?
    @Published private(set) var houseError: String?
    @Published private(set) var houseStarted: String?
    /// Switches still on their way, so a refresh that started earlier doesn't flip them back.
    private var switching: [String: Bool] = [:]

    func refreshHouse() async {
        do {
            let json = try await hub.get("/api/home")
            guard let list = (json["automations"] as? [String: Any])?["automations"] as? [[String: Any]] else {
                throw HubError(message: (json["errors"] as? [String: Any])?["automations"] as? String ?? "Home Assistant isn't answering.")
            }
            var found = list.compactMap(HouseAutomation.init)
            for i in found.indices { if let on = switching[found[i].id] { found[i].on = on } }
            if found != house { house = found }
            houseError = nil
        } catch { houseError = error.localizedDescription }
    }

    func turn(_ a: HouseAutomation, on: Bool) {
        guard switching[a.id] == nil else { return }
        switching[a.id] = on
        if let i = house?.firstIndex(where: { $0.id == a.id }) { house?[i].on = on }
        Task {
            await act("setAutomationEnabled", [a.id, on])
            switching[a.id] = nil
            await refreshHouse()
        }
    }

    func run(_ a: HouseAutomation) {
        houseStarted = a.id
        Task {
            await act("runAutomation", [a.id])
            await refreshHouse()
            houseStarted = nil
        }
    }

    /// House actions answer 200 with `ok: false` when Home Assistant refuses.
    private func act(_ name: String, _ args: [Any]) async {
        do {
            let json = try await hub.post("/api/mobile/action", ["name": name, "args": args])
            saveError = json["ok"] as? Bool == true ? nil : json["error"] as? String ?? "Home Assistant didn't take that."
        } catch { saveError = error.localizedDescription }
    }

    // MARK: Editing

    func edit(_ a: Automation?) {
        saveError = nil
        withAnimation(Glass.open) { draft = a ?? Automation() }
    }
    func close() { draft = nil; saveError = nil }

    func save() {
        guard var a = draft, !saving else { return }
        a.name = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
        a.prompt = a.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.name.isEmpty { a.name = String(a.prompt.split(separator: "\n").first?.prefix(48) ?? "") }
        a.nextAt = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(a))
                _ = try await hub.post(Self.path, ["action": "save", "automation": json])
                await refresh()
                withAnimation(Glass.open) { close() }
            } catch { saveError = error.localizedDescription }
        }
    }
    func pause(_ a: Automation, _ paused: Bool) { act(["action": "pause", "id": a.id ?? "", "paused": paused]) }
    func run(_ a: Automation) { act(["action": "run", "id": a.id ?? ""]) }
    func delete(_ a: Automation) {
        Task {
            do { try await hub.delete(Self.path + "?id=" + (a.id ?? "")); withAnimation(Glass.open) { close() }; await refresh() } catch { saveError = error.localizedDescription }
        }
    }
    private func act(_ body: [String: Any]) {
        Task {
            do { _ = try await hub.post(Self.path, body); saveError = nil } catch { saveError = error.localizedDescription }
            await refresh()
        }
    }

    // MARK: This Mac's jobs

    private var worker: Task<Void, Never>?

    /// Asks the hub for work every 15 seconds, whether or not the window is open.
    func startWorker() {
        guard worker == nil else { return }
        // Without this macOS may slow a hidden app's timers to a crawl. The Mac can still sleep.
        let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Picking up automations")
        worker = Task { [weak self] in
            defer { ProcessInfo.processInfo.endActivity(awake) }
            while !Task.isCancelled {
                guard let self else { return }
                await self.pickUp()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func pickUp() async {
        while let json = try? await hub.post(Self.path, ["action": "claim"], timeout: 15), let run = json["run"] as? [String: Any], let r: AutomationRun = try? decode(run) {
            // Each on its own, so a long Claude job doesn't hold up a text.
            Task { await perform(r) }
        }
    }

    private func perform(_ run: AutomationRun) async {
        working += 1
        // The Mac stays awake until this one is done.
        let hold = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: run.name)
        defer { working -= 1; ProcessInfo.processInfo.endActivity(hold) }
        let result: Result<String, HubError>
        // Only when nothing went out, so trying again can't do it twice.
        var again = false
        switch run.runner {
        case .agent: result = await text(run)
        case .claude: result = await claude(run)
        case .muse:
            switch await askMuse?(run.prompt) ?? .notSent("Muse isn't set up in this app.") {
            case .said(let answer): result = .success(answer)
            case .notSent(let why): result = .failure(HubError(message: why)); again = true
            case .unclear(let why): result = .failure(HubError(message: why))
            }
        default: result = .failure(HubError(message: "This Mac doesn't know how to run that. Update Armstrong Hub."))
        }
        var body: [String: Any] = ["action": "report", "runId": run.id]
        switch result {
        case .success(let note): body["ok"] = true; body["note"] = note
        case .failure(let e): body["ok"] = false; body["error"] = e.message; body["retry"] = again
        }
        // The work is done either way: keep trying to say so if the hub can't be reached for a moment.
        for wait in [2, 5, 15, 30, 60, 0] {
            do { _ = try await hub.post(Self.path, body); break } catch is HubError { break } catch { try? await Task.sleep(for: .seconds(wait)) }
        }
        await refresh()
    }

    private func text(_ run: AutomationRun) async -> Result<String, HubError> {
        // Only agents you put on the board, whatever the hub says.
        guard let to = run.target, let agent = board.agents.first(where: { $0.id == to }) else { return .failure(HubError(message: "That agent isn't on your board any more, so nothing was sent.")) }
        await messages.refresh()
        let mark = try? await messages.newest()
        if let error = await messages.post(run.prompt, to: to) { return .failure(HubError(message: error)) }
        // Messages takes a text before it knows whether it got there, so give it a moment to say.
        if let mark {
            for _ in 0..<5 {
                try? await Task.sleep(for: .seconds(2))
                await messages.refresh(force: true)
                let sent = (try? await messages.bubbles(with: to, after: mark, until: nil))?.first { $0.mine && $0.text == run.prompt }
                if sent?.failed == true { return .failure(HubError(message: "The text to \(agent.name) wasn't delivered.")) }
                if sent?.delivered == true { break }
            }
        }
        return .success("Sent to \(agent.name).")
    }

    private func claude(_ run: AutomationRun) async -> Result<String, HubError> {
        // Only projects this app already shows, whatever the hub says.
        guard let path = run.target, let project = await ProjectScanner.scan().first(where: { $0.path.path == path }) else { return .failure(HubError(message: "That project isn't on this Mac any more.")) }
        return await withCheckedContinuation { done in
            let answer = Answer(done)
            do {
                let process = try ClaudeRunner.send(run.prompt, in: project.path, resume: nil) { answer.take($0) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 55 * 60) {
                    guard process.isRunning else { return }
                    answer.finish(.failure(HubError(message: "Claude was still going after 55 minutes, so it was stopped.")))
                    process.terminate()
                }
            } catch { answer.finish(.failure(HubError(message: error.localizedDescription))) }
        }
    }

    /// Collects Claude's last message and answers exactly once.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var said = ""
        private var done: CheckedContinuation<Result<String, HubError>, Never>?
        init(_ done: CheckedContinuation<Result<String, HubError>, Never>) { self.done = done }

        func take(_ event: ClaudeRunner.Event) {
            switch event {
            case .session: break
            case .text(let t): lock.withLock { said += t }
            case .tool: lock.withLock { said = "" }
            case .done(let error, let denied):
                let text = lock.withLock { said }.trimmingCharacters(in: .whitespacesAndNewlines)
                if let error { finish(.failure(HubError(message: error))) }
                else if denied > 0 { finish(.failure(HubError(message: "Claude needed your permission for \(denied == 1 ? "a step" : "\(denied) steps"), so it may not be finished. \(text)"))) }
                else { finish(.success(text.isEmpty ? "Done." : text)) }
            }
        }
        func finish(_ result: Result<String, HubError>) {
            let c = lock.withLock { let c = done; done = nil; return c }
            c?.resume(returning: result)
        }
    }

    // MARK: Opening at login

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { saveError = error.localizedDescription }
            objectWillChange.send()
        }
    }
}
