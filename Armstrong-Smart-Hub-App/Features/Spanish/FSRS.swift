import Foundation

/// The Free Spaced Repetition Scheduler (FSRS-5), the scheduler Anki uses: it models each card's
/// memory as a stability (days until recall drops to 90%) and a difficulty (1-10), and schedules
/// the next review for when you're about to forget it.
/// Formulas and default weights from github.com/open-spaced-repetition (MIT).
nonisolated enum FSRS {
    nonisolated enum Rating: Int, CaseIterable, Sendable {
        case again = 1, hard, good, easy

        var label: String {
            switch self {
            case .again: "Again"
            case .hard: "Hard"
            case .good: "Good"
            case .easy: "Easy"
            }
        }
    }

    /// new = never seen; learning = seen today and not yet remembered; review = remembered;
    /// relearning = forgotten after it had been remembered.
    nonisolated enum State: Int, Sendable { case new = 0, learning, review, relearning }

    nonisolated struct Memory: Sendable, Equatable {
        var stability: Double
        var difficulty: Double
    }

    /// FSRS-5's trained defaults.
    static let w: [Double] = [
        0.40255, 1.18385, 3.173, 15.69105, 7.1949, 0.5345, 1.4604, 0.0046, 1.54575, 0.1192,
        1.01925, 1.9395, 0.11, 0.29605, 2.2698, 0.2315, 2.9898, 0.51655, 0.6621,
    ]
    static let decay = -0.5
    static let factor = 19.0 / 81.0
    /// The recall chance a review is scheduled for.
    static let desiredRetention = 0.9
    static let maxInterval = 36_500.0

    /// The chance of recalling a card `elapsed` days after its last review.
    static func retrievability(elapsed: Double, stability: Double) -> Double {
        pow(1 + factor * max(elapsed, 0) / max(stability, 0.01), decay)
    }

    /// Days until recall falls to the desired retention.
    static func interval(stability: Double) -> Double {
        let days = stability / factor * (pow(desiredRetention, 1 / decay) - 1)
        return min(max(days, 1), maxInterval)
    }

    private static func clampD(_ d: Double) -> Double { min(max(d, 1), 10) }

    private static func initialDifficulty(_ r: Rating) -> Double {
        clampD(w[4] - exp(w[5] * Double(r.rawValue - 1)) + 1)
    }

    /// The memory after a grade. `memory` is nil for a card never graded; `elapsed` is days since
    /// its last review.
    static func next(_ memory: Memory?, rating: Rating, elapsed: Double) -> Memory {
        guard let m = memory else {
            return Memory(stability: w[rating.rawValue - 1], difficulty: initialDifficulty(rating))
        }
        let g = Double(rating.rawValue)

        // Difficulty: moves against the grade, damped near 10, and drifts back toward the
        // difficulty of a fresh "Easy".
        let delta = -w[6] * (g - 3)
        let damped = m.difficulty + delta * (10 - m.difficulty) / 9
        let difficulty = clampD(w[7] * initialDifficulty(.easy) + (1 - w[7]) * damped)

        let stability: Double
        if elapsed < 1 {
            // Seen again the same day.
            stability = m.stability * exp(w[17] * (g - 3 + w[18]))
        } else {
            let r = retrievability(elapsed: elapsed, stability: m.stability)
            if rating == .again {
                let forgot = w[11] * pow(m.difficulty, -w[12]) * (pow(m.stability + 1, w[13]) - 1) * exp(w[14] * (1 - r))
                stability = min(forgot, m.stability)
            } else {
                let hard = rating == .hard ? w[15] : 1
                let easy = rating == .easy ? w[16] : 1
                stability = m.stability * (exp(w[8]) * (11 - m.difficulty) * pow(m.stability, -w[9])
                    * (exp(w[10] * (1 - r)) - 1) * hard * easy + 1)
            }
        }
        return Memory(stability: max(stability, 0.01), difficulty: difficulty)
    }

    /// When a graded card comes back. "Again" (and a still-shaky "Hard" on a new card) brings it
    /// back in this session, a few minutes on; anything else waits whole days.
    static func due(after rating: Rating, state: State, memory: Memory, now: Date) -> (Date, State) {
        switch rating {
        case .again:
            return (now.addingTimeInterval(60), state == .new || state == .learning ? .learning : .relearning)
        case .hard where state == .new || state == .learning:
            return (now.addingTimeInterval(5 * 60), .learning)
        default:
            let days = interval(stability: memory.stability).rounded()
            // Due at 4 am local time that day, so a card is ready for the morning, not mid-afternoon.
            let cal = Calendar.current
            let target = cal.date(byAdding: .day, value: Int(days), to: now) ?? now
            let morning = cal.date(bySettingHour: 4, minute: 0, second: 0, of: target) ?? target
            return (morning, .review)
        }
    }

    /// "10 min", "3 days", "2 mo": what a grade button would schedule, shown under it.
    static func preview(_ memory: Memory?, state: State, rating: Rating, elapsed: Double, now: Date = Date()) -> String {
        let m = next(memory, rating: rating, elapsed: elapsed)
        let (when, _) = due(after: rating, state: state, memory: m, now: now)
        let seconds = when.timeIntervalSince(now)
        if seconds < 3600 { return "\(max(Int(seconds / 60), 1)) min" }
        let days = Int((seconds / 86_400).rounded())
        if days < 1 { return "today" }
        if days < 31 { return days == 1 ? "1 day" : "\(days) days" }
        if days < 365 { return "\(days / 30) mo" }
        return String(format: "%.1f yr", Double(days) / 365)
    }
}
