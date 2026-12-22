import AppKit
import SwiftUI

/// The Mac app: one window of glass cards (Dashboard/), and the notch (Notch/). Data comes from the
/// house hub on the Pi and from this Mac; the old hub web pages it used to show are gone.
@main @MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private var window: NSWindow!
    private var notch: NotchController!
    private var desk: DeskModel!

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        notch = NotchController()
        // `--no-notch` keeps a second copy (a build being checked) from drawing over the installed one's notch.
        if args.contains("--no-notch") { notch.model.start() } else { notch.start() }
        desk = DeskModel(notch: notch.model)

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 880),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Armstrong Hub"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 620)
        window.delegate = self
        let host = NSHostingView(rootView: RootView().environmentObject(desk).environmentObject(notch.model).environmentObject(desk.messages).environmentObject(desk.board).environmentObject(desk.automations).environmentObject(desk.muse).environmentObject(desk.instinct).environmentObject(desk.pins).environmentObject(desk.dictation))
        host.sizingOptions = []
        window.contentView = host
        applyLook()
        window.center()
        window.setFrameAutosaveName("HubDashboard")
        window.makeKeyAndOrderFront(nil)

        NSApp.mainMenu = makeMenu()
        NSApp.activate()
        // Clicking a reply in the notch brings the window up on that chat.
        notch.model.openAgent = { [weak self] notice in
            guard let self else { return }
            self.notch.model.endPeek()
            self.notch.close()
            self.showWindow(nil)
            NSApp.activate()
            self.desk.read(notice)
        }
        desk.start()
        // Only the installed app does the hub's work: a copy being checked must never take a real job.
        if !args.contains("--no-notch") { desk.automations.startWorker() }

        // `--page finance` opens a card at launch (for checks).
        if let i = args.firstIndex(of: "--page"), i + 1 < args.count, let page = Page(rawValue: args[i + 1]) { desk.open(page) }
        #if DEBUG
        // `--ask jarvis "…"` sends a message, `--first-project` opens the newest project (test builds only).
        if let i = args.firstIndex(of: "--ask"), i + 2 < args.count, let agent = DeskModel.Agent(rawValue: args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.desk.agent = agent; self.desk.draft = args[i + 2]; self.desk.send() }
        }
        // `--dictate <recording>` speaks a recording into the bar, `--send` sends it. `--pin` puts up made-up pins and hands
        // the first one to `--talk`'s agent (only with a test database).
        if let i = args.firstIndex(of: "--dictate"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                self.desk.dictation.start(after: self.desk.draft, file: URL(fileURLWithPath: args[i + 1])) { self.desk.draft = $0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if args.contains("--send") { self.desk.send() } else { self.desk.toggleSpeaking() } }
            }
        }
        if args.contains("--pin"), args.contains("--messages-db") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                for c in (self.desk.messages.conversations ?? []).filter({ !$0.mine && !$0.group }).prefix(2) { self.desk.pins.add(c) }
                for t in ["Renew the passport", "Find a cabin near the lift for six people, two nights, under $200", "Send the invoice"] { self.desk.pins.add(t) }
                if args.contains("--hand"), let pin = self.desk.pins.all.first(where: { $0.conversation != nil }), let to = self.desk.chosen { self.desk.hand(pin, to: to) }
                if args.contains("--send"), !args.contains("--dictate") { self.desk.send() }
            }
        }
        // `--things` pins one of everything else (only with a test database).
        if args.contains("--things"), args.contains("--messages-db") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
                guard let d = self.desk else { return }; let p = d.pins
                p.add("https://www.example.com/cabins/aspen-lodge")
                p.add(url: URL(fileURLWithPath: "/System/Library/Desktop Pictures"))
                p.add(.init(kind: .reply, id: "jarvis"), "The dishwasher finished and the hall light is still on.")
                if let e = d.week?.first(where: { $0.end > Date() }) { p.add(.init(event: e), e.title) }
                if let x = d.projects?.first { p.add(.init(project: x), x.name) }
                if let x = d.sessions?.first { p.add(.init(session: x), x.title) }
                if let x = d.titles?.first { p.add(.init(title: x), x.name) }
            }
        }
        // Runs jobs from a hub on this Mac only, with made-up messages.
        if args.contains("--work"), args.contains("--messages-db"), HubClient.shared.baseURL.host() == "127.0.0.1" { desk.automations.startWorker() }
        if let i = args.firstIndex(of: "--talk"), i + 1 < args.count, let agent = DeskModel.Agent(rawValue: args[i + 1]) { desk.talk(to: agent) }
        // `--sign-in` opens Muse's sign-in page (a copy being checked keeps nothing).
        if args.contains("--muse-page") {
            // Presses the first button Muse offers, for `--choose`.
            if args.contains("--choose") { DispatchQueue.main.asyncAfter(deadline: .now() + 12) { if let l = self.desk.threads[.muse]?.lines.last(where: { !$0.choices.isEmpty }) { self.desk.choose(l.choices[0], under: l) } } }
        }
        if args.contains("--sign-in") { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.desk.museLive.signIn() } }
        // `--notice open|dismiss` does what a click on the first notification does.
        if let i = args.firstIndex(of: "--notice"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                guard let n = self.desk.notices.first else { return }
                if args[i + 1] == "open" { self.desk.read(n) } else { self.desk.dismiss(n.id) }
            }
        }
        // `--notch-image <file>` draws the notch into pictures instead of over the installed one's.
        if let i = args.firstIndex(of: "--notch-image"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
                let m = self.notch.model, host = NSHostingView(rootView: NotchRoot(model: m, controller: self.notch))
                let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: NotchController.canvas), styleMask: .borderless, backing: .buffered, defer: false)
                w.contentView = host
                w.orderBack(nil)
                func shoot(_ n: Int) {
                    guard let r = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
                    host.cacheDisplay(in: host.bounds, to: r)
                    try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(args[i + 1])\(n).png"))
                }
                if let n = m.notices.first { m.peek(n) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { shoot(1); m.endPeek() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { shoot(2); m.isOpen = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { shoot(3) }
            }
        }
        if args.contains("--new-automation") { DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.desk.automations.edit(args.contains("--first") ? self.desk.automations.all?.first : nil) } }
        // `--rate-events` likes the first event and passes on the last (only on a hub on this Mac).
        if args.contains("--rate-events"), HubClient.shared.baseURL.host() == "127.0.0.1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                guard let e = self.desk.cityEvents?.events, let first = e.first, let last = e.last else { return }
                self.desk.rate(first, "like")
                if last.id != first.id { self.desk.rate(last, "pass") }
            }
        }
        // `--flip-house` switches Home Assistant's first automation and runs the second (only on a hub on this Mac).
        if args.contains("--flip-house"), HubClient.shared.baseURL.host() == "127.0.0.1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                let a = self.desk.automations
                if let first = a.house?.first { a.turn(first, on: !first.on) }
                if let other = a.house?.dropFirst().first { a.run(other) }
            }
        }
        // `--first-task` opens the task that changed hands most and drafts a hand-off (only with a test database).
        if args.contains("--first-task") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                let board = self.desk.board
                guard args.contains("--messages-db"), let t = board.tasks.max(by: { $0.steps.count < $1.steps.count }) else { return }
                board.show(t.id)
                if let other = board.agents.first(where: { a in !t.steps.contains { $0.agent == a.id } }) { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { board.choose(other.id, for: t.id) } }
            }
        }
        // `--first-chat` opens the newest conversation, `--type "…"` sends to it (only with a test database).
        if args.contains("--first-chat") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                guard args.contains("--messages-db"), let c = self.desk.messages.conversations?.first else { return }
                self.desk.messages.show(c)
                if let i = args.firstIndex(of: "--type"), i + 1 < args.count { self.desk.messages.drafts[c.id] = args[i + 1]; self.desk.messages.send() }
            }
        }
        if args.contains("--first-project") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.desk.project = self.desk.projects?.first }
        }
        #endif
    }

    /// The chat you left open is in front of you again.
    func applicationDidBecomeActive(_ notification: Notification) { if desk?.visible == true { desk.looked() } }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon with the window closed brings it back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow(nil) }
        return true
    }

    /// Nothing is fetched for a window you can't see.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        desk.visible = window.occlusionState.contains(.visible)
    }

    /// The photograph is a bright one, so the window is light unless you ask it to follow the Mac.
    private var followsSystem: Bool {
        get { UserDefaults.standard.bool(forKey: "desk.followSystemLook") }
        set { UserDefaults.standard.set(newValue, forKey: "desk.followSystemLook"); applyLook() }
    }
    private func applyLook() { window.appearance = followsSystem ? nil : NSAppearance(named: .aqua) }

    // MARK: Menus

    @objc private func toggleLook(_ sender: Any?) { followsSystem.toggle() }

    @objc private func openCard(_ sender: NSMenuItem) { showWindow(nil); desk.open(Page.allCases[sender.tag]) }
    @objc private func home(_ sender: Any?) { showWindow(nil); desk.home() }
    @objc private func back(_ sender: Any?) { desk.back() }
    @objc private func reload(_ sender: Any?) { desk.refreshAll() }
    @objc private func quickChat(_ sender: Any?) { showWindow(nil); desk.talk(to: desk.agent) }
    @objc private func speak(_ sender: Any?) { showWindow(nil); if desk.dictation.on { desk.toggleSpeaking() } else if let to = desk.chosen { desk.speak(to: to) } }
    @objc private func showWindow(_ sender: Any?) { window.makeKeyAndOrderFront(nil) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleLook(_:)) { item.state = followsSystem ? .on : .off }
        return item.action == #selector(back(_:)) ? desk.page != nil || desk.chatOpen || desk.barOpen || desk.dictation.on : true
    }

    private func makeMenu() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: "About Armstrong Hub", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Armstrong Hub", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Armstrong Hub", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu(app, title: "Armstrong Hub"))

        // Without an Edit menu, ⌘C/⌘V/⌘A don't reach the text fields.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenu(edit, title: "Edit"))

        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Follow System Appearance", action: #selector(toggleLook(_:)), keyEquivalent: "").target = self
        main.addItem(submenu(view, title: "View"))

        let go = NSMenu(title: "Go")
        go.addItem(withTitle: "Dashboard", action: #selector(home(_:)), keyEquivalent: "0").target = self
        let escape = go.addItem(withTitle: "Back", action: #selector(back(_:)), keyEquivalent: "\u{1b}")
        escape.keyEquivalentModifierMask = []
        escape.target = self
        go.addItem(withTitle: "Quick Chat", action: #selector(quickChat(_:)), keyEquivalent: "k").target = self
        go.addItem(withTitle: "Speak to Agent", action: #selector(speak(_:)), keyEquivalent: "d").target = self
        go.addItem(withTitle: "Refresh", action: #selector(reload(_:)), keyEquivalent: "r").target = self
        go.addItem(.separator())
        for (index, page) in Page.allCases.enumerated() {
            let item = go.addItem(withTitle: page.title, action: #selector(openCard(_:)), keyEquivalent: index < 9 ? "\(index + 1)" : "")
            item.tag = index
            item.target = self
        }
        main.addItem(submenu(go, title: "Go"))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let full = windowMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Armstrong Hub", action: #selector(showWindow(_:)), keyEquivalent: "").target = self
        main.addItem(submenu(windowMenu, title: "Window"))
        NSApp.windowsMenu = windowMenu

        return main
    }

    private func submenu(_ menu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}
