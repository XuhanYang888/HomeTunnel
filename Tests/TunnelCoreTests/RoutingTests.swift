import Testing
import Foundation
@testable import TunnelCore

actor FakeProvider: RoutingClient {
    let id: String
    var online: Bool
    var active: String?
    var changes: [Bool] = []
    var failure: TunnelError?
    var delay = false
    var failAfterWrite = false
    let defaultDNS: Status.DefaultDNS

    init(_ id: String, online: Bool = true, selected: String? = nil, error: TunnelError? = nil,
         defaultDNS: Status.DefaultDNS = .ready) {
        self.id = id
        self.online = online
        active = selected
        failure = error
        self.defaultDNS = defaultDNS
    }

    func status() throws -> Status {
        if let failure { throw failure }
        return Status(nodes: [Node(id: id, name: id, address: "100.96.0.2", online: online, available: true)],
                      activeID: active, localAddress: "100.96.0.1", defaultDNS: defaultDNS)
    }

    func set(_ enabled: Bool, id: String) async throws -> Status {
        guard id == self.id, active == nil || active == id else { throw TunnelError.message("Conflict") }
        changes.append(enabled)
        if delay && enabled { try await Task.sleep(for: .milliseconds(150)) }
        active = enabled ? id : nil
        if enabled && failAfterWrite { throw TunnelError.unconfirmed("Failed to verify") }
        return try status()
    }

    func simulateLink(online: Bool, selected: String? = nil, error: TunnelError? = nil) {
        self.online = online
        active = selected
        failure = error
    }
    func slowWrite() { delay = true }
    func loseConfirmation() { failAfterWrite = true }
}

@Test func noBackupUnlessRequestedAndConfirmedOffline() async throws {
    let primary = FakeProvider("ts", online: false)
    let spare = FakeProvider("nb")
    let service = Routing(tailscale: primary, netBird: spare, check: { _ in true })
    await #expect(throws: TunnelError.self) { try await service.connect(.tailscale, id: "ts") }
    #expect(await spare.changes.isEmpty)
    let result = try await service.connect(.tailscale, id: "ts", backupID: "nb")
    #expect(result.provider == .netBird)
    #expect(await primary.changes.isEmpty)
    #expect(await spare.changes == [true])
}

@Test func onlyReplaceOwnedOfflineExitWithReadyBackup() async throws {
    let primary = FakeProvider("ts", online: false, selected: "ts")
    let spare = FakeProvider("nb")
    let service = Routing(tailscale: primary, netBird: spare, check: { _ in true })
    await #expect(throws: TunnelError.self) { try await service.connect(.tailscale, id: "ts", backupID: "nb") }
    await #expect(throws: TunnelError.self) {
        try await service.connect(.tailscale, id: "ts", backupID: "missing", replacingOwned: true)
    }
    #expect(await primary.changes.isEmpty)
    #expect(await spare.changes.isEmpty)
    let result = try await service.connect(.tailscale, id: "ts", backupID: "nb", replacingOwned: true)
    #expect(result.provider == .netBird)
    #expect(await primary.changes == [false])
    #expect(await spare.changes == [true])
}

@Test func respectOtherExitsAndNeverFallbackOnLoginOrParseFailure() async {
    let spare = FakeProvider("nb")
    for primary in [FakeProvider("ts", selected: "someone-else"),
                    FakeProvider("ts", error: .inactive("Login required")),
                    FakeProvider("ts", error: .message("Unknown status"))] {
        let service = Routing(tailscale: primary, netBird: spare, check: { _ in true })
        await #expect(throws: TunnelError.self) { try await service.connect(.tailscale, id: "ts", backupID: "nb") }
        #expect(await primary.changes.isEmpty)
    }
    #expect(await spare.changes.isEmpty)
    let primary = FakeProvider("ts")
    let other = FakeProvider("nb", selected: "unrelated")
    let service = Routing(tailscale: primary, netBird: other, check: { _ in true })
    await #expect(throws: TunnelError.self) { try await service.connect(.tailscale, id: "ts") }
    #expect(await primary.changes.isEmpty)
    #expect(await other.changes.isEmpty)
}

@Test func cancelledOrUnconfirmedConnectReleasesOnlyItsOwnRoute() async {
    for cancel in [true, false] {
        let primary = FakeProvider("ts")
        let spare = FakeProvider("nb")
        if cancel { await spare.slowWrite() } else { await spare.loseConfirmation() }
        let service = Routing(tailscale: primary, netBird: spare, check: { _ in true })
        let attempt = Task { try await service.connect(.netBird, id: "nb") }
        if cancel {
            for _ in 0..<100 {
                if !(await spare.changes.isEmpty) { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            attempt.cancel()
        }
        if case .success = await attempt.result { Issue.record("Unexpected success") }
        #expect(await primary.changes.isEmpty)
        #expect(await spare.changes == [true, false])
        #expect(await spare.active == nil)
    }
}

@Test func systemRouteMustBelongToSelectedProvider() async throws {
    let primary = FakeProvider("ts")
    let spare = FakeProvider("nb", error: .inactive("Signed out"))
    let conflict = Routing(tailscale: primary, netBird: spare, check: { _ in false })
    await #expect(throws: TunnelError.self) { try await conflict.connect(.tailscale, id: "ts") }
    #expect(await primary.changes.isEmpty)
    let mismatch = Routing(tailscale: primary, netBird: spare, check: { $0 == nil })
    await #expect(throws: TunnelError.self) { try await mismatch.connect(.tailscale, id: "ts") }
    #expect(await primary.changes == [true, false])
}

@Test func absentInterfaceAddressCannotVerifyDirectRoutingAsHome() async throws {
    let fake = FakeProvider("ts", selected: "ts")
    let service = Routing(tailscale: fake, netBird: FakeProvider("nb"), check: { $0 == nil })
    let selected = try await fake.status()
    let missing = Status(nodes: selected.nodes, activeID: selected.activeID, localAddress: nil)
    #expect(await service.verified(missing) == false)
}

@Test func missingOnlineFieldDoesNotAuthorizeFallback() throws {
    let status = try Status(data: Data("""
    {"BackendState":"Running","Peer":{"x":{"ID":"ts","HostName":"Mini",
      "ExitNodeOption":true,"TailscaleIPs":["100.64.0.2"]}}}
    """.utf8))
    #expect(status.nodes.first?.available == false)
}

@Test func recoveryDuringPreflightKeepsPrimary() async throws {
    actor Recovering: RoutingClient {
        var reads = 0
        func status() -> Status {
            reads += 1
            let node = Node(id: "ts", name: "Home", address: "100.96.0.2", online: reads > 1, available: true)
            return Status(nodes: [node], activeID: "ts", localAddress: "100.96.0.1")
        }
        func set(_ enabled: Bool, id: String) throws -> Status {
            Issue.record("A recovered primary should be left alone")
            throw TunnelError.message("Unexpected mutation")
        }
    }
    let spare = FakeProvider("nb")
    let service = Routing(tailscale: Recovering(), netBird: spare, check: { _ in true })
    let result = try await service.connect(.tailscale, id: "ts", backupID: "nb", replacingOwned: true)
    #expect(result.provider == .tailscale)
    #expect(await spare.changes.isEmpty)
}

@Test func onlyRepairOwnedStaleExitOnConfirmedDirectRoute() async throws {
    actor Probe {
        var verified = false
        func check(_ address: String?, direct: Bool) -> Bool {
            if address == nil { return direct }
            defer { verified = true }
            return verified
        }
    }
    for direct in [false, true] {
        let primary = FakeProvider("ts", selected: "ts")
        let probe = Probe()
        let service = Routing(tailscale: primary, netBird: FakeProvider("nb"),
                              check: { await probe.check($0, direct: direct) })
        if direct {
            let result = try await service.connect(.tailscale, id: "ts", replacingOwned: true)
            #expect(result.status.activeID == "ts")
            #expect(await primary.changes == [false, true])
        } else {
            await #expect(throws: CancellationError.self) {
                try await service.connect(.tailscale, id: "ts", replacingOwned: true)
            }
            #expect(await primary.changes.isEmpty)
        }
    }
}
