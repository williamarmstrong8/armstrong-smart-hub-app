import SwiftUI

/// The Fire TV remote as a full page, laid out like the Apple TV Remote on iPhone, in the app's glass.
struct RemoteSheet: View {
    let entity: HAEntity

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var sending: RemoteCommand?
    @State private var toast = Toast()
    @State private var taps = 0
    @State private var presses = RemotePresses()
    @State private var typing = false
    @State private var typed = ""
    @FocusState private var typeFocused: Bool

    @State private var anchor: CGPoint?
    @State private var swiped = false
    @State private var padPressed = false

    private let pad = RoundedRectangle(cornerRadius: 44, style: .continuous)

    /// The Apple TV Remote's layout as a full page: back, a wide pill and power across the top,
    /// the touch surface filling the middle, then Play-Pause and Home along the bottom.
    var body: some View {
        VStack(spacing: 22) {
            topBar
            touchSurface
            if typing { typeBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
            bottomBar
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.9), value: typing)
        .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .hubPageStyle()
        .toolbar(.hidden, for: .navigationBar)
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .toast(toast)
        .task { await sendPresses() }
        .task { await keepWarm() }
    }

    // MARK: Pieces

    private var topBar: some View {
        HStack(spacing: 14) {
            // Leaves this page (not a TV command; Back for the TV is the big button below).
            Button { dismiss() } label: {
                ZStack {
                    Color.clear.glassGlare(.regular.interactive(), in: Circle())
                    Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold))
                }
                .frame(width: 56, height: 56)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel("Close remote")
            volumeRocker
            Button {
                typing.toggle()
                if typing { typeFocused = true } else { typeFocused = false }
            } label: {
                ZStack {
                    Color.clear.glassGlare(.regular.interactive(), in: Circle())
                    Image(systemName: "keyboard").font(.system(size: 20, weight: .semibold))
                }
                .frame(width: 56, height: 56)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel("Type on the TV")
            key(.power, "Power", size: 56) { Image(systemName: "power").font(.system(size: 20, weight: .semibold)) }
        }
    }

    /// Volume down and up as one glass pill: minus on the left, plus on the right.
    private var volumeRocker: some View {
        let canAdjust = entity.remoteTarget(.volumeUp) != nil
        return ZStack {
            Color.clear.glassGlare(.regular.interactive(), in: .capsule)
            HStack(spacing: 0) {
                Button { press(.volumeDown) } label: {
                    Image(systemName: "minus").font(.system(size: 20, weight: .semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }
                .accessibilityLabel("Volume down")
                Image(systemName: "speaker.wave.2").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                Button { press(.volumeUp) } label: {
                    Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }
                .accessibilityLabel("Volume up")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .clipShape(.capsule)
        .disabled(!canAdjust)
        .opacity(canAdjust ? 1 : 0.35)
    }

    /// A glass field that sends what's typed to the TV's text box (search, sign-in).
    private var typeBar: some View {
        HStack(spacing: 10) {
            TextField("Type on the TV", text: $typed)
                .focused($typeFocused)
                .submitLabel(.send)
                .onSubmit { sendTyped() }
                .padding(.horizontal, 18).frame(height: 52)
                .glassGlare(.regular.interactive(), in: .capsule)
            Button { sendTyped() } label: {
                Image(systemName: "arrow.up").font(.system(size: 18, weight: .bold))
                    .frame(width: 52, height: 52)
                    .glassGlare(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(typed.isEmpty)
            .accessibilityLabel("Send text")
        }
    }

    private func sendTyped() {
        let text = typed
        guard !text.isEmpty, let target = entity.remoteTarget(.select) else { return }
        taps += 1
        typed = ""
        Task {
            do {
                let _: Empty? = try await session.api.run("remote", [.string(target), .string("text"), .string(text)])
            } catch {
                toast.error(error)
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            key(.playPause, "Play or pause", size: 84) { Image(systemName: "playpause").font(.system(size: 26, weight: .semibold)) }
            Spacer()
            key(.back, "Back", size: 112) { Image(systemName: "chevron.left").font(.system(size: 34, weight: .semibold)) }
            Spacer()
            key(.home, "Home", size: 84) { Image(systemName: "house").font(.system(size: 26, weight: .semibold)) }
        }
    }

    /// The touch surface: swipe to move (keep dragging to keep moving), tap to select.
    private var touchSurface: some View {
        ZStack {
            Color.clear.glassGlare(.regular, in: pad)
            Color.white.opacity(padPressed ? 0.10 : 0).clipShape(pad)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func key<Label: View>(
        _ command: RemoteCommand, _ title: String, size: CGFloat, @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            press(command)
        } label: {
            ZStack {
                Color.clear.glassGlare(.regular.interactive(), in: Circle())
                label()
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .disabled(entity.remoteTarget(command) == nil)
        .allowsHitTesting(sending != command)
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
