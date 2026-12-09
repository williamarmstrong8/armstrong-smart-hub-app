import Foundation

/// Plain light commands the iPad handles itself, with no model and no spoken answer:
/// "turn my lights off", "dim the lights", "lamp to 40 percent", "make my lights red",
/// "warm white", "turn off main room". With no room named, "lights" is William's room lamp;
/// "main room" is the Copper Lights and the living room lamp together.
nonisolated struct LightCommand: Equatable, Sendable {
    enum Action: Equatable, Sendable { case off, on, down, up, level(Int), color([Int]), kelvin(Int) }
    enum Room: Equatable, Sendable { case williams, main, all }
    let action: Action
    let room: Room

    static func parse(_ transcript: String) -> LightCommand? {
        var t = transcript.lowercased()
            .replacingOccurrences(of: "%", with: " percent")
            .replacingOccurrences(of: "[^a-z0-9 ]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        for lead in ["hey jarvis ", "jarvis ", "okay ", "ok ", "please ", "can you ", "could you "] where t.hasPrefix(lead) {
            t.removeFirst(lead.count)
        }
        // Filler at either end doesn't change the command ("and turn the main room lights on now").
        for _ in 0..<2 {
            for tail in [" please", " jarvis", " thanks", " thank you", " now", " right now", " for me", " as well", " too", " again"] where t.hasSuffix(tail) {
                t.removeLast(tail.count)
            }
        }
        t = t.trimmingCharacters(in: .whitespaces)
        for lead in ["and ", "also ", "now ", "go ahead and ", "jarvis "] where t.hasPrefix(lead) {
            t.removeFirst(lead.count)
        }
        // "Turn the lights off in the main room" is "turn main room lights off".
        for phrase in [" in the main room", " in main room"] where t.contains(phrase) {
            t = t.replacingOccurrences(of: phrase, with: "")
            t = t.replacingOccurrences(of: "\\b(the |my )?(lights?|lamps?)\\b", with: "main room lights", options: .regularExpression)
        }

        let bit = "( (a )?(bit|little|little bit|touch|notch|some))?"
        let rooms: [(Room, String)] = [
            (.all, "(all (of )?(the |my )?lights?|every light|all lights?)( in the (house|apartment))?"),
            (.main, "(the |my )?main room( lights?| lamps?)?"),
            (.williams, "(my |the |william s |williams )?(room )?(lights?|lamp)"),
        ]
        let verbs: [(Action, [String])] = [
            (.off, ["turn off S", "switch off S", "turn S off", "switch S off", "S off", "kill S", "shut off S", "shut S off"]),
            (.on, ["turn on S", "switch on S", "turn S on", "switch S on", "S on"]),
            (.down, ["turn down S\(bit)", "turn S down\(bit)", "dim S\(bit)", "lower S\(bit)", "S down\(bit)", "make S dimmer", "S dimmer"]),
            (.up, ["turn up S\(bit)", "turn S up\(bit)", "brighten S\(bit)", "raise S\(bit)", "S up\(bit)", "make S brighter", "S brighter"]),
        ]
        for (room, subject) in rooms {
            for (action, forms) in verbs {
                for form in forms {
                    let pattern = "^" + form.replacingOccurrences(of: "S", with: "(\(subject))") + "$"
                    if t.range(of: pattern, options: .regularExpression) != nil { return LightCommand(action: action, room: room) }
                }
            }
        }
        if t == "lights out" { return LightCommand(action: .off, room: .williams) }

        // A level, a color or a white: "lamp to 40 percent", "make my lights red", "change the
        // color to blue", "warm white". With no light named at all, it's William's room lamp.
        let shades = Self.colors.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        let whites = Self.whites.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        let set = "(set|turn|put|make|change|switch)"
        for (room, subject) in rooms {
            let s = "(\(subject))"
            if let n = capture(t, "^(\(set) )?\(s) (to |at )?([0-9]{1,3})(?: percent)?$"), let pct = Int(n) {
                return LightCommand(action: .level(min(max(pct, 1), 100)), room: room)
            }
            for (pattern, table) in [(shades, Self.colors.mapValues { Action.color($0) }), (whites, Self.whites.mapValues { Action.kelvin($0) })] {
                let forms = ["^\(set) \(s) (to |into )?(\(pattern))$", "^\(s) (to )?(\(pattern))$",
                             "^(change|set|switch) (the )?colou?r of \(s) to (\(pattern))$"]
                for f in forms {
                    if let word = capture(t, f), let action = table[word] { return LightCommand(action: action, room: room) }
                }
            }
        }
        for (pattern, table) in [(shades, Self.colors.mapValues { Action.color($0) }), (whites, Self.whites.mapValues { Action.kelvin($0) })] {
            // Never a bare "red": mid-conversation that's usually an answer, not a command.
            for f in ["^(change|set|switch|make) (the )?(light |lamp )?colou?r( to)? (\(pattern))$", "^(\(pattern))(?: light| lights| lamp)$"] {
                if let word = capture(t, f), let action = table[word] { return LightCommand(action: action, room: .williams) }
            }
            if pattern == shades, let word = capture(t, "^(make|turn) (it|them) (\(pattern))$"), let action = table[word] {
                return LightCommand(action: action, room: .williams)
            }
        }
        return nil
    }

    /// The last capture group of `pattern` in `text`, or nil if it doesn't match.
    private static func capture(_ text: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        for i in stride(from: m.numberOfRanges - 1, through: 1, by: -1) {
            if let r = Range(m.range(at: i), in: text) { return String(text[r]) }
        }
        return nil
    }

    static let colors: [String: [Int]] = [
        "red": [255, 0, 0], "orange": [255, 120, 0], "amber": [255, 150, 30], "yellow": [255, 210, 0],
        "green": [0, 255, 60], "teal": [0, 200, 170], "cyan": [0, 220, 255], "light blue": [100, 180, 255],
        "blue": [0, 60, 255], "purple": [140, 0, 255], "violet": [160, 60, 255], "lavender": [190, 150, 255],
        "magenta": [255, 0, 200], "pink": [255, 80, 160], "hot pink": [255, 20, 140],
    ]
    static let whites: [String: Int] = [
        "warm": 2700, "warm white": 2700, "warmer": 2400, "soft white": 2700, "white": 4000,
        "neutral": 4000, "neutral white": 4000, "cool": 5500, "cool white": 5500, "cooler": 5500,
        "daylight": 6500, "bright white": 6500,
    ]
}
