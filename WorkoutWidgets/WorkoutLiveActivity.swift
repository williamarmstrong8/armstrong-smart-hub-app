import AppIntents
import ActivityKit
import SwiftUI
import WidgetKit

/// The workout on the lock screen and in the Dynamic Island: the next set with
/// a check button, or the rest countdown with −15, +15 and Skip; and once it's
/// finished, a short summary that goes after 15 minutes.
struct WorkoutLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkoutActivityAttributes.self) { context in
            LockScreenView(attributes: context.attributes, state: context.state, resting: resting(context))
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "armstronghub://workout"))
        } dynamicIsland: { context in
            let resting = resting(context)
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.name, systemImage: "dumbbell.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(WidgetColor.blue).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    WorkoutClock(attributes: context.attributes, state: state)
                        .font(.subheadline.weight(.semibold)).monospacedDigit().multilineTextAlignment(.trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        if state.isFinished {
                            WorkoutSummary(state: state)
                        } else if resting, let end = state.restEndsAt {
                            RestCountdown(endsAt: end, total: state.restTotal, font: .system(size: 32, weight: .medium))
                            RestButtons(height: 36)
                        } else {
                            HStack(alignment: .center) {
                                NextSetText(state: state)
                                Spacer(minLength: 8)
                                if state.exerciseName != nil { CompleteSetButton(size: 48) }
                            }
                        }
                        RepsBar(state: state)
                    }
                    .padding(.top, 2)
                }
            } compactLeading: {
                WorkoutCompactLeading(state: state, resting: resting)
            } compactTrailing: {
                WorkoutCompactTrailing(attributes: context.attributes, state: state, resting: resting)
            } minimal: {
                if resting, let end = state.restEndsAt {
                    IslandTimerRing(interval: end.addingTimeInterval(-max(state.restTotal, 1))...end,
                                    symbol: "timer", tint: WidgetColor.blue)
                } else {
                    IslandValueRing(value: state.isFinished ? 1 : state.repFraction,
                                    symbol: state.isFinished ? "checkmark" : "dumbbell.fill", tint: WidgetColor.blue)
                }
            }
            .keylineTint(WidgetColor.blue)
            .widgetURL(URL(string: "armstronghub://workout"))
        }
    }

    /// Resting until the timer runs out. The app marks the content stale at
    /// that moment, so this flips back to the next set even if the app is asleep.
    private func resting(_ context: ActivityViewContext<WorkoutActivityAttributes>) -> Bool {
        context.state.restEndsAt != nil && !context.isStale && !context.state.isFinished
    }
}

/// Rest countdown while resting, the workout's running time otherwise.
private struct WorkoutCompactLeading: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var state: WorkoutActivityState
    var resting: Bool

    var body: some View {
        if limited, resting, let end = state.restEndsAt {
            IslandTimerRing(interval: end.addingTimeInterval(-max(state.restTotal, 1))...end,
                            symbol: "timer", tint: WidgetColor.blue)
        } else if limited, !state.isFinished {
            IslandValueRing(value: state.repFraction, symbol: "dumbbell.fill", tint: WidgetColor.blue)
        } else {
            IslandGlyph(symbol: state.isFinished ? "checkmark" : resting ? "timer" : "dumbbell.fill", tint: WidgetColor.blue)
        }
    }
}

private struct WorkoutCompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var attributes: WorkoutActivityAttributes
    var state: WorkoutActivityState
    var resting: Bool

    var body: some View {
        if limited {
            EmptyView()
        } else if resting, let end = state.restEndsAt {
            IslandCountdown(end: end, tint: WidgetColor.blue)
        } else if let ended = state.endedAt {
            Text(IslandClock.duration(ended.timeIntervalSince(attributes.startedAt)))
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(WidgetColor.blue)
        } else {
            IslandElapsed(start: attributes.startedAt, tint: WidgetColor.blue)
        }
    }
}

/// The workout's running time, or how long it took once finished.
private struct WorkoutClock: View {
    var attributes: WorkoutActivityAttributes
    var state: WorkoutActivityState

    var body: some View {
        if let ended = state.endedAt {
            Text(IslandClock.duration(ended.timeIntervalSince(attributes.startedAt)))
        } else {
            Text(attributes.startedAt, style: .timer).frame(maxWidth: 90, alignment: .trailing)
        }
    }
}

/// What the workout came to, shown for a while after Finish.
private struct WorkoutSummary: View {
    var state: WorkoutActivityState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(WidgetColor.green)
            VStack(alignment: .leading, spacing: 1) {
                Text("Workout done").font(.headline)
                Text("\(state.setsDone) sets · \(state.volume)").font(.subheadline).foregroundStyle(WidgetColor.muted)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
    }
}

private struct LockScreenView: View {
    var attributes: WorkoutActivityAttributes
    var state: WorkoutActivityState
    var resting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LiveHeader(title: attributes.name, symbol: "dumbbell.fill", tint: WidgetColor.blue) {
                WorkoutClock(attributes: attributes, state: state)
                    .font(.subheadline.weight(.semibold)).monospacedDigit().multilineTextAlignment(.trailing)
            }
            if state.isFinished {
                WorkoutSummary(state: state)
            } else if resting, let end = state.restEndsAt {
                RestCountdown(endsAt: end, total: state.restTotal)
                RestButtons()
            } else {
                HStack(alignment: .center) {
                    NextSetText(state: state)
                    Spacer(minLength: 8)
                    if state.exerciseName != nil { CompleteSetButton() }
                }
            }
            RepsBar(state: state)
        }
        .foregroundStyle(.white)
        .lockScreenMargins()
    }
}
