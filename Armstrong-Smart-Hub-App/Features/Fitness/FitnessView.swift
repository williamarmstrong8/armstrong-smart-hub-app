import Charts
import SwiftUI

/// The fitness console, in place of Garmin Connect: an overview of dials and
/// tiles, each opening its own page (FitnessPages.swift). Live numbers come straight from the watch over
/// Bluetooth; history comes from the hub, which parses the files the watch
/// hands over on each sync.
struct FitnessView: View {
    @Environment(AppSession.self) private var session
    @Environment(WatchLink.self) private var watch
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var store = FitnessStore.shared
    @State private var checkins = CheckinStore.shared
    @State private var showingWatch = false
    @State private var pairing = false
    @State private var workouts = WorkoutStore.shared
    /// The pages open on top of the overview.
    @State private var path = NavigationPath()
    /// Notification taps: the card to scroll to.
    @State private var router = AppRouter.shared
    @AppStorage("workouts.unit") private var unit: WeightUnit = .localDefault
    /// When the watch last played its sync ring. It plays at most every 6 hours;
    /// syncs in between still run, just without it.
    @AppStorage("fitness.syncAnimationAt") private var syncAnimationAt: Double = 0
    @State private var showSyncRing = false

    var body: some View {
        NavigationStack(path: $path) {
            withDemoCues
                .sheet(isPresented: $showingWatch) { WatchSheet() }
                .sheet(isPresented: $pairing) { PairWatchSheet() }
        }
    }

    // The page is split into a few computed views so each modifier chain type-checks quickly.

    /// The overview cards.
    private var cards: some View {
        LazyVStack(spacing: HubLayout.sectionGap) {
            if watch.savedWatchID == nil {
                AlcoholCard(fitness: store)
                StravaDraftsCard().id(AppRouter.Card.strava)
                DietCard().id(AppRouter.Card.diet)
                GymPassCard()
                workoutsSection
            } else {
                if let error = store.error, !store.loaded {
                    ErrorBanner(message: error)
                }
                VStack(spacing: HubLayout.sectionGap) {
                    MorningCheckin(store: checkins)
                        .id(AppRouter.Card.checkin)
                    // Runs and workouts waiting to go to Strava (StravaViews.swift).
                    StravaDraftsCard().id(AppRouter.Card.strava)
                    AlcoholCard(fitness: store)
                    today
                }
                // What he eats and how he feels after (DietViews.swift).
                DietCard().id(AppRouter.Card.diet)
                // Live updates stay inside individual overview rows.
                BrickCard(padding: 0) {
                    OverviewList(store: store).padding(.horizontal, HubLayout.cardPadding)
                }
                // The key tag's barcode, by the workouts. It also opens by itself at the gym (GymPass).
                GymPassCard()
                // Keep the carousel's horizontal scroll targets together.
                workoutsSection
                syncStatus
            }
        }
        .environment(\.fitnessCards, true)
        .padding(.horizontal, HubLayout.gutter)
    }

    /// The scrolling page, which scrolls to a card when a notification asks for one.
    private var scrollingPage: some View {
        ScrollViewReader { scroller in
            ScrollView(.vertical) {
                VStack(spacing: HubLayout.sectionGap) {
                    // Keep the hero and its account/watch presentation eagerly mounted.
                    sheet
                    cards
                }
                .padding(.bottom, HubLayout.bottomInset)
                .containerRelativeFrame(.horizontal)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            // A notification tapped: scroll to its card once the page has laid out.
            .onChange(of: router.pendingCard, initial: true) { _, card in
                guard let card else { return }
                path = NavigationPath()
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    withAnimation(.snappy) { scroller.scrollTo(card, anchor: .top) }
                    router.pendingCard = nil
                }
            }
            .demoScroll()
        }
    }

    /// The page with its styling and the pages it opens.
    private var routedPage: some View {
        scrollingPage
            .hubPageStyle(backdrop: true)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: FitnessActivity.self) { ActivityPage(activity: $0, store: store) }
            .navigationDestination(for: FitnessPage.self) { $0.view(store: store) }
            .navigationDestination(for: WorkoutRoute.self) { WorkoutDetailPage(id: $0.id, store: workouts) }
            .navigationDestination(for: ExerciseRoute.self) { ExerciseDetailPage(route: $0, store: workouts) }
    }

    /// Loading, syncing and refreshing.
    private var loadedPage: some View {
        routedPage
            // The workout screen opens from the tab bar (MainTabView), which needs this for zones.
            // The check-in day turns over at waking, so it follows the newest sleep.
            .onChange(of: store.lastNight?.endDate, initial: true) { _, end in
                checkins.lastWake = end
                if checkins.page != nil, checkins.page?.day != checkins.day { Task { await checkins.load(api: session.api) } }
            }
            .onChange(of: store.snapshot?.metrics?.profile?.maxHr, initial: true) { _, max in
                if let max { workouts.maxHr = max }
            }
            .task {
                async let logged: Void = workouts.load(api: session.api)
                async let checkedIn: Void = checkins.load(api: session.api)
                await store.load(api: session.api)
                await autoSync()
                await logged
                await checkedIn
            }
            // While the page is open, keep the live link up: reconnect a dropped or
            // stalled one, or reopen a heart rate stream that went quiet.
            .task {
                while !Task.isCancelled {
                    watch.keepHeartRateFlowing()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    watch.ensureConnected()
                    Task { await autoSync() }
                }
                // A new day, or answers that waited for the hub.
                if phase == .active, checkins.page?.day != checkins.day || !checkins.pending.isEmpty {
                    Task { await checkins.load(api: session.api) }
                }
            }
            .refreshable {
                // Keep refresh active until both independent loads finish.
                async let synced: Void = autoSync(force: true)
                async let logged: Void = workouts.load(api: session.api)
                await (synced, logged)
            }
            .onChange(of: watch.files.isSyncing, initial: true) { _, syncing in
                guard syncing else { return }
                showSyncRing = Date.now.timeIntervalSince1970 - syncAnimationAt >= Self.syncRingEvery
                if showSyncRing { syncAnimationAt = Date.now.timeIntervalSince1970 }
            }
            .onChange(of: watch.files.lastSync) {
                Task { await store.load(api: session.api) }
                Task { await StravaDrafts.shared.checkProcessing() }
                // Last night's sleep only reaches the hub on a sync, and the guess needs it.
                Task { await checkins.load(api: session.api) }
            }
    }

    /// Hooks for the scripted demo takes (debug builds only).
    private var withDemoCues: some View {
        loadedPage
        #if DEBUG
            .onAppear {
                DemoCue.on("sync") { Task { await watch.files.sync(api: session.api) } }
                // `nav readiness|recovery|strain|sleep|heart|energy|training|health|workout|activity`, then `back`.
                DemoCue.on("nav", arg: { name in
                    let pages: [String: FitnessPage] = ["readiness": .readiness, "recovery": .recovery, "strain": .strain,
                                                        "sleep": .sleep, "heart": .heart, "energy": .energy,
                                                        "training": .training, "health": .health]
                    if let page = pages[name] { path.append(page) }
                    else if name == "workout", let w = workouts.home?.workouts.first { path.append(WorkoutRoute(id: w.id)) }
                    else if name == "activity", let a = store.activities.first { path.append(a) }
                })
                DemoCue.on("back") { if !path.isEmpty { path.removeLast() } }
                DemoCue.on("workout.start") { startWorkout(workouts.home?.routines.first) }
                DemoCue.on("workout.set") {
                    guard let w = workouts.active else { return }
                    for e in w.exercises {
                        if let s = e.sets.first(where: { $0.completedAt == nil }) {
                            workouts.toggle(e.id, s.id, liveHr: watch.heartRate?.bpm)
                            return
                        }
                    }
                }
                DemoCue.on("workout.close") { workouts.isPresented = false }
                DemoCue.on("workout.end") { workouts.isPresented = false; workouts.discard() }
            }
        #endif
    }

    // MARK: Workouts

    private var workoutsSection: some View {
        WorkoutsSection(store: workouts, onStart: startWorkout, onResume: { workouts.isPresented = true })
    }

    private func startWorkout(_ routine: Routine?) {
        if workouts.active == nil { workouts.start(routine, unit: unit) }
        workouts.isPresented = true
    }

    // MARK: Watch

    private var welcome: some View {
        VStack(spacing: 10) {
            Text("Connect your Garmin").font(.title2.bold())
            Text("The watch talks straight to this phone, and your history goes to the hub. No Garmin Connect, no Garmin cloud.")
                .multilineTextAlignment(.center)
                .foregroundStyle(BrickLook.soft)
            Button { pairing = true } label: {
                HStack(spacing: 6) { TablerIcon(name: "plus", size: 18); Text("Pair your watch") }
            }
                .buttonStyle(.borderedProminent)
                .padding(.top, 6)
        }
    }

    private var watchTitle: String {
        let name = watch.identity?.model ?? watch.savedWatchName ?? "Forerunner 965"
        return name.localizedCaseInsensitiveContains("forerunner") ? name : "Forerunner \(name)"
    }

    /// Sync status, centered at the bottom of the page.
    private var syncStatus: some View {
        WatchSyncStatus(store: store) { showingWatch = true }
    }

    /// A good sync stays fresh this long; opening the page or returning to the
    /// app inside the window doesn't sync again. Pull-to-refresh always does.
    private static let staleAfter: TimeInterval = 10 * 60
    /// The sync ring on the watch plays at most this often.
    private static let syncRingEvery: TimeInterval = 6 * 3600
    /// After a failed sync, wait this long before retrying on its own.
    private static let retryAfter: TimeInterval = 60

    /// Reconnects if needed, waits briefly for the watch, then syncs. Runs on
    /// open and on return to the foreground only when the last sync is stale,
    /// and always on pull-to-refresh.
    private func autoSync(force: Bool = false) async {
        guard watch.savedWatchID != nil else { return }
        let files = watch.files
        if !force, files.isSyncing { return }
        if !force, let last = files.lastSync {
            let age = Date.now.timeIntervalSince(last.finishedAt)
            // A sync that left files behind (cut short in the background, or the hub
            // was out of reach) isn't a good one: go again as after a failure.
            let complete = last.failed == nil && last.remaining == 0 && files.store.pendingUpload == 0
            if age < (complete ? Self.staleAfter : Self.retryAfter) { return }
        }
        watch.ensureConnected()
        var waited = 0.0
        while watch.state != .connected, waited < 20 {
            try? await Task.sleep(for: .milliseconds(500))
            waited += 0.5
            if Task.isCancelled { return }
        }
        let before = files.lastSync
        await files.sync(api: session.api)
        // A sync that finished loads the page through onChange(of: lastSync); loading here as
        // well decoded the whole snapshot twice at once. Pull-to-refresh waits for its own load.
        if force || files.lastSync == before { await store.load(api: session.api) }
    }

    // MARK: Today

    private var workoutDays: Set<Date> {
        // Watch recordings plus routines logged in the app, so a session counts either way.
        let watch = store.activities.compactMap { $0.start.map { Calendar.current.startOfDay(for: $0) } }
        let logged = (workouts.home?.workouts ?? []).compactMap { $0.start.map { Calendar.current.startOfDay(for: $0) } }
        return Set(watch + logged)
    }

    /// Consecutive days with a workout, counting back from today (or from
    /// yesterday while today's workout is still to come).
    private var streak: Int {
        let calendar = Calendar.current
        let days = workoutDays
        var day = calendar.startOfDay(for: .now)
        if !days.contains(day), let yesterday = calendar.date(byAdding: .day, value: -1, to: day) { day = yesterday }
        var count = 0
        while days.contains(day) {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    /// The top sheet, like Brick's: the watch floating on it, the day, and the three scores.
    private var sheet: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: HubLayout.minHitTarget)
                .padding(.top, HubLayout.topInset)
            Button { if watch.savedWatchID != nil { showingWatch = true } else { pairing = true } } label: {
                SyncingWatchHero(store: store, showRing: showSyncRing)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Watch settings")
            .padding(.top, 4)
            if watch.savedWatchID != nil {
                Button { showingWatch = true } label: {
                    Text(watchTitle)
                        .font(.largeTitle.weight(.regular))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens watch details")
                .padding(.top, HubLayout.topInset + 14)
                Spacer(minLength: HubLayout.sectionGap)
                // The rings animate their own changes (TodayScores), so the live Body Battery
                // redraws just them rather than the whole page.
                TodayScores(store: store)
                    .transaction { transaction in
                        // ScoreRing also has its own animation in the shared component.
                        if reduceMotion {
                            transaction.animation = nil
                            transaction.disablesAnimations = true
                        }
                    }
            } else {
                welcome.padding(.top, HubLayout.sectionGap)
            }
        }
        .frame(height: HubLayout.deviceSheetHeight, alignment: .top)
        .padding(.horizontal, HubLayout.gutter)
        .padding(.bottom, HubLayout.sectionGap)
        .frame(maxWidth: .infinity)
        .background {
            Color.clear
                .glassGlare(.regular, in: UnevenRoundedRectangle(bottomLeadingRadius: BrickLook.sheetRadius, bottomTrailingRadius: BrickLook.sheetRadius, style: .continuous), openEdges: [.top, .leading, .trailing])
                .padding(.top, -600)
                // Past the side walls too, so the glass's own edge highlight stays off screen.
                .padding(.horizontal, -4)
        }
    }

    /// This week: workouts and check-ins in one strip. Straight on the page.
    private var today: some View {
        let calendar = Calendar.current
        let week = calendar.dateInterval(of: .weekOfYear, for: .now)?.start ?? calendar.startOfDay(for: .now)
        let days = workoutDays
        let done = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: week) }.filter { days.contains($0) }.count
        return WeekStrip(store: checkins, workoutDays: days,
                         trailing: streak > 1 ? "\(streak)-day streak" : "\(done) of 7 days",
                         trailingTint: streak > 1 ? Fit.action : nil)
    }

}

// MARK: Sync

/// The watch hero with its sync ring. Its own view: the ring moves with every file the
/// watch hands over, and reading it in FitnessView redrew the whole page each time.
private struct SyncingWatchHero: View {
    @Environment(WatchLink.self) private var watch
    var store: FitnessStore
    var showRing: Bool

    var body: some View {
        let files = watch.files
        WatchHero(progress: showRing && files.isSyncing ? (files.fraction ?? 0.02) : nil,
                  time: store.updatedAt ?? files.lastSync?.finishedAt)
    }
}

/// The sync line at the bottom of the page. Its own view for the same reason: its text
/// changes with every file during a sync.
private struct WatchSyncStatus: View {
    @Environment(WatchLink.self) private var watch
    var store: FitnessStore
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(watch.files.progress ?? status)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens watch details")
    }

    private var status: String {
        // No hub: say so, rather than an error, since the page still works from the phone.
        if store.isOffline {
            let since = store.updatedAt.map { " from \($0.formatted(.relative(presentation: .named)))" } ?? ""
            return "Offline · hub data\(since), today from the watch"
        }
        if let last = watch.files.lastSync, let failed = last.failed { return failed }
        // Part of the hub's answer didn't read: say which, since that part of the page is stale or empty.
        if let problem = store.snapshot?.problems.first { return "Couldn't read part of the hub's data (\(problem))" }
        switch watch.state {
        case .connected:
            if let last = watch.files.lastSync {
                let when = last.finishedAt.formatted(.relative(presentation: .named))
                // Say so when a sync finished without everything: the page would otherwise look up to date.
                let waiting = watch.files.store.pendingUpload
                if waiting > 0 { return "Synced \(when) · \(waiting) file\(waiting == 1 ? "" : "s") waiting for the hub" }
                if last.remaining > 0 { return "Synced \(when) · \(last.remaining) more on the watch" }
                return "Synced \(when)"
            }
            return "Connected"
        case .connecting, .pairing, .handshaking: return "Connecting…"
        case let .failed(reason), let .bluetoothOff(reason): return reason
        default: return "Not connected"
        }
    }
}

// MARK: Watch sheet

/// The watch, its faces to send to it, and pairing.
struct WatchSheet: View {
    @Environment(WatchLink.self) private var watch
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false

    var body: some View {
        NavigationStack {
            GlassForm {
                GlassSection {
                    LabeledContent("Watch", value: watch.identity?.model ?? watch.savedWatchName ?? "–")
                    if let identity = watch.identity { LabeledContent("Firmware", value: identity.firmware) }
                    LabeledContent("Status", value: status)
                    switch watch.state {
                    case .connected, .connecting, .pairing, .handshaking:
                        Button("Disconnect", role: .destructive) { watch.disconnect() }
                    default:
                        Button("Connect") { watch.connectSaved() }
                    }
                }

                GlassSection {
                    WatchFacesCarousel()
                } header: {
                    Text("Watch faces")
                } footer: {
                    Text("Swipe through the faces and glances, then send one to the watch. To use a face, hold Up on the watch, then Watch Face.")
                }

                GlassSection {
                    Button("Pair a different watch") { pairing = true }
                    Button("Forget this watch", role: .destructive) {
                        watch.forget()
                        dismiss()
                    }
                } footer: {
                    Text("To fully unpair, also forget the watch in iOS Settings → Bluetooth.")
                }
            }
            .navigationTitle("Watch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $pairing) { PairWatchSheet() }
        }
    }

    private var status: String {
        switch watch.state {
        case let .bluetoothOff(reason), let .failed(reason): reason
        case .idle: "Not connected"
        case .scanning: "Scanning"
        case .connecting: "Connecting"
        case .pairing: "Pairing"
        case .handshaking: "Opening the data channel"
        case .connected: "Connected"
        }
    }
}

/// Finds watches in pairing mode and connects to the one the user picks.
struct PairWatchSheet: View {
    @Environment(WatchLink.self) private var watch
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GlassForm {
                GlassSection {
                    Label { Text("Unpair the watch from Garmin Connect or any other phone or computer. It holds one pairing at a time.") } icon: { Text("1").monospacedDigit().foregroundStyle(.secondary) }
                    Label { Text("On the watch: Settings → Connectivity → Phone → Pair Phone. Don't scan its QR code.") } icon: { Text("2").monospacedDigit().foregroundStyle(.secondary) }
                    Label { Text("Pick it below, then accept the pairing request iOS shows.") } icon: { Text("3").monospacedDigit().foregroundStyle(.secondary) }
                }
                .font(.subheadline)

                GlassSection {
                    if watch.candidates.isEmpty {
                        HStack {
                            ProgressView()
                            Text("Looking for watches…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(watch.candidates) { candidate in
                        Button {
                            watch.pair(candidate)
                            dismiss()
                        } label: {
                            HStack {
                                Text(candidate.name)
                                Spacer()
                                Text("\(candidate.rssi) dBm").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text("Nearby")
                } footer: {
                    Text("Only pick your own watch.")
                }
            }
            .navigationTitle("Pair watch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { watch.startScan() }
            .onDisappear { watch.stopScan() }
        }
    }
}
