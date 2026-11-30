import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

// Shared by the app and the WorkoutWidgets extension: the Brick in progress as
// the lock screen and Dynamic Island show it. The time ticks on its own; the
// app only updates it when the Brick starts, changes its end, or ends.

nonisolated struct FocusActivityState: Codable, Hashable, Sendable {
    var startedAt: Date
    /// The mode's timer, or a schedule's end. nil runs until the tag ends it.
    var endsAt: Date?
    /// Set when the Brick has ended: the activity shows how long, then goes.
    var endedAt: Date?
}

#if canImport(ActivityKit) && os(iOS)
nonisolated struct FocusActivityAttributes: ActivityAttributes {
    typealias ContentState = FocusActivityState
    /// "Deep Work".
    var modeName: String
    /// Strict modes can only be ended with the tag.
    var strict: Bool
}
#endif
