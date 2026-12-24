import SwiftUI

@main
struct HubApp: App {
    @UIApplicationDelegateAdaptor(HubAppDelegate.self) private var appDelegate
    @State private var session = AppSession()
    /// One Bluetooth link to the watch for the app's lifetime.
    @State private var watch = WatchLink()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // The iPad wall reads the phone's fitness data from the Pi instead of its own database.
        LocalHub.isWall = UIDevice.current.userInterfaceIdiom == .pad
        // The phone's and the wall's databases stay the same through iCloud.
        LocalSync.shared.start()
        // Lock screen and widget buttons run here, even when they wake the app in the background.
        WorkoutActions.handler = { action in
            WorkoutStore.shared.handle(action)
            #if os(iOS)
            await WorkoutActivityController.shared.flush()
            #endif
        }
        TVActions.handler = { await TVActivityController.shared.handle($0) }
        // Check-in notifications answer themselves from the lock screen.
        CheckinReminders.shared.start()
        // Home, work and gym geofences: an arrival can relaunch the app in the background.
        PlaceMonitor.shared.start()
        // Tells the hub which place and city you're in, by name.
        WhereReporter.shared.start()
        // Strava posting was removed: clear its saved keys, tokens and drafts from the phone.
        Keychain.delete("strava.credentials")
        Keychain.delete("strava.session")
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: "Strava"))
        #if os(iOS)
        WorkoutActivityController.shared.sync(WorkoutStore.shared)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(watch)
                #if DEBUG
                .onAppear { FitnessRenderDebug.runIfAsked(watch: watch, session: session) }
                #endif
                // Brick timers and schedules, whichever tab is open.
                .onChange(of: scenePhase, initial: true) { _, p in
                    guard p == .active else { return }
                    BrickStore.shared.check()
                    #if os(iOS)
                    // A Live Activity can only be started with the app open: catch up on one that couldn't be.
                    WorkoutActivityController.shared.sync(WorkoutStore.shared)
                    #endif
                }
                // Catch up with the other device whenever the app comes to the front.
                .onChange(of: scenePhase) { _, p in if p == .active { Task { await LocalSync.shared.syncNow() } } }
                // What's playing on the TV, checked while the app is open.
                .onChange(of: scenePhase, initial: true) { _, p in
                    guard session.isSignedIn else { return }
                    if p == .active { TVActivityController.shared.appBecameActive() }
                    if p == .background { TVActivityController.shared.appWentToBackground() }
                }
                // Live watch readings go to the hub from here, whichever tab is open (or none).
                .onChange(of: session.isSignedIn, initial: true) { _, signedIn in
                    watch.api = signedIn ? session.api : nil
                    CheckinReminders.shared.api = signedIn ? session.api : nil
                    // Drinks logged on the phone go to the hub, with a one-time backfill of the log so far.
                    AlcoholStore.shared.api = signedIn ? session.api : nil
                    TVActivityController.shared.api = signedIn ? session.api : nil
                    // Jarvis's build updates come in as notifications.
                    PushRegistration.shared.api = signedIn ? session.api : nil
                    // The morning and night health briefings, and the work done while the app is closed.
                    HealthBriefing.shared.api = signedIn ? session.api : nil
                    BackgroundRefresh.shared.api = signedIn ? session.api : nil
                    LifeContext.shared.api = signedIn ? session.api : nil
                    // The 8 am and 6 pm check-ins, from the last page the phone has.
                    if signedIn { Task { await CheckinReminders.shared.schedule(CheckinStore.shared) } }
                }
                // A sync after waking brings last night's sleep: guess again so 8 am can say what it thinks,
                // and send the morning briefing once the night is in.
                .onChange(of: watch.files.lastSync) { if session.isSignedIn { Task { await BackgroundRefresh.shared.run() } } }
                // Opening the app sends a briefing that's due; going to the background asks for the next refresh.
                .onChange(of: scenePhase) { _, p in
                    guard session.isSignedIn else { return }
                    if p == .active { Task { await HealthBriefing.shared.runIfDue() } }
                    if p == .background { BackgroundRefresh.shared.schedule() }
                }
                .onChange(of: scenePhase) { _, p in if p == .background { watch.live.save() } }
                // Drinks logged while the hub was out of reach.
                .onChange(of: scenePhase) { _, p in if p == .active, session.isSignedIn { AlcoholStore.shared.sync() } }
                // Meals agents sent to the Pi's food API join the diet log, then the day goes to the shared brain.
                .onChange(of: scenePhase, initial: true) { _, p in
                    if p == .active, session.isSignedIn { Task { await DietInbox.pull(api: session.api); await BrainSync.shared.run(api: session.api) } }
                }
                // Where you are, for the hub: a fresh look on opening, and when a workout starts or ends.
                .onChange(of: scenePhase, initial: true) { _, p in if p == .active, session.isSignedIn { WhereReporter.shared.refresh() } }
                .onChange(of: WorkoutStore.shared.isActive) { WhereReporter.shared.report() }
                // Opening the app at the gym puts the pass up, once a visit.
                .onChange(of: scenePhase, initial: true) { _, p in
                    if p == .active, session.isSignedIn, UIDevice.current.userInterfaceIdiom == .phone {
                        GymPass.shared.showIfJustArrived()
                    }
                }
        }
        // iOS's background refreshes (BackgroundRefresh.schedule asks for them).
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            await BackgroundRefresh.shared.run()
        }
    }
}

/// Signed in shows the tabs; signed out shows the login screen.
struct RootView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.openURL) private var openURL

    #if DEBUG
    /// BRICK_PREVIEW=1 opens straight on the Brick tab with sample data, for screenshots.
    private var brickPreview: Bool { ProcessInfo.processInfo.environment["BRICK_PREVIEW"] != nil }
    #else
    private let brickPreview = false
    #endif

    var body: some View {
        Group {
            if session.isSignedIn || brickPreview {
                // The iPad is an always-on panel: just the dashboard, no tabs.
                if UIDevice.current.userInterfaceIdiom == .pad {
                    // Full screen on the wall: no clock, Wi-Fi or battery along the top,
                    // and the home bar fades out (iPadOS brings it back on a touch at the bottom edge).
                    DashboardTab()
                        .statusBarHidden()
                        .persistentSystemOverlays(.hidden)
                } else {
                    MainTabView()
                }
            } else {
                LoginView()
            }
        }
        .tint(HubDesign.action)
        // Dumb Phone's launcher: a widget's link always opens the hub, so another app's link that lands here
        // goes straight on to that app. Here rather than on the tabs, so it works signed out or mid-launch too.
        .onOpenURL { url in
            guard let scheme = url.scheme, scheme != "armstronghub", !scheme.hasPrefix("com.googleusercontent") else { return }
            openURL(url)
        }
        // No scroll bars anywhere; pages scroll without the indicator popping up.
        .scrollIndicators(.hidden)
    }
}

enum HubTab: Hashable {
    case home, finance, fitness, brick, reflection
}

/// The iPhone's tabs.
///
/// Every redraw of this view makes each tab's view again (and with it each tab's
/// `@State` stores), so its body reads nothing that changes often: the live heart
/// rate and the title card's drag each have their own small view below.
struct MainTabView: View {
    @State private var workouts = WorkoutStore.shared
    @State private var titles = TitleCardPresenter.shared
    /// Notification taps: which tab to show.
    @State private var router = AppRouter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tab: HubTab = {
        #if DEBUG
        if Demo.isOn {
            BrickStore.shared.demoSeed()
            switch Demo.startTab {
            case "fitness": return .fitness
            case "focus", "brick": return .brick
            case "finance": return .finance
            case "calendar": return .home
            default: return .home
            }
        }
        if ProcessInfo.processInfo.environment["BRICK_PREVIEW"] != nil {
            BrickStore.shared.debugSeed()
            return .brick
        }
        #endif
        return .home
    }()

    var body: some View {
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house", value: .home) {
                HomeView()
            }
            Tab("Finance", systemImage: "wallet.bifold", value: .finance) {
                FinanceView()
            }
            Tab("Fitness", systemImage: "figure.run", value: .fitness) {
                FitnessView()
            }
            Tab(Demo.copy("Brick", "Focus"), systemImage: Demo.isOn ? "circle" : "iphone.slash", value: .brick) {
                BrickView()
            }
            Tab("Reflection", systemImage: "leaf", value: .reflection) {
                ReflectionView()
            }
        }
        // The workout in progress, closed: a card above the tab bar that opens it again.
        .tabViewBottomAccessory(isEnabled: workouts.isActive) {
            MiniWorkoutBar(store: workouts)
        }
        // Keep the tab layout stable without re-rendering it through a live blur.
        // These modifiers apply only to the underlying tabs, not the modal overlay.
        .allowsHitTesting(titles.pick == nil)
        .accessibilityHidden(titles.pick != nil)
        .overlay { TitleCardDim(titles: titles) }
        .overlay {
            GeometryReader { geometry in
                if let p = titles.pick {
                    let presentationID = titles.presentationID
                    MediaDetailCard(pick: p, presentationID: presentationID,
                                    poster: titles.poster, toast: titles.toast, reveal: $titles.reveal,
                                    onChanged: titles.onChanged,
                                    onClose: {
                                        guard titles.presentationID == presentationID else { return }
                                        titles.close()
                                    }, onSent: {
                                        guard titles.presentationID == presentationID else { return }
                                        titles.sent()
                                    })
                        .id(presentationID)
                        .transition(reduceMotion ? .identity : .offset(y: geometry.size.height + 32))
                }
            }
            .allowsHitTesting(titles.pick != nil)
        }
        .sensoryFeedback(.impact(weight: .heavy), trigger: titles.sentAt) { _, now in now != nil }
        .onChange(of: tab) { titles.close() }
        .onDisappear { titles.close() }
        // Widgets and the TV's Live Activity open their tab: armstronghub://home, /fitness, /brick.
        #if DEBUG
        .onAppear {
            DemoCue.on("tab", arg: { name in
                switch name {
                case "home": tab = .home
                case "finance": tab = .finance
                case "calendar": tab = .home
                case "fitness": tab = .fitness
                case "focus", "brick": tab = .brick
                default: break
                }
            })
        }
        #endif
        // A notification tapped: its tab (the page scrolls to the card itself).
        .onChange(of: router.request, initial: true) { _, request in
            if let request { tab = request.tab }
        }
        .onOpenURL { url in
            guard url.scheme == "armstronghub" else { return }
            switch url.host() {
            case "home": tab = .home
            case "finance": tab = .finance
            case "calendar": tab = .home
            case "fitness": tab = .fitness
            case "brick": tab = .brick
            case "reflection": tab = .reflection
            // The workout's Live Activity: straight back into the workout, or Fitness once it's done.
            case "workout":
                tab = .fitness
                if workouts.active != nil { workouts.isPresented = true }
            default: break
            }
        }
        .toast(titles.toast)
        // The rest timer's line around the screen, while the workout is minimised.
        .overlay { RestStroke(store: workouts) }
        .fullScreenCover(isPresented: $workouts.isPresented) {
            ActiveWorkoutView(store: workouts, maxHr: workouts.maxHr)
        }
        // A finished workout asks how it felt.
        .sheet(item: $workouts.justFinished) { finished in
            SessionFeedbackSheet(kind: "workout", id: finished.id, title: finished.name)
        }
        // Live readings go into the workout in progress, whichever screen is showing.
        .background { WorkoutHeartRateFeed(workouts: workouts) }
        // The rest runs out with the workout closed too.
        .task(id: workouts.restEndsAt) {
            guard let end = workouts.restEndsAt else { return }
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            guard !Task.isCancelled, workouts.restEndsAt == end else { return }
            workouts.skipRest()
        }
        // A timed set started from the lock screen is logged with the workout closed too. The open
        // workout does this itself (with a buzz), so it gets there first.
        .task(id: workouts.setTimer) {
            guard let timer = workouts.setTimer else { return }
            try? await Task.sleep(for: .seconds(max(0, timer.endsAt.timeIntervalSinceNow) + 0.5))
            guard !Task.isCancelled, workouts.setTimer == timer else { return }
            workouts.finishSetTimer(liveHr: workouts.recentBpm)
        }
    }
}

/// Hands each live heart rate to the workout in progress. Its own view: the reading
/// changes every second, and reading it in MainTabView redrew the whole tab bar (and
/// remade every tab's stores, each reading its saved file) once a second.
private struct WorkoutHeartRateFeed: View {
    @Environment(WatchLink.self) private var watch
    let workouts: WorkoutStore

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: watch.heartRateAt) { _, at in
                if let at, let bpm = watch.heartRate?.bpm, workouts.isActive { workouts.record(bpm: bpm, at: at) }
            }
    }
}

/// The dim behind an open title card. Its own view: `reveal` changes on every frame
/// of the card's drag.
private struct TitleCardDim: View {
    let titles: TitleCardPresenter

    var body: some View {
        Color.black.opacity(0.4 * min(max(titles.reveal, 0), 1))
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
