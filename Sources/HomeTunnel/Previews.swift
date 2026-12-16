#if DEBUG
import SwiftUI
import AppKit
import ScreenCaptureKit

/// Capture only the debug process's own sample windows. Unlike bitmap
/// caching, this includes the native glass, split view and window chrome.
@MainActor
func captureWindow(_ window: NSWindow, file: String, dark: Bool) async throws {
    guard #available(macOS 14.4, *) else { return }
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    try await Task.sleep(for: .milliseconds(650))
    let content = try await SCShareableContent.currentProcess
    guard let sample = content.windows.first(where: { $0.windowID == window.windowNumber }) else {
        throw CocoaError(.fileReadUnknown)
    }
    let filter = SCContentFilter(desktopIndependentWindow: sample)
    let config = SCStreamConfiguration()
    config.width = Int(sample.frame.width * 2)
    config.height = Int(sample.frame.height * 2)
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    let path = URL(fileURLWithPath: ".build/live-\(file).png")
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: path)
}

// Native switches take their active tint from the host window, even offscreen.
private final class PreviewWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor
func renderPreviews() {
    func snapshot<V: View>(_ view: V, _ file: String, dark: Bool) {
        let host = NSHostingView(rootView: view.environment(\.appearsActive, true))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let bounds = NSRect(origin: .zero, size: host.fittingSize)
        let window = PreviewWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = host.appearance
        window.contentView = host
        window.makeKey()
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds)!
        host.cacheDisplay(in: bounds, to: bitmap)
        let path = URL(fileURLWithPath: ".build/\(file).png")
        try! bitmap.representation(using: .png, properties: [:])!.write(to: path)
    }
    for active in [false, true] {
        let model = TunnelModel()
        model.preview(active: active)
        for dark in [false, true] {
            let frame = RoundedRectangle(cornerRadius: PanelLayout.previewRadius, style: .continuous)
            let panel = Panel(model: model, settings: {})
                .background(Color(nsColor: .windowBackgroundColor), in: frame)
                .containerShape(frame)
            snapshot(panel, "panel-\(active)-\(dark)", dark: dark)
        }
        if !active {
            model.preview(active: false, recovering: true)
            let outline = RoundedRectangle(cornerRadius: PanelLayout.previewRadius, style: .continuous)
            let recovering = Panel(model: model, settings: {})
                .background(Color(nsColor: .windowBackgroundColor), in: outline)
                .containerShape(outline)
            snapshot(recovering, "panel-recovering", dark: false)
            model.preview(active: false)
            let settings = SettingsView(model: model, preferences: model.preferences)
                .background(Color(nsColor: .windowBackgroundColor))
            snapshot(settings, "settings", dark: false)
            snapshot(settings, "settings-dark", dark: true)
            func networks(_ file: String) {
                let sheet = WiFiNetworksSheet(model: model)
                    .background(Color(nsColor: .windowBackgroundColor))
                snapshot(sheet, file, dark: false)
                snapshot(sheet, file + "-dark", dark: true)
            }
            networks("networks-empty")
            model.previewNetworks(["Campus Wi-Fi", "Studio", "Phone Hotspot"])
            networks("networks")
            model.preferences.section = .autoConnect
            snapshot(settings, "settings-selected", dark: false)
            snapshot(settings, "settings-selected-dark", dark: true)
            model.previewNetworks([String(repeating: "W", count: 32)] + (1...15).map { "Network \($0)" })
            networks("networks-long")
            model.previewSetup()
            model.preferences.section = .connection
            snapshot(settings, "settings-netbird", dark: false)
            snapshot(settings, "settings-netbird-dark", dark: true)
            snapshot(settings.font(.system(size: 18)).controlSize(.large), "settings-large", dark: false)
            model.preview(active: false)
            model.previewNetworks(["Campus"])
            model.previewSmart()
            let frame = RoundedRectangle(cornerRadius: PanelLayout.previewRadius, style: .continuous)
            let smartPanel = Panel(model: model, settings: {})
                .background(Color(nsColor: .windowBackgroundColor), in: frame)
                .containerShape(frame)
            snapshot(smartPanel, "panel-smart", dark: true)
            model.preferences.section = .diagnostics
            snapshot(settings, "settings-health", dark: false)
            snapshot(settings, "settings-health-dark", dark: true)
            model.preferences.section = .smart
            snapshot(settings, "settings-smart", dark: false)
            model.previewSmart(dns: .repairing)
            snapshot(smartPanel, "panel-dns-repair", dark: false)
            model.previewSmart(dns: .unavailable)
            snapshot(smartPanel, "panel-dns-failed", dark: true)
        }
    }
}
#endif
