import ActivityKit
import SwiftUI
import WidgetKit

/// A meditation on the lock screen and in the Dynamic Island: the time left,
/// ticking down in the session's colour, and a ring that empties with it. No
/// buttons: the session is something to sit with, not operate.
struct MeditationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MeditationActivityAttributes.self) { context in
            MeditationLockScreen(attributes: context.attributes, done: done(context), finished: context.state.finished)
                // The flood colour behind it, as in the app; StandBy runs it edge to edge.
                .activityBackgroundTint(Color(liveHex: context.attributes.colorHex))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "armstronghub://reflection"))
        } dynamicIsland: { context in
            let a = context.attributes
            let tint = islandTint(a)
            let done = done(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Meditation", systemImage: "wind")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(tint).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(a.pattern)
                        .font(.subheadline.weight(.medium)).foregroundStyle(WidgetColor.muted).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    MeditationBody(attributes: a, tint: tint, done: done, finished: context.state.finished, big: 34)
                        .padding(.top, 2)
                }
            } compactLeading: {
                MeditationCompactLeading(attributes: a, tint: tint, done: done)
            } compactTrailing: {
                MeditationCompactTrailing(attributes: a, tint: tint, done: done)
            } minimal: {
                if done {
                    IslandGlyph(symbol: "checkmark", tint: tint)
                } else {
                    IslandTimerRing(interval: a.startsAt...a.endsAt, symbol: "wind", tint: tint)
                }
            }
            .keylineTint(tint)
            .widgetURL(URL(string: "armstronghub://reflection"))
        }
    }

    /// Finished, or out of time (the app was closed before the last breath).
    private func done(_ context: ActivityViewContext<MeditationActivityAttributes>) -> Bool {
        context.state.finished || context.isStale
    }

    /// The flood colours are deep, made for white text; on the island's black they're lifted a little.
    private func islandTint(_ a: MeditationActivityAttributes) -> Color {
        Color(liveHex: a.colorHex).mix(with: .white, by: 0.35)
    }
}

private struct MeditationCompactLeading: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var attributes: MeditationActivityAttributes
    var tint: Color
    var done: Bool

    var body: some View {
        if done {
            IslandGlyph(symbol: "checkmark", tint: tint)
        } else if limited {
            // Landscape: one 28 pt circle, so the ring carries the time on its own.
            IslandTimerRing(interval: attributes.startsAt...attributes.endsAt, symbol: "wind", tint: tint)
        } else {
            IslandGlyph(symbol: "wind", tint: tint)
        }
    }
}

private struct MeditationCompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var attributes: MeditationActivityAttributes
    var tint: Color
    var done: Bool

    var body: some View {
        if limited {
            EmptyView()
        } else if done {
            Text("\(attributes.minutes)m").font(.system(size: 15, weight: .semibold)).foregroundStyle(tint)
        } else {
            IslandCountdown(end: attributes.endsAt, tint: tint)
        }
    }
}

/// The time left, large, and a bar that empties with it; or the summary once done.
private struct MeditationBody: View {
    var attributes: MeditationActivityAttributes
    var tint: Color
    var done: Bool
    var finished: Bool
    var big: CGFloat

    var body: some View {
        if done {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(finished ? "Well done" : "Session over").font(.headline)
                    Text("\(attributes.minutes) minutes of calm").font(.subheadline).foregroundStyle(WidgetColor.muted)
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(timerInterval: Date.now...max(attributes.endsAt, .now), countsDown: true)
                    .font(.system(size: big, weight: .light))
                    .monospacedDigit()
                ProgressView(timerInterval: attributes.startsAt...attributes.endsAt, countsDown: true) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .tint(tint)
            }
        }
    }
}

private struct MeditationLockScreen: View {
    var attributes: MeditationActivityAttributes
    var done: Bool
    var finished: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LiveHeader(title: "Meditation", symbol: "wind", tint: .white) {
                Text(attributes.pattern).font(.subheadline.weight(.medium)).opacity(0.75).lineLimit(1)
            }
            MeditationBody(attributes: attributes, tint: .white, done: done, finished: finished, big: 40)
        }
        .foregroundStyle(.white)
        .lockScreenMargins()
    }
}
