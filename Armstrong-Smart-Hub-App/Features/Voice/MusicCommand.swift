import Foundation

/// Plain music commands the iPad handles itself, with no model and no spoken answer:
/// "pause", "resume", "skip", "go back", "turn it up/down", "volume to 30", and "open the
/// record player" / "close the player" for the wall's full-screen player. Anything else,
/// including "play <something>", is left to Jarvis.
nonisolated enum MusicCommand: Equatable, Sendable {
    case pause, play, next, previous
    case volumeUp, volumeDown
    case volume(Int)
    case showPlayer, hidePlayer
    /// "Start the record player": the player, and the music too if it's stopped.
    case startPlayer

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
        // Filler on the end doesn't change it either ("start the record player as well").
        for _ in 0..<2 {
            for tail in [" please", " jarvis", " thanks", " thank you", " as well", " too", " now", " for me", " right now"] where t.hasSuffix(tail) {
                t.removeLast(tail.count)
            }
        }
        t = t.trimmingCharacters(in: .whitespaces)
        for lead in ["and ", "also ", "now "] where t.hasPrefix(lead) {
            t.removeFirst(lead.count)
        }

        func any(_ patterns: [String]) -> Bool {
            patterns.contains { t.range(of: "^(\($0))$", options: .regularExpression) != nil }
        }
        let music = "(the |this |that )?(music|song|track|it|this|that)"
        let bit = "( (a )?(bit|little|little bit|touch|notch|some))?"

        // The full-screen player: "open the music player", "show the record player", "bring up
        // spotify", "now playing", "show me the album". Checked first so "start the record player"
        // isn't taken as "play".
        // None of the openers is "start" or "put on", so "start the music" stays play.
        let surface = "(music|record|vinyl|turntable|jukebox|spotify|now playing|what s (playing|on)|album|player|song)"
        let opener = "(open|show|show me|bring up|pull up|put up|launch|go to|switch to|display|full ?screen)"
        let closer = "(close|hide|exit|dismiss|get rid of|put away|minimi[sz]e|back out of)"
        // "Start", "turn on", "fire up", "put on" the record player: open it, and play if it's stopped.
        if any(["(start|turn on|fire up|spin up|put on|crank up|get)( up)?( the| my| a)? (record player|turntable|jukebox|vinyl( player)?|record)( up| going| on)?",
                "(start|turn on|fire up)( the| my)? (music|record) player( up| going)?"]) { return .startPlayer }
        if any(["\(opener)( up)?( the| my| a)? .*\(surface).*",
                "(the )?(record|music) player", "now playing", "album (art|view|mode)"]) { return .showPlayer }
        if any(["\(closer)( the| my)? .*(player|view|screen|mode|album|now playing|spotify|record|vinyl|music|turntable|jukebox).*",
                "close( it| that| this)?", "exit", "go home", "(go )?back to (the )?(wall|dashboard|home( screen)?)",
                "show (me )?(the )?(wall|dashboard|home( screen)?)"]) { return .hidePlayer }

        if any(["pause", "pause \(music)", "stop \(music)", "stop playing", "hold on pause"]) { return .pause }
        if any(["play", "resume", "unpause", "keep playing", "play \(music)", "resume \(music)", "unpause \(music)", "start \(music)( again)?"]) { return .play }
        if any(["next", "skip", "next (song|track|one)", "skip \(music)", "skip (song|track)", "play the next (song|track|one)"]) { return .next }
        if any(["previous", "go back", "back", "previous (song|track|one)", "last (song|track)", "play the (last|previous) (song|track|one)", "go back a (song|track)"]) { return .previous }

        // "volume to 30", "set the music to 30 percent", "music 40"
        if let m = t.range(of: "^(set )?(the )?(music|volume|music volume)( volume)?( to| at)? ([0-9]{1,3})( percent)?$", options: .regularExpression) {
            let digits = t[m].split(separator: " ").compactMap { Int($0) }.last
            if let n = digits { return .volume(min(max(n, 0), 100)) }
        }
        if any(["turn \(music) up\(bit)", "turn up \(music)\(bit)", "turn (the )?volume up\(bit)", "turn up the volume\(bit)", "volume up\(bit)", "louder", "(a )?(bit|little) louder", "crank it( up)?", "up", "turn up", "turn it up( loud(er)?)?", "louder please", "pump it up", "(make it|make the music) louder"]) { return .volumeUp }
        if any(["turn \(music) down\(bit)", "turn down \(music)\(bit)", "turn (the )?volume down\(bit)", "turn down the volume\(bit)", "volume down\(bit)", "quieter", "softer", "(a )?(bit|little) (quieter|softer)", "lower \(music)", "down", "turn down", "(make it|make the music) quieter"]) { return .volumeDown }
        return nil
    }
}
