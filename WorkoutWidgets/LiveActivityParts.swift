import SwiftUI
import WidgetKit

// The pieces every Live Activity here is built from, so the workout, the
// meditation and the TV read as one family in the Dynamic Island:
// one coloured glyph on the camera's left, the live number on its right, both
// in the activity's colour (Apple's HIG: the two halves read as one thing).

/// The compact leading glyph, snug against the camera.
struct IslandGlyph: View {
    var symbol: String
    var tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// A countdown that ticks by itself, sized for the compact trailing slot.
/// `Text(timerInterval:)` takes all the width it's offered, so it's fixed to fit.
struct IslandCountdown: View {
    var end: Date
    /// When the countdown began. Given, the text stays the same view across updates instead of redrawing.
    var start: Date? = nil
    var tint: Color

    var body: some View {
        Text(timerInterval: min(start ?? .now, end)...end, countsDown: true)
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .multilineTextAlignment(.trailing)
            .frame(width: IslandClock.width(end.timeIntervalSinceNow))
    }
}

/// Time since `start`, ticking by itself.
struct IslandElapsed: View {
    var start: Date
    var tint: Color

    var body: some View {
        Text(timerInterval: start...start.addingTimeInterval(24 * 3600), countsDown: false)
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .multilineTextAlignment(.trailing)
            // It can pass an hour without being redrawn: shrink to fit rather than cut off.
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(width: IslandClock.width(Date.now.timeIntervalSince(start)))
    }
}

enum IslandClock {
    /// "4:05" fits in 40 pt, "1:04:05" in 58.
    static func width(_ seconds: TimeInterval) -> CGFloat { seconds >= 3600 ? 58 : 40 }

    /// "1h 20m", "12m", "45s".
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s >= 3600 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        if s >= 60 { return "\(s / 60)m" }
        return "\(s)s"
    }
}

/// A ring that empties (or fills) by itself across `interval`, with a glyph
/// inside: the minimal presentation, and the leading view when the island is
/// limited in width (it has to fit a 28 pt circle).
struct IslandTimerRing: View {
    var interval: ClosedRange<Date>
    var countsDown = true
    var symbol: String
    var tint: Color

    var body: some View {
        ProgressView(timerInterval: interval, countsDown: countsDown) {
            EmptyView()
        } currentValueLabel: {
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(tint)
        }
        .progressViewStyle(.circular)
        .tint(tint)
    }
}

/// The same ring for progress the app measures (reps done), not the clock.
struct IslandValueRing: View {
    var value: Double
    var symbol: String
    var tint: Color

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.25), lineWidth: 3)
            Circle().trim(from: 0, to: max(0.001, min(1, value)))
                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(tint)
        }
        .padding(2)
    }
}

/// The title row on the lock screen and at the top of the expanded island:
/// what this is, in its colour, and (optionally) something on the right.
struct LiveHeader<Trailing: View>: View {
    var title: String
    var symbol: String
    var tint: Color
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
    }
}

extension LiveHeader where Trailing == EmptyView {
    init(title: String, symbol: String, tint: Color) {
        self.init(title: title, symbol: symbol, tint: tint) { EmptyView() }
    }
}

/// The standard Live Activity margin on the lock screen (Apple's HIG: 14 pt).
extension View {
    func lockScreenMargins() -> some View { padding(14) }
}

extension Color {
    /// "#2F5BD3" → a colour. Grey when it can't be read.
    init(liveHex hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard digits.count == 6, let v = UInt32(digits, radix: 16) else {
            self = .gray
            return
        }
        self.init(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
