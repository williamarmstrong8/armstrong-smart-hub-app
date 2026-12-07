import Foundation

/// "Hey Jarvis" on the iPhone. The Pi writes the same voice session the wall gets; the phone
/// then adds what only it can do, because it holds all of William's data:
///
/// - read-only SQL over the phone's database, the finance summary, transaction search and a
///   wider calendar search (the chat agent's own tools, see LocalAgent);
/// - the Pi's device tools the wall doesn't have (devices, automations, the TV, Jellyfin);
/// - openScreen and logDrinks, which the app runs itself (PhoneJarvis.localTool).
///
/// The wall's iPad-only tools (the wake-up alarm, bedtime) come off the phone's list.
nonisolated enum PhoneVoiceTools {
    /// Voice tools only the wall iPad can run: its alarm lives in AlarmKit there.
    static let wallOnly: Set<String> = ["bedtime", "setWakeAlarm", "showWakeAlarm", "cancelWakeAlarm"]

    /// The chat agent's local tools the voice gets (the schema goes into the instructions instead of describeSchema).
    static let dataTools = ["queryDatabase", "getFinanceSummary", "searchTransactions", "getCalendarEvents"]

    /// Pi device tools left out: each repeats a voice tool (setLights, findTitle), or would
    /// download without the poster and a yes.
    static let skippedDevice: Set<String> = ["setLight", "searchMedia", "requestMedia", "loadSkill"]

    /// Run by the app on the main actor (PhoneJarvis), not here.
    static let appTools: [String: Any] = [
        "openScreen": [
            "description": "Open a tab of the Armstrong Hub app on the phone. home has the calendar, to-dos and the house; finance has money; fitness has sleep, readiness, workouts, drinks and the diet log; brick is phone blocking (Focus); reflection is journaling and check-ins.",
            "parameters": [
                "type": "object", "required": ["screen"],
                "properties": ["screen": ["type": "string", "enum": ["home", "finance", "fitness", "brick", "reflection"]]],
            ],
        ],
        "logDrinks": [
            "description": "Log drinks he just had (or had tonight) in the phone's drinks log. One call per kind.",
            "parameters": [
                "type": "object", "required": ["kind"],
                "properties": [
                    "kind": ["type": "string", "enum": ["beer", "wine", "liquor"], "description": "liquor covers cocktails and shots"],
                    "count": ["type": "integer", "minimum": 1, "maximum": 10, "default": 1],
                ],
            ],
        ],
    ]

    // MARK: Session

    /// The Pi's session config, made into the phone's.
    static func augment(_ config: [String: Any], template: URLRequest) async -> [String: Any] {
        var config = config
        var tools = (config["tools"] as? [[String: Any]] ?? []).filter { !wallOnly.contains($0["name"] as? String ?? "") }
        var names = Set(tools.compactMap { $0["name"] as? String })
        func add(_ name: String, _ def: Any?) {
            guard let def = def as? [String: Any], !names.contains(name) else { return }
            names.insert(name)
            tools.append(["type": "function", "name": name, "description": def["description"] ?? "",
                          "parameters": def["parameters"] ?? ["type": "object", "properties": [String: Any]()]])
        }
        for name in dataTools { add(name, LocalAgent.localTools[name]) }
        for (name, def) in appTools { add(name, def) }
        let device = await LocalAgent.deviceTools(template)
        for (name, def) in device.tools.sorted(by: { $0.key < $1.key }) where !skippedDevice.contains(name) { add(name, def) }
        config["tools"] = tools

        config["instructions"] = phoneInstructions(config["instructions"] as? String ?? "")

        if var options = config["providerOptions"] as? [String: Any], var gateway = options["gateway"] as? [String: Any] {
            gateway["tags"] = ["voice", "iphone"]
            options["gateway"] = gateway
            config["providerOptions"] = options
        }
        return config
    }

    static func phoneInstructions(_ pi: String) -> String {
        let text = pi
            .replacingOccurrences(of: "running on a wall-mounted iPad. You speak; the iPad shows a card for whatever you call.",
                                  with: "running on his iPhone. You speak; a panel drops down from the top of the phone with a card for whatever you call.")
            .replacingOccurrences(of: "the alarm is only known on the iPad", with: "the alarm is only known on the wall iPad")
        return text + """


        On the iPhone (this overrides anything above about the wall):
        - You're on William's iPhone, and it holds all of his own data: money and every transaction, his Garmin watch (sleep, stages, HRV, resting heart rate, readiness, body battery, steps, heart rate by the minute), workouts and sets, habits, check-ins, drinks, his low-FODMAP diet log with symptoms, the food in his kitchen, and to-dos. You can answer anything about it, and still control the house.
        - Quick questions a show tool answers (today's calendar, readiness, a balance, the weather, habits, to-dos) → that show tool, so its card appears.
        - Anything deeper → queryDatabase: trends, comparisons, totals ("how much did I spend on food in October"), averages, records, "when did I last…", "do I sleep worse after drinking". Write the SQL silently; call it again to fix an error or to dig further. Then answer in one or two spoken sentences with the number that matters, and how much data it rests on if it's thin. Never read SQL, tables or long lists aloud.
        - getFinanceSummary and searchTransactions have spending categories applied; getCalendarEvents searches further ahead or back than showCalendar, or by words.
        - The house beyond the lights: listDevices and setDevicePower; automations (listAutomations, runAutomation, setAutomationEnabled; ask before creating, changing or deleting one); the TV (pressTvButton); Jellyfin (getMediaStatus, listDownloads, playMedia). Downloads still go through findTitle and a yes.
        - "Open my finances", "show me fitness", "take me to Brick" → openScreen, then say nothing.
        - "I had two beers", "log a glass of wine" → logDrinks, then say tonight's total in a few words.
        - Bedtime, the wake-up alarm and the record player belong to the wall iPad: if asked here, say to ask the wall.

        Database (SQLite, read-only; the phone's own data):
        \(schema())
        \(LocalAgent.dataNotes)
        """
    }

    // MARK: Tools

    /// The phone's answer to a voice tool call, or nil when the tool isn't one of the phone's.
    static func run(_ name: String, _ args: [String: Any], template: URLRequest) async -> [String: Any]? {
        if dataTools.contains(name) { return ["output": object(await LocalAgent.runLocal(name, args))] }
        guard !skippedDevice.contains(name), !wallOnly.contains(name),
              await LocalAgent.deviceTools(template).tools[name] != nil else { return nil }
        return ["output": object(await LocalAgent.runDevice(name, args, template))]
    }

    static func object(_ value: Any) -> [String: Any] { value as? [String: Any] ?? ["result": value] }

    // MARK: Schema

    /// The table list counts every table's rows, so it's kept for a while: sessions are minted every few minutes.
    final class SchemaCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (at: Date, text: String)?
        func get() -> String? { lock.withLock { entry.flatMap { Date().timeIntervalSince($0.at) < 1800 ? $0.text : nil } } }
        func put(_ text: String) { lock.withLock { entry = (Date(), text) } }
    }
    static let schemaCache = SchemaCache()

    static func schema() -> String {
        if let hit = schemaCache.get() { return hit }
        let text = ReadOnly.schema()
        schemaCache.put(text)
        return text
    }
}
