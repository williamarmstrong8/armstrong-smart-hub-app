import SwiftUI

#if os(iOS)
import PhotosUI
import WebKit

// Instagram without Reels. iOS won't let one app change another, so this is Instagram's website with parts
// hidden (InstagramFilter.js.txt; .txt so Xcode copies it into the app), to use while the Brick blocks the real app.

/// What to hide. Everything is on to start but the home feed.
struct InstagramHides: Codable, Equatable {
    var reels = true
    var explore = true
    var suggested = true
    var feed = false

    private static let key = "brick.instagram"
    static var saved: InstagramHides { BrickEngine.load(InstagramHides.self, key) ?? InstagramHides() }
    func save() { BrickEngine.save(self, Self.key) }
}

struct InstagramPage: View {
    let store: BrickStore
    @State private var hides = InstagramHides.saved

    var body: some View {
        BrickPage(title: "Instagram") {
            BrickCard {
                Text("Instagram's website without the parts that keep you scrolling. Messages, stories, profiles and posting stay.")
                    .font(.system(size: 17)).foregroundStyle(BrickLook.soft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            BrickGlassButton(title: "Open Instagram") { InstagramLauncher.shared.open() }
            BrickCard {
                toggle(\.reels, "Hide Reels", "The Reels tab, reels in the feed and on profiles. One sent in a message still opens, by itself.")
                BrickDivider().padding(.vertical, 18)
                toggle(\.explore, "Hide Explore", "Search still works; the grid under it is gone.")
                BrickDivider().padding(.vertical, 18)
                toggle(\.suggested, "Hide suggested posts", "Home shows only accounts you follow.")
                BrickDivider().padding(.vertical, 18)
                toggle(\.feed, "Hide the home feed", "Home keeps only stories.")
            }
            Takeaway(text: "Add the Instagram app to a mode's blocked apps, so this is the only way in. Hold your profile picture to close Instagram. While bricked, these can be turned on but not off.")
                .padding(.horizontal, 4)
            BrickCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Give it its own icon").font(.system(size: 18))
                    Text("In Shortcuts, tap + and add Open Instagram without Reels. Then Share → Add to Home Screen, name it Instagram and pick a picture for the icon.")
                        .font(.system(size: 15)).foregroundStyle(BrickLook.soft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func toggle(_ key: WritableKeyPath<InstagramHides, Bool>, _ title: String, _ detail: String) -> some View {
        Toggle(isOn: Binding(get: { hides[keyPath: key] }, set: { hides[keyPath: key] = $0; hides.save() })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 18))
                Text(detail).font(.system(size: 15)).foregroundStyle(BrickLook.soft)
            }
        }
        .tint(BrickLook.bar)
        .disabled(store.isBlocking && hides[keyPath: key])
    }
}

/// Puts Instagram over whatever the app is showing, from the Brick's page or a Home Screen shortcut.
/// UIKit, because a SwiftUI cover can't open while another page's sheet or cover is up.
@MainActor
final class InstagramLauncher {
    static let shared = InstagramLauncher()
    private weak var shown: UIViewController?

    /// False when there's no window to show it in yet.
    @discardableResult
    func open() -> Bool {
        if shown?.presentingViewController != nil { return true }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
              var top = scene.keyWindow?.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        guard !top.isBeingPresented else { return false }
        let page = UIHostingController(rootView: InstagramBrowser(hides: .saved) { [weak self] in
            self?.shown?.presentingViewController?.dismiss(animated: true)
        })
        page.modalPresentationStyle = .fullScreen
        shown = page
        top.present(page, animated: false)
        return true
    }

    /// A shortcut can run a moment before the app's window is ready.
    func openWhenReady() async {
        for _ in 0..<50 {
            if open() { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Instagram's pages under a floating glass tab bar, like its own app. Each tab keeps its page loaded, so switching
/// is instant and stays where you left it.
private struct InstagramBrowser: View {
    let close: () -> Void
    @State private var tabs: InstagramTabs
    @State private var taps = 0
    @State private var posting = false
    @Namespace private var glass

    init(hides: InstagramHides, close: @escaping () -> Void) {
        self.close = close
        _tabs = State(initialValue: InstagramTabs(hides: hides))
    }

    var body: some View {
        ZStack {
            // Behind everything: a post just shared goes on uploading only while its page is on screen.
            if !posting, let sending = tabs.sending { InstagramWeb(web: sending.web).id(ObjectIdentifier(sending)).accessibilityHidden(true) }
            ForEach(InstagramTab.allCases, id: \.self) { tab in
                ZStack {
                    if tab == .search { InstagramSearch(tabs: tabs) }
                    if let site = tabs.sites[tab] { InstagramSiteView(site: site) }
                    if tab == .home, tabs.showsHeader { header }
                    if let over = tabs.over[tab] {
                        InstagramSiteView(site: over).id(ObjectIdentifier(over)).transition(.move(edge: .trailing))
                    }
                }
                .opacity(tabs.tab == tab ? 1 : 0)
                .allowsHitTesting(tabs.tab == tab)
                .accessibilityHidden(tabs.tab != tab)
            }
        }
        // Before signing in there's no tab bar, so no other way out.
        .overlay(alignment: .bottomTrailing) { if !tabs.account.isIn { closeButton } }
        .overlay(alignment: .bottom) {
            if tabs.showsBar { bar.transition(.opacity.combined(with: .offset(y: 24))) }
        }
        .animation(.smooth(duration: 0.25), value: tabs.showsBar)
        .overlay {
            if posting { InstagramNewPost(tabs: tabs) { posting = false; tabs.finishSending() }.transition(.move(edge: .bottom)) }
        }
        .animation(.smooth(duration: 0.3), value: posting)
        .background(InstagramLook.page.ignoresSafeArea())
        // The site makes its own room for the keyboard; the bar stays under it.
        .ignoresSafeArea(.keyboard)
        .sensoryFeedback(.selection, trigger: taps)
        .onAppear { tabs.start() }
        .onDisappear { tabs.pauseAll() }
    }

    /// Home's own header: new post, the name, likes.
    private var header: some View {
        HStack {
            headerButton("New post", "plus") { posting = true }
            Spacer()
            headerButton("Likes", "heart") { tabs.push("/notifications/", on: .home) }
        }
        .overlay { Text("Instagram").font(.custom("SnellRoundhand-Bold", size: 30)).accessibilityAddTraits(.isHeader) }
        .foregroundStyle(InstagramLook.ink)
        .padding(.horizontal, 8)
        .frame(height: InstagramLook.headerHeight)
        .background(InstagramLook.page.ignoresSafeArea(edges: .top))
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func headerButton(_ name: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button { taps += 1; action() } label: {
            Image(systemName: icon).font(.system(size: 23, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }

    /// New post sits in the middle, except on Home, which has it in the header.
    private var bar: some View {
        HStack(spacing: 0) {
            tab(.home, "Home", tabs.tab == .home ? "house.fill" : "house")
            tab(.messages, "Messages", tabs.tab == .messages ? "paperplane.fill" : "paperplane", badge: tabs.account.unread)
            if tabs.tab != .home {
                Button { taps += 1; posting = true } label: { slot(nil) { Image(systemName: "plus.app").font(.system(size: 22, weight: .medium)) } }
                    .accessibilityLabel("New post")
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
            tab(.search, "Search", "magnifyingglass")
            Button { taps += 1; tabs.go(.profile) } label: { slot(.profile) { InstagramFace(url: tabs.account.face, size: 26) } }
                .accessibilityLabel("Profile")
                .contextMenu {
                    Button("Reload", systemImage: "arrow.clockwise") { tabs.showing?.web.reload() }
                    Button("Close Instagram", systemImage: "xmark") { close() }
                }
        }
        .buttonStyle(.plain)
        .foregroundStyle(InstagramLook.ink)
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
        .frame(maxWidth: 420)
        .padding(.horizontal, 24)
        .animation(.snappy(duration: 0.3), value: tabs.tab)
    }

    private func tab(_ tab: InstagramTab, _ name: String, _ icon: String, badge: Int = 0) -> some View {
        Button { taps += 1; tabs.go(tab) } label: {
            slot(tab) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .medium))
                    .overlay(alignment: .topTrailing) {
                        if badge > 0 {
                            Text("\(badge)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                .background(InstagramLook.badge, in: .capsule)
                                .offset(x: 10, y: -7)
                        }
                    }
            }
        }
        .accessibilityLabel(badge > 0 ? "\(name), \(badge) unread" : name)
        .accessibilityAddTraits(tabs.tab == tab ? .isSelected : [])
    }

    /// One tab's space, with the pill behind it that slides to the tab showing.
    private func slot(_ tab: InstagramTab?, @ViewBuilder _ icon: () -> some View) -> some View {
        icon()
            .frame(maxWidth: .infinity, minHeight: InstagramLook.barHeight - 8)
            .background {
                if let tab, tab == tabs.tab {
                    Capsule().fill(InstagramLook.ink.opacity(0.14)).matchedGeometryEffect(id: "pill", in: glass)
                }
            }
            .contentShape(.capsule)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                .foregroundStyle(InstagramLook.ink)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: .circle)
        }
        .accessibilityLabel("Close Instagram")
        .padding(16)
    }
}

/// One of the site's pages, covered until it has something to show.
private struct InstagramSiteView: View {
    let site: InstagramSite

    var body: some View {
        InstagramWeb(web: site.web).id(ObjectIdentifier(site))
            // Under the bar and the home indicator, so posts show through the glass.
            .ignoresSafeArea(.container, edges: .bottom)
            .overlay {
                if let problem = site.problem { failure(problem) } else if !site.ready {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(InstagramLook.page).ignoresSafeArea(.container, edges: .bottom)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: site.ready)
            .background(InstagramLook.page.ignoresSafeArea())
    }

    private func failure(_ problem: String) -> some View {
        ContentUnavailableView {
            Label("Instagram didn't open", systemImage: "wifi.exclamationmark")
        } description: { Text(problem) } actions: {
            Button("Try again") { site.open() }
        }
        .background(InstagramLook.page)
    }
}

private struct InstagramFace: View {
    let url: URL?
    let size: CGFloat
    var body: some View {
        AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
            Image(systemName: "person.crop.circle").resizable()
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
    }
}

struct InstagramPerson: Codable, Hashable {
    var username: String
    var name: String
    var face: URL?
    var verified: Bool
    var following: Bool
}

/// Search drawn by the app: there at once, and with the people you follow first, which the website doesn't do.
private struct InstagramSearch: View {
    let tabs: InstagramTabs
    @State private var text = ""
    @State private var found: [InstagramPerson] = []
    @State private var state = Answer.none
    @State private var recent = BrickEngine.load([InstagramPerson].self, "brick.instagram.recent") ?? []
    @FocusState private var typing: Bool
    private enum Answer { case none, some, failed }
    private var query: String { text.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(InstagramLook.soft)
                TextField("Search", text: $text)
                    .focused($typing).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                if !text.isEmpty {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(InstagramLook.soft) }
                        .buttonStyle(.plain).accessibilityLabel("Clear")
                }
            }
            .font(.system(size: 17))
            .padding(.horizontal, 14).frame(height: 44)
            .background(InstagramLook.field, in: .capsule)
            .padding(.horizontal, 16).padding(.vertical, 8)
            list
        }
        .foregroundStyle(InstagramLook.ink)
        .background(InstagramLook.page.ignoresSafeArea())
        .task(id: query) { await search() }
    }

    @ViewBuilder private var list: some View {
        let people = query.isEmpty ? recent : found
        if people.isEmpty {
            Group {
                if query.isEmpty { Text("Search for people") }
                else if state == .failed { Text("Instagram didn't answer. Check your connection and try again.") }
                else if state == .some { Text("Nobody found for “\(query)”") }
                else { ProgressView() }
            }
            .font(.system(size: 17)).foregroundStyle(InstagramLook.soft).multilineTextAlignment(.center)
            .padding(.horizontal, 32).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if query.isEmpty {
                        HStack {
                            Text("Recent").font(.system(size: 17, weight: .semibold))
                            Spacer()
                            Button("Clear") { recent = []; BrickEngine.save(recent, "brick.instagram.recent") }.foregroundStyle(InstagramLook.soft)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                    ForEach(people, id: \.username) { row($0) }
                }
                .padding(.bottom, InstagramLook.barHeight + 12)
            }
            .scrollDismissesKeyboard(.immediately)
            .buttonStyle(.plain)
        }
    }

    private func row(_ person: InstagramPerson) -> some View {
        Button {
            typing = false
            recent = Array(([person] + recent.filter { $0.username != person.username }).prefix(12))
            BrickEngine.save(recent, "brick.instagram.recent")
            tabs.push("/\(person.username)/", on: .search)
        } label: {
            HStack(spacing: 12) {
                InstagramFace(url: person.face, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(person.username).font(.system(size: 15, weight: .semibold))
                        if person.verified { Image(systemName: "checkmark.seal.fill").font(.system(size: 12)).foregroundStyle(.blue) }
                    }
                    Text([person.name, person.following ? "Following" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 15)).foregroundStyle(InstagramLook.soft)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 8).contentShape(.rect)
        }
    }

    private func search() async {
        guard !query.isEmpty else { found = []; state = .none; return }
        // Waits for a pause in typing. A new letter cancels this and starts again.
        try? await Task.sleep(for: .milliseconds(250))
        if Task.isCancelled { return }
        let people = await tabs.people(query)
        if Task.isCancelled { return }
        found = people ?? []
        state = people == nil ? .failed : .some
    }
}

/// New post, like the app's: your photos, then Instagram's own edit and caption pages with the one you picked.
private struct InstagramNewPost: View {
    let tabs: InstagramTabs
    let close: () -> Void
    @State private var pick: [PhotosPickerItem] = []
    @State private var photo: UIImage?
    @State private var site: InstagramSite?
    @State private var step = Step.picking
    @State private var details = ""
    private enum Step { case picking, opening, editing, failed }

    var body: some View {
        ZStack {
            if let site {
                InstagramSiteView(site: site).opacity(step == .editing ? 1 : 0)
                    // Its new post pages have their own way out. A pop-up might not.
                    .overlay(alignment: .bottomTrailing) {
                        if step == .editing, !site.creating {
                            Button("Close", action: close).buttonStyle(.glass).padding(16)
                        }
                    }
            }
            if step != .editing {
                VStack(spacing: 0) {
                    top
                    switch step {
                    case .picking: picker
                    case .failed: failed
                    default: ProgressView("Opening your photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .background(InstagramLook.page.ignoresSafeArea())
            }
        }
        .foregroundStyle(InstagramLook.ink)
        .background(InstagramLook.page.ignoresSafeArea())
        .task(id: pick) {
            guard let data = try? await pick.first?.loadTransferable(type: Data.self), !Task.isCancelled else { return }
            photo = UIImage(data: data)
        }
        .task(id: step) { if step == .opening { await send() } }
        // Shared or thrown away: the site leaves its new post pages.
        .onChange(of: site?.creating) { was, now in if step == .editing, was == true, now == false { close() } }
    }

    private var top: some View {
        HStack {
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44) }
                .buttonStyle(.plain).accessibilityLabel("Close")
            Spacer()
            if step == .picking {
                Button("Next") { step = .opening }.font(.system(size: 17, weight: .semibold)).frame(minWidth: 44, minHeight: 44)
                    .disabled(photo == nil)
            }
        }
        .overlay { Text("New post").font(.system(size: 17, weight: .semibold)) }
        .padding(.horizontal, 8)
    }

    private var picker: some View {
        VStack(spacing: 0) {
            Color.clear.aspectRatio(1.15, contentMode: .fit)
                .overlay {
                    if let photo { Image(uiImage: photo).resizable().scaledToFit() }
                    else { Text("Pick a photo").foregroundStyle(InstagramLook.soft) }
                }
                .clipped()
            PhotosPicker(selection: $pick, maxSelectionCount: 1, selectionBehavior: .continuous, matching: .images) { Text("Photos") }
                .photosPickerStyle(.inline)
                .photosPickerDisabledCapabilities([.stagingArea, .selectionActions])
                .photosPickerAccessoryVisibility(.hidden, edges: .all)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    private var failed: some View {
        ContentUnavailableView {
            Label("New post didn't open", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text("Instagram's website may have changed its + button. Copy the details and send them to Claude to fix it.")
        } actions: {
            Button("Copy details") { UIPasteboard.general.string = details }
            Button("Pick again") { step = .picking }
        }
    }

    private func send() async {
        guard let photo, let data = Self.jpeg(photo) else { step = .picking; return }
        let site = tabs.newPost()
        self.site = site
        if let problem = await site.post(data) { details = problem; step = .failed } else if !Task.isCancelled { step = .editing }
    }

    /// Upright and no bigger than Instagram keeps.
    private static func jpeg(_ image: UIImage) -> Data? {
        let scale = min(1, 2048 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.92) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

/// The site's own colors, so the bar and the page are one surface.
private enum InstagramLook {
    static let page = HubDesign.adaptive(0xFFFFFF, 0x0C1014)
    static let ink = HubDesign.adaptive(0x0C1014, 0xF5F5F5)
    static let soft = HubDesign.adaptive(0x737373, 0xA8A8A8)
    static let field = HubDesign.adaptive(0xEFEFEF, 0x25292E)
    static let badge = Color(red: 1, green: 0.19, blue: 0.25)
    static let barHeight: CGFloat = 60
    static let headerHeight: CGFloat = 48
}

private struct InstagramWeb: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

private enum InstagramTab: CaseIterable { case home, messages, search, profile }

/// Whose Instagram this is, as the pages report it.
@MainActor @Observable
private final class InstagramAccount {
    /// Your username, from the site's own bar. Kept, so the tab bar is there from the start next time.
    var me = BrickEngine.defaults.string(forKey: "brick.instagram.me") {
        didSet { if me != oldValue { BrickEngine.defaults.set(me, forKey: "brick.instagram.me") } }
    }
    var signedIn = true
    var unread = 0
    var face: URL?
    var isIn: Bool { signedIn && me != nil }
}

/// The pages behind the tabs. Home loads first, then the others, so they're ready before they're tapped.
@MainActor @Observable
private final class InstagramTabs {
    private(set) var tab = InstagramTab.home
    private(set) var sites: [InstagramTab: InstagramSite] = [:]
    /// A page slid over a tab: likes over Home, a person over Search.
    private(set) var over: [InstagramTab: InstagramSite] = [:]
    let account = InstagramAccount()
    @ObservationIgnored private let hides: InstagramHides
    /// The new post page. Kept a while after sharing, since the site goes on uploading.
    private(set) var sending: InstagramSite?
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(hides: InstagramHides) { self.hides = hides }

    var showing: InstagramSite? { over[tab] ?? sites[tab] }
    /// Stories and a conversation take the whole screen.
    var showsBar: Bool { account.isIn && showing?.place != .full }
    var showsHeader: Bool { account.isIn && sites[.home]?.place == .home }

    /// Runs again when something that covered the page closes, which mustn't reload it.
    func start() {
        guard loading == nil else { return }
        let home = site(.home)
        loading = Task {
            // The others wait for Home, and for signing in.
            while !(home.ready && account.isIn) {
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
            }
            _ = site(.messages)
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { _ = site(.profile) }
        }
    }

    @discardableResult
    private func site(_ tab: InstagramTab) -> InstagramSite {
        if let site = sites[tab] { return site }
        let site = InstagramSite(path: path(tab), kind: tab == .home ? .home : .tab, hides: hides, account: account)
        site.onEnded = { [weak self, weak site] in if self?.showing === site { site?.wake() } }
        sites[tab] = site
        site.open()
        return site
    }

    private func path(_ tab: InstagramTab) -> String {
        switch tab {
        case .home: hides.suggested && !hides.feed ? "/?variant=following" : "/"
        case .messages: "/direct/inbox/"
        case .search: "/explore/"
        case .profile: "/\(account.me ?? "")/"
        }
    }

    /// Shows a tab. Tapped again, it closes what's over it, then goes back to its first page, then to the top.
    func go(_ target: InstagramTab) {
        if target != .search { site(target) }
        guard target == tab else {
            showing?.web.pauseAllMediaPlayback()
            tab = target
            showing?.wake()
            return
        }
        if over[target] != nil { pop(target) } else { sites[target]?.top() }
    }

    func push(_ path: String, on tab: InstagramTab) {
        let site = InstagramSite(path: path, kind: .over, hides: hides, account: account)
        site.onBack = { [weak self] in self?.pop(tab) }
        site.onEnded = { [weak self, weak site] in if self?.showing === site { site?.wake() } }
        withAnimation(.smooth(duration: 0.3)) { over[tab] = site }
        site.open()
    }

    private func pop(_ tab: InstagramTab) {
        over[tab]?.web.pauseAllMediaPlayback()
        withAnimation(.smooth(duration: 0.3)) { over[tab] = nil }
    }

    func newPost() -> InstagramSite {
        let site = InstagramSite(path: "/", kind: .post, hides: hides, account: account)
        sending = site
        site.open()
        return site
    }

    /// Long enough for a photo on a slow connection.
    func finishSending() {
        let site = sending
        Task {
            try? await Task.sleep(for: .seconds(120))
            if sending === site { sending = nil }
        }
    }

    /// Asked through the Home page, which is signed in. Nil when Instagram doesn't answer.
    func people(_ query: String) async -> [InstagramPerson]? {
        guard let web = sites[.home]?.web,
              let text = try? await web.callAsyncJavaScript("return window.__hubSearch ? await __hubSearch(q) : null",
                                                            arguments: ["q": query], contentWorld: .page) as? String else { return nil }
        return try? JSONDecoder().decode([InstagramPerson].self, from: Data(text.utf8))
    }

    func pauseAll() { for site in Array(sites.values) + Array(over.values) { site.web.pauseAllMediaPlayback() } }
}

/// One web view and its rules. The sign-in is kept by iOS's own web storage for this app; the app never reads it.
@MainActor @Observable
private final class InstagramSite: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    /// What the filter calls the page showing (its `place`). `other` is someone else's page, `full` one without the bar.
    enum Place: String { case home, search, messages, profile, full, other = "" }
    enum Kind { case home, tab, over, post }

    private(set) var problem: String?
    private(set) var place = Place.other { didSet { makeRoom() } }
    /// It has something to show. Stays true after that: a reload keeps the old page up until the new one comes.
    private(set) var ready = false
    /// On the site's new post pages.
    private(set) var creating = false
    @ObservationIgnored var onBack: (() -> Void)?
    @ObservationIgnored var onEnded: (() -> Void)?
    @ObservationIgnored let web: WKWebView
    @ObservationIgnored private let path: String
    @ObservationIgnored private let kind: Kind
    @ObservationIgnored private let account: InstagramAccount
    @ObservationIgnored private let filtered: Bool
    /// iOS ended this page to save memory. It loads again when it's next shown.
    @ObservationIgnored private var ended = false

    init(path: String, kind: Kind, hides: InstagramHides, account: InstagramAccount) {
        self.path = path
        self.kind = kind
        self.account = account
        let c = WKWebViewConfiguration()
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.defaultWebpagePreferences.preferredContentMode = .mobile
        // Without Safari's name Instagram treats this as an unknown browser.
        c.applicationNameForUserAgent = "Version/26.0 Mobile/15E148 Safari/604.1"
        struct Options: Encodable { var reels, explore, suggested, feed, pushed, create: Bool; var header: Int }
        // The header takes this much of Home, once you're signed in.
        let options = Options(reels: hides.reels, explore: hides.explore, suggested: hides.suggested, feed: hides.feed,
                              pushed: kind == .over, create: kind == .post, header: kind == .home ? Int(InstagramLook.headerHeight) : 0)
        var ready = false
        if let url = Bundle.main.url(forResource: "InstagramFilter.js", withExtension: "txt"),
           let filter = try? String(contentsOf: url, encoding: .utf8),
           let data = try? JSONEncoder().encode(options), let json = String(data: data, encoding: .utf8) {
            c.userContentController.addUserScript(WKUserScript(source: "window.__hubInstagram = \(json);\n\(filter)",
                                                               injectionTime: .atDocumentStart, forMainFrameOnly: true))
            ready = true
        }
        filtered = ready
        web = WKWebView(frame: .zero, configuration: c)
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.showsVerticalScrollIndicator = false
        web.scrollView.showsHorizontalScrollIndicator = false
        web.scrollView.decelerationRate = .normal
        if kind != .post {
            // Pull down to refresh, like the app. On Home it shows below the header.
            let pull = UIRefreshControl()
            pull.addAction(UIAction { [weak self] _ in self?.web.reload() }, for: .valueChanged)
            if kind == .home { pull.bounds.origin.y = -InstagramLook.headerHeight }
            web.scrollView.refreshControl = pull
        }
        if kind == .over {
            // Swipe back closes the page once it has nowhere else to go back to.
            let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swipedBack))
            edge.edges = .left
            web.addGestureRecognizer(edge)
        }
        c.userContentController.add(WeakHandler(self), name: "hub")
        makeRoom()
    }

    @objc private func swipedBack(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended, !web.canGoBack, gesture.translation(in: web).x > 60 || gesture.velocity(in: web).x > 500 else { return }
        onBack?()
    }

    /// Lets the last post scroll clear of the bar.
    private func makeRoom() {
        let room: CGFloat = kind == .post || place == .full ? 0 : InstagramLook.barHeight + 12
        if web.scrollView.contentInset.bottom != room { web.scrollView.contentInset.bottom = room }
    }

    /// Where the filter says the site is.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        struct News: Decodable { var tab: String; var signedIn, bar, ready, create: Bool; var me, face: String?; var unread: Int }
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host.hasSuffix("instagram.com"),
              let text = message.body as? String else { return }
        if text == "back" {
            if web.canGoBack { web.goBack() } else { onBack?() }
            return
        }
        guard let news = try? JSONDecoder().decode(News.self, from: Data(text.utf8)) else { return }
        // Home is where signing in and out happens.
        if kind == .home { account.signedIn = news.signedIn }
        if news.bar { account.unread = news.unread }
        if let name = news.me { account.me = name }
        if account.face == nil, let url = news.face.flatMap(URL.init(string:)), url.scheme == "https" { account.face = url }
        let now = Place(rawValue: news.tab) ?? .other
        if place != now { place = now }
        if creating != news.create { creating = news.create }
        if news.ready { ready = true }
    }

    /// Back to the tab's first page, or to the top if it's showing.
    func top() {
        let home: Place = switch path { case "/direct/inbox/": .messages; case "/", "/?variant=following": .home; default: .profile }
        if place == home {
            let scroll = web.scrollView
            scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: true)
        } else if let first = web.backForwardList.backList.last(where: { Self.path(of: $0.url) == path }) {
            web.go(to: first)
        } else { open() }
    }

    private static func path(of url: URL) -> String { url.path(percentEncoded: false) + (url.query().map { "?" + $0 } ?? "") }

    func wake() { if ended { ended = false; web.reload() } }

    func open() {
        // Never the unfiltered site.
        guard filtered else { problem = "The filter is missing from this build."; return }
        problem = nil
        web.load(URLRequest(url: URL(string: "https://www.instagram.com" + path)!))
        // Shown anyway after a while, in case the filter can't tell.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            self?.ready = true
        }
    }

    /// Hands a photo to the site's own + button. Nil once its new post page is up, or what went wrong.
    func post(_ photo: Data) async -> String? {
        var handed = false, last = "the page didn't load"
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return nil }
            if let problem { return problem }
            if !handed {
                handed = (try? await web.callAsyncJavaScript("if (!window.__hubPhoto || document.readyState === 'loading') return false; __hubPhoto(photo); return true",
                                                             arguments: ["photo": photo.base64EncodedString()], contentWorld: .page)) as? Bool == true
                continue
            }
            last = (try? await web.evaluateJavaScript("__hubCreate()")) as? String ?? "no answer"
            if last == "open" { return nil }
            // The page loaded again and lost it.
            if last == "no photo" { handed = false }
        }
        let names = (try? await web.evaluateJavaScript("__hubNames()")) as? String ?? "none"
        return "New post stopped at: \(last). Page: \(web.url?.path() ?? "none"). Buttons there: \(names)"
    }

    /// Instagram, and Facebook's sign-in pages only, so this can't become a browser with no filter.
    private static func stays(_ url: URL) -> Bool {
        if url.scheme == "about" || url.scheme == "blob" { return true }
        guard url.scheme == "https", let host = url.host()?.lowercased() else { return false }
        if host == "instagram.com" || host.hasSuffix(".instagram.com") { return true }
        guard host == "facebook.com" || host.hasSuffix(".facebook.com") else { return false }
        return url.path().range(of: #"^/(v[\d.]+/)?(login|dialog|oauth|x/oauth|checkpoint|recover|two_factor|two_step_verification|auth_platform|privacy/consent)"#,
                                options: .regularExpression) != nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if let frame = action.targetFrame, !frame.isMainFrame { return .allow }
        // "Open in the app" links.
        if url.path().hasPrefix("/_u/") || ["apps.apple.com", "applink.instagram.com"].contains(url.host() ?? "") { return .cancel }
        if Self.stays(url) { return .allow }
        // Other sites open in the browser, where the Brick's website blocks apply. App links go nowhere.
        if url.scheme == "https" || url.scheme == "http" { _ = await UIApplication.shared.open(url) }
        return .cancel
    }

    /// Links that ask for a new window open in this one.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { problem = nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { webView.scrollView.refreshControl?.endRefreshing() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { ended = true; onEnded?() }

    private func failed(_ error: Error) {
        web.scrollView.refreshControl?.endRefreshing()
        let e = error as NSError
        // A page replaced by another (the filter does this), or a link handed to the browser.
        if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        problem = error.localizedDescription + "\n\nIf the mode that's on blocks websites, it may be blocking instagram.com here too."
    }
}

/// The web view keeps its message handler alive, so it gets this instead of the site itself.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    private weak var target: InstagramSite?
    init(_ target: InstagramSite) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
#endif
