#if os(iOS)
import ActivityKit
import Foundation

/// Starts and ends the meditation's Live Activity. The session's whole length
/// is known at the start, so nothing is sent in between: the countdown and
/// ring run on their own.
@MainActor
final class MeditationActivityController {
    static let shared = MeditationActivityController()

    private var activity: Activity<MeditationActivityAttributes>?

    private init() {}

    func start(minutes: Int, pattern: String, colorHex: String, startsAt: Date, endsAt: Date) {
        endRunning()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = MeditationActivityAttributes(minutes: minutes, pattern: pattern, colorHex: colorHex,
                                                      startsAt: startsAt, endsAt: endsAt)
        // Stale at the end, so it reads "Session over" even if the app was closed partway.
        let content = ActivityContent(state: MeditationActivityState(finished: false), staleDate: endsAt)
        activity = try? Activity.request(attributes: attributes, content: content)
    }

    /// The last breath is done: a short "Well done", then it goes.
    func finish() {
        let content = ActivityContent(state: MeditationActivityState(finished: true), staleDate: nil)
        for running in Activity<MeditationActivityAttributes>.activities {
            Task { await running.end(content, dismissalPolicy: .after(.now.addingTimeInterval(10 * 60))) }
        }
        activity = nil
    }

    /// Closed early: gone at once. A finished session's summary is left alone.
    func cancel() {
        endRunning()
    }

    private func endRunning() {
        activity = nil
        for running in Activity<MeditationActivityAttributes>.activities where running.activityState == .active || running.activityState == .stale {
            Task { await running.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
#endif
