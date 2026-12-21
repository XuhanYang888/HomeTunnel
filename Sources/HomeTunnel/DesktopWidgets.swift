import SwiftUI
import Combine

enum DesktopSize: String, CaseIterable {
    case off = "Off", small = "Small", medium = "Medium"
}

struct DesktopFace: View {
    let face: WidgetFace
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        WidgetContent(face: face, illustrated: contrast != .increased)
            .padding(14)
            .frame(width: face.wide ? 340 : 158, height: 158)
            .background {
                if contrast == .increased { Color(nsColor: .windowBackgroundColor) }
                else { WidgetBackdrop(face: face) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
            }
    }
}

private struct DesktopTile: View {
    @ObservedObject var publisher: WidgetPublisher
    let coffee: Bool
    let wide: Bool
    let open: (WidgetDestination) -> Void
    let remove: () -> Void

    var body: some View {
        DesktopFace(face: WidgetFace(snapshot: publisher.current, coffee: coffee, wide: wide))
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onTapGesture { open(.controls) }
            .accessibilityAction(named: "Open HomeTunnel") { open(.controls) }
            .environment(\.openURL, OpenURLAction { url in
                guard let destination = WidgetDestination(rawValue: url.absoluteString) else { return .discarded }
                open(destination)
                return .handled
            })
            .contextMenu {
                Button("Open HomeTunnel") { open(.controls) }
                Button("Remove Widget", action: remove)
            }
    }
}

// Keep these below ordinary windows. A drag must not also open the menu.
private final class DesktopPanel: NSPanel {
    private var press: NSEvent?
    private var origin = NSPoint.zero
    private var dragging = false
    var positionKey = ""

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            press = event
            origin = frame.origin
            dragging = false
            return
        case .leftMouseDragged:
            guard let press else { break }
            let cursor = convertPoint(toScreen: event.locationInWindow)
            let x = cursor.x - press.locationInWindow.x
            let y = cursor.y - press.locationInWindow.y
            if dragging || hypot(x - origin.x, y - origin.y) >= 4 {
                dragging = true
                setFrameOrigin(NSPoint(x: x, y: y))
            }
            return
        case .leftMouseUp:
            guard let down = press else { break }
            press = nil
            if dragging {
                keepVisible()
                UserDefaults.standard.set(NSStringFromPoint(frame.origin), forKey: positionKey)
                return
            }
            super.sendEvent(down)
        default: break
        }
        super.sendEvent(event)
    }

    func keepVisible() {
        guard let bounds = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
        let y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
        setFrameOrigin(NSPoint(x: x, y: y))
    }
}

@MainActor final class DesktopWidgets {
    private var panels: [Bool: DesktopPanel] = [:]
    private var observers = Set<AnyCancellable>()
    private let preferences: Preferences
    private let publisher: WidgetPublisher
    private let open: (WidgetDestination) -> Void

    init(_ preferences: Preferences, publisher: WidgetPublisher, open: @escaping (WidgetDestination) -> Void) {
        self.preferences = preferences
        self.publisher = publisher
        self.open = open
        preferences.$connectionWidget.removeDuplicates().sink { [weak self] size in
            self?.show(size, coffee: false)
        }.store(in: &observers)
        preferences.$awakeWidget.removeDuplicates().sink { [weak self] visible in
            self?.show(visible ? .small : .off, coffee: true)
        }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.panels.values.forEach { $0.keepVisible() } }
            .store(in: &observers)
    }

    private func show(_ size: DesktopSize, coffee: Bool) {
        let old = panels.removeValue(forKey: coffee)
        old?.orderOut(nil)
        guard size != .off, let screen = NSScreen.main else { return }
        let wide = size == .medium
        let bounds = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let width: CGFloat = wide ? 340 : 158
        let key = coffee ? "awakeWidgetPosition" : "connectionWidgetPosition"
        let stored = UserDefaults.standard.string(forKey: key).map(NSPointFromString)
        let origin = old?.frame.origin ?? stored ?? NSPoint(x: bounds.maxX - width, y: bounds.minY + (coffee ? 0 : 176))
        let frame = NSRect(origin: origin, size: NSSize(width: width, height: 158))
        let panel = DesktopPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.positionKey = key
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: DesktopTile(publisher: publisher, coffee: coffee,
            wide: wide, open: open, remove: { [weak self] in
                if coffee { self?.preferences.awakeWidget = false }
                else { self?.preferences.connectionWidget = .off }
            }))
        panel.keepVisible()
        panel.orderFrontRegardless()
        panels[coffee] = panel
    }
}
