import AppIntents
import ActivityKit
import SwiftUI
import WidgetKit

/// The workout on the lock screen and in the Dynamic Island. Every moment of it
/// (the next set, a rest, a timed set, the summary) fills the same three rows, a
/// main row, a bar and a line of detail, so nothing jumps when one becomes the next.
/// iOS cuts a Live Activity off at 160 pt tall: the rows add up to well under that.
struct WorkoutLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkoutActivityAttributes.self) { context in
            let card = WorkoutCard(context)
            VStack(spacing: 10) {
                LiveHeader(title: card.title, symbol: "dumbbell.fill", tint: WidgetColor.blue) {
                    WorkoutClock(card: card)
                }
                WorkoutRows(card: card)
            }
            .foregroundStyle(.white)
            .lockScreenMargins()
            .activityBackgroundTint(.black)
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "armstronghub://workout"))
        } dynamicIsland: { context in
            let card = WorkoutCard(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(card.title, systemImage: "dumbbell.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(WidgetColor.blue).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    WorkoutClock(card: card)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    WorkoutRows(card: card)
                        .foregroundStyle(.white)
                        .padding(.top, 4)
                }
            } compactLeading: {
                WorkoutCompactLeading(card: card)
            } compactTrailing: {
                WorkoutCompactTrailing(card: card)
            } minimal: {
                WorkoutRing(card: card)
            }
            .keylineTint(card.tint)
            .widgetURL(URL(string: "armstronghub://workout"))
        }
    }
}

// MARK: What to show

/// One reading of the activity, so every presentation agrees on what's going on.
private struct WorkoutCard {
    enum Moment {
        case lifting
        case resting(ClosedRange<Date>)
        case timing(ClosedRange<Date>)
        /// A timed set ran out while the app was asleep: it still has to be checked off.
        case timeUp
        case allDone
        case finished(Date)
    }

    var moment: Moment
    var state: WorkoutActivityState
    var title: String
    var startedAt: Date
    /// Nil once it's too old to trust.
    var bpm: Int?

    init(_ context: ActivityViewContext<WorkoutActivityAttributes>) {
        let state = context.state
        self.state = state
        title = state.title ?? context.attributes.name
        startedAt = context.attributes.startedAt
        bpm = context.isStale ? nil : state.bpm
        // The app marks the content stale at the end of a countdown, so this moves on
        // to the next set even if the app is asleep.
        if let ended = state.endedAt {
            moment = .finished(ended)
        } else if let end = state.restEndsAt, end > .now, !context.isStale {
            moment = .resting(end.addingTimeInterval(-max(state.restTotal, 1))...end)
        } else if let end = state.timerEndsAt {
            moment = end > .now && !context.isStale
                ? .timing(end.addingTimeInterval(-max(state.timerTotal ?? 1, 1))...end) : .timeUp
        } else {
            moment = state.exerciseName == nil ? .allDone : .lifting
        }
    }

    /// Blue for the workout and its rests, green while a timed set runs or once it's done.
    var tint: Color {
        switch moment {
        case .timing, .timeUp, .finished: WidgetColor.green
        default: WidgetColor.blue
        }
    }

    var symbol: String {
        switch moment {
        case .lifting: "dumbbell.fill"
        case .resting: "timer"
        case .timing: "stopwatch.fill"
        case .timeUp, .allDone, .finished: "checkmark"
        }
    }

    /// The countdown on now, if there is one.
    var countdown: ClosedRange<Date>? {
        switch moment {
        case .resting(let range), .timing(let range): range
        default: nil
        }
    }

    /// "Bench Press · Set 2 of 4".
    var setLine: String { [state.exerciseName, state.setLabel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
}

// MARK: Lock screen and expanded island

/// The main row, the bar and the detail line, at fixed heights (86 pt in all).
private struct WorkoutRows: View {
    var card: WorkoutCard

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                headline.frame(maxWidth: .infinity, alignment: .leading)
                buttons
            }
            .frame(height: 50)
            bar.frame(height: 4)
            detail.frame(height: 16)
        }
    }

    @ViewBuilder private var headline: some View {
        switch card.moment {
        case .lifting:
            // The numbers to hit are what you look for between sets, so they're the big line.
            if card.state.target.isEmpty {
                lines(card.state.exerciseName ?? "", card.state.setLabel)
            } else {
                lines(card.state.target, card.setLine)
            }
        case .resting(let range), .timing(let range):
            Text(timerInterval: range, countsDown: true)
                .font(.system(size: 42, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(card.tint)
                .multilineTextAlignment(.leading)
        case .timeUp:
            lines("Time's up", card.setLine)
        case .allDone:
            lines("All sets done", "Tap to finish")
        case .finished:
            // The time it took is in the corner already.
            lines("Workout done", card.state.repsDone > 0 ? "\(card.state.repsDone) reps · \(card.state.volume)" : "Nice work")
        }
    }

    private func lines(_ big: String, _ small: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(big).font(.system(size: 24, weight: .semibold)).monospacedDigit().minimumScaleFactor(0.7)
            Text(small).font(.system(size: 14)).foregroundStyle(WidgetColor.muted)
        }
        .lineLimit(1)
        .contentTransition(.opacity)
    }

    @ViewBuilder private var buttons: some View {
        switch card.moment {
        case .lifting:
            if card.state.canStartTimer == true {
                RoundButton(intent: ToggleSetTimerIntent(set: card.state.setId), label: "Start timer", symbol: "play.fill")
            }
            check
        case .resting:
            RoundButton(intent: AdjustRestIntent(seconds: -15), label: "15 seconds less", text: "−15")
            RoundButton(intent: AdjustRestIntent(seconds: 15), label: "15 seconds more", text: "+15")
            RoundButton(intent: SkipRestIntent(), label: "Skip rest", symbol: "forward.end.fill", fill: WidgetColor.blue)
        case .timing:
            RoundButton(intent: ToggleSetTimerIntent(set: card.state.setId), label: "Stop timer", symbol: "stop.fill")
            check
        case .timeUp:
            check
        case .allDone:
            EmptyView()
        case .finished:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 36)).foregroundStyle(WidgetColor.green)
        }
    }

    private var check: some View {
        RoundButton(intent: CompleteSetIntent(set: card.state.setId), label: "Complete set", symbol: "checkmark", fill: WidgetColor.green)
    }

    /// The countdown while there is one, else how much of the workout is done.
    @ViewBuilder private var bar: some View {
        if let range = card.countdown {
            ProgressView(timerInterval: range, countsDown: true) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.linear)
            .tint(card.tint)
        } else {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(WidgetColor.track)
                    Capsule().fill(card.tint).frame(width: geo.size.width * card.state.setFraction)
                }
            }
        }
    }

    private var detail: some View {
        HStack(spacing: 8) {
            Text(detailText).lineLimit(1)
            Spacer(minLength: 0)
            if let bpm = card.bpm {
                HStack(spacing: 3) {
                    Image(systemName: "heart.fill")
                    Text("\(bpm)").contentTransition(.numericText())
                }
                .foregroundStyle(WidgetColor.heart)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Heart rate \(bpm)")
            }
        }
        .font(.system(size: 13, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(WidgetColor.muted)
    }

    private var detailText: String {
        let state = card.state
        switch card.moment {
        case .resting:
            guard state.exerciseName != nil else { return "Rest · last set done" }
            return "Next: " + [card.setLine, state.target].filter { !$0.isEmpty }.joined(separator: " · ")
        case .timing:
            return card.setLine
        case .lifting, .timeUp, .allDone, .finished:
            let sets = state.setsTotal.map { "\(state.setsDone) of \($0) sets" } ?? "\(state.setsDone) sets"
            if case .lifting = card.moment, let number = state.exerciseNumber, let count = state.exerciseCount {
                return "Exercise \(number) of \(count) · \(sets)"
            }
            return sets
        }
    }
}

/// A 46 pt circle with a symbol or a short text: grey, or filled for the main action.
private struct RoundButton<Intent: AppIntent>: View {
    var intent: Intent
    var label: String
    var symbol: String? = nil
    var text: String? = nil
    var fill: Color? = nil

    var body: some View {
        Button(intent: intent) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 18, weight: .bold))
                } else {
                    Text(text ?? "").font(.system(size: 15, weight: .semibold)).monospacedDigit()
                }
            }
            .foregroundStyle(fill == nil ? .white : .black)
            .frame(width: 46, height: 46)
            .background(fill ?? WidgetColor.track, in: .circle)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The workout's running time, or how long it took once finished.
private struct WorkoutClock: View {
    var card: WorkoutCard

    var body: some View {
        Group {
            if case .finished(let ended) = card.moment {
                Text(IslandClock.duration(ended.timeIntervalSince(card.startedAt)))
            } else {
                Text(timerInterval: card.startedAt...card.startedAt.addingTimeInterval(24 * 3600), countsDown: false)
            }
        }
        .font(.subheadline.weight(.medium))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .multilineTextAlignment(.trailing)
        .foregroundStyle(WidgetColor.muted)
        .frame(width: 66, alignment: .trailing)
    }
}

// MARK: Compact and minimal island

/// Sets done as a ring, or the countdown emptying: fits a 28 pt circle.
private struct WorkoutRing: View {
    var card: WorkoutCard

    var body: some View {
        if let range = card.countdown {
            IslandTimerRing(interval: range, symbol: card.symbol, tint: card.tint)
        } else {
            IslandValueRing(value: card.state.setFraction, symbol: card.symbol, tint: card.tint)
        }
    }
}

private struct WorkoutCompactLeading: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var card: WorkoutCard

    var body: some View {
        if limited {
            WorkoutRing(card: card)
        } else {
            IslandGlyph(symbol: card.symbol, tint: card.tint)
        }
    }
}

/// The countdown when there is one, else the workout's running time.
private struct WorkoutCompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var card: WorkoutCard

    var body: some View {
        if limited {
            EmptyView()
        } else if let range = card.countdown {
            IslandCountdown(end: range.upperBound, start: range.lowerBound, tint: card.tint)
        } else if case .finished(let ended) = card.moment {
            Text(IslandClock.duration(ended.timeIntervalSince(card.startedAt)))
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(card.tint)
        } else {
            IslandElapsed(start: card.startedAt, tint: card.tint)
        }
    }
}
