#if os(iOS)
import ActivityKit
import Foundation

/// Starts, updates and ends the Brick's Live Activity, from the same checks
/// that keep the Brick widget current. Only the app can start one, so a Brick
/// a schedule starts while the app is closed shows up the next time it opens.
@MainActor
final class FocusActivityController {
    static let shared = FocusActivityController()

    private var last: (name: String, state: FocusActivityState)?

    private init() {}

    func sync(_ store: BrickStore) {
        guard store.isBlocking, let session = store.current else {
            end()
            return
        }
        let name = store.blockingProfile?.name ?? session.profileName
        let state = FocusActivityState(startedAt: session.start, endsAt: store.endsAt)
        if let last, last.name == name, last.state == state,
           Activity<FocusActivityAttributes>.activities.contains(where: { $0.activityState == .active }) { return }

        // Stale when the timer runs out, so it reads as over even before the app catches up.
        let content = ActivityContent(state: state, staleDate: state.endsAt)
        if let running = Activity<FocusActivityAttributes>.activities.first(where: { $0.activityState == .active }),
           running.attributes.modeName == name {
            Task { await running.update(content) }
        } else {
            endRunning(summary: nil)
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            let attributes = FocusActivityAttributes(modeName: name, strict: store.blockingProfile?.strict ?? true)
            _ = try? Activity.request(attributes: attributes, content: content)
        }
        last = (name, state)
    }

    /// Unbricked: how long it ran, for 10 minutes, then gone.
    private func end() {
        guard let last else {
            // After a relaunch: anything left over from before is out of date.
            endRunning(summary: nil)
            return
        }
        var state = last.state
        state.endedAt = min(Date.now, state.endsAt ?? Date.now)
        self.last = nil
        endRunning(summary: state)
    }

    private func endRunning(summary state: FocusActivityState?) {
        let content = state.map { ActivityContent(state: $0, staleDate: nil) }
        let policy: ActivityUIDismissalPolicy = state == nil ? .immediate : .after(.now.addingTimeInterval(10 * 60))
        for running in Activity<FocusActivityAttributes>.activities where running.activityState == .active || running.activityState == .stale {
            Task { await running.end(content, dismissalPolicy: policy) }
        }
    }
}
#endif
