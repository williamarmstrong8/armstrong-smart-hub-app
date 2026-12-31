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
            Takeaway(text: "Add the Instagram app to a mode's blocked apps, so this is the only way in. While bricked, these can be turned on but not off.")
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

/// The site, full screen, with a way back and out.
private struct InstagramBrowser: View {
    let close: () -> Void
    @State private var site: InstagramSite

    init(hides: InstagramHides, close: @escaping () -> Void) {
        self.close = close
        _site = State(initialValue: InstagramSite(hides: hides))
    }

    var body: some View {
        NavigationStack {
            InstagramWeb(web: site.web)
                .ignoresSafeArea(.container, edges: .bottom)
                .overlay {
                    if let problem = site.problem {
                        ContentUnavailableView {
                            Label("Instagram didn't open", systemImage: "wifi.exclamationmark")
                        } description: { Text(problem) } actions: {
                            Button("Try again") { site.open() }
                        }
                        .background(BrickLook.page)
                    }
                }
                .navigationTitle("Instagram")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.left") { site.web.goBack() }
                            .disabled(!site.canGoBack)
                        Button("Reload", systemImage: "arrow.clockwise") { site.reload() }
                    }
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { close() } }
                }
        }
        .onAppear { site.open() }
        .onDisappear { site.close() }
    }
}

private struct InstagramWeb: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// The web view and its rules. The sign-in is kept by iOS's own web storage for this app; the app never reads it.
@MainActor @Observable
private final class InstagramSite: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var problem: String?
    private(set) var canGoBack = false
    @ObservationIgnored let web: WKWebView
    @ObservationIgnored private let filtered: Bool
    @ObservationIgnored private var watch: NSKeyValueObservation?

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
        watch = web.observe(\.canGoBack) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.canGoBack = self.web.canGoBack
            }
        }
    }

    func open() {
        // Never the unfiltered site.
        guard filtered else { problem = "The filter is missing from this build."; return }
        problem = nil
        web.load(URLRequest(url: URL(string: "https://www.instagram.com/")!))
    }

    func reload() { if web.url == nil || problem != nil { open() } else { web.reload() } }

    /// Stops any sound when the page is closed.
    func close() {
        web.stopLoading()
        web.pauseAllMediaPlayback()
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
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    private func failed(_ error: Error) {
        let e = error as NSError
        // A page replaced by another (the filter does this), or a link handed to the browser.
        if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        problem = error.localizedDescription + "\n\nIf the mode that's on blocks websites, it may be blocking instagram.com here too."
    }
}
#endif
