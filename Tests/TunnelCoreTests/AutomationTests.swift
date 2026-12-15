import Foundation
import Testing
@testable import TunnelCore
@testable import HomeTunnel

@MainActor
private final class SimulatedWiFi: WiFiReading {
    var name: String?
    var access: WiFiAccess = .granted
    var authorizationChanged: (() -> Void)?
    var current: String? { access == .granted ? name : nil }
    var requests = 0
    func capture(_ completion: @escaping (String?) -> Void) {
        requests += 1
        completion(current)
    }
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
    f.wifi.access = .denied
    try await f.observe("Home")
    #expect(f.model.wifiWarning != nil)
    f.wifi.access = .granted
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

@Test @MainActor func restoredLocationPermissionReevaluatesSelectedNetworkInBackground() async throws {
    let f = AutomationFixture()
    f.wifi.access = .denied
    try await f.observe("Campus")
    #expect(f.model.wifiWarning == WiFiAccess.denied.message)
    #expect(await f.primary.changes.isEmpty)

    // No open settings window, network change, or manual refresh.
    f.wifi.access = .granted
    f.wifi.authorizationChanged?()
    #expect(f.model.wifiWarning == nil)
    for _ in 0..<100 where !f.model.active { try await Task.sleep(for: .milliseconds(30)) }
    #expect(f.model.active)
    #expect(await f.primary.changes == [true])

    f.wifi.access = .denied
    f.wifi.authorizationChanged?()
    #expect(f.model.wifiWarning == WiFiAccess.denied.message)
    #expect(f.model.active)
    f.wifi.name = "Guest"
    f.wifi.access = .granted
    f.wifi.authorizationChanged?()
    for _ in 0..<100 where f.model.active { try await Task.sleep(for: .milliseconds(30)) }
    #expect(await f.primary.changes == [true, false])
    try await f.finish()
}

@Test @MainActor func permissionAndMissingWiFiAreSeparateAndPreserveManualOff() async throws {
    let f = AutomationFixture()
    f.wifi.access = .undetermined
    try await f.observe(nil)
    #expect(f.model.wifiWarning == WiFiAccess.undetermined.message)
    f.wifi.access = .granted
    f.model.refreshWiFiAccess()
    #expect(f.model.wifiWarning == WiFiAccess.granted.message)
    #expect(await f.primary.changes.isEmpty)
    try await f.observe("Campus")
    f.model.toggle()
    try await f.settle()
    f.wifi.access = .denied
    f.wifi.authorizationChanged?()
    f.wifi.access = .granted
    f.wifi.authorizationChanged?()
    try await f.observe("Campus")
    #expect(f.model.wifiWarning == nil)
    #expect(await f.primary.changes == [true, false])
    try await f.finish()
}


@Test @MainActor func savedWiFiRuleCanRequestAccessAgainAfterUpdate() async throws {
    let f = AutomationFixture()
    try await f.model.stop()
    f.wifi.access = .undetermined
    let service = Routing(tailscale: f.primary, netBird: f.spare, check: { _ in true })
    let model = TunnelModel(defaults: f.defaults, wifi: f.wifi, makeRouter: { _ in service })
    let initial = f.wifi.requests
    model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    await model.refresh()
    #expect(f.wifi.requests == initial)
    model.refreshWiFiAccess()
    model.refreshWiFiAccess()
    #expect(f.wifi.requests == initial + 1)
    #expect(await f.primary.changes.isEmpty)
    try await model.stop()
    f.defaults.removePersistentDomain(forName: f.suite)
}

@Test @MainActor func sameNetworkWakeRetriesAfterProviderRecovers() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    f.model.willSleep()
    f.model.updatePath(interfaces: [], wireless: false, disconnected: true)
    await f.primary.simulateLink(online: false, error: .inactive("Starting"))
    f.model.wake()
    await f.model.refresh()
    #expect(f.model.reconnecting)
    f.model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    try await f.observe("Campus")
    await f.primary.simulateLink(online: true)
    for _ in 0..<200 where !f.model.active { try await Task.sleep(for: .milliseconds(40)) }
    #expect(await f.primary.changes == [true, true])
    #expect(f.model.active && !f.model.reconnecting)
    try await f.finish()
}

@Test @MainActor func manualOffCancelsWakeRetryEvenWithoutWiFi() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    f.model.willSleep()
    f.model.updatePath(interfaces: [], wireless: false, disconnected: true)
    await f.primary.simulateLink(online: true)
    f.model.wake()
    await f.model.refresh()
    #expect(f.model.title == "Reconnecting…")
    f.model.toggle()
    f.model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    try await f.observe("Campus")
    #expect(!f.model.reconnecting && !f.model.active)
    #expect(await f.primary.changes == [true])
    try await f.finish()
}

@Test @MainActor func interruptedAutoConnectDoesNotResumeOnUnlistedWiFi() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    f.model.willSleep()
    await f.primary.simulateLink(online: true)
    f.model.wake()
    try await f.observe("Guest")
    #expect(!f.model.reconnecting && !f.model.active)
    #expect(await f.primary.changes == [true])
    try await f.finish()
}

@Test @MainActor func offlineOwnedExitFallsBackAfterWake() async throws {
    let f = AutomationFixture(backup: true)
    try await f.observe("Campus")
    f.model.willSleep()
    await f.primary.simulateLink(online: false, selected: "ts")
    f.model.wake()
    for _ in 0..<150 where !f.model.usingBackup { try await Task.sleep(for: .milliseconds(40)) }
    #expect(f.model.active && f.model.usingBackup && !f.model.reconnecting)
    #expect(await f.primary.changes == [true, false])
    #expect(await f.spare.changes == [true])
    try await f.finish()
}

@Test @MainActor func reviewOffWhenStatusIsMissing() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    await f.primary.simulateLink(online: true, selected: "ts", error: .message("Status unavailable"))
    await f.model.refresh()
    try #require(f.model.reconnecting && f.model.canToggle)
    f.model.toggle()
    await f.primary.simulateLink(online: true, selected: "ts")
    try await f.observe("Campus")
    #expect(!f.model.active, "Off should be reconciled with the still-active owned exit")
    try await f.finish()
}

@Test @MainActor func reviewExternalOffAfterOwnConnection() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    await f.primary.simulateLink(online:true, selected:nil)
    await f.model.refresh()
    try await Task.sleep(for:.milliseconds(2500))
    #expect(await f.primary.changes == [true], "External deselection should be respected on a steady network")
    try await f.finish()
}

@Test @MainActor func reviewRemovingAllWhileWifiUnreadable() async throws {
    let f = AutomationFixture()
    try await f.observe("Campus")
    f.wifi.access = .denied
    f.model.chooseNetworks(WiFiNetworks())
    try await f.observe(nil)
    #expect(!f.model.active,"Empty list has no possible matching network")
    try await f.finish()
}
