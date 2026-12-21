import AppKit
import SwiftUI
import Combine
import TunnelCore

private enum StatusIcon: String, CaseIterable {
    case disconnected = "house"
    case connected = "house.fill"
    case warning = "exclamationmark.triangle"
    case switching = "arrow.triangle.2.circlepath"

    static let size = NSSize(width: 18, height: 18)

    var image: NSImage? {
        guard let symbol = NSImage(systemSymbolName: rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium, scale: .medium)) else { return nil }
        // SF Symbols have different intrinsic sizes. Keep the template canvas
        // and the button's alignment rect constant across state changes.
        let image = NSImage(size: Self.size, flipped: false) { bounds in
            let scale = min(bounds.width / symbol.size.width, bounds.height / symbol.size.height)
            let width = symbol.size.width * scale
            let height = symbol.size.height * scale
            symbol.draw(in: NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                   width: width, height: height))
            return true
        }
        image.isTemplate = true
        return image
    }
}

@main
@MainActor
final class HomeTunnel: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model = TunnelModel(resumeSmart: CommandLine.arguments.contains("--resume-smart-routing"))
    private var popover: NSPopover! = NSPopover()
    private var item: NSStatusItem!
    private let widgets = WidgetPublisher()
    private var desktop: DesktopWidgets?
    private var pendingWidget: WidgetDestination?
    private var observer: AnyCancellable?
    private var settings: NSWindow?
    private var wantsPanel = false
    private var transition = 0
    private var outsideClicks: [Any] = []

    static func main() {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--watch-smart-proxy" {
            Task.detached {
                await SmartRouting.watchProxy(args[2])
                exit(0)
            }
            dispatchMain()
        }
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
        item.button?.imageScaling = .scaleNone
        item.button?.action = #selector(pressed)
        item.button?.target = self
        item.button?.setAccessibilityLabel("HomeTunnel")
        if let cell = item.button?.cell as? NSButtonCell {
            cell.showsStateBy = cell.highlightsBy
        }
        // A transient popover can dismiss before the status button receives
        // the very same click. Only the button toggles the panel.
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        let panel = Panel(model: model, settings: { [weak self] in self?.showSettings() })
        let controller = NSHostingController(rootView: panel)
        controller.sizingOptions = [.preferredContentSize]
        // Keep the host inside AppKit's visible content rectangle. Full-size
        // content extends under the arrow and the clipped edges of the glass.
        popover.contentViewController = controller
        observer = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.updateIcon()
            self.widgets.changed(self.model)
        }
        model.preferences.shortcut.action = { [weak self] in self?.quickSwitch() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
                                                         name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping),
                                                         name: NSWorkspace.willSleepNotification, object: nil)
        // An updater can hand off an active assertion for this launch only.
        if CommandLine.arguments.contains("--resume-keep-awake") { model.keepAwake(true) }
        updateIcon()
        #if DEBUG
        if CommandLine.arguments.contains("--capture-ui") {
            model.preview(active: false)
            Task { await captureUI() }
            return
        }
        if CommandLine.arguments.contains("--check-accessibility") {
            model.preview(active: false)
            Task { await checkAccessibility() }
            return
        }
        if CommandLine.arguments.contains("--check-panel") {
            model.preview(active: false)
            checkPanel()
            return
        }
        if CommandLine.arguments.contains("--check-settings") {
            model.preview(active: false)
            Task { await checkSettings() }
            return
        }
        if CommandLine.arguments.contains("--check-switch-layout") {
            checkSwitchLayout()
            return
        }
        if CommandLine.arguments.contains("--check-awake") {
            // No provider clients or network monitor during the power test.
            Task {
                model.keepAwake(true)
                guard model.awake && model.powerError == nil else { exit(1) }
                let duration = CommandLine.arguments.contains("--idle-test") ? 140 : 3
                try? await Task.sleep(for: .seconds(duration))
                model.keepAwake(false)
                exit(!model.awake && model.powerError == nil ? 0 : 1)
            }
            return
        }
        #endif
        model.start()
        if Bundle.main.bundleIdentifier == "app.hometunnel.mac" {
            widgets.start(model)
            desktop = DesktopWidgets(model.preferences, publisher: widgets) { [weak self] in self?.openWidget($0) }
        }
        if let pendingWidget { openWidget(pendingWidget) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // URLs can come from any app. Navigation only, never a route or power change.
        guard let url = urls.first, let destination = WidgetDestination(rawValue: url.absoluteString) else { return }
        if item == nil { pendingWidget = destination }
        else { openWidget(destination) }
    }

    private func openWidget(_ destination: WidgetDestination) {
        pendingWidget = nil
        switch destination {
        case .controls: setPanelVisible(true)
        case .diagnostics:
            model.preferences.section = .diagnostics
            showSettings()
        }
    }

    @objc private func woke() { model.wake() }
    @objc private func sleeping() { model.willSleep() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        desktop = nil
        widgets.close()
        model.keepAwake(false)
        // Release AppKit's popover window before the app closes its own windows.
        stopWatchingClicks()
        transition += 1
        popover?.delegate = nil
        popover?.close()
        popover = nil
        // A second copy exits before installing a status item. It must never
        // undo the DNS override held by the running copy.
        guard item != nil else { return .terminateNow }
        Task {
            do { try await model.stop() }
            catch {
                let alert = NSAlert(error: error)
                alert.informativeText = "HomeTunnel will retry on its next launch. Check Wi-Fi proxy settings and your Tailscale DNS preference."
                alert.runModal()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private var lastSymbol: StatusIcon?

    private func updateIcon() {
        let message = model.issue ?? model.automationWarning
        let warning = message != nil || model.powerError != nil
        let showProgress = !warning && (model.busy || model.reconnecting || model.checkingHomeDNS) && !wantsPanel && popover?.isShown != true
        let symbol: StatusIcon = showProgress ? .switching :
            (warning ? .warning : (model.active && !model.mayGoDirect ? .connected : .disconnected))
        if symbol != lastSymbol {
            lastSymbol = symbol
            item.button?.image = symbol.image
        }
        let state = [model.title, message, model.mayGoDirect ? "Traffic may go direct" : nil,
                     model.powerError ?? (model.awake ? "Keep Awake is on" : nil)].compactMap { $0 }.joined(separator: " · ")
        let tip = "HomeTunnel · \(state)\nOption-click to toggle"
        guard item.button?.toolTip != tip else { return }
        item.button?.toolTip = tip
        item.button?.setAccessibilityValue(state)
    }

    @objc private func closeFrontWindow() {
        if wantsPanel { setPanelVisible(false) }
        else if settings?.isVisible == true { settings?.performClose(nil) }
    }

    @objc private func pressed() {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            item.button?.state = wantsPanel ? .on : .off
            quickSwitch()
            return
        }
        setPanelVisible(!wantsPanel)
    }

    private func quickSwitch() {
        if model.canToggle || model.switching == true { model.toggle() }
        else { setPanelVisible(true) }
    }

    private var reduceMotion: Bool {
        #if DEBUG
        if CommandLine.arguments.contains("--reduce-motion") { return true }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func setPanelVisible(_ visible: Bool) {
        guard let popover, let button = item?.button, wantsPanel != visible else { return }
        guard !visible || button.window != nil else { return }
        wantsPanel = visible
        button.state = visible ? .on : .off
        if !reduceMotion, !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            // Ease the native selection highlight into its new state without
            // moving the status item or changing the house's connection symbol.
            let release = CABasicAnimation(keyPath: "opacity")
            release.fromValue = 0.8
            release.toValue = 1
            release.duration = 0.14
            release.timingFunction = CAMediaTimingFunction(name: .easeOut)
            button.layer?.add(release, forKey: "HomeTunnel.press")
        }
        if visible && !popover.isShown {
            updateIcon()
            watchOutsideClicks()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else {
            fadePanel(in: visible)
        }
    }

    // Animate the whole window so the chevron, material and content stay
    // together. The same window can reverse direction until dismissal finishes.
    private func fadePanel(in opening: Bool) {
        transition += 1
        let current = transition
        guard let window = popover.contentViewController?.view.window, !reduceMotion else {
            if opening { popover.contentViewController?.view.window?.alphaValue = 1 }
            else { popover.close() }
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = opening ? 0.15 : 0.11
            context.timingFunction = CAMediaTimingFunction(name: opening ? .easeOut : .easeIn)
            window.animator().alphaValue = opening ? 1 : 0
        } completionHandler: { [weak self] in
            guard !opening else { return }
            Task { @MainActor in
                guard let self, self.transition == current, !self.wantsPanel else { return }
                self.popover?.close()
            }
        }
    }

    private func watchOutsideClicks() {
        guard outsideClicks.isEmpty else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // Handle Escape even before SwiftUI has a focused control. An outside
        // click still goes to its destination, including another app's menu.
        let local = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53, self.wantsPanel else { return event }
                self.setPanelVisible(false)
                return nil
            }
            guard let window = event.window, window !== self.item.button?.window,
                  window !== self.popover?.contentViewController?.view.window else { return event }
            self.setPanelVisible(false)
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            guard let self, let button = self.item.button, let window = button.window else { return }
            // A menu bar hosted by another process may forward the press.
            let icon = window.convertToScreen(button.convert(button.bounds, to: nil))
            if !icon.contains(NSEvent.mouseLocation) { self.setPanelVisible(false) }
        }
        outsideClicks = [local, global].compactMap { $0 }
    }

    private func stopWatchingClicks() {
        outsideClicks.forEach { NSEvent.removeMonitor($0) }
        outsideClicks.removeAll()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshWiFiAccess()
    }

    func applicationDidResignActive(_ notification: Notification) {
        // AppKit can suspend an inactive window's animation. Never depend on
        // a pending fade completion to dismiss after switching apps.
        if popover?.isShown == true { popover.close() }
    }

    func popoverDidShow(_ notification: Notification) {
        guard wantsPanel else { popover.close(); return }
        let window = popover.contentViewController?.view.window
        let animated = !reduceMotion
        window?.alphaValue = animated ? 0 : 1
        model.setVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKey()
        // On first presentation AppKit still has to finish window setup.
        // Starting the animation inside show() can skip its first frames.
        guard animated else { return }
        let current = transition
        DispatchQueue.main.async { [weak self] in
            guard let self, self.transition == current, self.wantsPanel else { return }
            self.fadePanel(in: true)
        }
    }

    func popoverWillClose(_ notification: Notification) {
        transition += 1
        wantsPanel = false
        item.button?.state = .off
        stopWatchingClicks()
    }

    func popoverDidClose(_ notification: Notification) {
        updateIcon()
        model.setVisible(false)
    }

    @objc private func showSettings() {
        setPanelVisible(false)
        if settings == nil {
            let size = SettingsView.size
            let limit = min(size.height, max(260, (NSScreen.main?.visibleFrame.height ?? 900) - 60))
            let view = SettingsView(model: model, preferences: model.preferences, heightLimit: limit)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: limit),
                                  styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.toolbarStyle = .unified
            window.titlebarAppearsTransparent = true
            window.contentViewController = NSHostingController(rootView: view)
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
        if notification.object as? NSWindow === settings {
            model.setVisible(false, settings: true)
            // Discard the transient hostname and results when Settings closes.
            settings = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if settings?.isVisible == true { settings?.makeKeyAndOrderFront(nil) }
        else { setPanelVisible(true) }
        return true
    }
}

#if DEBUG
extension HomeTunnel {
    private func captureUI() async {
        do {
            try await Task.sleep(for: .milliseconds(400))
            setPanelVisible(true)
            for (file, active, smart) in [("direct", false, false), ("full", true, false), ("smart", false, true)] {
                model.preview(active: active)
                if smart { model.previewSmart() }
                let window = popover.contentViewController!.view.window!
                try await captureWindow(window, file: file, dark: active || smart)
            }
            showSettings()
            for section in SettingsSection.allCases {
                model.preferences.section = section
                try await captureWindow(settings!, file: section.rawValue, dark: false)
            }
            try await captureWindow(settings!, file: "health-dark", dark: true)
            exit(0)
        } catch {
            print("Capture failed", error)
            exit(1)
        }
    }

    private func checkAccessibility() async {
        // SwiftUI and AppKit vend different element types. Walk the
        // public accessibility selectors in this test process only.
        func controls(_ element: AnyObject, depth: Int = 0) -> [String: [AnyObject]] {
            guard depth < 16 else { return [:] }
            var result = [String: [AnyObject]]()
            let label = element.accessibilityLabel?() ?? nil
            let title = element.accessibilityTitle?() ?? nil
            if let name = [label, title].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                result[name] = [element]
            }
            for child in element.accessibilityChildren?() ?? [] {
                result.merge(controls(child as AnyObject, depth: depth + 1), uniquingKeysWith: +)
            }
            return result
        }

        func verify(_ view: NSView, _ names: [String]) {
            let tree = controls(view)
            for name in names where tree[name]?.count != 1 {
                print("Missing or duplicate accessibility control:", name)
                exit(1)
            }
        }

        func command(_ key: String, code: UInt16, window: NSWindow) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
            else { exit(1) }
            NSApp.postEvent(event, atStart: false)
        }

        try? await Task.sleep(for: .milliseconds(450))
        setPanelVisible(true)
        try? await Task.sleep(for: .milliseconds(500))
        guard let panel = popover.contentViewController?.view, let window = panel.window else { exit(1) }
        verify(panel, ["Off", "Full", "Smart", "Diagnostics…", "Copy public IP", "Keep Awake", "Settings…", "Quit"])
        for enabled in [true, false] {
            guard let toggle = controls(panel)["Keep Awake"]?.first,
                  toggle.accessibilityPerformPress?() == true else { print("Keep Awake action failed"); exit(1) }
            try? await Task.sleep(for: .milliseconds(300))
            guard model.awake == enabled, model.powerError == nil else { print("Keep Awake state failed"); exit(1) }
        }
        print("Keep Awake switch passed")
        model.previewSmart()
        try? await Task.sleep(for: .milliseconds(250))
        verify(panel, ["Off", "Full", "Smart", "TLS replies via home", "Keep Awake", "Settings…", "Quit"])
        model.preview(active: false)
        try? await Task.sleep(for: .milliseconds(250))
        command(",", code: 43, window: window)
        try? await Task.sleep(for: .milliseconds(650))
        guard let settings, settings.isKeyWindow, let form = settings.contentView, !popover.isShown else {
            print("Settings shortcut failed")
            exit(1)
        }
        verify(form, ["Keep Awake", "Launch at login", "Show public IP address",
                      "Toggle home routing with Control Option H"])
        model.preferences.section = .connection
        try? await Task.sleep(for: .milliseconds(350))
        verify(form, ["Routing", "Provider", "Home device"])
        model.previewSmart(dns: .repairing)
        model.preferences.section = .smart
        try? await Task.sleep(for: .milliseconds(350))
        verify(form, ["Home Mac SSH username", "Automatically repair home DNS"])
        model.preferences.section = .widgets
        try? await Task.sleep(for: .milliseconds(350))
        verify(form, ["Connection widget", "Keep Awake widget"])
        model.preferences.section = .diagnostics
        try? await Task.sleep(for: .milliseconds(350))
        verify(form, ["Repair History…", "Website hostname", "Test"])
        guard controls(form)["Repair History…"]?.first?.accessibilityPerformPress?() == true else { exit(1) }
        try? await Task.sleep(for: .milliseconds(500))
        guard let history = settings.attachedSheet?.contentView,
              controls(history)["Done"]?.first?.accessibilityPerformPress?() == true else { exit(1) }
        try? await Task.sleep(for: .milliseconds(500))
        model.preview(active: false)
        model.preferences.section = .autoConnect
        try? await Task.sleep(for: .milliseconds(350))
        verify(form, ["Connect on selected Wi-Fi networks", "Choose Networks…"])
        guard let choose = controls(form)["Choose Networks…"]?.first,
              choose.accessibilityPerformPress?() == true else { print("Choose Networks action failed"); exit(1) }
        try? await Task.sleep(for: .milliseconds(500))
        guard let sheet = settings.attachedSheet, let editor = sheet.contentView else { exit(1) }
        verify(editor, ["Wi-Fi network name", "Add Current Network", "Cancel", "Save"])
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53) else { exit(1) }
        NSApp.postEvent(escape, atStart: false)
        try? await Task.sleep(for: .milliseconds(500))
        guard settings.attachedSheet == nil else { print("Sheet Escape failed"); exit(1) }
        print("Accessibility labels, Wi-Fi editor action and Escape passed")
        command("w", code: 13, window: settings)
        try? await Task.sleep(for: .milliseconds(450))
        guard !settings.isVisible else { print("Close shortcut failed"); exit(1) }
        print("Settings and Close shortcuts passed")
        exit(0)
    }

    private func checkSwitchLayout() {
        Task {
            model.preview(active: false)
            try? await Task.sleep(for: .milliseconds(500))
            setPanelVisible(true)
            try? await Task.sleep(for: .milliseconds(500))
            guard let host = popover.contentViewController?.view, let window = host.window else { exit(1) }
            let initial = window.frame
            let content = host.frame
            guard let button = item.button, let bar = button.window else { exit(1) }
            let anchor = bar.convertToScreen(button.convert(button.bounds, to: nil))
            for icon in StatusIcon.allCases {
                button.image = icon.image
                try? await Task.sleep(for: .milliseconds(180))
                guard button.image?.size == StatusIcon.size, button.image?.isTemplate == true,
                      bar.convertToScreen(button.convert(button.bounds, to: nil)) == anchor,
                      window.frame == initial else {
                    print("Status item moved for", icon.rawValue)
                    exit(1)
                }
                print(icon.rawValue, "stable:", anchor)
            }
            lastSymbol = nil
            updateIcon()
            let states: [(Bool, Bool?, Bool)] = [
                (false, true, false), (true, nil, false), (false, nil, true),
                (true, nil, false), (true, false, false), (false, nil, false)
            ]
            for (active, switching, recovering) in states {
                model.preview(active: active, switching: switching, recovering: recovering)
                // Catch movement during the transition, even if the final
                // frame returns to its original position.
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard popover.isShown, host.window === window, window.frame == initial,
                          host.frame == content else {
                        print(model.title, "expected:", initial, content, "actual:", window.frame, host.frame)
                        exit(1)
                    }
                }
                print(model.title, "stable:", window.frame, host.frame)
            }
            // The warning adds a row. Only its bottom edge may move.
            setPanelVisible(false)
            try? await Task.sleep(for: .milliseconds(300))
            model.preview(active: false, warning: true)
            try? await Task.sleep(for: .milliseconds(200))
            guard lastSymbol == .warning else { exit(1) }
            postStatusClick()
            try? await Task.sleep(for: .milliseconds(350))
            for warning in [true, false, true] {
                model.preview(active: false, warning: warning)
                try? await Task.sleep(for: .milliseconds(350))
                guard let frame = host.window?.frame, popover.isShown,
                      lastSymbol == (warning ? .warning : .disconnected),
                      let value = button.accessibilityValue() as? String, value.contains(model.title),
                      model.issue.map({ value.contains($0) }) ?? !warning,
                      frame.midX == initial.midX, frame.maxY == initial.maxY,
                      bar.convertToScreen(button.convert(button.bounds, to: nil)) == anchor else {
                    print("Warning shifted popover:", initial, host.window?.frame as Any)
                    exit(1)
                }
            }
            print("Warning open and recovery anchor stable")
            exit(0)
        }
    }

    // Exercise button tracking and local event monitors with real down/up pairs.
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
            let previousApp = NSWorkspace.shared.frontmostApplication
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
            print("Reduce Motion:", reduceMotion, "Status button layer:", item.button?.layer != nil)
            for click in 2...7 {
                postStatusClick(right: click == 5 || click == 6)
                try? await Task.sleep(for: .milliseconds(300))
                checkVisibility(!click.isMultiple(of: 2), "click \(click)")
            }
            // Start open. Reverse a close, then alternate bursts ending both
            // open and closed. A stale completion must never close a reopen.
            var expected = true
            for count in [2, 3, 2, 5, 7, 3] {
                for index in 0..<count {
                    postStatusClick(right: index % 3 == 2)
                    expected.toggle()
                    try? await Task.sleep(for: .milliseconds(35))
                }
                try? await Task.sleep(for: .milliseconds(300))
                checkVisibility(expected, "burst of \(count)")
            }
            guard let window = popover.contentViewController?.view.window,
                  let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                      isARepeat: false, keyCode: 53) else { exit(1) }
            NSApp.postEvent(escape, atStart: false)
            try? await Task.sleep(for: .milliseconds(300))
            checkVisibility(false, "Escape")
            postStatusClick()
            try? await Task.sleep(for: .milliseconds(300))
            checkVisibility(true, "reopen after Escape")
            print("Status item: alternating clicks, rapid reversals and Escape passed")
            guard ready else { exit(1) }
            await checkSettings(returningTo: previousApp)
        }
    }

    private func checkVisibility(_ visible: Bool, _ step: String) {
        let window = popover.contentViewController?.view.window
        guard wantsPanel == visible, popover.isShown == visible,
              item.button?.state == (visible ? .on : .off),
              outsideClicks.isEmpty == !visible,
              !visible || (window?.isVisible == true && window?.alphaValue == 1) else {
            print("Unexpected panel state after", step, "requested:", wantsPanel, "shown:", popover.isShown,
                  "button:", item.button?.state.rawValue as Any, "alpha:", window?.alphaValue as Any)
            exit(1)
        }
    }

    private func checkSettings(returningTo previousApp: NSRunningApplication? = nil) async {
        showSettings()
        try? await Task.sleep(for: .milliseconds(800))
        guard let window = settings, let host = window.contentView else { exit(1) }
        if CommandLine.arguments.contains("--check-panel") {
            checkVisibility(false, "Settings")
            postStatusClick()
            try? await Task.sleep(for: .milliseconds(350))
            checkVisibility(true, "open over Settings")
            // Click blank padding in another HomeTunnel window.
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                guard let click = NSEvent.mouseEvent(with: type, location: NSPoint(x: 5, y: 5),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: 1) else { exit(1) }
                NSApp.postEvent(click, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(350))
            checkVisibility(false, "outside click")
            postStatusClick()
            try? await Task.sleep(for: .milliseconds(300))
            checkVisibility(true, "before deactivation")
            if let previousApp, previousApp != .current, !previousApp.isTerminated {
                NSApp.yieldActivation(to: previousApp)
                previousApp.activate()
                // Activation is asynchronous. Distinguish a refused handoff
                // from a panel that remains open after deactivation.
                for _ in 0..<40 {
                    if !NSApp.isActive && previousApp.isActive { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard !NSApp.isActive, previousApp.isActive else {
                    print("macOS did not transfer focus to the previous app")
                    exit(1)
                }
                checkVisibility(false, "return to previous app")
            } else {
                applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
                checkVisibility(false, "resign active callback")
            }
            print("Status item: Settings, outside dismissal and deactivation passed")
        }
        let frame = window.frame
        let size = host.bounds.size
        // Full-size content includes the system toolbar above the SwiftUI pane.
        var passed = window.isVisible && size.width == SettingsView.size.width
            && size.height >= SettingsView.size.height && size.height <= SettingsView.size.height + 60
        for section in SettingsSection.allCases {
            model.preferences.section = section
            try? await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            print("Settings", section.rawValue, host.bounds.size, "required:", host.fittingSize)
            func overflows(_ view: NSView) -> Bool {
                if let scroll = view as? NSScrollView, let document = scroll.documentView,
                   scroll.frame.width > 300, document.frame.height > scroll.contentSize.height + 1 {
                    return true
                }
                return view.subviews.contains { overflows($0) }
            }
            if overflows(host) { print("Unexpected Settings scroll", section.rawValue); passed = false }
            passed = passed && host.bounds.size == size && frame == window.frame
                && host.fittingSize == size
        }
        model.preferences.section = .connection
        model.previewSetup()
        try? await Task.sleep(for: .milliseconds(350))
        let setupFits = host.bounds.size == size && window.screen?.visibleFrame.contains(window.frame) == true
        let compact = NSHostingView(rootView:
            SettingsView(model: model, preferences: model.preferences, heightLimit: 360)
                .environment(\.controlSize, .large)
                .font(.system(size: 18))
                .environment(\.dynamicTypeSize, .accessibility3))
        let compactSize = compact.fittingSize
        print("Constrained Settings size:", compactSize)
        let compactFits = compactSize.height == 360 && compactSize.width == host.bounds.width
        settings?.close()
        exit(passed && setupFits && compactFits ? 0 : 1)
    }
}
#endif
