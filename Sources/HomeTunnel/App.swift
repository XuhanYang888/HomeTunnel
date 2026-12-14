import AppKit
import SwiftUI
import Combine

@main
@MainActor
final class HomeTunnel: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model = TunnelModel()
    private var popover: NSPopover! = NSPopover()
    private var item: NSStatusItem!
    private var observer: AnyCancellable?
    private var settings: NSWindow?
    private var dismissingMouseDown: TimeInterval?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        #if DEBUG
        if CommandLine.arguments.contains("--preview") {
            renderPreviews()
            return
        }
        #endif
        let delegate = HomeTunnel()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
               $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
           }) {
            existing.activate()
            NSApp.terminate(nil)
            return
        }
        let mainMenu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Close", action: #selector(closeFrontWindow), keyEquivalent: "w").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit HomeTunnel", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let itemMenu = NSMenuItem()
        itemMenu.submenu = appMenu
        mainMenu.addItem(itemMenu)
        NSApp.mainMenu = mainMenu
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        item.button?.action = #selector(pressed)
        item.button?.target = self
        item.button?.setAccessibilityLabel("HomeTunnel")
        popover.behavior = .transient
        popover.delegate = self
        // The status item remains interactive through rapid open/close cycles.
        popover.animates = false
        let panel = Panel(model: model, settings: { [weak self] in self?.showSettings() })
            .onExitCommand { [weak self] in self?.popover.close() }
        let controller = NSHostingController(rootView: panel)
        controller.sizingOptions = [.preferredContentSize]
        // Keep the host inside AppKit's visible content rectangle. Full-size
        // content extends under the arrow and the clipped edges of the glass.
        popover.contentViewController = controller
        observer = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateIcon() }
        model.preferences.shortcut.action = { [weak self] in self?.quickSwitch() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
                                                         name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping),
                                                         name: NSWorkspace.willSleepNotification, object: nil)
        updateIcon()
        model.start()
        #if DEBUG
        if CommandLine.arguments.contains("--check-panel") { checkPanel() }
        if CommandLine.arguments.contains("--check-awake") {
            Task {
                model.keepAwake(true)
                guard model.awake && model.powerError == nil else { exit(1) }
                try? await Task.sleep(for: .seconds(2))
                model.keepAwake(false)
                exit(!model.awake && model.powerError == nil ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--check-settings") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                await checkSettings()
            }
        }
        #endif
    }

    @objc private func woke() { model.wake() }
    @objc private func sleeping() { model.willSleep() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.keepAwake(false)
        // Release AppKit's popover window before the app closes its own windows.
        popover?.close()
        popover?.delegate = nil
        popover = nil
        // A second copy exits before installing a status item. It must never
        // undo the DNS override held by the running copy.
        guard item != nil else { return .terminateNow }
        Task {
            do { try await model.stop() }
            catch {
                let alert = NSAlert(error: error)
                alert.informativeText = "HomeTunnel will retry on its next launch. You can also enable Use Tailscale DNS settings in Tailscale."
                alert.runModal()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private var lastIconState = ""

    private func updateIcon() {
        let state = model.title + (model.issue == nil ? "" : "!") + (model.awake ? " · Keep Awake" : "")
        guard lastIconState != state else { return }
        lastIconState = state
        let symbol = model.busy ? "arrow.triangle.2.circlepath" :
            (model.issue != nil ? "exclamationmark.triangle" : (model.active ? "house.fill" : "house"))
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: "HomeTunnel")
        icon?.isTemplate = true
        item.button?.image = icon
        item.button?.toolTip = "HomeTunnel · \(state)\nOption-click to toggle"
        item.button?.setAccessibilityValue(model.title)
    }

    @objc private func closeFrontWindow() {
        if popover.isShown { popover.close() }
        else if settings?.isVisible == true { settings?.performClose(nil) }
    }

    @objc private func pressed() {
        let event = NSApp.currentEvent
        if event?.modifierFlags.contains(.option) == true {
            quickSwitch()
            return
        }
        // AppKit can dismiss a transient popover and deliver that same mouse-down
        // to the status item. Ignore only the replay, even on rapid clicks.
        if let event, event.type == .leftMouseDown || event.type == .rightMouseDown,
           event.timestamp == dismissingMouseDown { return }
        if popover.isShown { popover.close() }
        else { showPanel() }
    }

    private func quickSwitch() {
        if model.canToggle || model.switching == true { model.toggle() }
        else if !popover.isShown { showPanel() }
    }

    private func showPanel() {
        guard let button = item?.button, button.window != nil, !popover.isShown else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidShow(_ notification: Notification) {
        model.setVisible(true)
        // Request keyboard focus after presentation. AppKit owns the window.
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverWillClose(_ notification: Notification) {
        let event = NSApp.currentEvent
        dismissingMouseDown = event?.type == .leftMouseDown || event?.type == .rightMouseDown
            ? event?.timestamp : nil
    }

    func popoverDidClose(_ notification: Notification) {
        model.setVisible(false)
    }

    @objc private func showSettings() {
        if popover.isShown { popover.close() }
        if settings == nil {
            let host = NSHostingView(rootView: SettingsView(model: model, preferences: model.preferences))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.contentView = host
            window.title = "HomeTunnel Settings"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settings = window
        }
        model.setVisible(true, settings: true)
        settings?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settings { model.setVisible(false, settings: true) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if settings?.isVisible == true { settings?.makeKeyAndOrderFront(nil) }
        else if !popover.isShown { showPanel() }
        return true
    }
}

#if DEBUG
extension HomeTunnel {
    // A direct performClick bypasses the transient popover's mouse-down handling.
    private func postStatusClick(right: Bool = false) {
        guard let button = item.button, let window = button.window else { return }
        let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
        let location = button.convert(center, to: nil)
        let types: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in types {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func checkPanel() {
        Task {
            try? await Task.sleep(for: .seconds(1))
            postStatusClick()
            try? await Task.sleep(for: .seconds(4))
            print("Panel:", popover.isShown, popover.contentSize, "Status:", model.title,
                  "Switch enabled:", model.canToggle, "Latency:", model.latency ?? "unknown",
                  "IP lookup:", model.ip != nil, "Icon:", item.button?.image != nil)
            // contentSize alone can include the clipped rim and arrow.
            let fits = popover.contentViewController.map { controller in
                let host = controller.view
                print("Visible content:", host.safeAreaRect, "Host bounds:", host.bounds)
                return host.window != nil && host.safeAreaRect.contains(host.bounds)
            } ?? false
            let ready = model.canToggle && popover.isShown && fits
                && popover.contentSize.width == PanelLayout.width + 2 * PanelLayout.inset
                && popover.contentSize.height > 220
            for click in 2...7 {
                postStatusClick(right: click == 5 || click == 6)
                try? await Task.sleep(for: .milliseconds(click == 2 ? 400 : 150))
                guard popover.isShown == !click.isMultiple(of: 2) else {
                    print("Unexpected popover visibility after click", click)
                    exit(1)
                }
            }
            print("Status item: seven alternating open/close clicks passed")
            guard ready else { exit(1) }
            await checkSettings()
        }
    }

    private func checkSettings() async {
        showSettings()
        try? await Task.sleep(for: .milliseconds(800))
        guard let window = settings, let host = window.contentView else { exit(1) }
        @MainActor func fitsSettings() -> Bool {
            host.layoutSubtreeIfNeeded()
            print("Settings bounds:", host.bounds.size, "required:", host.fittingSize)
            return abs(host.bounds.height - host.fittingSize.height) < 1
                && window.contentLayoutRect.size == host.bounds.size
        }
        let initial = fitsSettings()
        let height = host.bounds.height
        let oldError = model.preferences.error
        model.preferences.error = "Allow HomeTunnel under Login Items in System Settings."
        try? await Task.sleep(for: .milliseconds(350))
        let expanded = fitsSettings() && host.bounds.height > height
        model.preferences.error = oldError
        try? await Task.sleep(for: .milliseconds(350))
        let passed = window.isVisible && initial && expanded && fitsSettings()
            && host.bounds.height == height
        model.previewSetup()
        try? await Task.sleep(for: .milliseconds(350))
        let setupFits = fitsSettings() && window.screen?.visibleFrame.contains(window.frame) == true
        settings?.close()
        exit(passed && setupFits ? 0 : 1)
    }
}
#endif
