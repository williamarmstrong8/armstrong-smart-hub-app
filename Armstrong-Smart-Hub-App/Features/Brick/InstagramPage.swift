import SwiftUI

#if os(iOS)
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

/// The site under an Instagram-style tab bar. The site draws its own header, feed and messages.
private struct InstagramBrowser: View {
    let close: () -> Void
    @State private var site: InstagramSite
    @State private var taps = 0

    init(hides: InstagramHides, close: @escaping () -> Void) {
        self.close = close
        _site = State(initialValue: InstagramSite(hides: hides))
    }

    var body: some View {
        VStack(spacing: 0) {
            InstagramWeb(web: site.web)
                .overlay { if let problem = site.problem { failure(problem) } }
                // Before signing in there's no tab bar, so no other way out.
                .overlay(alignment: .bottomTrailing) { if !site.hasBar && site.problem == nil { closeButton } }
            if site.showsBar { bar }
        }
        .background(InstagramLook.page.ignoresSafeArea())
        // The site makes its own room for the keyboard; the bar stays under it.
        .ignoresSafeArea(.keyboard)
        .sensoryFeedback(.selection, trigger: taps)
        .onAppear { site.openIfNeeded() }
        .onDisappear { site.web.pauseAllMediaPlayback() }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            tab("Home", site.tab == .home ? "house.fill" : "house") { site.go(.home) }
            tab("Search", "magnifyingglass", bold: site.tab == .search) { site.go(.search) }
            tab("New post", "plus.app") { site.create() }
            tab("Messages", site.tab == .messages ? "paperplane.fill" : "paperplane", badge: site.unread) { site.go(.messages) }
            Button { taps += 1; site.go(.profile) } label: {
                face.frame(maxWidth: .infinity, minHeight: 49).contentShape(Rectangle())
            }
            .accessibilityLabel("Profile")
            .contextMenu {
                Button("Reload", systemImage: "arrow.clockwise") { site.web.reload() }
                Button("Close Instagram", systemImage: "xmark") { close() }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(InstagramLook.ink)
        .background(alignment: .top) { InstagramLook.line.frame(height: 0.5) }
    }

    private func tab(_ name: String, _ icon: String, bold: Bool = false, badge: Int = 0, _ action: @escaping () -> Void) -> some View {
        Button { taps += 1; action() } label: {
            Image(systemName: icon)
                .font(.system(size: 24, weight: bold ? .bold : .regular))
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text("\(badge)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                            .background(InstagramLook.badge, in: .capsule)
                            .offset(x: 10, y: -7)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 49)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(badge > 0 ? "\(name), \(badge) unread" : name)
    }

    private var face: some View {
        AsyncImage(url: site.face) { $0.resizable().scaledToFill() } placeholder: {
            Image(systemName: "person.crop.circle").resizable()
        }
        .frame(width: 26, height: 26)
        .clipShape(.circle)
        .padding(2)
        .overlay { if site.tab == .profile { Circle().stroke(InstagramLook.ink, lineWidth: 1.5) } }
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

    private func failure(_ problem: String) -> some View {
        ContentUnavailableView {
            Label("Instagram didn't open", systemImage: "wifi.exclamationmark")
        } description: { Text(problem) } actions: {
            Button("Try again") { site.open() }
            Button("Close") { close() }
        }
        .background(InstagramLook.page)
    }
}

/// The site's own colors, so the bar and the page are one surface.
private enum InstagramLook {
    static let page = HubDesign.adaptive(0xFFFFFF, 0x0C1014)
    static let ink = HubDesign.adaptive(0x0C1014, 0xF5F5F5)
    static let line = HubDesign.adaptive(0xDBDBDB, 0x25292E)
    static let badge = Color(red: 1, green: 0.19, blue: 0.25)
}

private struct InstagramWeb: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// The web view and its rules. The sign-in is kept by iOS's own web storage for this app; the app never reads it.
@MainActor @Observable
private final class InstagramSite: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    /// What the filter calls the page showing (its `place`). `other` is someone else's page, `full` one without the bar.
    enum Place: String { case home, search, messages, profile, full, other = "" }

    private(set) var problem: String?
    private(set) var tab = Place.home
    private(set) var unread = 0
    private(set) var face: URL?
    /// Your username, from the site's own bar. Kept, so the tab bar is there from the start next time.
    private(set) var me = BrickEngine.defaults.string(forKey: "brick.instagram.me")
    private(set) var signedIn = true
    /// The site's + button couldn't be found, so its own bar is showing for now.
    private var usesSiteBar = false
    @ObservationIgnored let web: WKWebView
    @ObservationIgnored private let filtered: Bool

    /// Drawn once the filter has found the site's bar and hidden it, so there's never two or none.
    var hasBar: Bool { signedIn && me != nil && !usesSiteBar }
    /// Stories, a conversation and a new post take the whole screen.
    var showsBar: Bool { hasBar && tab != .full }

    init(hides: InstagramHides) {
        let c = WKWebViewConfiguration()
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.defaultWebpagePreferences.preferredContentMode = .mobile
        // Without Safari's name Instagram treats this as an unknown browser.
        c.applicationNameForUserAgent = "Version/26.0 Mobile/15E148 Safari/604.1"
        var ready = false
        if let url = Bundle.main.url(forResource: "InstagramFilter.js", withExtension: "txt"),
           let filter = try? String(contentsOf: url, encoding: .utf8),
           let data = try? JSONEncoder().encode(hides), let json = String(data: data, encoding: .utf8) {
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
        // Pull down to refresh, like the app.
        let pull = UIRefreshControl()
        pull.addAction(UIAction { [weak self] _ in self?.web.reload() }, for: .valueChanged)
        web.scrollView.refreshControl = pull
        c.userContentController.add(WeakHandler(self), name: "hub")
    }

    /// Coming back from the photo picker mustn't lose the post being made.
    func openIfNeeded() { if web.url == nil { open() } }

    /// Where the filter says the site is.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        struct News: Decodable { var tab: String; var signedIn: Bool; var bar: Bool; var me: String?; var face: String?; var unread: Int }
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host.hasSuffix("instagram.com"),
              let text = message.body as? String,
              let news = try? JSONDecoder().decode(News.self, from: Data(text.utf8)) else { return }
        tab = Place(rawValue: news.tab) ?? .other
        signedIn = news.signedIn
        if news.bar { unread = news.unread }
        if let name = news.me, name != me {
            me = name
            BrickEngine.defaults.set(name, forKey: "brick.instagram.me")
        }
        if let url = news.face.flatMap(URL.init(string:)), url.scheme == "https" { face = url }
    }

    /// A tab: goes there, or back to the top if it's the one showing.
    func go(_ place: Place) {
        if tab == place {
            let scroll = web.scrollView
            scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: true)
            return
        }
        let to = switch place {
        case .home, .full, .other: "/"
        case .search: "/explore/"
        case .messages: "/direct/inbox/"
        case .profile: "/\(me ?? "")/"
        }
        web.evaluateJavaScript("window.__hubGo ? __hubGo('\(to)') : location.assign('\(to)')")
    }

    /// Presses the site's own + button. If it can't be found, the site's bar comes back, which has one.
    func create() {
        web.evaluateJavaScript("window.__hubCreate ? __hubCreate() : false") { [weak self] done, _ in
            guard let self, done as? Bool != true else { return }
            self.usesSiteBar = true
            self.web.evaluateJavaScript("window.__hubShowBar && __hubShowBar()")
        }
    }

    func open() {
        // Never the unfiltered site.
        guard filtered else { problem = "The filter is missing from this build."; return }
        problem = nil
        web.load(URLRequest(url: URL(string: "https://www.instagram.com/")!))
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

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { problem = nil; usesSiteBar = false }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { webView.scrollView.refreshControl?.endRefreshing() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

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
