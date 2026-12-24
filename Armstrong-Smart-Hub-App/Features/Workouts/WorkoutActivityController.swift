import Foundation

/// What the lock screen and widget show, built from the workout in progress,
/// and what their buttons do.
extension WorkoutStore {
    /// The next set to do. It follows the exercise last worked on, so doing them out of order (or
    /// swapping to a free machine) doesn't point back at one that was passed over; supersets alternate.
    var nextSet: (exercise: DraftExercise, set: DraftSet)? {
        guard let exercises = active?.exercises else { return nil }
        // A timed set counting down is the one being done.
        if let timer = setTimer, let running = pendingSet(timer.set) { return running }
        var order = exercises
        let lastDone = exercises.indices
            .compactMap { i -> (index: Int, at: Date)? in exercises[i].sets.compactMap(\.completedAt).max().map { (index: i, at: $0) } }
            .max { $0.at < $1.at }?.index
        if let lastDone {
            let current = exercises[lastDone]
            let after = Array(exercises[(lastDone + 1)...]), before = Array(exercises[..<lastDone])
            if let group = current.superset {
                let partners = (after + before).filter { $0.superset == group }
                order = partners + [current] + after + before
            } else {
                order = [current] + after + before
            }
        }
        for exercise in order {
            if let set = exercise.sets.first(where: { $0.completedAt == nil }) { return (exercise, set) }
        }
        return nil
    }

    /// The watch's last reading in this workout, if it's from the last 15 seconds.
    var recentBpm: Int? {
        guard let workout = active, let last = workout.heartRate.last, last.count == 2,
              Date.now.timeIntervalSince(workout.startedAt.addingTimeInterval(last[0])) < 15 else { return nil }
        return Int(last[1])
    }

    var activityState: WorkoutActivityState? {
        guard let workout = active else { return nil }
        let unit = workout.unit
        var state = WorkoutActivityState(exerciseName: nil, setLabel: "", target: "", isTimed: false,
                                         restEndsAt: nil, restTotal: restTotal,
                                         repsDone: workout.repProgress.done, repsTotal: workout.repProgress.total,
                                         volume: WorkoutFormat.volume(workout.volumeKg, unit: unit),
                                         setsDone: workout.completedSets.count, bpm: recentBpm)
        state.title = workout.name
        state.setsTotal = workout.exercises.reduce(0) { $0 + $1.sets.count }
        state.exerciseCount = workout.exercises.count
        if let end = restEndsAt, end > .now { state.restEndsAt = end }
        guard let (exercise, set) = nextSet else { return state }
        state.exerciseName = exercise.name
        state.isTimed = exercise.isDuration
        state.setId = set.id
        state.exerciseNumber = workout.exercises.firstIndex { $0.id == exercise.id }.map { $0 + 1 }
        if let timer = setTimer, timer.set == set.id {
            state.timerEndsAt = timer.endsAt
            state.timerTotal = timer.total
        }
        // A circuit being walked through times its own moves.
        state.canStartTimer = exercise.isDuration && (player == nil || player?.run != exercise.circuit?.run)
        if set.kind == .warmup {
            state.setLabel = "Warm-up set"
        } else {
            let working = exercise.sets.filter { $0.kind != .warmup }
            let index = (working.firstIndex { $0.id == set.id } ?? 0) + 1
            state.setLabel = "Set \(index) of \(working.count)"
        }
        let reps = set.repsText.isEmpty ? set.repsHint : set.repsText
        if exercise.isDuration {
            state.target = WorkoutFormat.timer(reps)
        } else {
            let weight = set.weightText.isEmpty ? set.weightHint : set.weightText
            switch (WorkoutFormat.number(weight), reps.isEmpty) {
            case let (w?, false) where w > 0: state.target = "\(weight) \(unit.rawValue) × \(reps)"
            case (_, false): state.target = "\(reps) reps"
            case let (w?, true) where w > 0: state.target = "\(weight) \(unit.rawValue)"
            default: state.target = ""
            }
        }
        return state
    }

    /// A button on the lock screen, Dynamic Island or widget.
    func handle(_ action: WorkoutAction) {
        switch action {
        case .completeSet(let id):
            // Already checked off: a second tap on a card that hadn't caught up yet.
            guard let (exercise, set) = pendingSet(id) else { return }
            if let timer = setTimer, timer.set == set.id, timer.endsAt <= .now {
                finishSetTimer(liveHr: recentBpm)
            } else {
                toggle(exercise.id, set.id, liveHr: recentBpm)
            }
        case .toggleTimer(let id):
            guard let (exercise, set) = pendingSet(id), exercise.isDuration else { return }
            toggleSetTimer(exercise.id, set.id)
        case .adjustRest(let seconds):
            adjustRest(by: TimeInterval(seconds))
        case .skipRest:
            skipRest()
        }
    }

    /// The set a button was showing, if it's still to do; the next one when the button didn't say.
    private func pendingSet(_ id: UUID?) -> (exercise: DraftExercise, set: DraftSet)? {
        guard let id else { return nextSet }
        for exercise in active?.exercises ?? [] {
            if let set = exercise.sets.first(where: { $0.id == id && $0.completedAt == nil }) { return (exercise, set) }
        }
        return nil
    }
}

#if os(iOS)
import ActivityKit
import WidgetKit

/// Starts, updates and ends the workout's Live Activity, and hands the same
/// state to the home screen widget. Updates go out one at a time, in order.
@MainActor
final class WorkoutActivityController {
    static let shared = WorkoutActivityController()

    private typealias Running = Activity<WorkoutActivityAttributes>

    private var activity: Running?
    /// What the activity last showed, and when it was sent; nil when there's no activity.
    private var sent: WorkoutActivityState?
    private var sentAt = Date.distantPast
    /// What the home screen widget last showed.
    private var widget: WorkoutActivityState?
    /// What the workout came to, kept from Finish so the activity can show it after the workout is gone.
    private var summary: WorkoutActivityState?
    /// The start of a workout whose activity was swiped away: it stays away.
    private var swipedAway: Date?

    private var dirty = false
    private var worker: Task<Void, Never>?

    private init() {}

    /// Everything changed in one go (a set checked off and its rest started) goes out as one update,
    /// since this runs only after the change is complete.
    func sync(_ store: WorkoutStore) {
        dirty = true
        guard worker == nil else { return }
        worker = Task {
            while dirty {
                dirty = false
                await push(store)
            }
            worker = nil
        }
    }

    /// Waits until the last change is on the lock screen.
    func flush() async {
        await worker?.value
    }

    /// Called by Finish while the workout is still there: the activity ends on a
    /// summary (sets, volume, time) rather than vanishing.
    func finishing(_ store: WorkoutStore) {
        guard var state = store.activityState else { return }
        state.endedAt = .now
        state.restEndsAt = nil
        state.timerEndsAt = nil
        state.exerciseName = nil
        state.setId = nil
        state.bpm = nil
        summary = state
    }

    private func push(_ store: WorkoutStore) async {
        guard let workout = store.active, workout.endedAt == nil, let state = store.activityState else {
            await end()
            return
        }
        updateWidget(workout, state)

        // Swiped away: it was in the way, so it isn't put back for the rest of this workout.
        if let activity, activity.activityState == .dismissed, isSame(activity, workout) { swipedAway = workout.startedAt }
        guard swipedAway != workout.startedAt else { return }

        if let sent, Self.withoutHeart(sent) == Self.withoutHeart(state) {
            if sent.bpm == nil, state.bpm == nil { return }
            // Heart rate alone changes every few seconds: send a new one at most every 15 s,
            // and a steady one every 30 s, before the card counts it as old.
            if Date.now.timeIntervalSince(sentAt) < (sent.bpm == state.bpm ? 30 : 15) { return }
        }

        // One activity per workout: anything else is a leftover (an older workout, or its summary).
        // A stale one is still this workout's: iOS marks it so when a rest runs out.
        let current = Running.activities.first { isSame($0, workout) && Self.isLive($0) }
        for other in Running.activities where other.id != current?.id {
            await other.end(nil, dismissalPolicy: .immediate)
        }

        // Stale when the countdown runs out, so the card moves on by itself even with the app
        // asleep; otherwise once the heart rate on it is too old to trust.
        let heartExpires: Date? = state.bpm == nil ? nil : Date.now.addingTimeInterval(60)
        let stale: Date? = state.restEndsAt ?? state.timerEndsAt ?? heartExpires
        let content = ActivityContent(state: state, staleDate: stale)
        if let current {
            activity = current
            sent = state
            sentAt = .now
            await current.update(content)
        } else {
            sent = nil
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            // Fails with the app in the background; it's tried again on the next change, or when the app opens.
            guard let started = try? Running.request(
                attributes: WorkoutActivityAttributes(name: workout.name, startedAt: workout.startedAt),
                content: content) else { return }
            activity = started
            sent = state
            sentAt = .now
        }
    }

    private func end() async {
        sent = nil
        activity = nil
        swipedAway = nil
        if widget != nil || WorkoutSnapshot.read() != nil {
            widget = nil
            WorkoutSnapshot.write(nil)
            WidgetCenter.shared.reloadTimelines(ofKind: WorkoutSnapshot.widgetKind)
        }
        // A finished workout stays on the lock screen for 15 minutes; a discarded one goes at once.
        let closing = summary.map { ActivityContent(state: $0, staleDate: nil) }
        let policy: ActivityUIDismissalPolicy = closing == nil ? .immediate : .after(.now.addingTimeInterval(15 * 60))
        summary = nil
        // Only ones still running, so a summary already showing keeps its 15 minutes.
        for running in Running.activities where Self.isLive(running) {
            await running.end(closing, dismissalPolicy: policy)
        }
    }

    /// The home screen widget doesn't reload for heart rate alone.
    private func updateWidget(_ workout: ActiveWorkout, _ state: WorkoutActivityState) {
        let next = Self.withoutHeart(state)
        guard next != widget else { return }
        widget = next
        WorkoutSnapshot.write(WorkoutSnapshot(name: workout.name, startedAt: workout.startedAt, state: state))
        WidgetCenter.shared.reloadTimelines(ofKind: WorkoutSnapshot.widgetKind)
    }

    private static func withoutHeart(_ state: WorkoutActivityState) -> WorkoutActivityState {
        var state = state
        state.bpm = nil
        return state
    }

    private static func isLive(_ activity: Running) -> Bool {
        activity.activityState != .ended && activity.activityState != .dismissed
    }

    private func isSame(_ activity: Running, _ workout: ActiveWorkout) -> Bool {
        abs(activity.attributes.startedAt.timeIntervalSince(workout.startedAt)) < 1
    }
}
#endif
