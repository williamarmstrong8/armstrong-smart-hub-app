import Foundation

/// Plain light commands the iPad handles itself, with no model and no spoken answer:
/// "turn my lights off", "dim the lights", "turn off main room". With no room named, "lights"
/// is William's room lamp; "main room" is the Copper Lights and the living room lamp together.
nonisolated struct LightCommand: Equatable, Sendable {
    enum Action: Equatable, Sendable { case off, on, down, up }
    enum Room: Equatable, Sendable { case williams, main }
    let action: Action
    let room: Room

    static func parse(_ transcript: String) -> LightCommand? {
        var t = transcript.lowercased()
            .replacingOccurrences(of: "[^a-z0-9 ]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        for lead in ["hey jarvis ", "jarvis ", "okay ", "ok ", "please ", "can you ", "could you "] where t.hasPrefix(lead) {
            t.removeFirst(lead.count)
        }
        for tail in [" please", " jarvis", " thanks", " thank you"] where t.hasSuffix(tail) {
            t.removeLast(tail.count)
        }
        t = t.trimmingCharacters(in: .whitespaces)

        let bit = "( (a )?(bit|little|little bit|touch|notch|some))?"
        let rooms: [(Room, String)] = [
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
        return nil
    }
}
