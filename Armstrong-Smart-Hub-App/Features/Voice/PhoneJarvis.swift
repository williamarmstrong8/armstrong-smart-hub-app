import AVFoundation
import SwiftUI
import UIKit

/// "Hey Jarvis" on the iPhone, anywhere in the app.
///
/// The same VoiceAgent as the wall: the wake word runs on the phone while the app is open, and
/// Jarvis drops out of the Dynamic Island (JarvisIsland) in its own window above everything,
/// sheets and the workout cover included. Its session carries the phone's extra tools
/// (PhoneVoiceTools); the two that need the app itself run here.
@MainActor
@Observable
final class PhoneJarvis {
    static let shared = PhoneJarvis()

    let agent = VoiceAgent()

    /// Account › Jarvis. On by default.
    var listens: Bool = UserDefaults.standard.object(forKey: "jarvis.phone.listens") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(listens, forKey: "jarvis.phone.listens")
            apply()
        }
    }

    /// Another part of the app has the mic (saying a meal for the diet log): Jarvis lets go until it's done.
    @ObservationIgnored var paused = false {
        didSet { if paused != oldValue { apply() } }
    }

    /// The phone's volume is all the way down (or nearly): Jarvis can't be heard, so its reply
    /// is shown in the panel instead, and stays up long enough to read.
    private(set) var quiet = false
    private static let quietVolume: Float = 0.07
    @ObservationIgnored private var volumeWatch: NSKeyValueObservation?

    @ObservationIgnored private var api: APIClient?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var window: JarvisWindow?
    @ObservationIgnored private var hide: Task<Void, Never>?
    /// Where the panel is on screen, so taps elsewhere reach the app while Jarvis only listens.
    @ObservationIgnored var panel: CGRect = .zero

    private init() {
        agent.localTool = { [weak self] name, arguments in await self?.runTool(name, arguments) }
        agent.lingerAfterReply = { [weak self] reply in
            guard self?.quiet == true else { return 0 }
            // About a reading pace, a couple of seconds at least and never more than twelve.
            return min(12, 2 + Double(reply.split(separator: " ").count) / 3.5)
        }
        let threshold = Self.quietVolume
        volumeWatch = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { [weak self] session, _ in
            let quiet = session.outputVolume < threshold
            Task { @MainActor in self?.quiet = quiet }
        }
        watchPresented()
    }

    func setAPI(_ api: APIClient?) {
        self.api = api
        apply()
    }

    /// The mic is only used while the app is in front: it stops in the background and starts
    /// again on return. A pulled-down Control Center (inactive) changes nothing.
    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active: active = true
        case .background: active = false
        default: return
        }
        apply()
    }

    private func apply() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        guard let api, listens, active, !paused, !Demo.isOn else {
            agent.stop()
            return
        }
        installWindow()
        Task { await agent.start(api: api) }
    }

    // MARK: Window

    private func installWindow() {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let window = JarvisWindow(windowScene: scene)
        // Above the status bar, where the Dynamic Island is.
        window.windowLevel = .statusBar + 1
        window.catches = { [weak self] point in
            guard let self, self.agent.presented else { return false }
            return self.agent.hasCard || self.panel.contains(point)
        }
        let host = UIHostingController(rootView: JarvisIsland(jarvis: self) { [weak self] rect in self?.panel = rect })
        host.view.backgroundColor = .clear
        window.rootViewController = host
        // Never key: the keyboard and focus stay with the app.
        window.isHidden = !agent.presented
        self.window = window
    }

    private func watchPresented() {
        withObservationTracking { _ = agent.presented } onChange: { [weak self] in
            Task { @MainActor in
                self?.presentedChanged()
                self?.watchPresented()
            }
        }
    }

    /// The window shows only while Jarvis is up, and stays a moment after so the panel can shrink back.
    private func presentedChanged() {
        hide?.cancel()
        if agent.presented {
            window?.isHidden = false
        } else {
            hide = Task {
                try? await Task.sleep(for: .seconds(0.8))
                guard !Task.isCancelled, !agent.presented else { return }
                window?.isHidden = true
                panel = .zero
            }
        }
    }

    // MARK: The app's own tools

    private func runTool(_ name: String, _ arguments: String) async -> (output: [String: Any], view: VoiceView?)? {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        switch name {
        case "openScreen":
            let tabs: [String: HubTab] = ["home": .home, "finance": .finance, "fitness": .fitness, "brick": .brick, "reflection": .reflection]
            guard let tab = tabs[args["screen"] as? String ?? ""] else { return (["error": "There's no screen called that."], nil) }
            AppRouter.shared.open(tab)
            // The screen is what was asked for: get out of the way.
            agent.finishAfterReply()
            return (["ok": true, "opened": args["screen"] ?? ""], nil)
        case "logDrinks":
            guard let kind = DrinkKind(rawValue: args["kind"] as? String ?? "") else {
                return (["error": "Say beer, wine or liquor."], nil)
            }
            let count = min(max((args["count"] as? NSNumber)?.intValue ?? 1, 1), 10)
            let store = AlcoholStore.shared
            store.add(kind, count: count)
            return (["ok": true, "logged": "\(count) \(kind.rawValue)", "drinksTonight": store.drinks(on: AlcoholStore.night(of: .now))], nil)
        default:
            return nil
        }
    }
}

/// Jarvis's window: it takes taps only on the panel (or the whole screen while a card is up),
/// so the app underneath keeps working while Jarvis listens.
final class JarvisWindow: UIWindow {
    var catches: (CGPoint) -> Bool = { _ in false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard catches(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}
