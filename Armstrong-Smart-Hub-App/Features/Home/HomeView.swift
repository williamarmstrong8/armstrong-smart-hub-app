import SwiftUI

private let groups: [(title: String, kinds: Set<ControlKind>)] = [
    ("Lights", [.light]),
    ("Entertainment", [.remote, .mediaPlayer]),
    ("Climate", [.climate]),
    ("Locks", [.lock]),
    ("Switches", [.toggle]),
]

/// Home on the iPhone: devices as cards you tap, automations, today's habits,
/// and what's downloading or ready to watch.
struct HomeView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = HomeStore()
    @State private var habits = HabitsStore()
    @State private var pi = PiStore()
    @State private var agenda = AgendaStore()
    @State private var toast = Toast()
    @State private var light: HAEntity?
    @State private var remote: HAEntity?
    @State private var editingHabit: HabitEditTarget?
    @State private var managing = false
    @State private var display = false
    @State private var showAutomations = false
    @State private var searching = false
    /// Where the closed search bar sits on screen, so the search page's field rises from it.
    @State private var searchBarY: CGFloat?
    @State private var showBackground = false
    @State private var showAccount = false
    @State private var showAgent = false

    var body: some View {
        NavigationStack {
            HubTabPage(hero: {
                if store.state?.configured != false { hero }
            }, content: {
                content
            }, mountains: true)
            // The search page's keyboard mustn't resize Home underneath it: that scrolled the page
            // when search closed.
            .ignoresSafeArea(.keyboard)
            .toolbarBackground(HubDesign.page, for: .navigationBar)
            .allowsHitTesting(!searching)
            .accessibilityHidden(searching)
            .overlay {
                ZStack {
                    if searching {
                        MediaSearchView(startY: searchBarY, onPick: open) { searching = false }
                            .transition(.opacity)
                    }
                }
                .hubAnimation(value: searching)
            }
            // A title requested from search flies to the shelf, so the search page gets out of its way.
            .onAppear {
                TitleCardPresenter.shared.revealShelf = { searching = false }
            }
            // An open title card follows its download from the same polls.
            .onChange(of: store.state?.requests ?? [], initial: true) { _, requests in
                TitleCardPresenter.shared.requests = requests
            }
            .onChange(of: shelfRequests.map { "\($0.id)\($0.stage.rawValue)" }, initial: true) { _, _ in store.trackSearching(shelfRequests) }
            // Shelf titles' details are fetched ahead, so their cards open complete.
            .task(id: shelf.map(\.id)) { await MediaDetailCache.prefetch(shelf, api: session.api) }
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                async let a: Void = store.refresh(api: session.api)
                async let b: Void = habits.load(api: session.api)
                async let c: Void = pi.load(api: session.api)
                async let d: Void = agenda.load(api: session.api, refresh: true)
                _ = await (a, b, c, d)
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                habits.rollDay()
                async let fresh: Void = habits.load(api: session.api)
                await store.poll(api: session.api)
                await fresh
            }
            // The Pi card refreshes every minute while Home is open, and every 15 seconds while
            // the Pi is out of reach, so it turns green again soon after the Pi is back.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await pi.load(api: session.api)
                    try? await Task.sleep(for: .seconds(pi.failures > 0 ? 15 : 60))
                }
            }
            .task { if !habits.fetched { await habits.load(api: session.api) } }
            // An NFC tag logged a habit while the app was in the background.
            .onReceive(NotificationCenter.default.publisher(for: .habitsChanged)) { _ in
                Task { await habits.load(api: session.api) }
            }
            // The next event, every few minutes while Home is open.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await agenda.load(api: session.api)
                    try? await Task.sleep(for: .seconds(300))
                }
            }
            .sheet(item: $light) { e in
                LightSheet(entityID: e.id, store: store, toast: toast)
                    .presentationDetents([.medium, .large])
            }
            // The remote is a full page over everything, tab bar included. Covering (not pushing)
            // leaves the tab bar alone underneath, so closing it doesn't glitch the bar or background.
            .fullScreenCover(isPresented: Binding(get: { remote != nil }, set: { if !$0 { remote = nil } })) {
                if let e = remote { RemoteSheet(entity: store.entity(e.id) ?? e) }
            }
            .sheet(isPresented: $managing) {
                ManageDevicesView(entities: store.entities, visible: store.state?.visible) {
                    Task { await store.refresh(api: session.api) }
                }
            }
            .sheet(isPresented: $showAutomations) {
                NavigationStack {
                    ScrollView {
                        if let payload = store.state?.automations {
                            AutomationsSection(payload: payload, store: store, toast: toast).padding(16)
                        }
                    }
                    .hubPageStyle()
                    .toolbarBackground(.hidden, for: .navigationBar)
                    .navigationTitle("Automations")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showAutomations = false } } }
                }
                .presentationDetents([.medium, .large])
                .presentationBackground { AmbientBackdrop() }
                .toast(toast)
            }
            .sheet(isPresented: $showBackground) { BackgroundSettingsView() }
            .sheet(isPresented: $showAccount) { SettingsView() }
            .sheet(isPresented: $showAgent) { AgentView().presentationDragIndicator(.visible) }
            .fullScreenCover(isPresented: $display) {
                DisplayModeView(store: store)
            }
            .habitEditor($editingHabit, store: habits)
            #if DEBUG
            .onAppear {
                DemoCue.on("light.toggle") { if let e = store.entity("light.living_room") { toggle(e) } }
                DemoCue.on("light.sheet") { light = store.entity("light.living_room") }
                DemoCue.on("light.close") { light = nil }
                DemoCue.on("lock") { if let e = store.entity("lock.front_door") { toggle(e) } }
            }
            #endif
            .toast(toast)
        }
    }

    /// What's on its way, then what's ready; a title just requested from its card goes first until
    /// the hub lists it.
    private var shelfRequests: [MediaRequest] {
        let real = store.activeDownloads + store.ready
        let pending = TitleCardPresenter.shared.justRequested.filter { p in !real.contains { $0.tmdbId == p.tmdbId } }
        return store.shelfOrdered(pending + real)
    }

    /// Shelf titles as the card opens them.
    private var shelf: [MediaPick] {
        store.shelfOrdered(store.activeDownloads + store.ready).compactMap { r in
            r.tmdbId.map { MediaPick(id: $0, mediaType: r.mediaType, title: r.title, posterURL: r.posterURL,
                                     known: r.stage == .available ? .available : .requested) }
        }
    }

    private func open(_ p: MediaPick) {
        TitleCardPresenter.shared.open(p, api: session.api) { Task { await store.refresh(api: session.api) } }
    }

    /// Everything that used to sit in the page's corners, behind one button at the bottom.
    private var settingsButton: some View {
        Menu {
            Button("Display mode", systemImage: "rectangle.on.rectangle") { display = true }
            Button("Choose devices", systemImage: "slider.horizontal.3") { managing = true }
                .disabled(store.entities.isEmpty)
            Button("Automations", systemImage: "bolt") { showAutomations = true }
                .disabled(store.state?.automations == nil || store.state?.errors.automations != nil)
            Button("Add habit", systemImage: "plus.circle") { editingHabit = .new }
            Button("Background", systemImage: "photo") { showBackground = true }
            Button("Account", systemImage: "person.crop.circle") { showAccount = true }
        } label: {
            Label("Settings", systemImage: "gearshape")
                .font(.headline)
                .foregroundStyle(HubDesign.ink)
                .padding(.horizontal, 24)
                .frame(minHeight: 52)
                .glassGlare(.regular.interactive(), in: .capsule)
                .contentShape(.capsule)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    /// A Jarvis greeting, the next event as a glass card, then Jarvis (with a Pi badge beside it
    /// only when the Pi has a problem).
    private var hero: some View {
        let line = HomeGreeting.line(name: session.user?.firstName ?? "")
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            Text(line)
                .font(.system(size: 40, weight: .light))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            NextEventCard(agenda: agenda)
                .padding(.top, 24)
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                piBadge
                remoteBadge
                jarvisButton
            }
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity)
        .frame(height: HubLayout.heroHeight)
    }

    /// A badge that opens the TV remote.
    private var remoteBadge: some View {
        // Always shown: prefers a reachable TV, then any TV, then a placeholder so the sheet
        // still opens (its keys are disabled until a TV is known).
        let tv = store.entities.first(where: { $0.control == .remote && !$0.isUnavailable })
            ?? store.entities.first(where: { $0.isTV && !$0.isUnavailable })
            ?? store.entities.first(where: { $0.control == .remote || $0.isTV })
            ?? HAEntity(id: "remote.none", name: "TV", state: "unavailable", control: .remote)
        return Button { remote = tv } label: {
            Label("Remote", systemImage: "appletvremote.gen4.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(HubDesign.ink)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .glassGlare(.regular.interactive(), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("TV remote")
        .accessibilityHint("Opens the remote")
    }

    /// A badge like the Pi's, beside it.
    private var jarvisButton: some View {
        Button { showAgent = true } label: {
            Text("Jarvis")
                .font(.footnote.weight(.medium))
                .foregroundStyle(HubDesign.ink)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .glassGlare(.regular.tint(HubDesign.action.opacity(0.35)).interactive(), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ask Jarvis")
        .accessibilityHint("Opens the data agent")
    }

    /// Only shown when something is wrong: a red "Can't reach the Pi" or what's down.
    /// A healthy Pi (or one not yet known) shows nothing.
    @ViewBuilder
    private var piBadge: some View {
        if pi.unreachable {
            NavigationLink { PiDetailView(pi: pi) } label: { badge(problem: "Can't reach the Pi") }
                .buttonStyle(.plain)
        } else if let status = pi.status, status.available, let containers = status.containers, !containers.isEmpty,
                  let problem = problemText(status) {
            NavigationLink { PiDetailView(pi: pi) } label: { badge(problem: problem) }
                .buttonStyle(.plain)
                .opacity(pi.fresh ? 1 : 0.7)
        }
    }

    private func problemText(_ status: PiStatus) -> String? {
        let bad = status.troubled
        let down = (status.services ?? []).filter { !$0.up }
        if let s = down.first { return down.count == 1 ? "\(s.name) is down" : "\(down.count) services down" }
        if !bad.isEmpty { return bad.count == 1 ? "\(bad[0].name) is down" : "\(bad.count) containers down" }
        return nil
    }

    private func badge(problem: String?) -> some View {
        HStack(spacing: 8) {
            if problem != nil { Circle().fill(HubDesign.danger).frame(width: 8, height: 8) }
            Text(problem ?? "").font(.footnote).foregroundStyle(BrickLook.soft)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassGlare(.regular, in: .capsule)
    }

    @ViewBuilder
    private var content: some View {
        if let state = store.state, !state.configured {
            MessageView(
                title: "Connect the Pi companion",
                systemImage: "network.slash",
                message: "Set HEARTHBOARD_URL and HEARTHBOARD_TOKEN on the hub, then pull to refresh."
            )
        } else {
            // A single missed poll stays quiet (the next one usually catches up); from the
            // second, the lights say they're only the last known state.
            if store.unreachable, let error = store.loadError {
                ErrorBanner(message: store.entities.isEmpty ? error : "\(error) Showing the last known state.") {
                    Task { await store.refresh(api: session.api) }
                }
            } else if let error = store.state?.errors.entities, store.loadError == nil {
                ErrorBanner(message: store.entities.isEmpty ? error : "\(error) Showing the last known state.") {
                    Task { await store.refresh(api: session.api) }
                }
            }

            if store.state == nil {
                DeviceSkeleton()
            } else {
                // Together, so no birthday today leaves no gap.
                VStack(alignment: .leading, spacing: 0) {
                    BirthdayCards()
                    VStack(alignment: .leading, spacing: HubLayout.sectionGap) {
                        DeviceGroups(store: store, large: false, onOpen: open, onToggle: toggle, onBrightness: setBrightness)
                    }
                }
            }

            habitsSection

            TodoSection(items: $agenda.todos)

            if pi.unreachable {
                NavigationLink { PiDetailView(pi: pi) } label: {
                    PiStatusCard(status: pi.status ?? .placeholder, unreachable: true, lastSeen: pi.lastSeen)
                }
                .buttonStyle(.plain)
            } else if let status = pi.status {
                if status.available {
                    NavigationLink { PiDetailView(pi: pi) } label: { PiStatusCard(status: status) }
                        .buttonStyle(.plain)
                }
            } else {
                PiStatusCard(status: .placeholder)
                    .redacted(reason: .placeholder)
                    .accessibilityHidden(true)
            }

            // The TV's Polaroid wall: see every card, hide one, or delete it from the Pi.
            if !Demo.isOn {
                NavigationLink { GuestbookView() } label: { GuestbookRow() }
                    .buttonStyle(.plain)
            }

            // Keep the actual control mounted: a fixed-height placeholder jumps at larger text sizes.
            MediaSearchBar { searching = true }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { searchBarY = $0 }
                .opacity(searching ? 0 : 1)
                .accessibilityHidden(searching)

            if let problem = store.state?.errors.requests {
                Text("Download status isn't updating: \(problem)")
                    .font(.footnote).foregroundStyle(BrickLook.soft)
            } else if !shelfRequests.isEmpty {
                MediaShelf(requests: shelfRequests, hiding: TitleCardPresenter.shared.landingID, onPick: open)
            }

            settingsButton
        }
    }

    /// Today's habits as the dashboard's circles. Tap to fill; hold to edit.
    @ViewBuilder
    private var habitsSection: some View {
        if habits.loaded, !habits.habits.isEmpty {
            let today = habits.today
            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 18) {
                    ForEach(habits.habits) { habit in
                        HabitButton(habit: habit, done: habits.isDone(habit.id, today), saving: habits.isSaving(habit.id, today),
                                    progress: habits.progress(habit, today), detail: habits.detail(habit, today), size: 84) {
                            Task { await habits.toggle(habit, today, api: session.api, toast: toast) }
                        }
                        .contextMenu { Button("Edit", systemImage: "pencil") { editingHabit = .habit(habit) } }
                    }
                }
            }
        }
    }

    private func open(_ entity: HAEntity) {
        if entity.isTV { remote = entity } else if entity.hasLightControls { light = entity }
    }

    private func setBrightness(_ entity: HAEntity, _ pct: Int) {
        Task { await store.setLight(entity, .init(on: true, brightnessPct: pct), api: session.api, toast: toast) }
    }

    private func toggle(_ entity: HAEntity) {
        if entity.isTV { remote = entity; return }
        Task { await store.toggle(entity, api: session.api, toast: toast) }
    }
}

/// Devices grouped by kind, each a card that is itself the switch.
struct DeviceGroups: View {
    let store: HomeStore
    let large: Bool
    /// Kept for callers; every card toggles on tap now.
    var tapToToggle = true
    let onOpen: (HAEntity) -> Void
    let onToggle: (HAEntity) -> Void
    var onBrightness: (HAEntity, Int) -> Void = { _, _ in }

    var body: some View {
        let shown = store.shownEntities
        ForEach(groups, id: \.title) { group in
            let items = shown.filter { group.kinds.contains($0.control) }
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    if large { SectionHeader(title: group.title) }
                    if group.kinds.contains(.light) {
                        VStack(spacing: 12) {
                            ForEach(items) { e in
                                LightSwitch(entity: e, pending: store.pending.contains(e.id), large: large) {
                                    onToggle(e)
                                } onAdjust: {
                                    onOpen(e)
                                } onBrightness: { pct in
                                    onBrightness(e, pct)
                                }
                            }
                        }
                    } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: large ? 200 : 150), spacing: 10)], spacing: 10) {
                        ForEach(items) { e in
                            DeviceButton(entity: e, pending: store.pending.contains(e.id), compact: !large) {
                                onToggle(e)
                            } onAdjust: {
                                onOpen(e)
                            }
                        }
                    }
                    }
                }
            }
        }
    }
}

struct SectionHeader: View {
    let title: String
    var meta: String?

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.title2)
            if let meta { BrickCaps(text: meta).foregroundStyle(HubDesign.secondary).monospacedDigit() }
        }
        .frame(maxWidth: .infinity)
    }
}
