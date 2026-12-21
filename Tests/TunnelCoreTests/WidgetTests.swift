import Foundation
import Testing
@testable import HomeTunnel
@testable import TunnelCore

@Test func widgetSnapshotsExpireAndRejectInvalidData() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = WidgetSnapshot.path(home: folder)
    let now = Date()
    #expect(WidgetSnapshot.read(from: file, now: now) == nil)
    let sample = WidgetSnapshot(route: .smart, network: .tailscale, power: .display, awakeSince: now, updated: now)
    try sample.write(to: file)
    #expect(WidgetSnapshot.read(from: file, now: now) == sample)
    #expect(WidgetSnapshot.read(from: file, now: now.addingTimeInterval(-60)) == nil)
    #expect(WidgetSnapshot.read(from: file, now: now.addingTimeInterval(WidgetSnapshot.lifetime)) == nil)
    var future = sample
    future.awakeSince = now.addingTimeInterval(1)
    try future.write(to: file)
    #expect(WidgetSnapshot.read(from: file, now: now) == nil)
    try Data("partial".utf8).write(to: file)
    #expect(WidgetSnapshot.read(from: file, now: now) == nil)
}

@Test @MainActor func widgetSummarizesVerifiedRoutesWithoutPrivateIdentifiers() throws {
    let name = "widgets.\(UUID())"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let model = TunnelModel(defaults: defaults)
    #expect(model.widgetRoute == .checking)
    model.preview(active: false)
    #expect(model.widgetRoute == .off)
    model.preview(active: true, switching: false)
    #expect(model.widgetRoute == .changing)
    model.preview(active: true)
    #expect(model.widgetRoute == .full)
    model.previewSmart()
    #expect(model.widgetRoute == .otherExit)
    let now = Date()
    let initial = model.widgetSnapshot(previous: nil, now: now)
    #expect(initial.power == .display && initial.awakeSince == now)
    let next = model.widgetSnapshot(previous: initial, now: now.addingTimeInterval(120))
    #expect(next.awakeSince == initial.awakeSince)
    let json = try JSONEncoder().encode(next)
    let fields = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(Set(fields.keys) == ["route", "network", "power", "awakeSince", "updated"])
    model.preview(active: false)
    model.previewSmart()
    #expect(model.widgetRoute == .smart)
    model.previewSmart(dns: .unavailable)
    #expect(model.widgetRoute == .interrupted)
    model.previewSmart(dns: .repairing)
    #expect(model.widgetRoute == .checking)
    model.preview(active: false)
    let off = model.widgetSnapshot(previous: next, now: now.addingTimeInterval(130))
    #expect(off.power == .off && off.awakeSince == nil)
}

@Test func widgetURLsAcceptOnlyExplicitNavigation() {
    #expect(WidgetDestination(rawValue: "hometunnel://controls") == .controls)
    #expect(WidgetDestination(rawValue: "hometunnel://diagnostics") == .diagnostics)
    for text in ["hometunnel://connect", "hometunnel://controls?route=smart", "hometunnel://awake", "https://controls"] {
        #expect(WidgetDestination(rawValue: text) == nil)
    }
}
