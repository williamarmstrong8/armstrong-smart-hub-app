import AuthenticationServices
import SwiftUI

/// What Spotify is playing, from the Pi's hub (`/api/mobile/spotify`), for the wall: the
/// now-playing card that stands in for the fitness card, and the album pop-up when a song starts.
struct SpotifyPlaying: Decodable, Equatable {
    let title: String
    let subtitle: String
    let album: String?
    let image: String?
    let durationMs: Int
    var progressMs: Int
    var isPlaying: Bool
    let device: String?
    let uri: String
    var at: String

    /// Where the song is now, running the clock on from when the hub read it.
    func progress(at now: Date) -> Double {
        guard durationMs > 0 else { return 0 }
        var ms = Double(progressMs)
        if isPlaying, let read = ISO.parse(at) { ms += now.timeIntervalSince(read) * 1000 }
        return min(max(ms / Double(durationMs), 0), 1)
    }

    /// The same song, played or paused from now: what the wall shows before Spotify confirms it.
    func with(isPlaying playing: Bool, at now: Date = .now) -> SpotifyPlaying {
        var next = self
        next.progressMs = Int(progress(at: now) * Double(durationMs))
        next.isPlaying = playing
        next.at = now.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
        return next
    }
}

private struct SpotifyState: Decodable {
    let status: String
    let playing: SpotifyPlaying?
    /// Connected before the hub asked to see what he plays most: one more sign-in adds it.
    let reconnect: Bool?
}

@MainActor
@Observable
final class NowPlayingStore {
    private(set) var status = "unknown"
    private(set) var playing: SpotifyPlaying?
    /// The song the pop-up is showing, while it's up.
    private(set) var popup: SpotifyPlaying?
    private(set) var pausedAt: Date?
    /// The wall's full-screen player is up ("Jarvis, open the record player").
    private(set) var playerShown = false

    private var seenFirst = false
    /// A play or pause the wall already shows. When Spotify plays on the phone, the command goes
    /// through the phone's app, which reports the change a second or more late, so until Spotify
    /// agrees (or a few seconds pass) a stale answer mustn't flip the cover back.
    private var expected: (isPlaying: Bool, until: Date)?
    private var lastURI: String?
    private var popupTask: Task<Void, Never>?
    /// Puts the player away a few seconds after the music stops (not when a song merely ends).
    private var closeTask: Task<Void, Never>?
    /// How long the music must stay stopped before the player closes: a tap to pause and
    /// straight back to play keeps it up.
    private static let closeAfterStop: Double = 4

    /// The card swaps in while music plays, and stays a few minutes after a pause.
    var showsCard: Bool {
        guard let playing else { return false }
        if playing.isPlaying { return true }
        return pausedAt.map { Date.now.timeIntervalSince($0) < 300 } ?? false
    }

    var isConnected: Bool { status == "connected" }
    var needsConnect: Bool { status == "not_connected" }
    /// Spotify works, but Jarvis can't see what he plays most until it's connected again.
    private(set) var reconnect = false
    /// The wall's "Connect Spotify" / "Reconnect Spotify" pill.
    var offersConnect: Bool { needsConnect || reconnect }

    /// Polls every few seconds while connected, once a minute otherwise.
    func run(api: APIClient) async {
        while !Task.isCancelled {
            await load(api: api)
            try? await Task.sleep(for: .seconds(isConnected ? 3 : 60))
        }
    }

    func load(api: APIClient) async {
        guard let state: SpotifyState = try? await api.get("/api/mobile/spotify") else { return }
        status = state.status
        reconnect = state.reconnect ?? false
        apply(state.playing)
    }

    private func apply(_ incoming: SpotifyPlaying?) {
        var next = incoming
        if let e = expected {
            if Date.now > e.until || incoming == nil || incoming?.isPlaying == e.isPlaying {
                expected = nil
            } else if let incoming {
                // Spotify hasn't caught up: keep the wall's own clock for the same song.
                next = playing?.uri == incoming.uri ? playing : incoming.with(isPlaying: e.isPlaying)
            }
        }
        // The music stopped while the player was up: put the player away. Opening it while
        // nothing plays leaves it alone, so you can press play on it.
        let wasPlaying = playing?.isPlaying == true
        let isPlaying = next?.isPlaying == true
        if isPlaying {
            closeTask?.cancel()
            closeTask = nil
        } else if wasPlaying, playerShown, closeTask == nil {
            closeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.closeAfterStop))
                guard !Task.isCancelled, let self, self.playerShown, self.playing?.isPlaying != true else { return }
                self.closeTask = nil
                self.setPlayer(false)
            }
        }
        // The full-screen player already shows the new song; no pop-up over it.
        if let next, next.isPlaying, next.uri != lastURI, seenFirst, !playerShown {
            showPopup(next)
        }
        if let next {
            if next.isPlaying { pausedAt = nil } else if pausedAt == nil { pausedAt = .now }
            lastURI = next.uri
        }
        playing = next
        seenFirst = true
    }

    private func showPopup(_ song: SpotifyPlaying) {
        popupTask?.cancel()
        withAnimation(.smooth(duration: 0.45)) { popup = song }
        popupTask = Task {
            try? await Task.sleep(for: .seconds(7))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.6)) { popup = nil }
        }
    }

    func setPlayer(_ shown: Bool) {
        closeTask?.cancel()
        closeTask = nil
        if shown { popupTask?.cancel(); popup = nil }
        withAnimation(.smooth(duration: 0.7)) { playerShown = shown }
    }

    func dismissPopup() {
        popupTask?.cancel()
        withAnimation(.smooth(duration: 0.4)) { popup = nil }
    }

    // MARK: Control

    private struct ControlBody: Encodable { let op = "control"; let action: String }
    private struct ControlReply: Decodable { let playing: SpotifyPlaying? }

    /// play, pause, toggle, next or previous. A play or pause shows on the wall at once; the
    /// rest updates from the answer, then from a couple of quick looks, because a phone tells
    /// Spotify about the change late.
    func control(_ action: String, api: APIClient, toast: Toast) async {
        if let p = playing, ["play", "pause", "toggle"].contains(action) {
            let want = action == "toggle" ? !p.isPlaying : action == "play"
            expected = nil
            apply(p.with(isPlaying: want))
            expected = (want, .now + 6)
        }
        do {
            let reply: ControlReply = try await api.post("/api/mobile/spotify", body: ControlBody(action: action))
            if let p = reply.playing { lastURI = p.uri; apply(p) }
        } catch {
            expected = nil
            toast.error(error)
            await load(api: api)
            return
        }
        for wait in [0.8, 1.6] {
            try? await Task.sleep(for: .seconds(wait))
            await load(api: api)
        }
    }

    // MARK: Connecting Spotify

    private struct ConnectBody: Encodable { let op = "connect" }
    private struct ConnectReply: Decodable { let url: String }
    private static var holder: PresentationContext?

    /// The hub's Spotify sign-in in a browser sheet. Spotify sends the browser back to the hub,
    /// which keeps the tokens and bounces to armstronghub://spotify.
    func connect(api: APIClient, toast: Toast) async {
        do {
            let reply: ConnectReply = try await api.post("/api/mobile/spotify", body: ConnectBody())
            guard let url = URL(string: reply.url) else { return }
            let callback: URL = try await withCheckedThrowingContinuation { continuation in
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "armstronghub") { url, error in
                    if let url { continuation.resume(returning: url) } else { continuation.resume(throwing: error ?? URLError(.badServerResponse)) }
                }
                let context = PresentationContext()
                Self.holder = context
                session.presentationContextProvider = context
                session.start()
            }
            Self.holder = nil
            let ok = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ok" }?.value == "1"
            if ok { toast.show("Spotify connected") } else { toast.show("Spotify wasn't connected") }
            await load(api: api)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            Self.holder = nil
        } catch {
            Self.holder = nil
            toast.error(error)
        }
    }

    private final class PresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}

// MARK: The card

/// Joins the top row beside the weather while music plays: just the album cover, filling the card.
/// Tap to pause or play; hold for Reconnect Spotify.
///
/// Square, one card tall: the clock card beside it gives up the width. The plain background
/// sets that size and the cover only fills it (as an overlay), so the image can't change it.
struct NowPlayingTile: View {
    let store: NowPlayingStore
    let onControl: (String) -> Void
    let onReconnect: () -> Void
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        if let p = store.playing {
            let shape = RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous)
            BrickLook.card
                .frame(width: height, height: height)
                .overlay {
                    AsyncImage(url: p.image.flatMap(URL.init(string:))) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "music.note").font(.system(size: 40)).foregroundStyle(BrickLook.soft)
                    }
                }
                .clipShape(shape)
                .opacity(p.isPlaying ? 1 : 0.55)
                .animation(.easeOut(duration: 0.3), value: p.isPlaying)
                .contentShape(shape)
                .onTapGesture { onControl(p.isPlaying ? "pause" : "play") }
                .contextMenu {
                    Button("Reconnect Spotify", systemImage: "arrow.triangle.2.circlepath", action: onReconnect)
                }
                .accessibilityLabel("\(p.title) by \(p.subtitle)")
        }
    }
}

/// The album cover, rounded, with a soft placeholder while it loads.
struct AlbumArt: View {
    let url: String?
    let size: CGFloat
    var radius: CGFloat = 14

    var body: some View {
        AsyncImage(url: url.flatMap(URL.init(string:))) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(BrickLook.track)
                .overlay { Image(systemName: "music.note").font(.system(size: size * 0.3)).foregroundStyle(BrickLook.soft) }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

// MARK: The pop-up

/// When a new song starts: the cover big in the middle of the wall for a few seconds.
/// Tap anywhere to close it sooner.
struct NowPlayingPopup: View {
    let song: SpotifyPlaying
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            AsyncImage(url: song.image.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill().blur(radius: 60).opacity(0.45)
            } placeholder: { Color.clear }
            .ignoresSafeArea()
            VStack(spacing: 28) {
                AlbumArt(url: song.image, size: 420, radius: 24)
                    .shadow(color: .black.opacity(0.35), radius: 30, y: 14)
                VStack(spacing: 8) {
                    Text(song.title)
                        .font(.system(size: 40, weight: .semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Text([song.subtitle, song.album].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(BrickLook.soft)
                        .lineLimit(1)
                }
                .padding(.horizontal, 60)
            }
            .foregroundStyle(BrickLook.ink)
        }
        .contentShape(.rect)
        .onTapGesture(perform: onClose)
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }
}
