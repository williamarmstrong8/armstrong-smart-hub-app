import AppKit
import EventKit
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case finance, agents, messages, house, fitness, projects, today, events, music, watch, servers, brain
    var id: String { rawValue }

    var title: String {
        switch self {
        case .finance: "Finance"
        case .agents: "Agents"
        case .messages: "Messages"
        case .fitness: "Fitness"
        case .house: "Smart Home"
        case .projects: "Projects"
        case .today: "Calendar"
        case .events: "Events"
        case .music: "Music"
        case .watch: "Movies & TV"
        case .servers: "Servers"
        case .brain: "Brain"
        }
    }
}

/// What the dashboard shows that the notch doesn't already keep: money, fitness, projects, agents,
/// movies, the Pis and the quick chat. Music, lights, timers and weather come from NotchModel.
@MainActor
final class DeskModel: ObservableObject {
    // MARK: Navigation

    @Published private(set) var page: Page?
    @Published var project: Project?
    /// Where the opened card sits in the window (0…1), so its page grows out of it.
    @Published private(set) var origin: UnitPoint = .center

    func open(_ page: Page, from origin: UnitPoint = .center) {
        self.origin = origin
        messages.close()
        board.close()
        automations.close()
        fromPin = false
        closeBar()
        withAnimation(Glass.open) { self.page = page; project = nil }
        Task { await refresh(page) }
    }

    /// The open conversation came from a pin, so going back means going home.
    private var fromPin = false

    func openText(_ pin: Pin) {
        guard let c = messages.conversations?.first(where: { $0.id == pin.conversation }) else { return open(.messages) }
        open(.messages)
        fromPin = true
        messages.show(c)
    }

    /// Goes to whatever a pin is about.
    func open(_ thing: Pin.Thing) {
        switch thing.kind {
        case .link: if let url = URL(string: thing.id), ["http", "https"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
        case .file: if !NSWorkspace.shared.open(URL(fileURLWithPath: thing.id)) { NSSound.beep() }
        case .project: open(.projects); project = projects?.first { $0.id == thing.id }
        case .session: openInClaude(thing.id)
        case .event: open(.today)
        case .title: open(.watch)
        case .reply: if let spot = spot(thing.id) { talk(to: spot); if hasConversation { openChat() } }
        }
    }

    func back() {
        if dictation.on { return dictation.cancel() }
        withAnimation(Glass.open) {
            if barOpen { barOpen = false } else if chatOpen { chatOpen = false } else if messages.open != nil { messages.close(); if fromPin { page = nil } } else if board.open != nil { board.close() } else if automations.draft != nil { automations.close() } else if project != nil { project = nil } else { page = nil }
        }
    }

    func home() { withAnimation(Glass.open) { messages.close(); board.close(); automations.close(); project = nil; page = nil } }

    // MARK: Data

    @Published var finances: Finances?
    @Published var financeError: String?
    @Published var fitness: Fitness?
    @Published var fitnessError: String?
    @Published var projects: [Project]?
    @Published var sessions: [AgentSession]?
    @Published var jobs: [BuildJob] = []
    @Published var builderOnline = false
    @Published var titles: [Title]?
    @Published var watchError: String?
    /// The TV has been asked at least once, so no state means it isn't answering.
    @Published var tvChecked = false
    @Published var pis: [PiBox]?
    @Published var piError: String?
    /// What the brain on the Pi knows about you.
    @Published private(set) var brain: Brain?
    @Published private(set) var brainError: String?
    /// Nil until the calendar has been read, so a week waiting on permission doesn't look free.
    @Published var week: [CalendarEvent]?

    let notch: NotchModel
    let messages = MessagesModel()
    let board: BoardModel
    let pins: PinsModel
    let dictation = Dictation()
    let automations: AutomationsModel
    /// Where you are, as the hub on the Pi works it out.
    @Published private(set) var whereabouts: Whereabouts?
    let muse = MuseModel()
    let museLive = MuseLive()
    private(set) lazy var museChat = MuseChat(page: museLive)
    /// Muse answers live once you're signed in. By email otherwise, or when its page can't be used.
    @Published private(set) var museByEmail = false
    var museIsLive: Bool { museLive.signedIn && !museByEmail }
    /// What each way of reaching Muse last said, and its unread news.
    private var museSaid: [Bool: ([ChatLine], Bool, String?)] = [:]
    private var museNews: [Bool: AgentNotice] = [:]
    let instinct: TextAgentModel
    private let hub = HubClient.shared
    private let reader = SessionReader()
    private let store = EKEventStore()
    private var loops: [Task<Void, Never>] = []
    /// Set by the window: nothing is fetched while it's closed or fully covered.
    var visible = true { didSet { if visible != oldValue { messages.hidden = !visible; if visible { looked(); Task { await messages.refresh(force: true) } } } } }

    init(notch: NotchModel) { self.notch = notch; board = BoardModel(messages: messages); pins = PinsModel(messages: messages); instinct = TextAgentModel(agent: .instinct, messages: messages, board: board); automations = AutomationsModel(messages: messages, board: board) }

    func start() {
        muse.show = { [weak self] in self?.museSaid[false] = ($0, $1, $2); self?.showMuse() }
        museChat.show = { [weak self] in self?.museSaid[true] = ($0, $1, $2); self?.showMuse() }
        museChat.watching = { [weak self] in self.map { $0.museIsLive && $0.watching(.muse) } ?? false }
        museChat.news = { [weak self] in self?.museNews[true] = $0; self?.tellMuse() }
        museChat.fallback = { [weak self] in self?.emailInstead($0) }
        instinct.show = { [weak self] in self?.mirror(.instinct, $0, $1, $2) }
        instinct.watching = { [weak self] in
            guard let self else { return false }
            return self.watching(.instinct) || (NSApp.isActive && self.visible && self.page == .messages && self.messages.open.map { $0.id == self.instinct.handle } == true)
        }
        muse.watching = { [weak self] in self.map { !$0.museIsLive && $0.watching(.muse) } ?? false }
        muse.news = { [weak self] in self?.museNews[false] = $0; self?.tellMuse() }
        instinct.news = { [weak self] in self?.notify(.instinct, $0) }
        automations.askMuse = { [weak self] in await self?.museChat.ask($0) ?? .notSent("Muse isn't set up in this app.") }
        muse.start()
        museChat.start()
        pins.agents = { [weak self] in Set((self?.board.agents.map(\.id) ?? []) + [self?.instinct.handle].compactMap { $0 }) }
        every(3) { await $0.messages.refresh(); await $0.pins.refresh(); await $0.board.refresh(); await $0.instinct.refresh(); $0.boardNews() }
        // Replies have to be noticed while the window is closed too.
        every(5, hidden: true) { await $0.messages.refresh(); await $0.pins.refresh(); await $0.board.refresh(); await $0.instinct.refresh(); $0.boardNews() }
        every(4) { await $0.loadSessions(); if $0.week == nil { await $0.loadWeek() } }
        every(20) { await $0.notch.loadLights(); await $0.notch.loadTV(); $0.tvChecked = true }
        every(10) { await $0.automations.refresh() }
        every(30) { if $0.page == .house { await $0.automations.refreshHouse() } }
        every(20) { await $0.loadWhere() }
        every(30) { await $0.loadPis(); await $0.loadJobs() }
        // A finished change shows in the notch too.
        every(30, hidden: true) { await $0.loadJobs() }
        every(60) { if $0.page == .brain || $0.brain == nil { await $0.loadBrain() } }
        every(60) { await $0.loadEvents() }
        every(120) { await $0.loadProjects(); await $0.loadTitles(); await $0.loadWeek() }
        every(300) { await $0.loadFitness() }
        every(900) { await $0.loadFinances() }
    }

    private func every(_ seconds: Double, hidden: Bool = false, _ work: @escaping @MainActor (DeskModel) async -> Void) {
        loops.append(Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.visible != hidden { await work(self) }
                try? await Task.sleep(for: .seconds(seconds))
            }
        })
    }

    func refreshAll() {
        for p in Page.allCases { Task { await refresh(p) } }
    }

    func refresh(_ page: Page) async {
        switch page {
        case .finance: await loadFinances()
        case .agents: await loadSessions(); await loadJobs()
        case .messages: await messages.refresh(force: true)
        case .fitness: await loadFitness()
        case .house:
            async let lights: Void = notch.loadLights()
            async let schedule: Void = automations.refresh()
            async let house: Void = automations.refreshHouse()
            async let place: Void = loadWhere()
            _ = await (lights, schedule, house, place)
        case .projects: await loadProjects()
        case .today: await loadWeek()
        case .events: await loadEvents()
        case .music: await notch.loadMusic(); await notch.loadPlaylists()
        case .watch: await loadTitles(); await notch.loadTV(); tvChecked = true
        case .servers: await loadPis()
        case .brain: await loadBrain()
        }
    }

    /// Things to do in New York that Muse found.
    @Published private(set) var cityEvents: CityEvents?
    @Published private(set) var eventsError: String?
    private func loadEvents() async {
        do {
            let found = try JSONDecoder().decode(CityEvents.self, from: JSONSerialization.data(withJSONObject: try await hub.get("/api/mobile/events")))
            if found != cityEvents { cityEvents = found }
            eventsError = nil
        } catch { eventsError = error is DecodingError ? "The hub on the Pi needs its events update." : error.localizedDescription }
    }
    func rate(_ e: CityEvent, _ pick: String) {
        guard e.pick != pick, let i = cityEvents?.events.firstIndex(where: { $0.id == e.id }) else { return }
        cityEvents?.events[i].pick = pick
        Task {
            var failed: String?
            do { _ = try await hub.post("/api/mobile/events", ["id": e.id, "pick": pick]) } catch { failed = error.localizedDescription }
            await loadEvents()
            if let failed { eventsError = "That wasn't saved: \(failed)" }
        }
    }

    private var loadingFinances = false
    private func loadFinances() async {
        guard !loadingFinances else { return }
        loadingFinances = true
        defer { loadingFinances = false }
        do { finances = try await Ledger.load(); financeError = nil } catch { financeError = error.localizedDescription }
    }

    private func loadFitness() async {
        do { fitness = Fitness(try await hub.get("/api/mobile/fitness/shared")); fitnessError = nil } catch { fitnessError = error.localizedDescription }
    }

    private var scanning = false
    private func loadProjects() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let found = await ProjectScanner.scan()
        if found != projects { projects = found }
    }

    private func loadSessions() async {
        let reader = reader, waiting = Set(notch.claude.filter { $0.state == .needsYou }.map(\.id))
        let found = await Task.detached(priority: .utility) { reader.scan(waiting: waiting) }.value
        if found != sessions { sessions = found }
    }

    private func loadJobs() async {
        guard let json = try? await hub.post("/api/mobile/voice/tool", ["name": "appChangeStatus", "arguments": [String: Any]()]),
              let output = json["output"] as? [String: Any] else { builderOnline = false; return }
        let before = Dictionary(jobs.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        jobs = (output["jobs"] as? [[String: Any]] ?? []).compactMap(BuildJob.init)
        // A change that finished since the last look is the builder's reply.
        for j in jobs where ["done", "failed"].contains(j.status) && before[j.id].map({ $0 != j.status }) == true {
            var t = threads[.builder] ?? Thread()
            t.lines.append(ChatLine(role: .jarvis, text: j.detail ?? "\(j.status == "done" ? "Done" : "It failed"): \(j.request)", failed: j.status == "failed"))
            threads[.builder] = t
            replied(.builder)
        }
        builderOnline = output["macOnline"] as? Bool ?? false
    }

    private func loadTitles() async {
        do {
            let json = try await hub.get("/api/home")
            guard let list = json["requests"] as? [[String: Any]] else {
                throw HubError(message: (json["errors"] as? [String: Any])?["requests"] as? String ?? "The movie library isn't answering.")
            }
            titles = list.compactMap(Title.init).filter { $0.stage != "declined" }
            watchError = nil
        } catch { watchError = error.localizedDescription }
    }

    private func loadWhere() async {
        // Out of reach, or a hub without this yet: say nothing rather than something old.
        let found = (try? await hub.get("/api/mobile/where")).flatMap(Whereabouts.init)
        if found != whereabouts { whereabouts = found }
    }

    private func loadBrain() async {
        do {
            guard let found = Brain(try await hub.get("/api/brain")) else { throw HubError(message: "The hub on the Pi doesn't have the brain yet.") }
            if found != brain { brain = found }
            brainError = nil
        } catch { brainError = error.localizedDescription }
    }
    /// True when it was saved.
    func addToBrain(_ text: String) async -> Bool {
        do { _ = try await hub.post("/api/brain/facts?source=mac", ["text": text]) } catch { brainError = error.localizedDescription; return false }
        await loadBrain()
        return true
    }
    func forgetInBrain(_ id: String) async {
        var query = URLComponents()
        query.path = "/api/brain/facts"
        query.queryItems = [URLQueryItem(name: "id", value: id)]
        do { try await hub.delete(query.string ?? "") } catch { brainError = error.localizedDescription; return }
        await loadBrain()
    }

    private func loadPis() async {
        do {
            let json = try await hub.get("/api/mobile/pi")
            pis = [PiBox(json), (json["audio"] as? [String: Any]).flatMap(PiBox.init)].compactMap { $0 }
            piError = nil
        } catch { piError = error.localizedDescription }
    }

    private func loadWeek() async {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 7, to: start)!
        week = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
            .sorted { $0.startDate < $1.startDate }.map(CalendarEvent.init)
    }

    // MARK: Movies

    @Published var playStatus: String?

    func play(_ title: Title) {
        playStatus = "Starting \(title.name)…"
        Task {
            do {
                let json = try await hub.post("/api/mobile/voice/tool", ["name": "playTitle", "arguments": ["id": title.tmdb, "type": title.kind]], timeout: 90)
                playStatus = (json["output"] as? [String: Any])?["error"] as? String ?? "\(title.name) is on the TV"
            } catch { playStatus = error.localizedDescription }
            try? await Task.sleep(for: .seconds(5))
            playStatus = nil
        }
    }

    // MARK: Quick chat

    enum Agent: String, CaseIterable, Identifiable {
        case jarvis, claude, muse, instinct, builder, team
        /// The ones you chat with; the board is for tasks that pass between the agents you text.
        static let own: [Agent] = [.jarvis, .claude, .muse, .instinct, .builder]
        var id: String { rawValue }
        /// These answer in their own time, so you can add something while they work.
        var takesMore: Bool { self == .muse || self == .instinct }
        var name: String { self == .team ? "Board" : rawValue.capitalized }
        var role: String {
            switch self {
            case .jarvis: "Runs the house"
            case .claude: "Works in your projects"
            case .muse: "Runs your errands"
            case .instinct: "Answers by text"
            case .builder: "Changes your apps"
            case .team: "Tasks for the agents you text"
            }
        }
    }

    struct Thread {
        var lines: [ChatLine] = []
        var busy = false
        var activity: String?
        var session: String?
        var folder: URL?
    }

    @Published var agent: Agent = .jarvis
    @Published var threads: [Agent: Thread] = [:]
    @Published var draft = "" {
        didSet {
            if draft.isEmpty { handing = nil }
            // Typing takes over from the microphone.
            if dictation.on, draft != dictation.written { dictation.cancel() }
        }
    }
    /// The pin the draft came from, marked as given once it's sent.
    private var handing: Pin.ID?
    /// The sidebar with the chosen agent's answers.
    @Published private(set) var chatOpen = false
    /// The bar to tell the chosen agent something. It goes away once you've sent.
    @Published var barOpen = false
    /// Bumped to put the cursor in the chat field.
    @Published var focusChat = 0
    /// Which project Claude works in, and which app the builder changes.
    @Published var claudeProject: Project.ID?
    @Published var builderApp = "hub"

    static let builderApps = [("hub", "Hub app"), ("tv", "TV app")]
    private var running: [Agent: () -> Void] = [:]
    private let waitLines: [Agent: ChatLine] = [.muse: ChatLine(role: .jarvis, text: ""), .instinct: ChatLine(role: .jarvis, text: "")]

    /// Shows a conversation that lives somewhere else: Muse's in your email, Instinct's in Messages.
    private func mirror(_ agent: Agent, _ lines: [ChatLine], _ busy: Bool, _ activity: String?) {
        var t = Thread()
        t.lines = lines
        // The spinner sits in a reply that hasn't come yet.
        if busy, let wait = waitLines[agent] { t.lines.append(wait) }
        t.busy = busy
        t.activity = activity
        let old = threads[agent]
        if t.lines != old?.lines || t.busy != old?.busy || t.activity != old?.activity { threads[agent] = t }
    }

    private func showMuse() { if let s = museSaid[museIsLive] { mirror(.muse, s.0, s.1, s.2) } else { mirror(.muse, [], false, nil) } }
    private func tellMuse() { notify(.muse, museNews[true] ?? museNews[false]) }
    func useEmail(_ email: Bool) { museByEmail = email; showMuse(); if chatOpen { looked() } }
    /// Muse's page didn't work, so this one goes the slow way.
    private func emailInstead(_ text: String) {
        guard muse.connected else {
            var t = threads[.muse] ?? Thread()
            t.lines += [ChatLine(role: .you, text: text), ChatLine(role: .jarvis, text: "Muse can't be reached right now, so it wasn't sent.", failed: true)]
            museSaid[true] = (t.lines, false, nil)
            return showMuse()
        }
        useEmail(true)
        muse.send(text)
    }
    func choose(_ choice: String, under line: ChatLine) { museChat.choose(choice, under: line) }

    var thread: Thread { threads[agent] ?? Thread() }
    var target: Project? { projects?.first { $0.id == claudeProject } ?? projects?.first }

    /// Picks an agent: the sidebar when it has something to show you, else the bar to tell it something.
    func talk(to agent: Agent, about project: Project? = nil) {
        self.agent = agent
        if let project { claudeProject = project.id }
        // Muse is one running conversation, so it opens as one. An emailed answer you haven't read comes first.
        if agent == .muse, museLive.signedIn { useEmail(muse.unread && !museChat.unread) }
        if agent == .muse, !needsSetup(agent) || !museLive.signedIn { return openChat() }
        let news = notices.contains { $0.id == chosen?.id } || agent == .team && openTasks.contains { board.column($0) == .you }
        if !needsSetup(agent), project == nil, news || thread.busy && !agent.takesMore || chatOpen && hasConversation { openChat() } else { compose() }
    }

    func compose() {
        // An open conversation has the bar's place to itself; the agents get it back.
        withAnimation(Glass.open) { messages.close(); board.close(); chatOpen = false; barOpen = true }
        focusChat += 1
    }
    func openChat() {
        withAnimation(Glass.open) { barOpen = false; chatOpen = true }
        looked()
        focusChat += 1
    }
    func closeBar() { if barOpen { dictation.cancel(); withAnimation(Glass.open) { barOpen = false } } }
    func closeChat() { dictation.cancel(); withAnimation(Glass.open) { chatOpen = false } }

    /// There's something to look back at.
    var hasConversation: Bool { agent == .team ? !openTasks.isEmpty : !thread.lines.isEmpty }

    /// Opens what a notification is about.
    func read(_ notice: AgentNotice) {
        agent = notice.agent
        if let from = notice.from { boardAgent = from.id }
        if agent == .muse, museLive.signedIn { useEmail(muse.unread && !museChat.unread) }
        openChat()
    }

    // MARK: Agents in the open

    /// One of the agents standing on the home screen: your own, or one you text from the board.
    struct Spot: Identifiable, Equatable {
        /// The agent's own key, or its number or email for one from the board.
        let id: String
        let name: String
        let role: String
        var own: Agent?
    }
    var spots: [Spot] {
        // Instinct has its own chat, so it doesn't stand there twice.
        Agent.own.map { Spot(id: $0.rawValue, name: $0.name, role: $0.role, own: $0) }
            + board.agents.filter { $0.id != instinct.handle }.map { Spot(id: $0.id, name: $0.name, role: "Takes tasks by text") }
    }
    func spot(_ id: String) -> Spot? { spots.first { $0.id == id } }
    var chosen: Spot? { agent == .team ? taskAgent.flatMap { spot($0.id) } : spot(agent.rawValue) }
    /// Claude sessions that stopped for you in the last three days, without the ones you've put away.
    var waitingSessions: [AgentSession] { (sessions ?? []).filter { s in s.state == .needsYou && s.at > Date().addingTimeInterval(-3 * 86400) && putAway[s.id].map { s.at.timeIntervalSince1970 > $0 } ?? true } }
    /// When each session you put away was last active: it comes back if it stops for you again.
    @Published private var putAway = UserDefaults.standard.dictionary(forKey: "desk.sessionsPutAway") as? [String: Double] ?? [:]
    func putAway(_ s: AgentSession) {
        withAnimation(Glass.open) { putAway[s.id] = s.at.timeIntervalSince1970 }
        putAway = putAway.filter { $0.value > Date().addingTimeInterval(-7 * 86400).timeIntervalSince1970 }
        if messages.testFile == nil { UserDefaults.standard.set(putAway, forKey: "desk.sessionsPutAway") }
    }

    func talk(to spot: Spot) {
        if let own = spot.own { talk(to: own) } else { newTask(for: spot.id) }
    }

    /// A click on an agent. A second one puts it away.
    func tap(_ spot: Spot) {
        if chosen?.id == spot.id, barOpen { closeBar() } else if chosen?.id == spot.id, chatOpen { closeChat() } else { talk(to: spot) }
    }

    func speak(to spot: Spot) {
        talk(to: spot)
        if !needsSetup(agent), !dictation.on { toggleSpeaking() }
    }
    /// The microphone writes into the message bar. Nothing goes out until you send it.
    func toggleSpeaking() {
        if dictation.on { Task { await dictation.finish() } } else { dictation.start(after: draft) { [weak self] in self?.draft = $0 } }
    }

    static func payload(_ pin: Pin) -> String { "armstrong-pin:\(pin.id.uuidString)" }
    static func pinned(_ payload: String) -> Pin.ID? { payload.hasPrefix("armstrong-pin:") ? UUID(uuidString: String(payload.dropFirst(14))) : nil }

    /// Writes the message to the agent for you to check and send.
    func hand(_ pin: Pin, to spot: Spot) {
        ask(pin.thing?.kind == .link ? (pin.text == pin.thing!.id ? pin.text : "\(pin.text)\n\(pin.thing!.id)") : pin.conversation == nil ? pin.text : "\(pin.name ?? "Someone") texted me: “\(pin.text)”\n\nHelp me write a reply.", spot)
        handing = pin.id
    }
    func hand(dropped text: String, to spot: Spot) -> Bool {
        if let id = Self.pinned(text) {
            guard let pin = pins.all.first(where: { $0.id == id }) else { return false }
            hand(pin, to: spot)
        } else { ask(text, spot) }
        return true
    }
    private func ask(_ text: String, _ spot: Spot) {
        dictation.cancel()
        // Always the bar: in the sidebar it would be a reply to something else.
        if let own = spot.own { agent = own } else { agent = .team; boardAgent = spot.id }
        compose()
        // Another pin's words make way; your own stay.
        let typed = handing == nil ? draft.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        draft = typed.isEmpty ? text : typed + "\n\n" + text
    }

    func send() {
        // The last words are still settling: send once they're in.
        if dictation.on { Task { await dictation.finish(); send() }; return }
        let pin = handing, to = chosen?.id, had = !draft.isEmpty
        dispatch()
        guard had, draft.isEmpty else { return }
        if let pin, let to { pins.give(pin, to: to) }
        // From here on the agent's badge tells you how it's going.
        withAnimation(Glass.open) { barOpen = false }
    }

    private func dispatch() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !thread.busy || agent.takesMore else { return }
        let agent = agent
        if agent.takesMore { return sendAway(text) }
        if agent == .team { return sendToBoard(text) }
        if agent == .builder, text.count < 8 { NSSound.beep(); return }
        draft = ""
        var t = thread
        t.lines.append(ChatLine(role: .you, text: text))
        let history = t.lines.map { ["role": $0.role == .you ? "user" : "assistant", "content": $0.text] }
        let reply = ChatLine(role: .jarvis, text: "")
        t.lines.append(reply)
        t.busy = true
        threads[agent] = t
        switch agent {
        case .jarvis: askJarvis(Array(history.suffix(16)), reply.id)
        case .claude: askClaude(text, reply.id)
        case .builder: askBuilder(text, reply.id)
        case .muse, .instinct, .team: break
        }
    }

    /// Which of your text agents gets the next task.
    @Published var boardAgent: BoardAgent.ID?
    var taskAgent: BoardAgent? { board.agents.first { $0.id == boardAgent } ?? board.agents.first }

    func newTask(for agent: BoardAgent.ID) {
        boardAgent = agent
        talk(to: .team)
    }

    /// The chosen text agent's unfinished tasks: the one it's on, then what waits for it.
    var openTasks: [BoardTask] {
        guard let id = taskAgent?.id else { return [] }
        return board.tasks.filter { !$0.done && $0.steps.last?.agent == id }.sorted { ($0.steps.last?.state == .queued ? 1 : 0, $0.created) < ($1.steps.last?.state == .queued ? 1 : 0, $1.created) }
    }
    func openTask(_ id: UUID) { open(.agents); board.show(id) }

    /// The task a message in the sidebar answers.
    var answering: BoardTask? { openTasks.first { [.sent, .failed].contains($0.steps.last?.state) } }

    private func sendToBoard(_ text: String) {
        // With nobody on the board yet, keep what was typed and go and add someone.
        guard let to = taskAgent else { return open(.agents) }
        draft = ""
        if chatOpen, let t = answering {
            board.drafts[t.id] = .init(agent: to.id, text: text, suggested: "")
            board.pass(t.id)
        } else { board.start(text, with: to.id) }
    }

    /// Whether the agent has to be connected, or its settings are open.
    func needsSetup(_ a: Agent) -> Bool { a == .muse ? muse.editing || !museIsLive && !muse.connected : a == .instinct && (!instinct.connected || instinct.choosing) }

    /// You've seen the open conversation.
    func looked() { if chatOpen, let id = chosen?.id { dismiss(id) } }

    // MARK: Notifications

    @Published private(set) var notices: [AgentNotice] = []
    /// The one showing at home for a few seconds.
    @Published private(set) var toast: AgentNotice?
    private var toastEnd: Task<Void, Never>?

    /// The chat is open in a window you're actually using.
    private func watching(_ id: String) -> Bool { chatOpen && chosen?.id == id && visible && NSApp.isActive }
    private func watching(_ a: Agent) -> Bool { watching(a.rawValue) }

    private func notify(_ a: Agent, _ notice: AgentNotice?) { notify(a.rawValue, notice) }
    private func notify(_ id: String, _ notice: AgentNotice?) {
        let old = notices.first { $0.id == id }
        guard notice != old else { return }
        withAnimation(Glass.open) { notices = (notices.filter { $0.id != id } + (notice.map { [$0] } ?? [])).sorted { $0.at > $1.at } }
        notch.notices = notices
        let count = notices.reduce(0) { $0 + $1.count }
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
        if let notice, notice.count > old?.count ?? 0 || notice.at > old?.at ?? .distantPast {
            // The window shows its own. The notch does too while you're in another app.
            if visible { show(notice) }
            if !(visible && NSApp.isActive) { notch.peek(notice) }
        } else {
            if notch.peeking?.id == id { notch.endPeek() }
            if toast?.id == id { withAnimation(Glass.open) { toast = nil } }
        }
    }

    private func show(_ notice: AgentNotice) {
        withAnimation(Glass.open) { toast = notice }
        toastEnd?.cancel()
        toastEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { withAnimation(Glass.open) { self?.toast = nil } }
        }
    }

    /// Jarvis, Claude or the builder finished an answer.
    private func replied(_ a: Agent) {
        guard !watching(a), let line = threads[a]?.lines.last, line.role == .jarvis else { return }
        notify(a, AgentNotice(agent: a, text: line.text, count: (notices.first { $0.id == a.rawValue }?.count ?? 0) + 1, at: Date(), failed: line.failed))
    }

    /// The newest reply you've seen from each agent on the board, and the texts to them you know didn't arrive.
    private lazy var boardSeen: [String: Int64] = messages.testFile == nil ? UserDefaults.standard.dictionary(forKey: "desk.boardSeen") as? [String: Int64] ?? [:] : [:]
    private var failuresSeen: Set<UUID> = []

    private func boardSteps(_ id: String) -> [BoardStep] {
        board.tasks.compactMap { t in t.done ? nil : t.steps.last.flatMap { $0.agent == id && $0.until == nil ? $0 : nil } }
    }
    private func boardFailed(_ s: BoardStep) -> Bool { s.state == .failed || board.undelivered.contains(s.id) }

    /// Notifies about what the agents on the board said since you last looked.
    private func boardNews() {
        for a in board.agents where a.id != instinct.handle {
            if watching(a.id) { seeBoard(a.id) }
            let steps = boardSteps(a.id), new = steps.flatMap { board.replies[$0.id] ?? [] }.filter { $0.id > boardSeen[a.id] ?? 0 }.sorted { $0.id < $1.id }
            if let last = new.last {
                notify(a.id, AgentNotice(agent: .team, text: last.text.isEmpty ? "Sent a file." : last.text, count: new.count, at: last.at, from: a))
            } else if let bad = steps.last(where: { boardFailed($0) && !failuresSeen.contains($0.id) }) {
                notify(a.id, AgentNotice(agent: .team, text: bad.error ?? "Your text wasn't delivered.", count: 1, at: bad.at, failed: true, from: a))
            } else { notify(a.id, nil) }
        }
        // Nothing left to say for an agent that was taken off the board.
        for n in notices where n.from != nil && !board.agents.contains(where: { $0.id == n.id && $0.id != instinct.handle }) { notify(n.id, nil) }
    }
    private func seeBoard(_ id: String) {
        let steps = boardSteps(id)
        failuresSeen.formUnion(steps.filter(boardFailed).map(\.id))
        guard let newest = steps.flatMap({ board.replies[$0.id] ?? [] }).map(\.id).max(), newest > boardSeen[id] ?? 0 else { return }
        boardSeen[id] = newest
        if messages.testFile == nil { UserDefaults.standard.set(boardSeen, forKey: "desk.boardSeen") }
    }

    /// Puts a notification away: you've seen it.
    func dismiss(_ id: String) {
        switch Agent(rawValue: id) {
        case .muse: if museIsLive { museChat.seen() } else { muse.seen() }
        case .instinct: instinct.seen()
        case nil: seeBoard(id); notify(id, nil)
        default: notify(id, nil)
        }
    }

    private func sendAway(_ text: String) {
        // Until it's connected, or while the last one is still going out, keep what was typed.
        guard !needsSetup(agent), thread.activity != "Sending…" else { return }
        draft = ""
        if agent == .muse { if museIsLive { museChat.send(text) } else { muse.send(text) } } else { instinct.send(text) }
    }

    func stop() {
        if agent == .muse { return museIsLive ? museChat.stopWaiting() : muse.stopWaiting() }
        if agent == .instinct { return instinct.stopWaiting() }
        running[agent]?()
        finish(agent, fallback: "Stopped.", tell: false)
    }

    func newChat() {
        if agent == .muse { return muse.newChat() }
        if agent == .instinct { return instinct.newChat() }
        if thread.busy { stop() }
        threads[agent] = nil
    }

    private func append(_ text: String, _ agent: Agent, _ id: UUID) {
        guard let i = threads[agent]?.lines.firstIndex(where: { $0.id == id }) else { return }
        // A new paragraph when the agent picks up again after using a tool.
        if threads[agent]?.activity != nil, threads[agent]?.lines[i].text.isEmpty == false { threads[agent]?.lines[i].text += "\n\n" }
        threads[agent]?.activity = nil
        threads[agent]?.lines[i].text += text
    }

    private func fail(_ message: String, _ agent: Agent, _ id: UUID) {
        guard let i = threads[agent]?.lines.firstIndex(where: { $0.id == id }) else { return }
        let said = threads[agent]?.lines[i].text ?? ""
        threads[agent]?.lines[i].text = said.isEmpty ? message : said + "\n\n" + message
        threads[agent]?.lines[i].failed = true
    }

    private func finish(_ agent: Agent, fallback: String = "Done.", tell: Bool = true) {
        running[agent] = nil
        guard var t = threads[agent] else { return }
        t.busy = false
        t.activity = nil
        if let last = t.lines.indices.last, t.lines[last].role == .jarvis, t.lines[last].text.isEmpty { t.lines[last].text = fallback }
        threads[agent] = t
        // The builder only said it has the request; its answer is the finished change.
        if tell, agent != .builder || t.lines.last?.failed == true { replied(agent) }
    }

    private func askJarvis(_ history: [[String: String]], _ id: UUID) {
        let task = Task {
            do {
                try await JarvisChat.shared.turn(history: history) { event in
                    Task { @MainActor in
                        switch event {
                        case .text(let piece): self.append(piece, .jarvis, id)
                        case .tool(let name): self.threads[.jarvis]?.activity = JarvisChat.label(for: name)
                        case .failed(let message): self.fail(message, .jarvis, id)
                        }
                    }
                }
            } catch {
                if Task.isCancelled { return }
                fail(error.localizedDescription, .jarvis, id)
            }
            if Task.isCancelled { return }
            // Let the last streamed words land before the reply is marked finished.
            await Task.yield()
            finish(.jarvis)
            await notch.refreshHub()
            await notch.loadLights()
        }
        running[.jarvis] = { task.cancel() }
    }

    private func askClaude(_ text: String, _ id: UUID) {
        guard let folder = target?.path else { fail("No project to work in yet.", .claude, id); return finish(.claude) }
        // A session belongs to its folder: another project starts a new one.
        let resume = threads[.claude]?.folder == folder ? threads[.claude]?.session : nil
        threads[.claude]?.folder = folder
        do {
            let process = try ClaudeRunner.send(text, in: folder, resume: resume) { event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // Stopped, or the chat was cleared: ignore what's still arriving.
                        guard self.threads[.claude]?.lines.contains(where: { $0.id == id }) == true, self.running[.claude] != nil else { return }
                        switch event {
                        case .session(let s): self.threads[.claude]?.session = s
                        case .text(let piece): self.append(piece, .claude, id)
                        case .tool(let name): self.threads[.claude]?.activity = ClaudeRunner.label(name)
                        case .done(let error, let denied):
                            if let error { self.fail(error, .claude, id) }
                            else if denied > 0 { self.append("\n\nI needed your permission for \(denied == 1 ? "one step" : "\(denied) steps"). Continue in Claude to allow it.", .claude, id) }
                            self.finish(.claude)
                            Task { await self.loadProjects() }
                        }
                    }
                }
            }
            running[.claude] = { process.terminate() }
        } catch {
            fail(error.localizedDescription, .claude, id)
            finish(.claude)
        }
    }

    private func askBuilder(_ text: String, _ id: UUID) {
        threads[.builder]?.activity = "Handing it over…"
        let app = builderApp
        let task = Task {
            do {
                let json = try await hub.post("/api/mobile/voice/tool", ["name": "shipAppChange", "arguments": ["app": app, "request": text]])
                let output = json["output"] as? [String: Any]
                if let error = output?["error"] as? String { fail(error, .builder, id) }
                else {
                    threads[.builder]?.activity = nil
                    append(output?["macOnline"] as? Bool == false ? "Queued. It starts when the builder is back online."
                                                                  : "On it. You'll get a text when it's coded, before anything is installed.", .builder, id)
                }
            } catch { fail(error.localizedDescription, .builder, id) }
            finish(.builder)
            await loadJobs()
        }
        running[.builder] = { task.cancel() }
    }

    /// Opens a session in the Claude app.
    func openInClaude(_ session: String) {
        guard let tool = ClaudeRunner.tool else { return notch.openClaude() }
        Task {
            // Falls back to just opening the app when the session can't be handed over.
            if await Shell.output(tool, ["--desktop", "--resume", session], in: Shell.home, timeout: 20) == nil { notch.openClaude() }
        }
    }
}

// MARK: Values

struct Title: Identifiable, Equatable {
    let id: String
    let tmdb: Int
    let name: String
    let kind: String
    let stage: String
    let progress: Double
    let poster: URL?

    init?(_ json: [String: Any]) {
        guard let name = json["title"] as? String, let tmdb = (json["tmdbId"] as? NSNumber)?.intValue else { return nil }
        self.name = name
        self.tmdb = tmdb
        kind = json["mediaType"] as? String ?? "movie"
        id = "\(kind)-\(tmdb)-\((json["id"] as? NSNumber)?.intValue ?? 0)"
        stage = json["stage"] as? String ?? ""
        progress = (json["progress"] as? NSNumber)?.doubleValue ?? 0
        poster = (json["posterURL"] as? String).flatMap(URL.init(string:))
    }
    var ready: Bool { stage == "available" }
}

struct PiBox: Identifiable, Equatable {
    struct Service: Identifiable, Equatable { let name: String; let up: Bool; var id: String { name } }
    let id: String
    let name: String
    let temperature: Double?
    let load, memory, disk: Double
    let memoryText, diskText: String
    let uptime: TimeInterval
    let services: [Service]

    init?(_ json: [String: Any]) {
        guard json["available"] as? Bool == true else { return nil }
        func n(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        name = json["name"] as? String ?? "Pi"
        id = json["host"] as? String ?? name
        temperature = (json["temperature"] as? NSNumber)?.doubleValue
        load = min(1, n((json["load"] as? [Any])?.first) / max(1, n(json["cores"])))
        let m = json["memory"] as? [String: Any], d = json["disk"] as? [String: Any]
        memory = n(m?["usedMB"]) / max(1, n(m?["totalMB"]))
        memoryText = String(format: "%.1f of %.0f GB", n(m?["usedMB"]) / 1024, n(m?["totalMB"]) / 1024)
        disk = n(d?["usedGB"]) / max(1, n(d?["totalGB"]))
        diskText = String(format: "%.0f of %.0f GB", n(d?["usedGB"]), n(d?["totalGB"]))
        uptime = n(json["uptimeSeconds"])
        services = (json["services"] as? [[String: Any]] ?? []).map { Service(name: $0["name"] as? String ?? "", up: $0["up"] as? Bool ?? false) }
    }
    var board: String { name.contains("4") ? "Pi4Board" : "Pi5Board" }
}

/// The iPhone's latest fitness snapshot, as it shares it through the hub.
struct Fitness {
    struct Point: Identifiable { let at: Date; let value: Double; var id: Date { at } }
    struct Night: Identifiable { let id: String; let day: Date; let hours: Double; let score: Int? }
    struct Workout: Identifiable { let id: String; let sport: String; let at: Date; let minutes: Int; let meters: Double?; let heart: Int? }

    var asOf: Date?
    var readiness: Int?
    var readinessLevel: String?
    var battery: Int?
    var batterySeries: [Point]
    var heart: [Point]
    var steps: [Point]
    var stepGoal: Int
    var nights: [Night]
    var workouts: [Workout]
    var restingHeart: Int?
    var hrv: Int?
    var vo2: Double?
    var bodyAge: Double?

    /// "Saturday" when the phone hasn't shared anything today, so old numbers don't pass for today's.
    var staleDay: String? {
        guard let day = steps.last?.at, !Calendar.current.isDateInToday(day) else { return nil }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return Date().timeIntervalSince(day) < 6 * 86400 ? day.formatted(.dateTime.weekday(.wide)) : day.formatted(.dateTime.month().day())
    }

    init(_ json: [String: Any]) {
        typealias J = [String: Any]
        func n(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        func at(_ v: Any?) -> Date? { (v as? String).flatMap(ISO8601.date) }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"

        let metrics = json["metrics"] as? J, body = metrics?["bodyBattery"] as? J, ready = metrics?["readiness"] as? J
        asOf = at(json["allDayThrough"])
        readiness = n(ready?["score"]).map { Int($0) }
        readinessLevel = ready?["level"] as? String
        battery = n(body?["current"]).map { Int($0) }
        batterySeries = (body?["series"] as? [J] ?? []).compactMap { p in at(p["at"]).flatMap { a in n(p["value"]).map { Point(at: a, value: $0) } } }.sorted { $0.at < $1.at }
        heart = (json["heartRate"] as? [J] ?? []).compactMap { p in at(p["at"]).flatMap { a in n(p["bpm"]).map { Point(at: a, value: $0) } } }.sorted { $0.at < $1.at }
        let days = json["days"] as? [J] ?? []
        steps = days.prefix(14).compactMap { d in (d["day"] as? String).flatMap(day.date).map { Point(at: $0, value: n(d["steps"]) ?? 0) } }.reversed()
        stepGoal = Int(n(days.first?["stepGoal"]) ?? 0)
        nights = (json["sleep"] as? [J] ?? []).prefix(14).compactMap { s in
            guard let id = s["id"] as? String, let end = at(s["end"]) else { return nil }
            let seconds = ["deepSeconds", "lightSeconds", "remSeconds"].reduce(0) { $0 + (n(s[$1]) ?? 0) }
            return Night(id: id, day: Calendar.current.startOfDay(for: end), hours: seconds / 3600, score: n(s["score"]).map { Int($0) })
        }
        workouts = (json["activities"] as? [J] ?? []).prefix(8).compactMap { a in
            guard let id = a["id"] as? String, let start = at(a["startTime"]) else { return nil }
            return Workout(id: id, sport: a["sport"] as? String ?? "workout", at: start, minutes: Int((n(a["movingSeconds"]) ?? n(a["elapsedSeconds"]) ?? 0) / 60),
                           meters: n(a["distanceMeters"]), heart: n(a["avgHr"]).map { Int($0) })
        }
        restingHeart = (n(days.first?["restingHr"]) ?? n((metrics?["profile"] as? J)?["restingHr"])).map { Int($0) }
        hrv = n((json["hrv"] as? [J])?.first?["lastNightAverage"]).map { Int($0) }
        vo2 = n((metrics?["vo2max"] as? J)?["value"])
        bodyAge = n((((json["insights"] as? J)?["age"] as? J)?["hubAge"] as? J)?["age"])
    }
}
