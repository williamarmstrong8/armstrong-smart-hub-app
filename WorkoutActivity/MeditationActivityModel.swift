import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

// Shared by the app and the WorkoutWidgets extension: a meditation as the lock
// screen and Dynamic Island show it. The whole session is known when it
// starts, so the countdown and ring tick on their own with no updates; the
// only update is the one that says it's done.

nonisolated struct MeditationActivityState: Codable, Hashable, Sendable {
    /// True once the last breath is done: the activity shows a short summary, then goes.
    var finished: Bool
}

#if canImport(ActivityKit) && os(iOS)
nonisolated struct MeditationActivityAttributes: ActivityAttributes {
    typealias ContentState = MeditationActivityState
    var minutes: Int
    /// "Box 4-4-4-4".
    var pattern: String
    /// The flood colour picked for the session, "#2F5BD3".
    var colorHex: String
    /// When the first breath starts (after "Get ready").
    var startsAt: Date
    /// When the last breath ends.
    var endsAt: Date
}
#endif
