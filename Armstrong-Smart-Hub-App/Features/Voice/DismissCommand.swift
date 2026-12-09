import Foundation

/// "Close that", "cancel", "never mind": the wall closes what's in front, with no model and no
/// answer. Jarvis's own card goes first; with none up, the record player, then a popup.
/// "Close the player" stays with MusicCommand; "dismiss the popup" names the popup.
nonisolated enum DismissCommand: Equatable, Sendable {
    /// Whatever is in front.
    case top
    case popup

    static func parse(_ transcript: String) -> DismissCommand? {
        var t = transcript.lowercased()
            .replacingOccurrences(of: "[^a-z ]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        for lead in ["hey jarvis ", "jarvis ", "okay ", "ok ", "oh ", "um ", "uh ", "no ", "please ", "can you ", "could you "] where t.hasPrefix(lead) {
            t.removeFirst(lead.count)
        }
        for tail in [" please", " jarvis", " thanks", " thank you"] where t.hasSuffix(tail) {
            t.removeLast(tail.count)
        }
        t = t.trimmingCharacters(in: .whitespaces)

        func any(_ patterns: [String]) -> Bool {
            patterns.contains { t.range(of: "^(\($0))$", options: .regularExpression) != nil }
        }
        let thing = "(it|that|this|that one|this one|that thing|this thing)"
        if any(["(close|dismiss|hide|clear|get rid of|x out|swipe away)( the| that| this)? (popup|pop up|notification|alert|banner|reminder)"]) {
            return .popup
        }
        if any(["cancel( \(thing))?", "never ?mind", "nevermind", "forget it", "forget about it", "close", "close \(thing)",
                "close (the )?(card|screen|window)", "dismiss( \(thing))?", "go away", "get rid of \(thing)", "hide \(thing)",
                "that s (all|it)", "that will be all", "that ll be all", "nothing", "no thanks", "all good", "i m good",
                "stop", "stop talking", "shut up", "exit", "clear (the )?screen"]) {
            return .top
        }
        return nil
    }
}
