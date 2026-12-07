import SwiftUI

/// The Fire TV remote, laid out like the Apple TV Remote on iPhone: touch surface, Back / TV,
/// Play-Pause / Mute and a volume rocker, in the app's glass.
struct RemoteSheet: View {
    let entity: HAEntity

    @Environment(AppSession.self) private var session
    @State private var sending: RemoteCommand?
    @State private var toast = Toast()
    @State private var taps = 0
    @State private var presses = RemotePresses()

    @State private var anchor: CGPoint?
    @State private var swiped = false
    @State private var padPressed = false

    private let pad = RoundedRectangle(cornerRadius: 36, style: .continuous)

    /// The layout of the Apple TV Remote on iPhone: a title bar, the big touch surface,
    /// then Back / TV, Play-Pause / Mute beside the tall volume rocker.
    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                topBar
                touchSurface
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 16) {
                        HStack(spacing: 16) {
                            round(.back, "Back", "chevron.left")
                            round(.home, "Home", "tv")
                        }
                        HStack(spacing: 16) {
                            round(.playPause, "Play or pause", "playpause.fill")
                            round(.mute, "Mute", "speaker.slash.fill")
                        }
                    }
                    volumeRocker
                }
                .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 16)
            .toolbar(.hidden, for: .navigationBar)
            .hubPageStyle()
            .sensoryFeedback(.impact(weight: .light), trigger: taps)
            .toast(toast)
            .task { await sendPresses() }
            .task { await keepWarm() }
        }
    }

    // MARK: Pieces

    private var topBar: some View {
        HStack(spacing: 12) {
            key(.power, "Power", size: 48) { Image(systemName: "power").foregroundStyle(.red) }
            Spacer()
            VStack(spacing: 1) {
                Text(entity.name).font(.headline)
                Text(entity.state.capitalized).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { press(.openJellyfin) } label: {
                ZStack {
                    Color.clear.glassGlare(.regular.interactive(), in: Circle())
                    if sending == .openJellyfin { ProgressView() } else { Image(systemName: "play.rectangle.fill") }
                }
                .frame(width: 48, height: 48)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(entity.remoteTarget(.openJellyfin) == nil || sending == .openJellyfin)
            .opacity(entity.remoteTarget(.openJellyfin) == nil ? 0.35 : 1)
            .accessibilityLabel("Open Jellyfin")
        }
    }

    /// The touch surface: swipe to move (keep dragging to keep moving), tap to select.
    private var touchSurface: some View {
        ZStack {
            Color.clear.glassGlare(.regular, in: pad)
            Color.white.opacity(padPressed ? 0.10 : 0).clipShape(pad)
            // Edge hints, the way the Apple TV remote marks its pad.
            VStack {
                Image(systemName: "chevron.compact.up")
                Spacer()
                Image(systemName: "chevron.compact.down")
            }
            HStack {
                Image(systemName: "chevron.compact.left")
                Spacer()
                Image(systemName: "chevron.compact.right")
            }
        }
        .font(.system(size: 30, weight: .semibold))
        .foregroundStyle(Color.secondary.opacity(0.7))
        .padding(10)
        .frame(maxWidth: .infinity)
        .aspectRatio(1, contentMode: .fit)
        .contentShape(pad)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    padPressed = true
                    let from = anchor ?? value.startLocation
                    anchor = from
                    let dx = value.location.x - from.x, dy = value.location.y - from.y
                    guard max(abs(dx), abs(dy)) > 46 else { return }
                    swiped = true
                    anchor = value.location
                    let command: RemoteCommand
                    if abs(dx) > abs(dy) { command = dx > 0 ? RemoteCommand.right : RemoteCommand.left }
                    else { command = dy > 0 ? RemoteCommand.down : RemoteCommand.up }
                    press(command)
                }
                .onEnded { _ in
                    if !swiped { press(.select) }
                    swiped = false
                    anchor = nil
                    padPressed = false
                }
        )
        .animation(.easeOut(duration: 0.12), value: padPressed)
        .accessibilityElement()
        .accessibilityLabel("Touch surface")
        .accessibilityHint("Swipe to move, double tap to select")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { press(.select) }
        .accessibilityAction(named: "Up") { press(.up) }
        .accessibilityAction(named: "Down") { press(.down) }
        .accessibilityAction(named: "Left") { press(.left) }
        .accessibilityAction(named: "Right") { press(.right) }
    }

    private func round(_ command: RemoteCommand, _ title: String, _ symbol: String) -> some View {
        key(command, title, size: 78) { Image(systemName: symbol).font(.system(size: 24, weight: .semibold)) }
    }

    /// The tall + / − pill.
    private var volumeRocker: some View {
        VStack(spacing: 0) {
            rockerHalf(.volumeUp, "Volume up", "plus")
            rockerHalf(.volumeDown, "Volume down", "minus")
        }
        .frame(width: 78, height: 172)
        .glassGlare(.regular, in: Capsule())
    }

    private func rockerHalf(_ command: RemoteCommand, _ title: String, _ symbol: String) -> some View {
        Button { press(command) } label: {
            Image(systemName: symbol).font(.system(size: 24, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .disabled(entity.remoteTarget(command) == nil)
        .opacity(entity.remoteTarget(command) == nil ? 0.35 : 1)
        .accessibilityLabel(title)
    }

    private func key<Label: View>(
        _ command: RemoteCommand, _ title: String, size: CGFloat, @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            press(command)
        } label: {
            ZStack {
                Color.clear.glassGlare(.regular.interactive(), in: Circle())
                if sending == command { ProgressView() } else { label() }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .disabled(entity.remoteTarget(command) == nil || sending == command)
        .opacity(entity.remoteTarget(command) == nil ? 0.35 : 1)
        .accessibilityLabel(title)
    }

    // MARK: Sending

    /// Taps never wait on each other: the haptic fires at once, and the press joins a line that
    /// goes out in order (separate requests could reach the hub out of order and move the TV's
    /// focus the wrong way). Power and Open Jellyfin wait for the TV's answer, so they skip it.
    private func press(_ command: RemoteCommand) {
        guard let target = entity.remoteTarget(command) else { return }
        taps += 1
        if command.waits {
            Task { await send(target, command) }
        } else {
            presses.add(target, command)
        }
    }

    private func sendPresses() async {
        for await (target, command) in presses.stream {
            await send(target, command)
        }
    }

    private func send(_ target: String, _ command: RemoteCommand) async {
        if command.waits { sending = command }
        defer { if command.waits { sending = nil } }
        struct Reply: Decodable { let lastError: String? }
        do {
            let reply: Reply? = try await session.api.run("remote", [.string(target), .string(command.rawValue)])
            if let message = reply?.lastError { toast.show(message, error: true) }
        } catch {
            toast.error(error)
        }
    }

    /// The Pi keeps a key server running on the Fire TV that makes a press take ~10 ms instead of
    /// the ~1.6 s `input keyevent` costs, but it quits after 10 idle minutes. Starting it (about a
    /// second) as the remote opens, and nudging it while the remote stays open, keeps that cost
    /// off the first press. This also opens the connection to the hub before the first tap.
    private func keepWarm() async {
        guard let target = entity.remoteTarget(.select) else { return }
        while !Task.isCancelled {
            _ = try? await session.api.run("remote", [.string(target), .string("warm")], as: Empty.self)
            try? await Task.sleep(for: .seconds(300))
        }
    }
}

/// The remote's presses, in the order they were made.
@MainActor
final class RemotePresses {
    let stream: AsyncStream<(String, RemoteCommand)>
    private let continuation: AsyncStream<(String, RemoteCommand)>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: (String, RemoteCommand).self)
    }

    func add(_ target: String, _ command: RemoteCommand) {
        continuation.yield((target, command))
    }

    deinit { continuation.finish() }
}
