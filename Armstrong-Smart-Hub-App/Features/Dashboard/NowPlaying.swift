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
    let progressMs: Int
    let isPlaying: Bool
    let device: String?
    let uri: String
    let at: String

    /// Where the song is now, running the clock on from when the hub read it.
    func progress(at now: Date) -> Double {
        guard durationMs > 0 else { return 0 }
        var ms = Double(progressMs)
        if isPlaying, let read = ISO.parse(at) { ms += now.timeIntervalSince(read) * 1000 }
        return min(max(ms / Double(durationMs), 0), 1)
    }
}

private struct SpotifyState: Decodable {
    let status: String
    let playing: SpotifyPlaying?
}

@MainActor
@Observable
final class NowPlayingStore {
    private(set) var status = "unknown"
    private(set) var playing: SpotifyPlaying?
    /// The song the pop-up is showing, while it's up.
    private(set) var popup: SpotifyPlaying?
    private(set) var pausedAt: Date?

    private var seenFirst = false
    private var lastURI: String?
    private var popupTask: Task<Void, Never>?

    /// The card swaps in while music plays, and stays a few minutes after a pause.
    var showsCard: Bool {
        guard let playing else { return false }
        if playing.isPlaying { return true }
        return pausedAt.map { Date.now.timeIntervalSince($0) < 300 } ?? false
    }

    var isConnected: Bool { status == "connected" }
    var needsConnect: Bool { status == "not_connected" }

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
        apply(state.playing)
    }

    private func apply(_ next: SpotifyPlaying?) {
        if let next, next.isPlaying, next.uri != lastURI, seenFirst {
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

    func dismissPopup() {
        popupTask?.cancel()
        withAnimation(.smooth(duration: 0.4)) { popup = nil }
    }

    // MARK: Control

    private struct ControlBody: Encodable { let op = "control"; let action: String }
    private struct ControlReply: Decodable { let playing: SpotifyPlaying? }

    /// play, pause, toggle, next or previous. Updates the card straight from the answer.
    func control(_ action: String, api: APIClient, toast: Toast) async {
        do {
            let reply: ControlReply = try await api.post("/api/mobile/spotify", body: ControlBody(action: action))
            if let p = reply.playing { lastURI = p.uri; apply(p) }
        } catch {
            toast.error(error)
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

/// Stands in for the fitness card while music plays: the album cover, the song, a progress
/// line and back / play-pause / next.
struct NowPlayingTile: View {
    let store: NowPlayingStore
    let onControl: (String) -> Void
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        if let p = store.playing {
            HStack(spacing: 20) {
                AlbumArt(url: p.image, size: height - 40)
                VStack(alignment: .leading, spacing: 0) {
                    BrickCaps(text: p.isPlaying ? "Now playing" : "Paused")
                        .foregroundStyle(BrickLook.soft)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(p.title)
                        .font(.system(size: 30, weight: .regular))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                    Text(p.subtitle)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(BrickLook.soft)
                        .lineLimit(1)
                    Spacer(minLength: 10)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Capsule().fill(BrickLook.track)
                            .frame(height: 4)
                            .overlay(alignment: .leading) {
                                GeometryReader { g in
                                    Capsule().fill(BrickLook.ink).frame(width: g.size.width * p.progress(at: context.date))
                                }
                            }
                    }
                    .frame(height: 4)
                    Spacer(minLength: 10)
                    HStack(spacing: 34) {
                        button("backward.fill", size: 22) { onControl("previous") }
                        button(p.isPlaying ? "pause.fill" : "play.fill", size: 30) { onControl(p.isPlaying ? "pause" : "play") }
                        button("forward.fill", size: 22) { onControl("next") }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(BrickLook.card, in: RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
            .foregroundStyle(BrickLook.ink)
        }
    }

    private func button(_ icon: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 52, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(CardPressStyle())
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
