import Foundation
import Testing
@testable import TunnelCore

@Test func finderLaunchUsesCLIForAllOperations() {
    let finder = ["HOME": "/Users/example", "PATH": "/usr/bin:/bin"]
    for args in [["status", "--json"], ["ping", "100.64.0.1"], ["set", "--exit-node=100.64.0.1"], ["set", "--exit-node="]] {
        let child = Tailscale.command(args, environment: finder)
        #expect(child.environment?["TAILSCALE_BE_CLI"] == "1")
        #expect(child.environment?["HOME"] == finder["HOME"])
        #expect(child.arguments == args)
    }
}

@Test func unexpectedStatusOutputGivesActionableError() async {
    for output in ["", "The Tailscale GUI failed to start: Cannot run Tailscale GUI. Another instance is already running.", "{}"] {
        let client = Tailscale { _ in Data(output.utf8) }
        do {
            _ = try await client.status()
            Issue.record("Unexpected output was accepted as a valid Tailscale status")
        } catch {
            #expect(error is TunnelError)
            #expect(error.localizedDescription.contains("Open Tailscale"))
        }
    }
}

private func sample(active: String? = nil, online: Bool = true, extra: Bool = false) -> Data {
    let exit = active.map { #","ExitNodeStatus":{"ID":"\#($0)","Online":\#(online)}"# } ?? ""
    let second = extra ? #","b":{"ID":"b","TailscaleIPs":["100.64.0.2"],"ExitNodeOption":true,"Online":true}"# : ""
    return Data("""
    {"BackendState":"Running","Peer":{"a":{"ID":"a","HostName":"Mini","Online":\(online),
    "TailscaleIPs":["fd7a::1","100.64.0.1"],"ExitNodeOption":true}\(second)}\(exit)}
    """.utf8)
}

@Test func selectOnlyUnambiguousHome() throws {
    let one = try Status(data: sample())
    #expect(one.home(savedID: nil)?.id == "a")
    #expect(one.home(savedID: "missing") == nil)
    let two = try Status(data: sample(extra: true))
    #expect(two.home(savedID: nil) == nil)
    #expect(two.home(savedID: "b")?.address == "100.64.0.2")
    #expect(try one.argument(for: "a", enable: true) == "--exit-node=100.64.0.1")
    #expect(try one.argument(for: "a", enable: false) == nil)
}

@Test func neverReplaceOtherExitNodes() throws {
    let status = try Status(data: sample(active: "other"))
    #expect(throws: TunnelError.self) { try status.argument(for: "a", enable: true) }
    #expect(throws: TunnelError.self) { try status.argument(for: "a", enable: false) }
}

@Test func offlineNodeCanStillBeDisabled() throws {
    let idle = try Status(data: sample(online: false))
    #expect(throws: TunnelError.self) { try idle.argument(for: "a", enable: true) }
    let stuck = try Status(data: sample(active: "a", online: false))
    #expect(try stuck.argument(for: "a", enable: false) == "--exit-node=")
}

@Test func rejectStoppedAndInvalidAddresses() throws {
    #expect(throws: TunnelError.self) { try Status(data: Data(#"{"BackendState":"Stopped"}"#.utf8)) }
    let data = String(decoding: sample(), as: UTF8.self).replacingOccurrences(of: "100.64.0.1", with: "bad")
    let status = try Status(data: Data(data.utf8))
    #expect(throws: TunnelError.self) { try status.argument(for: "a", enable: true) }
}

@Test func peerSelectionFallback() throws {
    let data = Data(#"{"BackendState":"Running","Peer":{"a":{"ID":"a","ExitNode":true}}}"#.utf8)
    let status = try Status(data: data)
    #expect(status.activeID == "a")
    #expect(try status.argument(for: "a", enable: false) == "--exit-node=")
}

@Test func pingOutput() {
    #expect(Tailscale.latency(from: "pong from mini (100.1.2.3) via DERP(tor) in 9.8ms\n") == "10 ms")
    #expect(Tailscale.latency(from: "pong from mini in 540µs") == "<1 ms")
    #expect(Tailscale.latency(from: "timeout") == nil)
}

@Test func wifiSwitching() {
    var policy = WiFiPolicy()
    func check(_ name: String?, routable: Bool = true) -> Bool? {
        policy.observe(ssid: name, home: "Home", routable: routable)
    }
    #expect(check(nil) == nil)
    #expect(check("Airport") == nil)
    #expect(check("Airport", routable: false) == nil)
    #expect(check("Airport") == true)
    policy.manualChange(on: "Airport")
    #expect(check("Airport") == nil)
    #expect(check("Home") == nil)
    #expect(check(nil) == nil)
    #expect(check("Home") == nil)
    #expect(check("Home") == false)
    #expect(check("Home") == nil)
}

@Test func routingRoundTrip() async throws {
    actor Mock {
        var active: String?
        var history: [[String]] = []
        func run(_ args: [String]) -> Data {
            history.append(args)
            if args == ["set", "--exit-node=100.64.0.1"] { active = "a" }
            if args == ["set", "--exit-node="] { active = nil }
            return sample(active: active)
        }
    }
    let mock = Mock()
    let client = Tailscale { await mock.run($0) }
    let on = try await client.set(true, id: "a")
    #expect(on.activeID == "a")
    let off = try await client.set(false, id: "a")
    #expect(off.activeID == nil)
    let read = ["status", "--json"]
    let history = await mock.history
    #expect(history == [read, ["set","--exit-node=100.64.0.1"], read, read, ["set","--exit-node="], read])
}

@Test func addressReadingAvoidsFalseFailures() {
    var reading = AddressReading()
    #expect(reading.state == .waiting)
    #expect(reading.needsRefresh())
    let now = Date()
    reading.finish("203.0.113.8", now: now)
    #expect(!reading.needsRefresh(now: now.addingTimeInterval(29)))
    #expect(reading.needsRefresh(now: now.addingTimeInterval(30)))
    reading.begin()
    #expect(reading.value == "203.0.113.8")
    reading.finish(nil)
    #expect(reading.state == .failed)
    #expect(reading.value == nil)
    reading.begin()
    #expect(reading.state == .waiting)
}

@Test func waitUntilExitNodeIsActuallyActive() async throws {
    actor Delayed {
        var reads = 0
        func invoke(_ args: [String]) -> Data {
            if args.first == "status" { reads += 1 }
            return sample(active: reads >= 3 ? "a" : nil)
        }
    }
    let delayed = Delayed()
    let client = Tailscale { await delayed.invoke($0) }
    let result = try await client.set(true, id: "a")
    #expect(result.activeID == "a")
    #expect(await delayed.reads == 3)
}

@Test func interruptedSelectionOverridesStaleOnlinePeer() throws {
    let data = Data("""
    {"BackendState":"Running","ExitNodeStatus":{"ID":"a","Online":false},
     "Peer":{"a":{"ID":"a","HostName":"Home","Online":true,"TailscaleIPs":["100.64.0.1"],"ExitNodeOption":true}}}
    """.utf8)
    let status = try Status(data: data)
    #expect(status.activeID == "a")
    #expect(status.home(savedID: "a")?.online == false)
    #expect(try status.argument(for: "a", enable: false) == "--exit-node=")
}

@Test func missingPeerDoesNotTrapUsersOnDeadRoute() throws {
    let status = try Status(data: Data(#"{"BackendState":"Running","ExitNodeStatus":{"ID":"a","Online":false}}"#.utf8))
    #expect(status.home(savedID: "a") == nil)
    #expect(try status.argument(for: "a", enable: false) == "--exit-node=")
    #expect(throws: TunnelError.self) { try status.argument(for: "b", enable: false) }
}
