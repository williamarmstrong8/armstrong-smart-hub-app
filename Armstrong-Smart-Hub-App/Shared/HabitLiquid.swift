import CoreMotion
import SwiftUI

/// The liquid in part-done habit circles follows the phone: its surface stays level as you tilt,
/// and a shake sloshes it. One motion feed serves every glass on screen, and runs only while one shows.
@MainActor
final class LiquidMotion {
    static let shared = LiquidMotion()

    /// The surface's angle on screen, in radians (positive: higher on the right).
    private(set) var tilt: Double = 0
    /// Extra choppiness from shaking, 0 when calm.
    private(set) var chop: Double = 0

    private var tiltSpeed: Double = 0
    /// Where the surface is heading, smoothed so a hand's small tremors don't ripple it.
    private var settled: Double = 0
    private var users = 0
    private let manager = CMMotionManager()

    func start() {
        users += 1
        guard users == 1, manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60
        manager.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let data else { return }
            MainActor.assumeIsolated { self?.step(data, dt: 1.0 / 60) }
        }
    }

    func stop() {
        users = max(0, users - 1)
        if users == 0 {
            manager.stopDeviceMotionUpdates()
            tilt = 0; tiltSpeed = 0; chop = 0; settled = 0
        }
    }

    /// A damped spring pulls the surface toward level; sideways jolts kick it, so it sways a few
    /// times and settles, the way water in a glass does.
    private func step(_ m: CMDeviceMotion, dt: Double) {
        // Gravity on the screen (y down). Lying flat there's little of it, so the pull toward a
        // tilt fades out instead of following noise.
        let gx = m.gravity.x, gy = -m.gravity.y
        let onScreen = (gx * gx + gy * gy).squareRoot()
        // How far "down" leans from the screen's bottom edge; the surface turns the same amount.
        let lean = atan2(gx, gy)
        let target = max(-1.0, min(1.0, lean)) * min(1, onScreen / 0.5)
        settled += (target - settled) * 0.06

        // Slow, heavily damped: it eases over and sways once or twice, not jitters.
        let omega = 4.5, damping = 0.35
        // Only a real jolt moves it; holding the phone doesn't.
        let ax = m.userAcceleration.x
        let kick = abs(ax) > 0.12 ? -(ax - (ax > 0 ? 0.12 : -0.12)) * 9 : 0
        let accel = omega * omega * (settled - tilt) - 2 * damping * omega * tiltSpeed + kick
        tiltSpeed += accel * dt
        tilt += tiltSpeed * dt
        tilt = max(-0.9, min(0.9, tilt))

        let a = m.userAcceleration
        let jolt = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
        chop = min(0.7, chop * 0.975 + max(0, jolt - 0.25) * 0.12)
    }
}

/// A glass part-filled with liquid: a refracting Liquid Glass body under a rolling surface, a
/// fainter wave behind, a bright meniscus, a few rising bubbles and a glint on the glass. It stays
/// level as the phone tilts and sloshes when shaken. Still (and level) under Reduce Motion.
struct HabitLiquid: View {
    var level: Double
    var size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let motion = LiquidMotion.shared
            let tilt = reduceMotion ? 0 : motion.tilt
            let chop = reduceMotion ? 0 : motion.chop
            let amp = size * (0.025 + 0.035 * chop)
            let speed = 1.2 + 1.0 * chop
            ZStack {
                // The far wave: fainter, moving the other way.
                LiquidWave(level: level, tilt: tilt, phase: -t * speed * 0.7 + 1.7, amplitude: amp * 0.9, waves: 1.3)
                    .fill(Color.white.opacity(0.10))
                // The body: real Liquid Glass, so what's behind bends through it.
                Color.clear
                    .glassEffect(.clear, in: LiquidWave(level: level, tilt: tilt, phase: t * speed, amplitude: amp, waves: 1))
                LiquidWave(level: level, tilt: tilt, phase: t * speed, amplitude: amp, waves: 1)
                    .fill(LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom))
                bubbles(t)
                    .mask(LiquidWave(level: level, tilt: tilt, phase: t * speed, amplitude: amp, waves: 1))
                // The meniscus: the bright line where light catches the surface.
                LiquidWave(level: level, tilt: tilt, phase: t * speed, amplitude: amp, waves: 1, surfaceOnly: true)
                    .stroke(LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0.35), .white.opacity(0.8)],
                                           startPoint: .leading, endPoint: .trailing),
                            lineWidth: max(1, size * 0.018))
                    .blendMode(.plusLighter)
                // A glint on the glass itself, top left, as if lit from above.
                Circle()
                    .trim(from: 0.55, to: 0.72)
                    .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: size * 0.035, lineCap: .round))
                    .padding(size * 0.09)
                    .blur(radius: size * 0.01)
                    .blendMode(.plusLighter)
            }
        }
        .clipShape(.circle)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { if !reduceMotion { LiquidMotion.shared.start() } }
        .onDisappear { if !reduceMotion { LiquidMotion.shared.stop() } }
    }

    /// Small bubbles drifting up and wobbling, each on its own loop.
    private func bubbles(_ t: Double) -> some View {
        Canvas { ctx, canvas in
            let seeds: [(x: Double, r: Double, speed: Double, offset: Double)] = [
                (0.32, 0.022, 0.18, 0.0), (0.58, 0.016, 0.24, 0.45), (0.71, 0.026, 0.14, 0.8), (0.45, 0.012, 0.3, 0.2),
            ]
            for s in seeds {
                let progress = (t * s.speed + s.offset).truncatingRemainder(dividingBy: 1)
                let y = canvas.height * (1 - progress * level)
                let x = canvas.width * s.x + sin(t * 2.2 + s.offset * 9) * canvas.width * 0.025
                let r = canvas.width * s.r
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                         with: .color(.white.opacity(0.45 * (1 - progress * 0.6))))
            }
        }
    }
}

/// The liquid below a wavy surface at `level` (0 empty, 1 full) of its rect, tilted by `tilt`
/// radians about the middle so it stays level with the ground.
struct LiquidWave: Shape {
    var level: Double
    var tilt: Double = 0
    var phase: Double
    var amplitude: CGFloat
    /// Whole waves across the width.
    var waves: Double
    /// Just the surface line, for the meniscus.
    var surfaceOnly = false

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let y0 = rect.maxY - rect.height * level
        let slope = CGFloat(tan(tilt))
        let steps = 48
        // A little past each side, so a steep tilt still reaches the glass's edge.
        let left = rect.minX - rect.width * 0.2, width = rect.width * 1.4
        for i in 0...steps {
            let x = left + width * CGFloat(i) / CGFloat(steps)
            let angle = Double(i) / Double(steps) * waves * 1.4 * 2 * .pi + phase
            let y = y0 + amplitude * CGFloat(sin(angle)) - slope * (x - rect.midX)
            if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
        }
        if !surfaceOnly {
            let bottom = rect.maxY + rect.height
            p.addLine(to: CGPoint(x: left + width, y: bottom))
            p.addLine(to: CGPoint(x: left, y: bottom))
            p.closeSubpath()
        }
        return p
    }
}
