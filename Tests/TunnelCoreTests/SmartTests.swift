import Foundation
import Testing
@testable import TunnelCore
@testable import HomeTunnel

private func target(_ authority: String) -> WebTarget? {
    WebTarget(Data("CONNECT \(authority) HTTP/1.1\r\nHost: ignored\r\n\r\n".utf8))
}

@Test func smartValidatesConnectAuthorityAndKeepsLocalNamesDirect() {
    #expect(target("Media.Example.COM.:443")?.host == "media.example.com")
    #expect(target("cdn.example.com:443")?.canTryHome == true)
    for host in ["localhost", "mini.local", "printer", "box.home.arpa", "desktop.ts.net",
                 "127.0.0.1", "[::1]", "10.0.1.2", "100.64.0.2", "0.0.0.0", "a.internal"] {
        #expect(target(host + ":443")?.canTryHome == false)
    }
    for bad in ["", ":443", "example.com", "host:22", "host:80", "foo..com:443",
                "user@host:443", "x/secret:443", "foo\nbar:443", "a\0.com:443", "host:22:443",
                "[::1%en0]:443", String(repeating: "x", count: 64) + ".com:443"] {
        #expect(target(bad) == nil, "Accepted \(bad.debugDescription)")
    }
    #expect(WebTarget(Data("GET https://example.com/ HTTP/1.1\r\n\r\n".utf8)) == nil)
    #expect(WebTarget(Data(repeating: 65, count: 16_385)) == nil)
}

@Test func smartCacheIsExactEphemeralAndIgnoresSlowSuccess() {
    var cache = SmartCache()
    let now = ContinuousClock.now
    func prefers(_ host: String, _ elapsed: Int = 0) -> Bool {
        cache.prefersHome(host, now: now + .seconds(elapsed))
    }
    cache.remember("example.com", directFailed: false, now: now)
    #expect(!prefers("example.com"))
    cache.remember("example.com", directFailed: true, now: now)
    #expect(prefers("example.com", 899))
    #expect(!prefers("cdn.example.com"))
    #expect(!prefers("example.com", 900))
    cache.remember("example.com", directFailed: true, now: now)
    cache.forget("example.com")
    #expect(!prefers("example.com"))
}

@Test func smartSSHRequiresTrustedHostAndUsesOnlyPrivateSockets() throws {
    func arguments(_ address: String, _ account: String) throws -> [String] {
        try HomeRelay.arguments(address: address, user: account, alias: "100.64.0.1", local: "/tmp/first", remote: "/tmp/second")
    }
    let args = try arguments("100.64.0.2", "alex")
    #expect(args.contains("BatchMode=yes") && args.contains("StrictHostKeyChecking=yes"))
    #expect(args.contains("HostKeyAlias=100.64.0.1"))
    #expect(args.contains("UseKeychain=yes"))
    #expect(args.contains("/tmp/first:/tmp/second"))
    #expect(!args.contains("-D") && !args.contains("-R"))
    #expect(throws: TunnelError.self) { try arguments("-V", "alex") }
    #expect(throws: TunnelError.self) { try arguments("100.64.0.2", "-p") }
    #expect(throws: TunnelError.self) { try arguments("100.64.0.2", "a b") }
}

@Test func dedicatedSSHKeyIsOptionalAndScoped() throws {
    func arguments(_ identity: String?) throws -> [String] {
        try HomeRelay.arguments(address: "100.64.0.2", user: "alex", alias: nil,
                                local: "/tmp/a", remote: "/tmp/b", identity: identity)
    }
    let legacy = try arguments(nil)
    #expect(!legacy.contains("-i") && !legacy.contains("IdentitiesOnly=yes"))
    let dedicated = try arguments("/home/test/key with spaces")
    let index = try #require(dedicated.firstIndex(of: "-i"))
    #expect(dedicated[index + 1] == "/home/test/key with spaces")
    #expect(dedicated.contains("IdentitiesOnly=yes") && dedicated.contains("ForwardAgent=no"))
}

@Test func relayErrorsNeverEchoPrivateSSHOutput() {
    func error(_ detail: String) -> String {
        HomeRelay.startupError(Data(("private.example: " + detail).utf8)).localizedDescription
    }
    #expect(error("Permission denied (publickey,password).").contains("SSH login failed"))
    #expect(error("Host key verification failed.").contains("host key"))
    #expect(error("Connection refused").contains("Remote Login"))
    #expect(!error("unexpected response").contains("private.example"))
}

private final class ProxyFixture {
    let suite = "app.hometunnel.smart.\(UUID().uuidString)"
    let defaults: UserDefaults
    var config: [String: Any] = ["ExceptionsList": ["*.local"]]
    var writes = [[String]]()
    var primary = true
    var refuseDisable = false
    var failedWrite = false
    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { defaults.removePersistentDomain(forName: suite) }

    func make(onDisable: @escaping () async -> Void = {}) -> WiFiProxy {
        WiFiProxy(defaults: defaults, read: { [self] _ in
            ProxyState(id: "wifi-id", name: "Wi-Fi", config: config, primary: primary)
        }, effective: { [self] in config }, run: { [self] args in
            writes.append(args)
            if args[0] == "-setsecurewebproxystate" {
                await onDisable()
                if refuseDisable { throw TunnelError.message("Denied") }
                config["HTTPSEnable"] = 0
            } else {
                config["HTTPSProxy"] = args[2]
                config["HTTPSPort"] = Int(args[3])
                config["HTTPSEnable"] = args[2].isEmpty ? 0 : 1
                if failedWrite { throw TunnelError.message("Confirmation lost") }
            }
        })
    }
}

@Test func smartProxyNeverReplacesExistingUserSettings() async {
    for settings in [["HTTPEnable": 1], ["HTTPSEnable": 1], ["SOCKSEnable": 1], ["ProxyAutoConfigEnable": 1],
                     ["ProxyAutoDiscoveryEnable": 1], ["HTTPSRequiresPassword": 1], ["HTTPSPort": 1234]] {
        let f = ProxyFixture()
        f.config = settings
        let proxy = f.make()
        await #expect(throws: TunnelError.self) { try await proxy.enable(port: 55555) }
        #expect(f.writes.isEmpty && !proxy.needsRestore)
    }
}

@Test func smartProxyRestoresAfterLostConfirmationAndRelaunch() async throws {
    let f = ProxyFixture()
    let proxy = f.make()
    f.failedWrite = true
    await #expect(throws: TunnelError.self) { try await proxy.enable(port: 55555) }
    #expect(proxy.isActive)
    f.failedWrite = false
    f.primary = false
    f.refuseDisable = true
    await #expect(throws: TunnelError.self) { try await proxy.restore() }
    #expect(proxy.needsRestore)
    f.refuseDisable = false
    try await f.make().restore()
    #expect(!proxy.needsRestore)
    #expect(f.config["HTTPSEnable"] as? Int == 0)
    #expect(f.config["HTTPSProxy"] as? String == "")
    #expect(f.config["ExceptionsList"] as? [String] == ["*.local"])
    let writes = f.writes
    try await proxy.restore()
    #expect(f.writes == writes)
}

@Test func smartProxyRespectsProxyEditedDuringSession() async throws {
    let f = ProxyFixture()
    let proxy = f.make()
    try await proxy.enable(port: 55555)
    #expect(proxy.isActive)
    f.config["HTTPSPort"] = 60000
    try await proxy.restore()
    #expect(f.writes.count == 1)
    #expect(f.config["HTTPSEnable"] as? Int == 1)
    #expect(!proxy.needsRestore)
}

private actor FakeSmart: SmartRoutingService {
    func checkAccess(address: String, user: String, alias: String?) {}
    var homeDNS = HomeDNS.ready
    var repairNode: String?
    func report(_ state: HomeDNS) { homeDNS = state }
    var started: [Provider] = []
    var stopped = 0
    var healthy = false
    var failNext = false
    func failOnce() { failNext = true }
    func recover() {}
    func start(destination: SmartDestination, user: String) throws {
        repairNode = destination.dnsRepairNode
        started.append(destination.provider)
        if failNext {
            failNext = false
            throw TunnelError.message("Relay unavailable")
        }
        healthy = true
    }
    func stop() { stopped += 1; healthy = false }
    func countIfHealthy() -> Int? { healthy ? 3 : nil }
    func clearCache() {}
    func drop() { healthy = false }
}

@Test @MainActor func homeDNSIsOptInAndKeepsTheProxyDuringRecovery() async throws {
    let suite = "HomeDNS.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let ts = FakeProvider("home")
    let router = Routing(tailscale: ts, netBird: FakeProvider("nb"), check: { $0 == nil })
    let smart = FakeSmart()
    let model = TunnelModel(defaults: defaults, smart: smart, makeRouter: { _ in router })
    model.chooseMode(.smart)
    await model.refresh()
    #expect(!model.repairsHomeDNS)
    model.setHomeDNSRepair(true)
    #expect(defaults.string(forKey: "dnsRepairNode") == "home")
    model.toggle()
    for _ in 0..<250 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await smart.repairNode == "home")
    for state in [HomeDNS.checking, .repairing, .unavailable, .restoreFailed, .ready] {
        await smart.report(state)
        await model.refresh()
        #expect(model.homeDNS == state)
        #expect(model.active && model.routeVerified && model.canToggle && !model.reconnecting)
        #expect(model.interrupted == (state != .ready))
        #expect((model.issue != nil) == (state == .unavailable || state == .restoreFailed))
    }
    #expect(await smart.stopped == 0)
    #expect(await ts.changes.isEmpty)
    try await model.stop()
    defaults.set("other", forKey: "node")
    let replacement = TunnelModel(defaults: defaults, smart: smart, makeRouter: { _ in router })
    #expect(!replacement.repairsHomeDNS)
    try await replacement.stop()
}

@Test @MainActor func smartModeNeverChangesExitsAndStopsOnLinkLoss() async throws {
    for online in [true, false] {
        let suite = "app.hometunnel.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("nb", forKey: "netBirdExit")
        defaults.set("peer", forKey: "netBirdPeer")
        defaults.set(["nb", "peer"], forKey: "testedExit")
        defaults.set(true, forKey: "backup")
        let ts = FakeProvider("ts", online: online)
        let nb = FakeProvider("nb")
        let smart = FakeSmart()
        let router = Routing(tailscale: ts, netBird: nb, check: { $0 == nil })
        let model = TunnelModel(defaults: defaults, smart: smart, makeRouter: { _ in router })
        #expect(model.mode == .full)
        model.chooseMode(.smart)
        await model.refresh()
        model.toggle()
        for _ in 0..<250 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
        await model.refresh()
        #expect(model.active && model.routeVerified && model.homeConnections == 3)
        #expect(model.usingBackup == !online)
        #expect(await smart.started == [online ? .tailscale : .netBird])
        model.chooseMode(.full)
        #expect(model.mode == .smart)
        await smart.drop()
        await model.refresh()
        for _ in 0..<250 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.active && !model.usingBackup && model.provider == .tailscale)
        #expect(model.commandError != nil)
        #expect(await smart.stopped == 1)
        #expect(await ts.changes.isEmpty)
        #expect(await nb.changes.isEmpty)
        try await model.stop()
    }
}

@Test func smartPreflightRefusesAnyExitOrConflictingVPN() async {
    for (tsID, nbID, direct) in [("ts", nil, true), (nil, "nb", true), (nil, nil, false)] as [(String?, String?, Bool)] {
        let ts = FakeProvider("ts", selected: tsID)
        let nb = FakeProvider("nb", selected: nbID)
        let router = Routing(tailscale: ts, netBird: nb, check: { _ in direct })
        await #expect(throws: TunnelError.self) {
            try await router.smartDestination(.tailscale, id: "ts", backupID: "nb", trustedPrimary: nil)
        }
        #expect(await ts.changes.isEmpty)
        #expect(await nb.changes.isEmpty)
    }
}

@Test @MainActor func smartRoutingFollowsSelectedWiFiWithoutSelectingAnExit() async throws {
    final class SampleWiFi: WiFiReading {
        var current: String? = "Office"
        var access: WiFiAccess = .granted
        var authorizationChanged: (() -> Void)?
        func capture(_ completion: @escaping (String?) -> Void) { completion(current) }
    }
    let suite = "app.hometunnel.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(RoutingMode.smart.rawValue, forKey: "routingMode")
    defaults.set("ts", forKey: "node")
    WiFiSettings(networks: WiFiNetworks(["Campus"]), enabled: true).save(to: defaults)
    let wifi = SampleWiFi()
    let primary = FakeProvider("ts")
    let backup = FakeProvider("nb")
    let router = Routing(tailscale: primary, netBird: backup, check: { $0 == nil })
    let smart = FakeSmart()
    let model = TunnelModel(defaults: defaults, wifi: wifi, smart: smart, makeRouter: { _ in router })
    model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    await model.refresh()
    await model.refresh()
    #expect(!model.active)
    for name in ["Campus", "Office"] {
        wifi.current = name
        await model.refresh()
        await model.refresh()
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.active == (name == "Campus"))
    }
    #expect(await smart.started == [.tailscale])
    #expect(await smart.stopped == 1)
    #expect(await primary.changes.isEmpty)
    #expect(await backup.changes.isEmpty)
    try await model.stop()
}

@Test @MainActor func explicitSmartResumeIsOneShotAndCannotSelectFullTunnel() async throws {
    for mode in [RoutingMode.smart, .full] {
        let suite = "app.hometunnel.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(mode.rawValue, forKey: "routingMode")
        defaults.set("ts", forKey: "node")
        let primary = FakeProvider("ts")
        let backup = FakeProvider("nb")
        let router = Routing(tailscale: primary, netBird: backup, check: { $0 == nil })
        let smart = FakeSmart()
        defaults.set(["date": Date(), "manual": true, "node": "ts"] as [String: Any], forKey: "smartHandoff")
        let model = TunnelModel(defaults: defaults, smart: smart, resumeSmart: true, makeRouter: { _ in router })
        await model.refresh()
        #expect(!model.busy && !model.active)
        model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
        await model.refresh()
        for _ in 0..<150 where model.busy || (mode == .smart && !model.active) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.active == (mode == .smart))
        #expect(defaults.object(forKey: "smartHandoff") == nil)
        if model.active { model.toggle() }
        for _ in 0..<150 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
        await model.refresh()
        #expect(!model.busy && !model.active)
        #expect(await smart.started.count == (mode == .smart ? 1 : 0))
        #expect(await primary.changes.isEmpty)
        #expect(await backup.changes.isEmpty)
        try await model.stop()
    }
}

@Test(arguments: [true, false]) @MainActor func manualSmartRoutingRebuildsDeadRelayAfterSleep(transientFailure: Bool) async throws {
    let suite = "app.hometunnel.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(RoutingMode.smart.rawValue, forKey: "routingMode")
    defaults.set("ts", forKey: "node")
    let ts = FakeProvider("ts")
    let service = Routing(tailscale: ts, netBird: FakeProvider("nb"), check: { $0 == nil })
    let smart = FakeSmart()
    let model = TunnelModel(defaults: defaults, smart: smart, makeRouter: { _ in service })
    model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    await model.refresh()
    model.toggle()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.active)
    model.willSleep()
    if transientFailure { await smart.failOnce() }
    await smart.drop()
    model.wake()
    await model.refresh()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.reconnecting && !model.active)
    for _ in 0..<260 where !model.active { try await Task.sleep(for: .milliseconds(40)) }
    #expect(await smart.started.count == (transientFailure ? 3 : 2))
    #expect(model.active && !model.reconnecting)
    #expect(await ts.changes.isEmpty)
    try await model.stop()
}

@Test func reviewSupersededProxyLease() async throws {
    let f = ProxyFixture()
    let newer:[String:Any] = ["id":"wifi","port":59876,"token":"new"]
    f.defaults.set(["id":"wifi","port":59875,"token":"old"] as [String:Any], forKey:"smartProxyLease")
    f.config = ["HTTPSEnable":1,"HTTPSProxy":"127.0.0.1","HTTPSPort":59875]
    let proxy = WiFiProxy(defaults:f.defaults,read:{ _ in
        ProxyState(id:"wifi",name:"Wi-Fi",config:f.config,primary:true)
    },effective:{ f.config },run:{ _ in
        f.config = ["HTTPSEnable":1,"HTTPSProxy":"127.0.0.1","HTTPSPort":59876]
        f.defaults.set(newer,forKey:"smartProxyLease")
    })
    try await proxy.restore()
    let remaining = f.defaults.dictionary(forKey:"smartProxyLease")?["token"] as? String
    #expect(remaining == "new")
}

@Test func watchdogWithOldTokenCannotTouchActiveSession() async throws {
    let f = ProxyFixture()
    let proxy = f.make()
    try await proxy.enable(port: 55600)
    try await proxy.restore(expectedToken: "old")
    #expect(proxy.isActive && proxy.needsRestore)
    #expect(f.writes.count == 1)
    try await proxy.restore()
    #expect(!proxy.needsRestore)
}

@Test func concurrentProxyRecoveryIsSerialized() async throws {
    actor Counter {
        var calls = 0
        func record() async {
            calls += 1
            try? await Task.sleep(for: .milliseconds(40))
        }
    }
    let counter = Counter()
    let f = ProxyFixture()
    let suite = f.suite
    let proxy = f.make { await counter.record() }
    try await proxy.enable(port: 55601)
    let service = SmartRouting(settings: proxy, makeProxy: { try SmartProxy(socket: $0) })
    async let first: Void = service.recover()
    async let second: Void = service.stop()
    async let third: Void = service.recover()
    _ = try await (first, second, third)
    #expect(await counter.calls == 1)
    #expect(UserDefaults(suiteName: suite)?.object(forKey: "smartProxyLease") == nil)
}
