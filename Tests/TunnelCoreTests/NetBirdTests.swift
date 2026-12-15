import Foundation
import Testing
@testable import TunnelCore

// The v0.85.1 CLI was run against a local fixture service. Only the fields
// consumed by the adapter are kept. The adjacent subnet stays selected.
private func networks(selected: Bool = false) -> Data {
    Data("""
    Available Networks:

      - ID: Home Mini
        Network: 0.0.0.0/0, ::/0
        Status: \(selected ? "Selected" : "Not Selected")

      - ID: other
        Network: 10.0.0.0/24
        Status: Selected

      - ID: intranet
        Domains: example.net
        Status: Selected
        Resolved IPs:
          [example.net]: 192.0.2.1
    """.utf8)
}

private func report(active: Bool, extraPeer: Bool = false) -> Data {
    let extra = extraPeer ? #",{"fqdn":"other.example.net","netbirdIp":"100.96.0.3","publicKey":"other-key","status":"Connected","networks":null}"# : ""
    return Data("""
    {"daemonStatus":"Connected","netbirdIp":"100.96.0.1/16","peers":{"details":[
        {"fqdn":"mini.example.net","netbirdIp":"100.96.0.2","publicKey":"sample-key",
        "status":"Connected","latency":11000000,"networks":\(active ? #"["0.0.0.0/0","::/0"]"# : "null")}\(extra)
    ]}}
    """.utf8)
}

private func dnsReport(active: Bool, groups: String) -> Data {
    let json = String(decoding: report(active: active), as: UTF8.self)
        .replacingOccurrences(of: #""peers":"#, with: "\"dnsServers\":[\(groups)],\"peers\":")
    return Data(json.utf8)
}

@Test func netBirdChangesOnlyOneExit() async throws {
    actor CLI {
        var on = false
        var changes: [[String]] = []
        func run(_ args: [String]) -> Data {
            if args == ["status", "--json"] {
                return dnsReport(active: on, groups: #"{"servers":["1.1.1.1:53"],"domains":[],"enabled":true}"#)
            }
            if args == ["networks", "ls"] { return networks(selected: on) }
            changes.append(args)
            on = args[1] == "select"
            return Data()
        }
    }
    let cli = CLI()
    let client = NetBird(peerID: "sample-key") { await cli.run($0) }
    let initial = try await client.status()
    #expect(initial.localAddress == "100.96.0.1")
    #expect(initial.nodes.count == 1)
    #expect(initial.peers.first?.latency == "11 ms")
    #expect(initial.activeID == nil)
    let enabled = try await client.set(true, id: "Home Mini")
    #expect(enabled.activeID == "Home Mini")
    #expect(enabled.nodes.first?.online == true)
    _ = try await client.set(true, id: "Home Mini")
    await #expect(throws: TunnelError.self) { try await client.set(false, id: "other") }
    let cleared = try await client.set(false, id: "Home Mini")
    #expect(cleared.activeID == nil)
    let commands = await cli.changes
    #expect(commands == [["networks", "select", "--append", "--", "Home Mini"],
                         ["networks", "deselect", "--", "Home Mini"]])
}

@Test func requiresEnabledAllDomainNetBirdNameserver() async throws {
    for (rule, expected): (String, Status.DefaultDNS) in [
        (#"{"servers":["1.1.1.1:53"],"domains":null,"enabled":true,"error":""}"#, .ready),
        (#"{"servers":["1.1.1.1:53"],"domains":[],"enabled":true}"#, .ready),
        (#"{"servers":["1.1.1.1:53"],"domains":["example.org"],"enabled":true}"#, .missing),
        (#"{"servers":["1.1.1.1:53"],"enabled":false}"#, .missing),
        (#"{"servers":["1.1.1.1:53"],"enabled":true,"error":"timeout"}"#, .missing),
        (#"{"servers":["1.1.1.1:53"],"enabled":true}"#, .missing),
        (#"{"servers":[],"enabled":true}"#, .missing),
        (#"{"servers":["1.1.1.1:53"],"domains":[],"enabled":false,"error":""}"#, .unavailable),
        (#"{"servers":["1.1.1.1:53"],"domains":null,"enabled":true,"error":"timeout"}"#, .unavailable),
        (#"{"servers":["1.1.1.1:53"],"domains":[],"enabled":false},{"servers":["9.9.9.9:53"],"domains":[],"enabled":true}"#, .ready)
    ] {
        let cli = NetBird { args in
            if args.first == "networks" { return networks() }
            return dnsReport(active: false, groups: rule)
        }
        let state = try await cli.status()
        #expect(state.defaultDNS == expected)
    }
}

@Test func netBirdRefusesUnsafeAndAmbiguousResponses() throws {
    let original = String(decoding: networks(selected: true), as: UTF8.self)
    #expect(try ExitNetwork.parse(Data("No networks available.\n".utf8)).isEmpty)
    for text in ["", "error", "Available Networks:", original + "\n  - ID: partial",
                 original.replacingOccurrences(of: "Home Mini", with: "all"),
                 original.replacingOccurrences(of: "Home Mini", with: "--help"),
                 original.replacingOccurrences(of: "other", with: "Home Mini"),
                 original.replacingOccurrences(of: "Selected", with: "Unknown"),
                 original.replacingOccurrences(of: "10.0.0.0/24", with: "0.0.0.0/0"),
                 original.replacingOccurrences(of: "10.0.0.0/24", with: "::/0")] {
        #expect(throws: TunnelError.self) { try ExitNetwork.parse(Data(text.utf8)) }
    }
}

@Test func netBirdRequiresThePinnedPeerToCarryTraffic() async throws {
    for key: String? in [nil, "deleted", "other-key", "sample-key"] {
        let client = NetBird(peerID: key) { args in
            args.first == "status" ? report(active: true, extraPeer: true) : networks(selected: true)
        }
        let state = try await client.status()
        #expect(state.nodes[0].online == (key == "sample-key"))
    }
    let removed = NetBird(peerID: "deleted") { args in
        args.first == "status" ? report(active: false) : networks()
    }
    let state = try await removed.status()
    #expect(state.nodes[0].address == nil)
}

@Test func netBirdLoginAndParsingErrorsNeverMutateNetworks() async {
    for json in ["", "{}", #"{"daemonStatus":"NeedsLogin"}"#, #"{"daemonStatus":"SessionExpired"}"#,
                 #"{"daemonStatus":"Connected","peers":{}}"#] {
        let client = NetBird { args in
            #expect(args == ["status", "--json"])
            return Data(json.utf8)
        }
        await #expect(throws: TunnelError.self) { try await client.set(true, id: "Home Mini") }
    }
}

@Test func onDemandPeerWakesOnlyWhenRequestedAndRechecksItsIdentity() async throws {
    actor Fixture {
        var wakes = [String]()
        func wake(_ ip: String) { wakes.append(ip) }
        func run(_ args: [String]) -> Data {
            if args.first == "networks" { return networks() }
            let live = report(active: false)
            guard wakes.isEmpty else { return live }
            let json = String(decoding: live, as: UTF8.self)
                .replacingOccurrences(of: #""status":"Connected""#, with: #""status":"Idle""#)
                .replacingOccurrences(of: #""daemonStatus""#, with: #""lazyConnectionEnabled":true,"daemonStatus""#)
            return Data(json.utf8)
        }
    }
    let fixture = Fixture()
    let client = NetBird(peerID: "sample-key", wake: { await fixture.wake($0) }) { await fixture.run($0) }
    let passive = try await client.status()
    #expect(passive.nodes.first?.online == false)
    #expect(passive.peers.first?.onDemand == true)
    _ = try await client.prepare(id: "other")
    #expect(await fixture.wakes.isEmpty)
    let ready = try await client.prepare(id: "Home Mini")
    #expect(ready.nodes.first?.online == true)
    #expect(await fixture.wakes == ["100.96.0.2"])
    _ = try await client.prepare(id: "Home Mini")
    #expect(await fixture.wakes.count == 1)
}

@Test func idlePeerCannotBeReplacedDuringWake() async {
    actor Fixture {
        var changed = false
        func replace() { changed = true }
        func read(_ args: [String]) -> Data {
            if args == ["networks", "ls"] { return networks() }
            #expect(args == ["status", "--json"])
            let json = String(decoding: report(active: false), as: UTF8.self)
            if changed { return Data(json.replacingOccurrences(of: "sample-key", with: "replacement").utf8) }
            return Data(json.replacingOccurrences(of: #""status":"Connected""#, with: #""status":"Idle""#)
                .replacingOccurrences(of: #""daemonStatus""#, with: #""lazyConnectionEnabled":true,"daemonStatus""#).utf8)
        }
    }
    let fixture = Fixture()
    let client = NetBird(peerID: "sample-key", wake: { _ in await fixture.replace() }) { await fixture.read($0) }
    await #expect(throws: TunnelError.self) { try await client.prepare(id: "Home Mini") }
}

@Test func loggedInWithoutAnExitIsNotAConnectionFailure() async throws {
    let client = NetBird { args in
        args.first == "status" ? report(active: false) : Data("No networks available.\n".utf8)
    }
    let state = try await client.status()
    #expect(state.peers.count == 1)
    #expect(state.nodes.isEmpty)
    #expect(state.activeID == nil)
    await #expect(throws: TunnelError.self) { try await client.set(true, id: "missing") }
}

@Test func reviewCarrierMismatchRepresentation() async throws {
    let cli = NetBird(peerID:"sample-key") { args in
        if args.first == "networks" { return networks(selected:true) }
        let json = String(decoding:report(active:false,extraPeer:true),as:UTF8.self)
           .replacingOccurrences(of:#""networks":null"#,with:#""networks":["0.0.0.0/0"]"#)
        return Data(json.utf8)
    }
    let status = try await cli.status()
    let exit = try #require(status.home(savedID:"Home Mini"))
    #expect(exit.available && !exit.online && status.activeID == exit.id)
    #expect(status.gateway == .multiple)
}

@Test func lostDNSAtFinalPreflightPreventsSelectionButAllowsDisconnect() async throws {
    actor CLI {
        var selected = false
        var changes = [String]()
        var reads = 0
        func externallySelect() { selected = true }
        func run(_ args: [String]) -> Data {
            switch args {
            case ["status", "--json"]:
                reads += 1
                return dnsReport(active: selected, groups:
                    #"{"servers":["1.1.1.1:53"],"domains":[],"enabled":\#(reads == 1)}"#)
            case ["networks", "ls"]: return networks(selected: selected)
            default:
                changes.append(args[1])
                selected = args[1] == "select"
                return Data()
            }
        }
    }
    let cli = CLI()
    let client = NetBird(peerID: "sample-key") { await cli.run($0) }
    let first = try await client.prepare(id: "Home Mini")
    #expect(first.defaultDNS == .ready)
    do {
        _ = try await client.set(true, id: "Home Mini", matching: first.profileID)
        Issue.record("Lost DNS must prevent selection")
    } catch TunnelError.beforeWrite(let reason) {
        #expect(reason.contains("DNS is unavailable"))
    }
    #expect(await cli.changes.isEmpty)
    await cli.externallySelect()
    let off = try await client.set(false, id: "Home Mini", matching: first.profileID)
    #expect(off.activeID == nil)
    #expect(await cli.changes == ["deselect"])
}
