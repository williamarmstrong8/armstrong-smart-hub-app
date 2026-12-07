import SwiftUI
import UIKit

/// The Fire TV remote as a full page, laid out like the Apple TV Remote on iPhone, in the app's glass.
struct RemoteSheet: View {
    let entity: HAEntity

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var sending: RemoteCommand?
    @State private var toast = Toast()
    @State private var taps = 0
    @State private var presses = RemotePresses()
    /// True while a text field on the TV has its on-screen keyboard up; the phone's keyboard follows it.
    @State private var tvKeyboard = false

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
            bottomBar
        }
        .background { TVKeyboardInput(active: tvKeyboard, onText: typeOnTV) }
        .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .hubPageStyle()
        .toolbar(.hidden, for: .navigationBar)
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .toast(toast)
        .task { await sendPresses() }
        .task { await keepWarm() }
        .task { await followTVKeyboard() }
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
        for await _ in presses.wakes {
            while let (target, op) = presses.take() {
                switch op {
                case .press(let command): await send(target, command)
                case .text(let text): await sendText(target, text)
                }
            }
        }
    }

    /// What the phone's keyboard typed: letters as they come, "\u{8}" for Backspace, "\n" for Return.
    private func typeOnTV(_ text: String) {
        guard let target = entity.remoteTarget(.select) else { return }
        presses.type(target, text)
    }

    private func sendText(_ target: String, _ text: String) async {
        struct Reply: Decodable { let lastError: String? }
        do {
            let reply: Reply? = try await session.api.run("remote", [.string(target), .string("text"), .string(text)])
            if let message = reply?.lastError { toast.show(message, error: true) }
        } catch {
            toast.error(error)
        }
    }

    /// Asks the Pi to wait for the TV's on-screen keyboard to open or close (it answers on a change,
    /// or after ~20 s), so opening a search on the TV brings up the phone's keyboard by itself.
    private func followTVKeyboard() async {
        guard let target = entity.remoteTarget(.select) else { return }
        struct State: Decodable { let open: Bool; let supported: Bool }
        while !Task.isCancelled {
            do {
                let state: State? = try await session.api.run("remoteKeyboard", [.string(target), .bool(tvKeyboard)], timeout: 40)
                guard let state, state.supported else { return }
                if state.open != tvKeyboard { tvKeyboard = state.open }
            } catch is CancellationError {
                return
            } catch {
                try? await Task.sleep(for: .seconds(5))
            }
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

/// The remote's presses and typing, in the order they were made. Letters typed while an earlier
/// request is still out go together in the next one.
@MainActor
final class RemotePresses {
    enum Op { case press(RemoteCommand), text(String) }

    let wakes: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private var queue: [(String, Op)] = []

    init() {
        (wakes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    func add(_ target: String, _ command: RemoteCommand) {
        queue.append((target, .press(command)))
        continuation.yield()
    }

    func type(_ target: String, _ text: String) {
        if let last = queue.last, last.0 == target, case .text(let earlier) = last.1 {
            queue[queue.count - 1].1 = .text(earlier + text)
        } else {
            queue.append((target, .text(text)))
        }
        continuation.yield()
    }

    func take() -> (String, Op)? {
        queue.isEmpty ? nil : queue.removeFirst()
    }

    deinit { continuation.finish() }
}

/// An invisible view that holds the iPhone keyboard while `active`, and hands every key to `onText`
/// (Backspace as "\u{8}", Return as "\n"). Plain key input: no autocorrect or smart punctuation,
/// so what's typed is exactly what reaches the TV.
struct TVKeyboardInput: UIViewRepresentable {
    let active: Bool
    let onText: (String) -> Void

    func makeUIView(context: Context) -> KeyView { KeyView() }

    func updateUIView(_ view: KeyView, context: Context) {
        view.onText = onText
        if active, !view.isFirstResponder {
            DispatchQueue.main.async { view.becomeFirstResponder() }
        } else if !active, view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    final class KeyView: UIView, UIKeyInput {
        var onText: (String) -> Void = { _ in }
        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var spellCheckingType: UITextSpellCheckingType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no
        var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
        var returnKeyType: UIReturnKeyType = .search
        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }  // so Backspace still reaches the TV with nothing typed here
        func insertText(_ text: String) { onText(text) }
        func deleteBackward() { onText("\u{8}") }
    }
}
