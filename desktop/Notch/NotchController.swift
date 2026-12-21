import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A borderless panel hanging from the top edge of the notched screen, above the menu bar and
/// full-screen apps, on every Space. The black shape inside it grows out of the camera notch;
/// the rest of the panel lets clicks through. Hovering the notch opens it, moving away closes
/// it, and ⌥Space opens it on Jarvis from anywhere.
@MainActor
final class NotchController {
    /// Big enough for the open notch, its shadow and the spring's overshoot.
    static let canvas = CGSize(width: 700, height: 260)

    let model = NotchModel()
    private var panel: NotchPanel!
    private var monitors: [Any] = []
    private var openWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?
    private var hotKey: EventHotKeyRef?

    func start() {
        panel = NotchPanel(contentRect: NSRect(origin: .zero, size: Self.canvas))
        let host = NSHostingView(rootView: NotchRoot(model: model, controller: self))
        host.sizingOptions = []
        panel.contentView = host
        place()
        panel.orderFrontRegardless()

        model.start()

        // Global monitors see the pointer over other apps; local ones see it over our own windows.
        // Neither needs Accessibility access for mouse events.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.pointerMoved()
            return event
        }) { monitors.append(m) }
        // A click elsewhere closes a pinned notch (one you were typing in).
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.clickedElsewhere() }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, self.model.isOpen, event.keyCode == UInt16(kVK_Escape) else { return event }
            self.close()
            return nil
        }) { monitors.append(m) }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        registerHotKey()

        // `--notch-open home|jarvis|settings` opens it at launch (for screenshots and checks).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--notch-open"), i + 1 < args.count, let tab = NotchModel.Tab(rawValue: args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.open(tab: tab); self.model.pinned = true }
        }
    }

    // MARK: Placement

    /// The built-in screen (the one with the camera notch), or the main one.
    private var screen: NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    func place() {
        let s = screen
        let frame = s.frame
        if s.safeAreaInsets.top > 0, let left = s.auxiliaryTopLeftArea, let right = s.auxiliaryTopRightArea {
            model.notchSize = CGSize(width: frame.width - left.width - right.width, height: s.safeAreaInsets.top)
            model.hasHardwareNotch = true
        } else {
            // No camera notch: draw one, a little taller than the menu bar so it reads as a shape.
            let menuBar = frame.maxY - s.visibleFrame.maxY
            model.notchSize = CGSize(width: 190, height: max(menuBar, 24) + 8)
            model.hasHardwareNotch = false
        }
        panel.setFrame(NSRect(x: frame.midX - Self.canvas.width / 2, y: frame.maxY - Self.canvas.height,
                              width: Self.canvas.width, height: Self.canvas.height), display: true)
    }

    /// Where the black shape is now, in screen coordinates.
    private func shapeRect(padding: CGFloat = 0) -> NSRect {
        let frame = screen.frame
        let size = model.size
        return NSRect(x: frame.midX - size.width / 2 - padding, y: frame.maxY - size.height - padding,
                      width: size.width + 2 * padding, height: size.height + padding + 1)
    }

    // MARK: Hover

    private func pointerMoved() {
        let p = NSEvent.mouseLocation
        let inside = shapeRect().contains(p)
        // Clicks reach the shape and pass straight through everywhere else.
        panel.ignoresMouseEvents = !inside

        if model.isOpen {
            if shapeRect(padding: 14).contains(p) {
                closeWork?.cancel(); closeWork = nil
            } else if !model.pinned, closeWork == nil {
                let work = DispatchWorkItem { [weak self] in self?.close() }
                closeWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
        } else {
            // A reply hanging out of the notch is for clicking, not for opening the notch over.
            if model.peeking != nil { openWork?.cancel(); openWork = nil; return }
            // A little slack below and beside the notch, as the pointer flicks up to it.
            if shapeRect(padding: 6).contains(p) {
                guard openWork == nil else { return }
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.shapeRect(padding: 6).contains(NSEvent.mouseLocation) else { self?.openWork = nil; return }
                    self.open()
                }
                openWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            } else {
                openWork?.cancel(); openWork = nil
            }
        }
    }

    private func clickedElsewhere() {
        guard model.isOpen, !shapeRect().contains(NSEvent.mouseLocation) else { return }
        close()
    }

    func open(tab: NotchModel.Tab? = nil) {
        openWork = nil
        closeWork?.cancel(); closeWork = nil
        if let tab { model.tab = tab }
        guard !model.isOpen else { return }
        model.isOpen = true
        // On Jarvis the notch stays open until Esc, a click elsewhere or ⌥Space: you're typing.
        model.pinned = model.tab == .jarvis
        panel.ignoresMouseEvents = false
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        model.opened()
    }

    func close() {
        closeWork?.cancel(); closeWork = nil
        openWork?.cancel(); openWork = nil
        guard model.isOpen else { return }
        model.isOpen = false
        model.pinned = false
        panel.resignKey()
        panel.ignoresMouseEvents = !shapeRect().contains(NSEvent.mouseLocation)
    }

    /// For the Jarvis field: typing needs the panel to be key (it doesn't activate the app).
    func focusForTyping() {
        panel.makeKey()
    }

    // MARK: ⌥Space

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let controller = Unmanaged<NotchController>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { controller.hotKeyPressed() }
            return noErr
        }, 1, &spec, me, nil)
        let id = EventHotKeyID(signature: OSType(0x4A525653), id: 1) // "JRVS"
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }

    private func hotKeyPressed() {
        if model.isOpen && model.tab == .jarvis {
            close()
        } else {
            open(tab: .jarvis)
            model.pinned = true
            focusForTyping()
        }
    }
}

/// Never activates the app, but can take keys for the Jarvis field.
final class NotchPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        // Above the menu bar.
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
