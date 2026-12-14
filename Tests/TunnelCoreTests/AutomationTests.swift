import Foundation
import Testing
@testable import TunnelCore
@testable import HomeTunnel

@MainActor
private final class SimulatedWiFi: WiFiReading {
    var name: String?
    var accessGranted = true
    var current: String? { accessGranted ? name : nil }
    func capture(_ completion: @escaping (String?) -> Void) { completion(current) }
}

@MainActor
private struct AutomationFixture {
    let wifi = SimulatedWiFi()
    let primary: FakeProvider
    let spare = FakeProvider("nb")
    let model: TunnelModel
    let defaults: UserDefaults
    let suite = "app.hometunnel.test.\(UUID().uuidString)"

    init(active: String? = nil, online: Bool = true, backup: Bool = false) {
        primary = FakeProvider("ts", online: online, selected: active)
        defaults = UserDefaults(suiteName: suite)!
        defaults.set("ts", forKey: "node")
        if backup {
            defaults.set("nb", forKey: "netBirdExit")
            defaults.set("peer", forKey: "netBirdPeer")
            defaults.set(["nb", "peer"], forKey: "testedExit")
            defaults.set(true, forKey: "backup")
        }
        let service = Routing(tailscale: primary, netBird: spare, check: { _ in true })
        model = TunnelModel(defaults: defaults, wifi: wifi, makeRouter: { _ in service })
        model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
        model.chooseNetworks(WiFiNetworks(["Campus", "Phone"]))
        model.automate(true)
    }

    func observe(_ name: String?) async throws {
        wifi.name = name
        await model.refresh()
        await model.refresh()
        try await settle()
    }

    func settle() async throws {
        for _ in 0..<300 {
            if !model.busy { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TunnelError.message("Timed out waiting for the simulated provider.")
    }

    func finish() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        try await model.stop()
    }
}

@Test @MainActor func autoConnectChangesOnlyItsOwnRoute() async throws {
    let f = AutomationFixture()
    try await f.observe("Unlisted")
    #expect(await f.primary.changes.isEmpty)
    try await f.observe("Campus")
    #expect(f.model.active && f.model.routeVerified)
    try await f.observe("Phone")
    try await f.observe(nil)
    f.wifi.accessGranted = false
    try await f.observe("Home")
    #expect(f.model.wifiWarning != nil)
    f.wifi.accessGranted = true
    f.model.updatePath(interfaces: ["en1"], wireless: false, disconnected: false)
    try await f.observe("Home")
    #expect(await f.primary.changes == [true])
    f.model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    try await f.observe("Home")
    #expect(await f.primary.changes == [true, false])
    #expect(f.model.wifiWarning == nil)
    try await f.finish()
}

@Test @MainActor func manualSwitchAndPauseTakePrecedence() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    f.model.toggle()
    try await f.settle()
    f.model.chooseNetworks(WiFiNetworks(["Campus", "Office"]))
    try await f.observe("Campus")
    #expect(!f.model.active)
    try await f.observe("Office")
    #expect(f.model.active)
    f.model.automate(false)
    try await f.observe("Home")
    #expect(f.model.active && !f.model.automatic)
    f.model.toggle()
    try await f.settle()
    f.model.automate(true)
    f.model.toggle()
    try await f.settle()
    try await f.observe("Office")
    try await f.observe("Guest")
    #expect(f.model.active)
    #expect(await f.primary.changes == [true, false, true, false, true])
    try await f.finish()
}

@Test @MainActor func alreadyActiveExitIsNeverTakenOver() async throws {
    for exit in ["ts", "unrelated"] {
        let f = AutomationFixture(active: exit)
        try await f.observe("Campus")
        try await f.observe("Home")
        #expect(await f.primary.changes.isEmpty)
        #expect(await f.primary.active == exit)
        try await f.finish()
    }
}

@Test @MainActor func removingLastNetworkReleasesOnlyAutomaticBackup() async throws {
    let f = AutomationFixture(online: false, backup: true)
    try await f.observe("Campus")
    #expect(f.model.active && f.model.usingBackup)
    f.model.chooseNetworks(WiFiNetworks())
    try await f.observe("Campus")
    #expect(!f.model.automatic && !WiFiSettings(defaults: f.defaults).enabled)
    #expect(f.model.provider == .tailscale && !f.model.active)
    #expect(await f.spare.changes == [true, false])
    #expect(await f.primary.changes.isEmpty)
    try await f.finish()
}

@Test @MainActor func changedPathCancelsPendingAutomaticConnection() async throws {
    let f = AutomationFixture()
    await f.primary.slowWrite()
    f.wifi.name = "Campus"
    await f.model.refresh()
    await f.model.refresh()
    for _ in 0..<100 {
        if !(await f.primary.changes.isEmpty) { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    f.wifi.name = "Home"
    f.model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    try await f.settle()
    try await f.observe("Home")
    #expect(await f.primary.changes == [true, false])
    #expect(!f.model.active)
    try await f.observe("Campus")
    #expect(f.model.active)
    try await f.finish()
}

@Test @MainActor func manualOffDuringAutomaticConnectDoesNotRetry() async throws {
    let f = AutomationFixture()
    await f.primary.slowWrite()
    f.wifi.name = "Phone"
    await f.model.refresh()
    await f.model.refresh()
    #expect(f.model.switching == true)
    f.model.toggle()
    try await f.settle()
    try await f.observe("Phone")
    #expect(!f.model.active)
    #expect(await f.primary.active == nil)
    try await f.observe("Campus")
    #expect(f.model.active)
    try await f.finish()
}

@Test @MainActor func wakeRechecksWiFiWithoutOpeningMenu() async throws {
    let f = AutomationFixture()
    f.model.willSleep()
    f.wifi.name = "Campus"
    await f.model.refresh()
    #expect(await f.primary.changes.isEmpty)
    f.model.wake()
    for _ in 0..<100 {
        if f.model.active { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(f.model.active)
    #expect(await f.primary.changes == [true])
    try await f.finish()
}
