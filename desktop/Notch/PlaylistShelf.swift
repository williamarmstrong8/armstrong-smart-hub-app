import SwiftUI

/// Your Spotify playlists as records on a shelf: the one in the middle faces you, the rest lean
/// away in stacks on either side. Rest the pointer left or right of the middle and the shelf
/// rolls that way: slowly near the middle, faster the further out you go. Click the middle
/// record to play it on the stereo, or any other to bring it to the middle.
struct MusicTab: View {
    @ObservedObject var model: NotchModel
    @State private var position: Double = 0

    var body: some View {
        VStack(spacing: 6) {
            if model.playlists.isEmpty {
                Text(model.playlistsError ?? "Loading your playlists…")
                    .font(.system(size: 12))
                    .foregroundStyle(model.playlistsError == nil ? NotchStyle.secondary : NotchStyle.danger)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PlaylistShelf(playlists: model.playlists, position: $position) { model.play($0) }
                    .frame(height: 118)
                caption
            }
        }
        .padding(.top, 2)
    }

    private var current: PlaylistCard? {
        let i = Int(position.rounded())
        return model.playlists.indices.contains(i) ? model.playlists[i] : nil
    }

    private var caption: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(current?.name ?? "").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(model.shelfStatus ?? details).font(.system(size: 11)).foregroundStyle(NotchStyle.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button { if let c = current { model.play(c) } } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14).frame(height: 28)
                    .background(Capsule().fill(.white))
            }
            .buttonStyle(.plain)
        }
        .animation(nil, value: position)
    }

    private var details: String {
        guard let c = current else { return "" }
        var parts: [String] = []
        if let n = c.songs { parts.append("\(n) songs") }
        if let o = c.owner { parts.append(o) }
        parts.append("\(Int(position.rounded()) + 1) of \(model.playlists.count)")
        return parts.joined(separator: " · ")
    }
}

struct PlaylistShelf: View {
    let playlists: [PlaylistCard]
    @Binding var position: Double
    let play: (PlaylistCard) -> Void

    /// Where the pointer is across the shelf: -1 at the left edge, 0 in the middle, 1 at the right.
    @State private var pointer: Double?
    @State private var ticker: Timer?
    @State private var lastTick = Date()

    private let cover: CGFloat = 112
    /// Inside this much of the middle, the shelf holds still.
    private let deadZone = 0.16

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                ForEach(visible, id: \.self) { i in
                    record(i, width: w)
                }
            }
            .frame(width: w, height: geo.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    pointer = Double((p.x - w / 2) / (w / 2))
                    start()
                case .ended:
                    pointer = nil
                }
            }
        }
        .onDisappear { ticker?.invalidate(); ticker = nil }
    }

    /// Only the records near the middle are drawn.
    private var visible: [Int] {
        let c = Int(position.rounded())
        return Array(max(0, c - 7)...min(playlists.count - 1, c + 7))
    }

    private func record(_ i: Int, width: CGFloat) -> some View {
        let d = Double(i) - position
        let lean = max(-1, min(1, d))
        // The middle one has room; the rest stack tight, like records on a shelf.
        let spread: Double = 66, stack: Double = 17
        let x = abs(d) <= 1 ? d * spread : (d > 0 ? 1 : -1) * (spread + (abs(d) - 1) * stack)
        // The middle record is the biggest; each one out is smaller, dimmer and softer, as if further back.
        let depth = 1 / (1 + abs(d) * 0.24)
        let p = playlists[i]
        return Artwork(url: p.image, size: cover, radius: 6)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.6), radius: 6, x: lean * -4)
            .rotation3DEffect(.degrees(-lean * 58), axis: (x: 0, y: 1, z: 0), anchor: lean > 0 ? .leading : .trailing, perspective: 0.45)
            .scaleEffect(depth)
            .brightness(-min(abs(d), 5) * 0.08)
            .blur(radius: max(0, abs(d) - 1.5) * 0.7)
            .offset(x: x)
            .zIndex(-abs(d))
            .opacity(abs(d) > 6.5 ? 0 : 1)
            .onTapGesture {
                if abs(d) < 0.5 { play(p) } else { withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { position = Double(i) } }
            }
            .help(p.name)
    }

    // MARK: Rolling

    private func start() {
        guard ticker == nil else { return }
        lastTick = Date()
        ticker = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
    }

    private func tick() {
        let now = Date()
        let dt = min(0.05, now.timeIntervalSince(lastTick))
        lastTick = now
        let last = Double(playlists.count - 1)

        if let p = pointer, abs(p) > deadZone {
            // Slow just past the middle, quick at the edges: from about one record a
            // second up to fifteen.
            let t = min(1, (abs(p) - deadZone) / (1 - deadZone))
            let speed = 0.9 + t * t * 14
            position = max(0, min(last, position + (p > 0 ? 1 : -1) * speed * dt))
            if position == 0 || position == last { settle(dt) }
        } else {
            // Ease onto the nearest record, then stop ticking.
            if settle(dt) && pointer == nil { ticker?.invalidate(); ticker = nil }
        }
    }

    /// Moves toward the nearest whole record; true once it's there.
    @discardableResult
    private func settle(_ dt: Double) -> Bool {
        let target = position.rounded()
        let gap = target - position
        if abs(gap) < 0.002 { position = target; return true }
        position += gap * min(1, dt * 12)
        return false
    }
}
