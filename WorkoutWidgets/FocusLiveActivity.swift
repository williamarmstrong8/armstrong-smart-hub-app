import ActivityKit
import SwiftUI
import WidgetKit

/// The Brick on the lock screen and in the Dynamic Island: which mode, and the
/// time left on its timer (or how long it's been on). No end button on
/// purpose: a Brick ends with its tag.
struct FocusLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FocusActivityAttributes.self) { context in
            FocusLockScreen(attributes: context.attributes, state: context.state, ended: ended(context))
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "armstronghub://brick"))
        } dynamicIsland: { context in
            let state = context.state
            let ended = ended(context)
            let tint = WidgetColor.green
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.modeName, systemImage: FocusLook.symbol)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(tint).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !ended, let end = state.endsAt {
                        Text("Until \(end, style: .time)")
                            .font(.subheadline.weight(.medium)).foregroundStyle(WidgetColor.muted).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    FocusBody(attributes: context.attributes, state: state, ended: ended, big: 34)
                        .padding(.top, 2)
                }
            } compactLeading: {
                FocusCompactLeading(state: state, ended: ended)
            } compactTrailing: {
                FocusCompactTrailing(state: state, ended: ended)
            } minimal: {
                if !ended, let end = state.endsAt {
                    IslandTimerRing(interval: state.startedAt...end, symbol: FocusLook.symbol, tint: tint)
                } else {
                    IslandGlyph(symbol: ended ? "checkmark" : FocusLook.symbol, tint: tint)
                }
            }
            .keylineTint(tint)
            .widgetURL(URL(string: "armstronghub://brick"))
        }
    }

    /// Ended by the app, or its timer ran out before the app caught up.
    private func ended(_ context: ActivityViewContext<FocusActivityAttributes>) -> Bool {
        context.state.endedAt != nil || context.isStale
    }
}

enum FocusLook {
    static let symbol = "iphone.slash"
}

private struct FocusCompactLeading: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var state: FocusActivityState
    var ended: Bool

    var body: some View {
        if limited, !ended, let end = state.endsAt {
            IslandTimerRing(interval: state.startedAt...end, symbol: FocusLook.symbol, tint: WidgetColor.green)
        } else {
            IslandGlyph(symbol: ended ? "checkmark" : FocusLook.symbol, tint: WidgetColor.green)
        }
    }
}

private struct FocusCompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    var state: FocusActivityState
    var ended: Bool

    var body: some View {
        if limited {
            EmptyView()
        } else if ended {
            Text(IslandClock.duration((state.endedAt ?? state.endsAt ?? .now).timeIntervalSince(state.startedAt)))
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(WidgetColor.green)
        } else if let end = state.endsAt {
            IslandCountdown(end: end, tint: WidgetColor.green)
        } else {
            IslandElapsed(start: state.startedAt, tint: WidgetColor.green)
        }
    }
}

/// The big clock and what ends it; or how long it ran, once over.
private struct FocusBody: View {
    var attributes: FocusActivityAttributes
    var state: FocusActivityState
    var ended: Bool
    var big: CGFloat

    var body: some View {
        if ended {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(WidgetColor.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Unbricked").font(.headline)
                    Text("\(attributes.modeName) for \(IslandClock.duration((state.endedAt ?? state.endsAt ?? .now).timeIntervalSince(state.startedAt)))")
                        .font(.subheadline).foregroundStyle(WidgetColor.muted)
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .lastTextBaseline) {
                    if let end = state.endsAt {
                        Text(timerInterval: Date.now...max(end, .now), countsDown: true)
                            .font(.system(size: big, weight: .light)).monospacedDigit()
                    } else {
                        Text(timerInterval: state.startedAt...state.startedAt.addingTimeInterval(24 * 3600), countsDown: false)
                            .font(.system(size: big, weight: .light)).monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    Text(attributes.strict ? "Tap your Brick to end" : "Bricked")
                        .font(.caption.weight(.medium)).foregroundStyle(WidgetColor.muted).lineLimit(1)
                }
                if let end = state.endsAt {
                    ProgressView(timerInterval: state.startedAt...end, countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                    .tint(WidgetColor.green)
                }
            }
        }
    }
}

private struct FocusLockScreen: View {
    var attributes: FocusActivityAttributes
    var state: FocusActivityState
    var ended: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LiveHeader(title: attributes.modeName, symbol: FocusLook.symbol, tint: WidgetColor.green) {
                if !ended, let end = state.endsAt {
                    Text("Until \(end, style: .time)").font(.subheadline.weight(.medium)).foregroundStyle(WidgetColor.muted)
                }
            }
            FocusBody(attributes: attributes, state: state, ended: ended, big: 40)
        }
        .foregroundStyle(.white)
        .lockScreenMargins()
    }
}
