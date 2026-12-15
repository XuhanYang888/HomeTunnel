import Foundation
import Testing
@testable import TunnelCore

@Test func recognizesOnlyTheFirstUnscopedDefaultResolver() {
    let split = """
    resolver #1
      domain   : private.example
      nameserver[0] : 100.100.100.100
    """
    let ts = """
    resolver #2
      search domain[0] : example
      nameserver[0] : 100.100.100.100
      nameserver[1] : fd7a:115c:a1e0::53
    """
    let nb = "resolver #3\n  nameserver[0] : 100.96.255.254\n  port : 53"
    let other = "resolver #4\n  nameserver[0] : 192.0.2.1"
    let scoped = "DNS configuration (for scoped queries)"
    func check(_ sections: String...) -> DefaultResolver {
        .identify(sections.joined(separator: "\n\n"), netBird: ["100.96.255.254"])
    }
    #expect(check(split, ts, nb) == .tailscale)
    #expect(check(split, nb, ts) == .netBird)
    #expect(check(other, ts, nb) == .other)
    #expect(check(split, scoped, nb) == .other)
    #expect(check("unexpected output") == .other)
    #expect(DefaultResolver.identify(ts, netBird: []) == .other)
}

private actor DNSClient {
    var enabled: Bool
    var writes: [Bool] = []
    private var profile = "A"
    let failAfterWrite: Bool
    let delay: Bool
    let unknownResolver: Bool

    init(enabled: Bool = true, failAfterWrite: Bool = false, delay: Bool = false, unknownResolver: Bool = false) {
        self.enabled = enabled
        self.failAfterWrite = failAfterWrite
        self.delay = delay
        self.unknownResolver = unknownResolver
    }

    func switchAccount(to id: String) { profile = id }
    func changePreference(_ value: Bool) { enabled = value }
    func resolver() -> DefaultResolver {
        if unknownResolver { return .other }
        return enabled ? .tailscale : .netBird
    }

    func run(_ args: [String]) async throws -> Data {
        switch args {
        case ["status", "--json"]:
            return Data(#"{"BackendState":"Running","Self":{"ID":"\#(profile)"}}"#.utf8)
        case ["dns", "status", "--json"]:
            return Data(#"{"TailscaleDNS":\#(enabled)}"#.utf8)
        case ["set", "--accept-dns=false"], ["set", "--accept-dns=true"]:
            enabled = args[1].hasSuffix("=true")
            writes.append(enabled)
            if !enabled {
                if delay { try await Task.sleep(for: .milliseconds(120)) }
                if failAfterWrite { throw TunnelError.message("Lost confirmation") }
            }
            return Data()
        default:
            Issue.record("Unexpected command \(args)")
            throw TunnelError.message("Invalid command")
        }
    }
}

private final class Fixture {
    let suite = "HomeTunnel.dns-tests.\(UUID().uuidString)"
    let client: DNSClient
    let ts = FakeProvider("ts")
    let nb = FakeProvider("nb")

    init(_ client: DNSClient = DNSClient()) { self.client = client }
    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    // Construct a fresh coordinator to exercise persistence between launches.
    func routing() -> Routing {
        let cli = Tailscale { [client] args in try await client.run(args) }
        let dns = NetBirdDNS(suite: suite, tailscale: cli, resolver: { [client] in await client.resolver() })
        return Routing(tailscale: ts, netBird: nb, dns: dns, check: { _ in true })
    }
}

@Test func noDNSChangeForTailscaleOrPreexistingOptOut() async throws {
    let f = Fixture(DNSClient(enabled: false))
    let r = f.routing()
    _ = try await r.connect(.tailscale, id: "ts")
    _ = try await r.disconnect(.tailscale, id: "ts")
    _ = try await r.connect(.netBird, id: "nb")
    _ = try await r.disconnect(.netBird, id: "nb")
    #expect(await f.client.writes.isEmpty)
    #expect(await f.client.enabled == false)
}

@Test func handoffRestoresAfterQuitRelaunchAndExternalDisconnect() async throws {
    let f = Fixture()
    let r = f.routing()
    let state = try await r.connect(.netBird, id: "nb").status
    try await r.refreshDNS(.netBird, status: state, verified: true)
    #expect(await f.client.writes == [false])
    try await r.suspendDNS()
    #expect(await f.client.enabled)
    let relaunched = f.routing()
    try await relaunched.refreshDNS(.netBird, status: state, verified: true)
    #expect(await f.client.enabled == false)
    let off = try await f.nb.set(false, id: "nb")
    try await f.routing().refreshDNS(.netBird, status: off, verified: false)
    try await f.routing().refreshDNS(.netBird, status: state, verified: true)
    #expect(await f.client.writes == [false, true, false, true])
}

@Test func interruptedExitAndRecoveryReconcileDNS() async throws {
    let f = Fixture()
    let r = f.routing()
    let state = try await r.connect(.netBird, id: "nb").status
    try await r.refreshDNS(.netBird, status: state, verified: false)
    #expect(await f.client.enabled)
    try await r.refreshDNS(.netBird, status: state, verified: true)
    _ = try await r.disconnect(.netBird, id: "nb")
    #expect(await f.client.writes == [false, true, false, true])
}

@Test func removingAndRestoringNetBirdNameserversUpdatesDNS() async throws {
    let f = Fixture()
    let r = f.routing()
    let state = try await r.connect(.netBird, id: "nb").status
    let missing = Status(nodes: state.nodes, activeID: "nb", localAddress: state.localAddress)
    await #expect(throws: TunnelError.self) {
        try await r.refreshDNS(.netBird, status: missing, verified: true)
    }
    #expect(await f.client.writes == [false, true])
    try await r.refreshDNS(.netBird, status: state, verified: true)
    _ = try await r.disconnect(.netBird, id: "nb")
    #expect(await f.client.writes == [false, true, false, true])
}

@Test func manualPreferenceChangesAreNotRepeatedlyOverridden() async throws {
    let f = Fixture()
    let r = f.routing()
    let state = try await r.connect(.netBird, id: "nb").status
    await f.client.changePreference(true)
    for _ in 0..<2 {
        await #expect(throws: TunnelError.self) {
            try await r.refreshDNS(.netBird, status: state, verified: true)
        }
    }
    await f.client.changePreference(false)
    _ = try await r.disconnect(.netBird, id: "nb")
    #expect(await f.client.writes == [false])
}

@Test func backupUsesSameDNSLifecycleAsManualSelection() async throws {
    let f = Fixture()
    let primary = FakeProvider("ts", online: false, selected: "ts")
    let cli = Tailscale { [client = f.client] in try await client.run($0) }
    let dns = NetBirdDNS(suite: f.suite, tailscale: cli, resolver: { [client = f.client] in await client.resolver() })
    let r = Routing(tailscale: primary, netBird: f.nb, dns: dns, check: { _ in true })
    let result = try await r.connect(.tailscale, id: "ts", backupID: "nb", replacingOwned: true)
    #expect(result.provider == .netBird)
    #expect(await f.client.writes == [false])
    _ = try await r.disconnect(.netBird, id: "nb")
    #expect(await f.client.writes == [false, true])
}

@Test func accountChangeDefersRestoreAndKeepsRecoveryRecord() async throws {
    let f = Fixture()
    let r = f.routing()
    _ = try await r.connect(.netBird, id: "nb")
    await f.client.switchAccount(to: "B")
    await #expect(throws: TunnelError.self) { try await r.disconnect(.netBird, id: "nb") }
    #expect(await f.client.writes == [false])
    #expect(await f.nb.active == nil)
    await f.client.switchAccount(to: "A")
    try await f.routing().refreshDNS(.netBird, status: f.nb.status(), verified: false)
    #expect(await f.client.writes == [false, true])
}

@Test func unknownDNSAndMissingNameserversNeverAuthorizeAWrite() async throws {
    let f = Fixture(DNSClient(unknownResolver: true))
    await #expect(throws: TunnelError.self) { try await f.routing().connect(.netBird, id: "nb") }
    #expect(await f.nb.active == nil)
    #expect(await f.client.writes.isEmpty)
    let primary = FakeProvider("ts", online: false, selected: "ts")
    let spare = FakeProvider("nb", defaultDNS: .missing)
    let r = Routing(tailscale: primary, netBird: spare, dns: NetBirdDNS(suite: f.suite), check: { _ in true })
    await #expect(throws: TunnelError.self) {
        try await r.connect(.tailscale, id: "ts", backupID: "nb", replacingOwned: true)
    }
    #expect(await primary.changes.isEmpty)
    #expect(await spare.changes.isEmpty)
    let client = Tailscale { _ in Data(#"{"TailscaleDNS":"false"}"#.utf8) }
    await #expect(throws: TunnelError.self) { try await client.acceptsDNS() }
}

@Test func failedOrCancelledDNSChangeRollsBackBothSettings() async {
    for cancel in [true, false] {
        let f = Fixture(DNSClient(failAfterWrite: !cancel, delay: cancel))
        let r = f.routing()
        let task = Task { try await r.connect(.netBird, id: "nb") }
        if cancel {
            for _ in 0..<100 {
                if !(await f.client.writes.isEmpty) { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            task.cancel()
        }
        if case .success = await task.result { Issue.record("Unexpected success") }
        #expect(await f.client.writes == [false, true])
        #expect(await f.nb.changes == [true, false])
    }
}

@Test func reviewDNSProfileHandoffMidOperation() async throws {
    actor State {
        var profile = "A"
        var accepts = true
        var writes:[String] = []
        func run(_ args:[String]) async throws -> Data {
            switch args {
            case ["status", "--json"]:
                let reply = Data(#"{"BackendState":"Running","Self":{"ID":"\#(profile)"}}"#.utf8)
                profile = "B"
                return reply
            case ["dns", "status", "--json"]:
                return Data(#"{"TailscaleDNS":\#(accepts)}"#.utf8)
            case ["set", "--accept-dns=false"], ["set", "--accept-dns=true"]:
                writes.append(profile)
                accepts = args.last!.hasSuffix("true")
                return Data()
            default: throw TunnelError.message("Unknown command")
            }
        }
    }
    let state = State()
    let f = Fixture()
    let cli = Tailscale { try await state.run($0) }
    let dns = NetBirdDNS(suite:f.suite, tailscale:cli, resolver:{await state.accepts ? .tailscale : .netBird})
    let r = Routing(tailscale:f.ts,netBird:f.nb,dns:dns,check:{_ in true})
    _ = try? await r.connect(.netBird,id:"nb")
    _ = try? await r.disconnect(.netBird,id:"nb")
    let observed = await state.writes
    let restored = await state.accepts
    #expect(observed.isEmpty && restored)
}

@Test func changingNetBirdAccountWithSameExitNameEndsDNSOverride() async throws {
    let f = Fixture()
    let router = f.routing()
    let status = try await router.connect(.netBird, id: "nb").status
    let other = Status(nodes: status.nodes, activeID: "nb", localAddress: "100.99.0.1", defaultDNS: .ready)
    await #expect(throws: TunnelError.self) {
        try await f.routing().refreshDNS(.netBird, status: other, verified: true)
    }
    try await f.routing().refreshDNS(.netBird, status: other, verified: true)
    #expect(await f.client.writes == [false, true])
}

@Test func concurrentDNSOptOutIsPreserved() async throws {
    actor Account {
        var reads = 0
        var writes = 0
        func run(_ args: [String]) throws -> Data {
            switch args {
            case ["status", "--json"]:
                return Data(#"{"BackendState":"Running","Self":{"ID":"A"}}"#.utf8)
            case ["dns", "status", "--json"]:
                reads += 1
                return Data((reads == 1 ? #"{"TailscaleDNS":true}"# : #"{"TailscaleDNS":false}"#).utf8)
            default:
                writes += 1
                return Data()
            }
        }
    }
    let account = Account()
    let fixture = Fixture()
    let dns = NetBirdDNS(suite: fixture.suite, tailscale: Tailscale { try await account.run($0) },
                         resolver: { .tailscale })
    let router = Routing(tailscale: fixture.ts, netBird: fixture.nb, dns: dns, check: { _ in true })
    await #expect(throws: TunnelError.self) { try await router.connect(.netBird, id: "nb") }
    #expect(await account.writes == 0)
    #expect(await fixture.nb.active == nil)
}

@Test func unavailableDNSLeavesThePrimaryAndPreferencesAlone() async throws {
    let f = Fixture(DNSClient())
    let primary = FakeProvider("ts", online: false, selected: "ts")
    let backup = FakeProvider("nb", defaultDNS: .unavailable)
    let routing = Routing(tailscale: primary, netBird: backup, dns: NetBirdDNS(suite: f.suite), check: { _ in true })
    do {
        _ = try await routing.connect(.tailscale, id: "ts", backupID: "nb", replacingOwned: true)
        Issue.record("Unavailable DNS should block handoff")
    } catch {
        #expect(error.localizedDescription.contains("DNS is unavailable"))
    }
    #expect(await primary.changes.isEmpty)
    #expect(await backup.changes.isEmpty)
    #expect(await primary.active == "ts")
    #expect(await f.client.writes.isEmpty)
}
