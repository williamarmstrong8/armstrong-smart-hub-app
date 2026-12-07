import SwiftUI
import UIKit

/// "Jarvis, open the record player": the whole wall becomes the song. The cover big in the
/// middle, the title and artist under it, a hairline for how far in, and behind it all a slow
/// drift of the cover's own colours. Stays up until you say "close the player" or swipe down.
///
/// Tap the cover to pause or play; swipe left for the next song, right for the one before.
struct MusicPlayerView: View {
    let store: NowPlayingStore
    let onControl: (String) -> Void
    let onClose: () -> Void

    @State private var palette = AlbumPalette.fallback
    /// The palette before the current one. It stays underneath, fully opaque, while the new one
    /// fades in over it, so a colour change never lets the wall show through.
    @State private var under = AlbumPalette.fallback
    @State private var paletteFor: String?

    /// How far the cover sits from the middle: follows your finger, then carries it off-screen.
    @State private var artX: CGFloat = 0
    /// How far the whole player has been pulled down (toward closing).
    @State private var pullY: CGFloat = 0
    @State private var axis: Axis?
    /// A swipe sent the cover off this way (-1 left for next, +1 right for previous) and is
    /// waiting for the new song to slide in from the other side.
    @State private var leaving: CGFloat?
    @State private var width: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            let art = min(geo.size.width, geo.size.height) * 0.56
            ZStack {
                Color.black
                DriftingGradient(palette: under)
                DriftingGradient(palette: palette)
                    .id(paletteFor ?? "none")
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
                // A little shade so white type reads on even the palest cover.
                Color.black.opacity(0.18)

                VStack(spacing: 36) {
                    if let p = store.playing {
                        AlbumArt(url: p.image, size: art, radius: 28)
                            .shadow(color: .black.opacity(0.35), radius: 40, y: 20)
                            .scaleEffect(p.isPlaying ? 1 : 0.94)
                            .opacity(p.isPlaying ? 1 : 0.8)
                            .animation(.smooth(duration: 0.5), value: p.isPlaying)
                            .rotationEffect(.degrees(Double(artX / max(width, 1)) * 8))
                            .offset(x: artX)
                            .id(p.uri)
                            .onTapGesture { onControl(p.isPlaying ? "pause" : "play") }

                        VStack(spacing: 10) {
                            Text(p.title)
                                .font(.system(size: 38, weight: .semibold))
                                .lineLimit(1)
                            Text(p.subtitle)
                                .font(.system(size: 24, weight: .medium))
                                .opacity(0.7)
                                .lineLimit(1)
                        }
                        .frame(width: art)
                        .id("text-\(p.uri)")
                        .transition(.opacity)
                        .animation(.smooth(duration: 0.6), value: p.uri)

                        ProgressLine(song: p).frame(width: art)
                    } else {
                        Image(systemName: "opticaldisc")
                            .font(.system(size: 120, weight: .ultraLight))
                            .opacity(0.6)
                        Text(store.needsConnect ? "Spotify isn't connected" : "Nothing playing")
                            .font(.system(size: 28, weight: .medium))
                            .opacity(0.7)
                    }
                }
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { width = geo.size.width }
            .onChange(of: geo.size.width) { _, w in width = w }
        }
        .offset(y: pullY)
        .ignoresSafeArea()
        .contentShape(.rect)
        .gesture(swipe)
        .onChange(of: store.playing?.uri) { _, _ in arrive() }
        .task(id: store.playing?.image) { await loadPalette(store.playing?.image) }
        .transition(.opacity)
    }

    // MARK: Swiping

    /// Sideways: the cover rides your finger, and past a third of the way (or flicked) it flies
    /// off and the next or previous song comes in from the other side. Down: the player follows
    /// and closes past a point.
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { drag in
                guard leaving == nil else { return }
                let t = drag.translation
                if axis == nil { axis = abs(t.width) > abs(t.height) ? .horizontal : .vertical }
                if axis == .horizontal { artX = t.width } else { pullY = max(t.height, 0) * 0.6 }
            }
            .onEnded { drag in
                defer { axis = nil }
                guard leaving == nil else { return }
                if axis == .vertical {
                    if drag.translation.height > 140 || drag.predictedEndTranslation.height > 400 { onClose() }
                    withAnimation(.smooth(duration: 0.35)) { pullY = 0 }
                    return
                }
                let x = drag.translation.width, flung = drag.predictedEndTranslation.width
                let far = width / 3
                guard store.playing != nil, abs(x) > far || abs(flung) > width * 0.6 else {
                    withAnimation(.spring(duration: 0.4, bounce: 0.25)) { artX = 0 }
                    return
                }
                let direction: CGFloat = (abs(x) > far ? x : flung) < 0 ? -1 : 1
                leaving = direction
                withAnimation(.easeIn(duration: 0.22)) { artX = direction * width }
                onControl(direction < 0 ? "next" : "previous")
                // "Previous" a few seconds into a song only restarts it, and a failed skip changes
                // nothing: either way, bring the cover back rather than leave the wall empty.
                let uri = store.playing?.uri
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    if leaving != nil, store.playing?.uri == uri { arrive() }
                }
            }
    }

    /// A new song (or a swipe that came to nothing): slide the cover in from the side opposite
    /// to where the last one went. A song change with no swipe just appears in place.
    private func arrive() {
        guard let direction = leaving else { return }
        leaving = nil
        var jump = SwiftUI.Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { artX = -direction * width }
        withAnimation(.spring(duration: 0.5, bounce: 0.15)) { artX = 0 }
    }

    private func loadPalette(_ url: String?) async {
        guard let url, url != paletteFor, let next = await AlbumPalette.load(url) else { return }
        under = palette
        withAnimation(.easeInOut(duration: 2.5)) {
            palette = next
            paletteFor = url
        }
    }
}

/// How far into the song, as a hairline that fills.
private struct ProgressLine: View {
    let song: SpotifyPlaying

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            GeometryReader { geo in
                Capsule().fill(.white.opacity(0.22))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.85))
                            .frame(width: geo.size.width * song.progress(at: context.date))
                            .animation(.linear(duration: 1), value: context.date)
                    }
            }
            .frame(height: 3)
        }
    }
}

// MARK: The background

/// A 3×3 mesh of the cover's colours whose inner points wander slowly, so the wall breathes
/// with the album rather than sitting still.
private struct DriftingGradient: View {
    let palette: AlbumPalette

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            MeshGradient(width: 3, height: 3, points: Self.points(t), colors: palette.mesh)
        }
        .ignoresSafeArea()
    }

    /// Corners pinned, edge midpoints slide along their edge, the centre roams. Different slow
    /// periods per point (tens of seconds) so it never visibly loops.
    private static func points(_ t: Double) -> [SIMD2<Float>] {
        func wave(_ period: Double, _ phase: Double, _ amount: Double) -> Float {
            Float(sin(t * 2 * .pi / period + phase) * amount)
        }
        return [
            [0, 0], [0.5 + wave(23, 0, 0.25), 0], [1, 0],
            [0, 0.5 + wave(29, 1, 0.25)],
            [0.5 + wave(19, 2, 0.2), 0.5 + wave(31, 3, 0.2)],
            [1, 0.5 + wave(27, 4, 0.25)],
            [0, 1], [0.5 + wave(37, 5, 0.25), 1], [1, 1],
        ]
    }
}

/// The main colours of a cover, picked from a tiny copy of it.
struct AlbumPalette: Equatable {
    let colors: [Color]

    static let fallback = AlbumPalette(colors: [
        Color(red: 0.12, green: 0.12, blue: 0.16), Color(red: 0.22, green: 0.2, blue: 0.28),
        Color(red: 0.1, green: 0.14, blue: 0.2), Color(red: 0.18, green: 0.16, blue: 0.22),
    ])

    /// Nine colours for the mesh, the strongest in the middle and the rest spread around it.
    var mesh: [Color] {
        let c = colors.isEmpty ? Self.fallback.colors : colors
        func at(_ i: Int) -> Color { c[i % c.count] }
        return [at(1), at(2), at(3),
                at(3), at(0), at(1),
                at(2), at(1), at(0)]
    }

    static func load(_ url: String) async -> AlbumPalette? {
        guard let address = URL(string: url),
              let data = try? await URLSession.shared.data(from: address).0 else { return nil }
        let colors = await Task.detached(priority: .utility) { AlbumPalette.dominant(in: data) }.value
        guard !colors.isEmpty else { return nil }
        return AlbumPalette(colors: colors.map { Color(red: $0.r, green: $0.g, blue: $0.b) })
    }

    nonisolated private struct RGB: Sendable { var r, g, b: Double }
    nonisolated private struct Bucket { var sum = RGB(r: 0, g: 0, b: 0); var count = 0; var weight = 0.0 }

    /// Shrinks the cover to 24×24, buckets the pixels by hue and brightness, and keeps the four
    /// buckets that cover the most of it, favouring colour over grey. Brightness is capped so the
    /// background never outshines the cover or washes out the white type.
    nonisolated private static func dominant(in data: Data) -> [RGB] {
        guard let image = UIImage(data: data)?.cgImage else { return [] }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return [] }

        var buckets: [Int: Bucket] = [:]
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            let maxC = max(r, g, b), minC = min(r, g, b)
            let sat = maxC == 0 ? 0 : (maxC - minC) / maxC
            var hue = 0.0
            if maxC != minC {
                if maxC == r { hue = (g - b) / (maxC - minC) }
                else if maxC == g { hue = 2 + (b - r) / (maxC - minC) }
                else { hue = 4 + (r - g) / (maxC - minC) }
                hue = (hue / 6).truncatingRemainder(dividingBy: 1)
                if hue < 0 { hue += 1 }
            }
            // Greys share buckets by brightness only; colours by hue and brightness.
            let key = sat < 0.18 ? 100 + Int(maxC * 4) : Int(hue * 12) * 10 + Int(maxC * 3)
            var bucket = buckets[key] ?? Bucket()
            bucket.sum.r += r; bucket.sum.g += g; bucket.sum.b += b
            bucket.count += 1
            bucket.weight += 0.35 + sat
            buckets[key] = bucket
        }
        return buckets.values
            .sorted { $0.weight > $1.weight }
            .prefix(4)
            .map { bucket in
                let n = Double(bucket.count)
                var c = RGB(r: bucket.sum.r / n, g: bucket.sum.g / n, b: bucket.sum.b / n)
                let brightest = max(c.r, c.g, c.b)
                if brightest > 0.75 {
                    let k = 0.75 / brightest
                    c = RGB(r: c.r * k, g: c.g * k, b: c.b * k)
                }
                return c
            }
    }
}
