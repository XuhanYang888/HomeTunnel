import Foundation
import Testing
@testable import TunnelCore

@Test func oldAwayRuleCannotTurnHomeIntoAnAutoConnectNetwork() throws {
    let suite = "app.hometunnel.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clean = WiFiSettings(defaults: defaults)
    #expect(!clean.enabled && !clean.previouslyUsedAwayRule)
    defaults.set(true, forKey: "automation")
    defaults.set("Home", forKey: "homeWiFi")
    let upgraded = WiFiSettings(defaults: defaults)
    #expect(upgraded.previouslyUsedAwayRule)
    #expect(!upgraded.enabled && upgraded.networks.names.isEmpty)

    let selected = WiFiNetworks(["Airport", "Phone", "Airport"])
    WiFiSettings(networks: selected, enabled: true).save(to: defaults)
    let restored = WiFiSettings(defaults: defaults)
    #expect(restored.enabled && !restored.previouslyUsedAwayRule)
    #expect(restored.networks.names == ["Airport", "Phone"])
    WiFiSettings(networks: selected, enabled: false).save(to: defaults)
    let paused = WiFiSettings(defaults: defaults)
    #expect(!paused.enabled && paused.networks == selected)

    WiFiSettings(networks: WiFiNetworks(), enabled: true).save(to: defaults)
    let removed = WiFiSettings(defaults: defaults)
    #expect(!removed.enabled && !removed.previouslyUsedAwayRule)
    defaults.set(true, forKey: "autoConnectSelectedWiFi")
    defaults.set(["", "   "], forKey: "selectedWiFiNetworks")
    #expect(!WiFiSettings(defaults: defaults).enabled)
}

@Test func networkNamesAreExactAndBounded() {
    var list = WiFiNetworks(["Office", " Office ", "office", "Office"])
    func add(_ name: String) -> Bool { list.add(name) }
    #expect(list.names.count == 3)
    #expect(!list.contains("OFFICE"))
    #expect(!add("Office"))
    #expect(!add("   "))
    #expect(!add("A\nB"))
    #expect(!add("A\0B"))
    #expect(add(String(repeating: "é", count: 16)))
    #expect(!add(String(repeating: "é", count: 17)))
    #expect(add("Café"))
    #expect(!list.contains("Cafe\u{301}"))
    #expect(add("Cafe\u{301}"))
    list.remove("Café")
    #expect(list.contains("Cafe\u{301}"))
    #expect(!list.contains("Café"))
    list.remove("Office")
    #expect(!list.contains("Office"))
    #expect(list.contains("office") && list.contains(" Office "))
}

@Test func selectedWiFiConfirmsBeforeChangingRoute() {
    var policy = WiFiPolicy()
    let networks = WiFiNetworks(["Airport", "Phone"])
    func read(_ ssid: String?, _ route: WiFiPolicy.Route = .idle, ready: Bool = true) -> Bool? {
        policy.observe(ssid: ssid, networks: networks, route: route, routable: ready)
    }
    #expect(read("Home") == nil)
    #expect(read("Home") == nil)
    #expect(read("Airport") == nil)
    #expect(policy.needsConfirmation)
    #expect(read(nil) == nil)
    #expect(!policy.needsConfirmation)
    #expect(read("Airport") == nil)
    #expect(read("Airport", ready: false) == nil)
    #expect(read("Airport") == true)
    #expect(read("Airport") == nil)
    #expect(read("Phone", .automatic) == nil)
    #expect(read("Phone", .automatic) == nil)
    #expect(read("", .automatic) == nil)
    #expect(read("Home", .automatic) == nil)
    policy.invalidateSample() // sleep or path changed between samples
    #expect(read("Home", .automatic) == nil)
    #expect(read("Home", .automatic) == false)
    #expect(read("Home", .automatic) == nil)
}

@Test func neverAdoptManualOrExternalExit() {
    var policy = WiFiPolicy()
    for ssid in ["Office", "Office", "Guest", "Guest", "Home", "Home"] {
        let action = policy.observe(ssid: ssid, networks: WiFiNetworks(["Office"]),
                                    route: .other, routable: true)
        #expect(action == nil)
    }
}

@Test func manualOffSurvivesUnrelatedEditsAndTransientReadings() {
    var policy = WiFiPolicy()
    var networks = WiFiNetworks(["Office"])
    func read(_ name: String?) -> Bool? {
        policy.observe(ssid: name, networks: networks, route: .idle, routable: true)
    }
    policy.manualChange(on: "Office")
    #expect(read("Office") == nil)
    #expect(read("Office") == nil)
    #expect(read("Phone") == nil)
    #expect(read(nil) == nil)
    let old = networks
    networks.add("Phone")
    policy.changeSelection(from: old, to: networks)
    #expect(read("Office") == nil)
    #expect(read("Office") == nil)
    #expect(read("Phone") == nil)
    #expect(read("Phone") == true)
    policy.manualChange(on: nil)
    #expect(read("Phone") == nil)
    #expect(read("Phone") == nil)
    #expect(read("Office") == nil)
    #expect(read("Office") == true)
}

@Test func editingCurrentNetworkReevaluatesOnlyAfterConfirmation() {
    var policy = WiFiPolicy()
    let empty = WiFiNetworks()
    let selected = WiFiNetworks(["Campus"])
    func read(_ list: WiFiNetworks, _ route: WiFiPolicy.Route) -> Bool? {
        policy.observe(ssid: "Campus", networks: list, route: route, routable: true)
    }
    #expect(read(empty, .idle) == nil)
    #expect(read(empty, .idle) == nil)
    policy.changeSelection(from: empty, to: selected)
    #expect(read(selected, .idle) == nil)
    #expect(read(selected, .idle) == true)
    policy.changeSelection(from: selected, to: empty)
    #expect(read(empty, .automatic) == nil)
    #expect(read(empty, .automatic) == false)
}
