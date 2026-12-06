import Foundation

/// Plain music commands the iPad handles itself, with no model and no spoken answer:
/// "pause", "resume", "skip", "go back", "turn it up/down", "volume to 30". Anything else,
/// including "play <something>", is left to Jarvis.
nonisolated enum MusicCommand: Equatable, Sendable {
    case pause, play, next, previous
    case volumeUp, volumeDown
    case volume(Int)

    static func parse(_ transcript: String) -> MusicCommand? {
        var t = transcript.lowercased()
            .replacingOccurrences(of: "%", with: " percent")
            .replacingOccurrences(of: "[^a-z0-9 ]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // Politeness and the wake word don't change what's meant.
        for lead in ["hey jarvis ", "jarvis ", "okay ", "ok ", "please ", "can you ", "could you "] where t.hasPrefix(lead) {
            t.removeFirst(lead.count)
        }
        for tail in [" please", " jarvis", " thanks", " thank you"] where t.hasSuffix(tail) {
            t.removeLast(tail.count)
        }
        t = t.trimmingCharacters(in: .whitespaces)

        func any(_ patterns: [String]) -> Bool {
            patterns.contains { t.range(of: "^(\($0))$", options: .regularExpression) != nil }
        }
        let music = "(the |this |that )?(music|song|track|it|this|that)"
        let bit = "( (a )?(bit|little|little bit|touch|notch|some))?"

        if any(["pause", "pause \(music)", "stop \(music)", "stop playing", "hold on pause"]) { return .pause }
        if any(["play", "resume", "unpause", "keep playing", "play \(music)", "resume \(music)", "unpause \(music)", "start \(music)( again)?"]) { return .play }
        if any(["next", "skip", "next (song|track|one)", "skip \(music)", "skip (song|track)", "play the next (song|track|one)"]) { return .next }
        if any(["previous", "go back", "back", "previous (song|track|one)", "last (song|track)", "play the (last|previous) (song|track|one)", "go back a (song|track)"]) { return .previous }

        // "volume to 30", "set the music to 30 percent", "music 40"
        if let m = t.range(of: "^(set )?(the )?(music|volume|music volume)( volume)?( to| at)? ([0-9]{1,3})( percent)?$", options: .regularExpression) {
            let digits = t[m].split(separator: " ").compactMap { Int($0) }.last
            if let n = digits { return .volume(min(max(n, 0), 100)) }
        }
        if any(["turn \(music) up\(bit)", "turn up \(music)\(bit)", "turn (the )?volume up\(bit)", "turn up the volume\(bit)", "volume up\(bit)", "louder", "(a )?(bit|little) louder", "crank it( up)?", "up"]) { return .volumeUp }
        if any(["turn \(music) down\(bit)", "turn down \(music)\(bit)", "turn (the )?volume down\(bit)", "turn down the volume\(bit)", "volume down\(bit)", "quieter", "softer", "(a )?(bit|little) (quieter|softer)", "lower \(music)", "down"]) { return .volumeDown }
        return nil
    }
}
