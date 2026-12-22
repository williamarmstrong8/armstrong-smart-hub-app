import SwiftUI
import WebKit

// Muse's live chat at muse.ai, for quicker answers than email. You sign in once on its own page, in the sidebar, and this
// Mac keeps the sign-in like a browser does. The hub never sees the password. MuseChat.swift talks through this page.

@MainActor
final class MuseLive: NSObject, ObservableObject {
    static let home: URL = {
        #if DEBUG
        // `--muse-page <address>`: a made-up Muse on this Mac.
        if let i = CommandLine.arguments.firstIndex(of: "--muse-page"), i + 1 < CommandLine.arguments.count, let u = URL(string: CommandLine.arguments[i + 1]), u.host() == "127.0.0.1" { return u }
        #endif
        return URL(string: "https://muse.ai/")!
    }()
    /// A second copy being checked must not use your sign-in or change what's saved.
    let testing = CommandLine.arguments.contains("--no-notch")

    @Published private(set) var loading = false
    @Published private(set) var problem: String?
    /// Shows the sign-in page in place of the conversation.
    @Published private(set) var signingIn = false
    @Published var signedIn = MuseLive.home.host() == "127.0.0.1" || UserDefaults.standard.bool(forKey: "muse.live") { didSet { if !testing { UserDefaults.standard.set(signedIn, forKey: "muse.live") } } }
    /// Shows the page itself, for what the hub's chat can't do.
    @Published private(set) var showing = false
    var onScreen: Bool { signingIn || showing }
    /// You just signed in.
    var arrived: (() -> Void)?
    private var watch: Task<Void, Never>?

    /// Made on first use, then kept, so the conversation is still there when you open the sidebar again.
    private(set) lazy var web: WKWebView = {
        let c = WKWebViewConfiguration()
        c.preferences.inactiveSchedulingPolicy = .none
        if testing { c.websiteDataStore = .nonPersistent() }
        return make(c)
    }()
    private var started = false
    /// Sign-in and connection windows the page opened.
    private var popups: [WKWebView: NSWindow] = [:]

    func signIn() {
        withAnimation(Glass.open) { signingIn = true }
        open()
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.signingIn, !Task.isCancelled else { return }
                guard await self.chatIsThere() else { continue }
                // Let the conversation finish drawing.
                try? await Task.sleep(for: .seconds(4))
                guard self.signingIn, await self.chatIsThere() else { continue }
                self.signedIn = true
                withAnimation(Glass.open) { self.signingIn = false }
                self.arrived?()
                return
            }
        }
    }
    func showPage() { withAnimation(Glass.open) { showing = true }; open() }
    func closePage() {
        watch?.cancel()
        withAnimation(Glass.open) { signingIn = false; showing = false }
    }

    /// Where the page lives while you don't see it. Pages in a window that's covered or closed are paused, so this one,
    /// far off the screen, always says it can be seen.
    private final class Stage: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }
    }
    private lazy var stage: NSWindow = {
        // As narrow as the sidebar, and tall so the last screens of messages are all drawn.
        let w = Stage(contentRect: NSRect(x: -9000, y: -9000, width: 400, height: 2400), styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isExcludedFromWindowsMenu = true
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        return w
    }()
    func park() {
        guard let v = stage.contentView, web.superview !== v else { return }
        web.frame = v.bounds
        web.autoresizingMask = [.width, .height]
        v.addSubview(web)
        stage.orderBack(nil)
    }
    func keepRunning() {
        if !onScreen { park() }
        if !started { load() }
    }

    /// A box to write a message in means you're in: the sign-in page only has a field for your number or email.
    private func chatIsThere() async -> Bool {
        guard web.url?.host() == Self.home.host() else { return false }
        return await (try? web.evaluateJavaScript("!!document.querySelector('textarea,[contenteditable=\"true\"],[role=\"textbox\"]') && !document.querySelector('input[type=password]')")) as? Bool ?? false
    }

    /// Saved when sending fails, to see what changed on the page: element names and labels, with the length of
    /// each text and not its words.
    func saveLayout() async {
        guard !testing, let text = try? await web.evaluateJavaScript(Self.outline) as? String else { return }
        let file = URL.applicationSupportDirectory.appending(path: "Armstrong Hub/muse-page.txt")
        guard (try? Data(text.utf8).write(to: file, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    static let outline = """
    (() => {
      const out = [location.pathname.replace(/[A-Za-z0-9_-]{12,}/g, '*')], skip = /^(SCRIPT|STYLE|NOSCRIPT|SVG|PATH|LINK|META)$/i;
      const walk = (e, d) => {
        if (out.length > 4000 || skip.test(e.tagName)) return;
        const own = [...e.childNodes].filter(n => n.nodeType === 3).map(n => n.data.trim()).join('');
        const keep = ['id', 'role', 'type', 'data-testid', 'contenteditable', 'placeholder', 'aria-live', 'aria-busy', 'aria-disabled'].filter(a => e.hasAttribute(a)).map(a => a + '=' + e.getAttribute(a).slice(0, 60));
        const label = e.getAttribute('aria-label');
        if (label) keep.push(/^(BUTTON|TEXTAREA|INPUT)$/.test(e.tagName) || label.length < 25 ? 'label=' + label.slice(0, 25) : 'label#' + label.length);
        out.push(' '.repeat(d) + e.tagName.toLowerCase() + ' ' + keep.join(' ') + ' .' + String(e.getAttribute('class') || '').slice(0, 80) + (own ? ' text#' + own.length : ''));
        for (const c of e.children) walk(c, d + 1);
        if (e.shadowRoot) for (const c of e.shadowRoot.children) walk(c, d + 1);
      };
      walk(document.body, 0);
      return out.join('\\n');
    })()
    """

    func open() {
        if !started || problem != nil { load() }
        // Once the sidebar has put it in the window.
        DispatchQueue.main.async { [self] in web.window?.makeFirstResponder(web) }
    }
    /// Starts from muse.ai again, wherever the page had got to.
    func load() {
        started = true
        problem = nil
        loading = true
        web.load(URLRequest(url: Self.home))
    }

    private func make(_ c: WKWebViewConfiguration) -> WKWebView {
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        return w
    }

    /// Muse and the Meta pages it signs you in with. Links to anywhere else open in your browser.
    private static func ours(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return true }
        return ["muse.ai", "meta.ai", "meta.com", "facebook.com", "instagram.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
    private static func browse(_ url: URL) {
        if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
    }

    private func failed(_ w: WKWebView, _ error: Error) {
        let e = error as NSError
        // Replaced by another page, or turned into a download or a browser link.
        if w !== web || e.code == NSURLErrorCancelled || e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        loading = false
        problem = e.localizedDescription
    }
}

extension MuseLive: WKNavigationDelegate, WKDownloadDelegate {
    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.shouldPerformDownload { return .download }
        guard let url = action.request.url, action.navigationType == .linkActivated, !Self.ours(url), w === web else { return .allow }
        Self.browse(url)
        return .cancel
    }
    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy { response.canShowMIMEType ? .allow : .download }

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { if w === web { loading = true; problem = nil } }
    func webView(_ w: WKWebView, didCommit n: WKNavigation!) {
        // Whose page it is, since there's no address bar.
        if w === web { loading = false } else { popups[w]?.title = w.url?.host() ?? "Muse" }
    }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { if w === web { loading = false } }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError error: Error) { failed(w, error) }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError error: Error) { failed(w, error) }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { if w === web { load() } }

    // Files Muse gives you land in Downloads.
    func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self; if w === web { loading = false } }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename name: String) async -> URL? {
        let folder = URL.downloadsDirectory, whole = (name as NSString).lastPathComponent as NSString
        var to = folder.appending(path: whole as String), n = 2
        while FileManager.default.fileExists(atPath: to.path) {
            to = folder.appending(path: "\(whole.deletingPathExtension) \(n)" + (whole.pathExtension.isEmpty ? "" : ".\(whole.pathExtension)"))
            n += 1
        }
        return to
    }
}

extension MuseLive: WKUIDelegate, NSWindowDelegate {
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures f: WKWindowFeatures) -> WKWebView? {
        // A plain link to somewhere else goes to your browser. A window the page opens itself is part of signing in.
        if let url = action.request.url, action.navigationType == .linkActivated, !Self.ours(url) { Self.browse(url); return nil }
        let popup = make(c)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: f.width?.doubleValue ?? 520, height: f.height?.doubleValue ?? 680), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = action.request.url?.host() ?? "Muse"
        window.isReleasedWhenClosed = false
        window.contentView = popup
        window.delegate = self
        window.center()
        popups[popup] = window
        window.makeKeyAndOrderFront(nil)
        return popup
    }
    func webViewDidClose(_ w: WKWebView) { popups[w]?.close() }
    func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        popups = popups.filter { $0.value !== window }
    }

    // Without these, attaching a file and the page's questions do nothing.
    func webView(_ w: WKWebView, runOpenPanelWith p: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = p.allowsMultipleSelection
        panel.canChooseDirectories = p.allowsDirectories
        return await panel.begin() == .OK ? panel.urls : nil
    }
    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async { _ = ask(message, frame, cancel: false) }
    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool { ask(message, frame, cancel: true) }
    private func ask(_ message: String, _ frame: WKFrameInfo, cancel: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if cancel { alert.addButton(withTitle: "Cancel") }
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Asks for the one-time sign-in at the top of Muse's sidebar, and shows its page while you do it.
struct MuseSignIn<Chat: View>: View {
    @ObservedObject var live: MuseLive
    @ViewBuilder let chat: Chat

    var body: some View {
        if live.onScreen {
            VStack(spacing: 0) {
                HStack {
                    Text(live.signingIn ? "Sign in on Muse's page" : "Muse's own page").font(.system(size: 13)).foregroundStyle(.secondary)
                    Spacer()
                    Button(live.signingIn ? "Cancel" : "Done") { live.closePage() }.buttonStyle(.glass)
                }
                .padding(.horizontal, 20)
                MuseLivePanel(live: live)
            }
        } else {
            if !live.signedIn { ask }
            chat
        }
    }

    private var ask: some View {
        HStack(spacing: 12) {
            Text("Sign in once so Muse can answer live instead of by email.").font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Sign in") { live.signIn() }.buttonStyle(.glassProminent).tint(Glass.accent)
        }
        .padding(14).background(.primary.opacity(0.06), in: .rect(cornerRadius: 18))
        .padding(.horizontal, 14).padding(.bottom, 8)
    }
}

/// The page, with what's going on while there's nothing to see.
struct MuseLivePanel: View {
    @ObservedObject var live: MuseLive

    var body: some View {
        ZStack {
            Page(live: live).opacity(live.problem == nil ? 1 : 0)
            if let problem = live.problem {
                VStack(spacing: 14) {
                    Text("Can't open Muse").font(.system(size: 17, weight: .semibold))
                    Text(problem).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Try again") { live.load() }.buttonStyle(.glass)
                }
                .padding(30)
            } else if live.loading { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(.rect(cornerRadius: 20))
        .padding(8)
    }

    private struct Page: NSViewRepresentable {
        let live: MuseLive
        func makeCoordinator() -> MuseLive { live }
        func makeNSView(context: Context) -> NSView {
            let holder = NSView(), web = live.web
            web.frame = holder.bounds
            web.autoresizingMask = [.width, .height]
            holder.addSubview(web)
            return holder
        }
        func updateNSView(_ holder: NSView, context: Context) {}
        // Back out of sight, still running.
        static func dismantleNSView(_ holder: NSView, coordinator live: MuseLive) { if live.web.superview === holder { live.park() } }
    }
}
