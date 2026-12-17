import Foundation
import Testing

@testable import HomeTunnel
@testable import TunnelCore

private actor ReviewProvider: RoutingClient {
    var active = false
    var writes = [Bool]()
    var failOff = false
    var failOn = false
    var mismatchOnSelect = false
    func refuseGateway() { mismatchOnSelect = true }
    var failedIdentity = false
    var replacement = false
    func replaceExit() { replacement = true }
    var reads = 0
    func refuseOff() { failOff = true }
    func loseReply() { failOn = true }
    func mismatch() { failedIdentity = true }
    func status() throws -> Status {
        reads += 1
        return Status(
            nodes: [Node(id: "ts", name: "Test", address: "100.64.0.2", online: !failedIdentity, available: true)],
            activeID: replacement ? "other" : (active ? "ts" : nil), localAddress: "100.64.0.1",
            defaultDNS: .ready, gateway: failedIdentity ? .multiple : .matched)
    }
    func set(_ enabled: Bool, id: String) async throws -> Status {
        writes.append(enabled)
        if !enabled && failOff {
            failOff = false
            throw TunnelError.message("Temporary failure")
        }
        active = enabled
        if enabled && mismatchOnSelect { throw TunnelError.gatewayMismatch }
        if enabled && failOn { throw TunnelError.message("Provider timed out after committing change") }
        return try status()
    }
}

private actor ReviewSmart: SmartRoutingService {
    var denyAccess = false
    func lockKey() { denyAccess = true }
    func checkAccess(address: String, user: String, alias: String?) throws {
        if denyAccess { throw TunnelError.message("SSH login failed") }
    }
    var homeDNS = HomeDNS.ready
    var lastRepair: DNSRepairReport?
    func repaired(_ outcome: DNSRepairReport.Outcome) {
        lastRepair = DNSRepairReport(outcome: outcome)
    }
    var isUp = false
    var stale = false
    var failures = 0
    var count = 0
    func loseLease() { stale = true }
    func failCleanup() {
        failures = 2
        isUp = false
    }
    func start(destination: SmartDestination, user: String) {
        isUp = true
        count += 1
    }
    func stop() throws {
        if failures > 0 {
            failures -= 1
            throw TunnelError.message("Temporary proxy restore failure")
        }
        isUp = false
    }
    func recover() throws { if stale { throw TunnelError.message("Missing Wi-Fi service") } }
    func countIfHealthy() -> Int? { isUp ? 1 : nil }
    func clearCache() {}
}

@MainActor private final class ReviewNetwork: WiFiReading {
    var current: String? = "Selected"
    var access: WiFiAccess = .granted
    var authorizationChanged: (() -> Void)?
    func capture(_ cb: @escaping (String?) -> Void) { cb(current) }
}

@MainActor private struct ReviewFixture {
    let p = ReviewProvider()
    let smart = ReviewSmart()
    let network = ReviewNetwork()
    let defaults: UserDefaults
    let suite = "Review.\(UUID())"
    let model: TunnelModel
    init(mode: RoutingMode = .full, provider: Provider = .tailscale, automatic: Bool = true, resume: Bool = false)
    {
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(mode.rawValue, forKey: "routingMode")
        defaults.set(provider.rawValue, forKey: "provider")
        defaults.set("ts", forKey: "node")
        defaults.set("ts", forKey: "netBirdExit")
        defaults.set("peer", forKey: "netBirdPeer")
        defaults.set(["ts", "peer"], forKey: "testedExit")
        WiFiSettings(networks: WiFiNetworks(["Selected"]), enabled: automatic).save(to: defaults)
        let other = FakeProvider("backup")
        let r =
            provider == .tailscale
            ? Routing(tailscale: p, netBird: other, check: { _ in true })
            : Routing(tailscale: other, netBird: p, check: { _ in true })
        model = TunnelModel(
            defaults: defaults, wifi: network, smart: smart, resumeSmart: resume, makeRouter: { _ in r })
    }
    func observe() async throws {
        model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
        await model.refresh()
        await model.refresh()
        for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    }
    func end() async {
        try? await model.stop()
        defaults.removePersistentDomain(forName: suite)
    }
}

@Test @MainActor func reviewFailedReleaseOnUnlistedNetwork() async throws {
    let f = ReviewFixture()
    try await f.observe()
    try #require(f.model.active)
    await f.p.refuseOff()
    f.network.current = "Guest"
    try await f.observe()
    for _ in 0..<5 { await f.model.refresh() }
    f.model.retry()
    try await Task.sleep(for: .milliseconds(2400))
    #expect(await f.p.writes == [true, false, false], "Expected a second release attempt")
    #expect(!f.model.active)
    await f.end()
}

@Test @MainActor func reviewMissingProxyServiceBlocksFull() async throws {
    let f = ReviewFixture(automatic: false)
    await f.smart.loseLease()
    await f.model.refresh()
    #expect(await f.p.reads > 0, "Full mode should retain ability to show actual provider state")
    await f.end()
}

@Test @MainActor func reviewSmartCleanupRecovers() async throws {
    let f = ReviewFixture(mode: .smart)
    try await f.observe()
    try #require(f.model.active)
    await f.smart.failCleanup()
    await f.model.refresh()
    try await Task.sleep(for: .milliseconds(2700))
    #expect(await f.smart.count == 2, "Transient restore failure should not stall automatic recovery")
    #expect(f.model.routeVerified)
    await f.end()
}

@Test @MainActor func reviewResumeBeforeWiFiPermission() async throws {
    let f = ReviewFixture(mode: .smart, resume: true)
    f.network.access = .undetermined
    try await f.observe()
    try await Task.sleep(for: .milliseconds(250))
    #expect(!f.model.active)
    #expect(await f.smart.count == 0)
    f.network.access = .granted
    f.network.current = "Guest"
    try await f.observe()
    try await Task.sleep(for: .milliseconds(300))
    #expect(!f.model.active, "An automatic session should not be converted to a permanent manual session")
    await f.end()
}

@Test func reviewMutationThenFailure() async throws {
    let p = ReviewProvider()
    let service = Routing(tailscale: p, netBird: FakeProvider("other"), check: { _ in true })
    await p.loseReply()
    await #expect(throws: TunnelError.self) { try await service.connect(.tailscale, id: "ts") }
    #expect(await !p.active, "Uncertain change should be reconciled on reported failure")
}

@Test @MainActor func reviewNetBirdIdentityMismatch() async throws {
    let f = ReviewFixture(provider: .netBird)
    try await f.observe()
    try #require(f.model.active)
    await f.p.mismatch()
    await f.model.refresh()
    try await Task.sleep(for: .milliseconds(2600))
    #expect(await !f.p.active, "Owned exit whose carrier is no longer verified is still selected")
    await f.end()
}

@Test @MainActor func pendingOffNeverReleasesAReplacement() async throws {
    let f = ReviewFixture()
    try await f.observe()
    await f.p.refuseOff()
    f.model.toggle()
    try await f.observe()
    try #require(f.model.disconnectPending)
    await f.p.replaceExit()
    await f.model.refresh()
    f.model.retry()
    try await f.observe()
    #expect(!f.model.disconnectPending)
    #expect(f.model.otherNode)
    #expect(await f.p.writes == [true, false])
    await f.end()
}

@Test @MainActor func rejoiningSelectedWiFiCancelsFailedRelease() async throws {
    let f = ReviewFixture()
    try await f.observe()
    await f.p.refuseOff()
    f.network.current = "Guest"
    try await f.observe()
    try #require(f.model.disconnectPending)
    f.network.current = "Selected"
    try await f.observe()
    f.model.retry()
    try await f.observe()
    #expect(f.model.active && !f.model.disconnectPending)
    #expect(await f.p.writes == [true, false])
    f.network.current = "Guest"
    try await f.observe()
    #expect(!f.model.active)
    await f.end()
}

@Test func commandLimitsOutputAndInheritedPipeLifetime() async throws {
    let normal = Process()
    normal.executableURL = URL(fileURLWithPath: "/bin/echo")
    normal.arguments = ["ok"]
    let reply = try await CommandOutput.read(normal, failure: "Command failed")
    #expect(reply == Data("ok\n".utf8))

    let oversized = Process()
    oversized.executableURL = URL(fileURLWithPath: "/bin/echo")
    oversized.arguments = ["oversized"]
    await #expect(throws: TunnelError.self) {
        try await CommandOutput.read(oversized, failure: "Too large", limit: 4)
    }

    let inherited = Process()
    inherited.executableURL = URL(fileURLWithPath: "/bin/sh")
    inherited.arguments = ["-c", "/bin/sleep 2 & exit 0"]
    await #expect(throws: TunnelError.self) {
        try await CommandOutput.read(inherited, failure: "Timed out", timeout: .milliseconds(200))
    }
}

@Test @MainActor func ipLookupRequiresOptInAndStopsWhenDisabled() async throws {
    actor Meter {
        var calls = 0
        func read() -> String {
            calls += 1
            return "192.0.2.1"
        }
    }
    let meter = Meter()
    let suite = "IPTests.\(UUID())"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let service = Routing(tailscale: FakeProvider("ts", online: false), netBird: FakeProvider("nb"), check: { _ in true })
    let model = TunnelModel(
        defaults: preferences, smart: ReviewSmart(),
        readPublicIP: { await meter.read() }, makeRouter: { _ in service })
    model.setVisible(true)
    await model.refresh()
    #expect(!model.showIP)
    #expect(await meter.calls == 0)
    model.showIP = true
    for _ in 0..<100 where model.ip == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.ip == "192.0.2.1")
    model.showIP = false
    await model.refresh()
    #expect(model.ip == nil)
    #expect(await meter.calls == 1)
    try await model.stop()
}

@Test @MainActor func splitIPv6WarnsWithoutCyclingTheIPv4Exit() async throws {
    let suite = "SplitRoute.\(UUID())"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    preferences.set("ts", forKey: "node")
    let primary = FakeProvider("ts", selected: "ts")
    let service = Routing(tailscale: primary, netBird: FakeProvider("nb"),
                          ipv6OutsideTunnel: { true }, check: { _ in true })
    let model = TunnelModel(defaults: preferences, smart: ReviewSmart(), makeRouter: { _ in service })
    await model.refresh()
    #expect(model.active && model.interrupted && model.routeVerified)
    #expect(model.issue?.contains("IPv6") == true)
    #expect(await primary.changes.isEmpty)
    try await model.stop()
}

@Test func changedProfilePreventsAnExitRelease() async throws {
    let current = FakeProvider("ts", selected: "ts")
    let service = Routing(tailscale: current, netBird: FakeProvider("nb"), check: { _ in true })
    await #expect(throws: TunnelError.self) {
        try await service.disconnect(.tailscale, id: "ts", profile: "previous")
    }
    #expect(await current.changes.isEmpty)
}

@Test func lostOffReplyIsReconciled() async throws {
    actor LostReply: RoutingClient {
        var active = true
        func status() -> Status {
            Status(nodes: [], activeID: active ? "ts" : nil, localAddress: "100.64.0.1")
        }
        func set(_ enabled: Bool, id: String) async throws -> Status {
            active = enabled
            throw TunnelError.message("Reply lost")
        }
    }
    let service = Routing(tailscale: LostReply(), netBird: FakeProvider("nb"), check: { _ in true })
    let result = try await service.disconnect(.tailscale, id: "ts")
    #expect(result.activeID == nil)
}

@Test @MainActor func initialGatewayMismatchRollsBackAndStopsAutomation() async throws {
    let f = ReviewFixture(provider: .netBird)
    await f.p.refuseGateway()
    try await f.observe()
    try await f.observe()
    #expect(!f.model.reconnecting && !f.model.active)
    #expect(f.model.gatewayAlert != nil && !f.model.backupReady)
    #expect(await f.p.writes == [true, false])
    await f.end()
}

@Test @MainActor func proxyRecoveryFailureStillAllowsFullTunnelOff() async throws {
    let f = ReviewFixture()
    try await f.observe()
    try #require(f.model.active)
    await f.smart.loseLease()
    await f.model.refresh()
    #expect(f.model.proxyError != nil && f.model.canToggle)
    f.model.toggle()
    try await f.observe()
    #expect(await f.p.writes == [true, false])
    #expect(!f.model.active && !f.model.canToggle)
    await f.end()
}

@Test func relayGreetingAcceptsEveryFragmentationAndRejectsUnexpectedOutput() throws {
    let bytes = Data("ready\n".utf8)
    for mask in 0..<(1 << (bytes.count - 1)) {
        var decoder = HomeRelay.Greeting()
        var start = 0
        for end in 1...bytes.count where end == bytes.count || mask & (1 << (end - 1)) != 0 {
            let ready = try decoder.receive(bytes[start..<end])
            #expect(ready == (end == bytes.count))
            start = end
        }
    }
    for suffix in ["", "dy\nextra", "private text", "dy\r\n"] {
        var decoder = HomeRelay.Greeting()
        let early = try decoder.receive(Data("rea".utf8))
        #expect(!early)
        #expect(throws: TunnelError.self) { try decoder.receive(Data(suffix.utf8)) }
    }
}

@Test func providerSymlinksAreCheckedAtTheirTarget() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bin = root.appendingPathComponent("bin")
    let cellar = root.appendingPathComponent("Cellar/netbird/1.0/bin")
    try files.createDirectory(at: cellar, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    try files.createDirectory(at: bin, withIntermediateDirectories: true)
    let target = cellar.appendingPathComponent("netbird")
    let link = bin.appendingPathComponent("netbird")
    try Data().write(to: target)
    try files.createSymbolicLink(at: link, withDestinationURL: target)
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    #expect(try CommandOutput.checkedExecutable(link) == target.resolvingSymlinksInPath())
    for mode in [0o775, 0o757, 0o644] {
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
        #expect(throws: TunnelError.self) { try CommandOutput.checkedExecutable(link) }
    }
    try files.removeItem(at: target)
    #expect(throws: TunnelError.self) { try CommandOutput.checkedExecutable(link) }
}

@Test @MainActor func menuSwitchesModesAndRemembersLastChoiceAcrossOff() async throws {
    let f = ReviewFixture(automatic: false)
    try await f.observe()
    #expect(f.model.menuRoute == .off)
    f.model.selectRoute(.smart)
    try await f.observe()
    #expect(f.model.menuRoute == .smart && f.model.active)
    #expect(await f.p.writes.isEmpty)
    f.model.selectRoute(.smart)
    #expect(!f.model.busy)
    f.model.selectRoute(.full)
    #expect(f.model.menuRoute == .full && f.model.busy)
    try await f.observe()
    #expect(f.model.active && f.model.routeVerified && f.model.mode == .full)
    #expect(await !f.smart.isUp)
    f.model.selectRoute(.smart)
    try await f.observe()
    #expect(await f.smart.count == 2)
    #expect(await f.p.writes == [true, false])
    #expect(f.model.menuRoute == .smart && f.model.routeVerified)
    f.model.selectRoute(.off)
    try await f.observe()
    #expect(f.model.menuRoute == .off && !f.model.active)
    #expect(f.defaults.string(forKey: "routingMode") == RoutingMode.smart.rawValue)
    f.model.toggle()
    try await f.observe()
    #expect(f.model.menuRoute == .smart && f.model.active)
    await f.end()
}

@Test @MainActor func rejectedSmartLoginKeepsFullAndClearsPendingRelease() async throws {
    let f = ReviewFixture()
    try await f.observe()
    try #require(f.model.active)
    await f.smart.lockKey()
    f.model.selectRoute(.smart)
    try await f.observe()
    try await f.observe()
    #expect(f.model.menuRoute == .full && f.model.active && f.model.routeVerified)
    #expect(!f.model.disconnectPending && f.model.issue == "SSH login failed")
    #expect(await f.p.writes == [true])
    #expect(await f.smart.count == 0)
    f.model.selectRoute(.off)
    try await f.observe()
    #expect(await f.p.writes == [true, false])
    await f.end()
}

@Test @MainActor func choosingOffDuringHandoffCancelsOnlyTheDestination() async throws {
    let f = ReviewFixture()
    try await f.observe()
    try #require(f.model.active)
    f.model.selectRoute(.smart)
    #expect(f.model.menuRoute == .smart && f.model.canSelectRoute(.off))
    f.model.selectRoute(.off)
    try await f.observe()
    try await f.observe()
    #expect(await f.p.writes == [true, false])
    #expect(await f.smart.count == 0)
    #expect(!f.model.active && f.model.menuRoute == .off && !f.model.reconnecting)
    await f.end()
}

@Test @MainActor func menuHandoffDoesNotStartSmartAfterUnconfirmedOff() async throws {
    let f = ReviewFixture()
    try await f.observe()
    await f.p.refuseOff()
    f.model.selectRoute(.smart)
    try await f.observe()
    #expect(f.model.disconnectPending && f.model.mode == .full)
    #expect(await f.smart.count == 0)
    f.model.retry()
    try await f.observe()
    #expect(!f.model.active && f.model.mode == .full)
    #expect(await f.smart.count == 0)
    await f.end()
}

@Test @MainActor func menuHandoffNeverStartsExitOverStaleProxy() async throws {
    let f = ReviewFixture(mode: .smart)
    try await f.observe()
    await f.smart.failCleanup()
    f.model.selectRoute(.full)
    try await f.observe()
    #expect(f.model.proxyError != nil && f.model.mode == .smart)
    #expect(!f.model.canSelectRoute(.full))
    f.model.retry()
    try await f.observe()
    #expect(await f.p.writes.isEmpty)
    #expect(!f.model.active && f.model.history.first?.action == .proxy)
    await f.end()
}

@Test @MainActor func menuCannotReplaceAnotherExit() async throws {
    let f = ReviewFixture(automatic: false)
    await f.p.replaceExit()
    try await f.observe()
    for route in MenuRoute.allCases {
        #expect(!f.model.canSelectRoute(route))
        f.model.selectRoute(route)
    }
    #expect(await f.p.writes.isEmpty)
    #expect(await f.smart.count == 0)
    await f.end()
}

@Test @MainActor func repairHistoryIsBoundedDeduplicatedAndClearable() async throws {
    let f = ReviewFixture(mode: .smart)
    try await f.observe()
    try #require(f.model.active)
    for _ in 0..<25 {
        await f.smart.repaired(.recovered)
        await f.model.refresh()
    }
    await f.smart.repaired(.restoreFailed)
    await f.model.refresh()
    await f.model.refresh()
    #expect(f.model.history.count == 20)
    #expect(f.model.history.first?.action == .restoreFailed)
    #expect(f.model.history.dropFirst().first?.action == .dns)
    f.model.clearHistory()
    await f.model.refresh()
    #expect(f.model.history.isEmpty)
    await f.end()
}
