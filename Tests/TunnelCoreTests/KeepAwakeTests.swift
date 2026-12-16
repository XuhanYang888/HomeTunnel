import Foundation
import IOKit.pwr_mgt
import Testing
@testable import HomeTunnel
@testable import TunnelCore

private final class PowerFixture {
    var holds: [IOPMAssertionID: String] = [:]
    var acquisitions: IOPMAssertionID = 0
    var blockCreation: String?
    var blockRelease: String?

    func makePower() -> KeepAwake {
        KeepAwake(assertions: .init(create: { [self] type in
            guard blockCreation != type else { return nil }
            acquisitions += 1
            holds[acquisitions] = type
            return acquisitions
        }, active: { [self] id, type in
            holds[id] == type
        }, release: { [self] id in
            if let blockRelease, holds[id] == blockRelease { return false }
            holds[id] = nil
            return true
        }))
    }
}

@Test func awakeModeChangesReleaseOnlyTheDisplayHold() {
    let fixture = PowerFixture()
    let power = fixture.makePower()
    #expect(!power.enabled)
    #expect(power.set(.macAndDisplay))
    #expect(power.set(.macAndDisplay))
    #expect(fixture.acquisitions == 2)
    #expect(Set(fixture.holds.values) == [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep])
    #expect(power.set(.macOnly))
    #expect(fixture.holds == [1: kIOPMAssertPreventUserIdleSystemSleep])
    #expect(power.set(.macAndDisplay))
    #expect(fixture.acquisitions == 3)
    #expect(power.set(nil))
    #expect(power.set(nil))
    #expect(!power.enabled && fixture.holds.isEmpty)
}

@Test func awakeStartRollsBackAndFailedOffRemainsRetryable() {
    let fixture = PowerFixture()
    let power = fixture.makePower()
    fixture.blockCreation = kIOPMAssertPreventUserIdleDisplaySleep
    #expect(!power.set(.macAndDisplay))
    #expect(!power.enabled && fixture.holds.isEmpty)
    fixture.blockCreation = nil
    #expect(power.set(.macAndDisplay))
    fixture.blockRelease = kIOPMAssertPreventUserIdleDisplaySleep
    #expect(!power.set(nil))
    #expect(power.enabled && Array(fixture.holds.values) == [kIOPMAssertPreventUserIdleDisplaySleep])
    fixture.blockRelease = nil
    #expect(power.set(nil))
    #expect(!power.enabled && fixture.holds.isEmpty)
}

@Test func awakeReleasesBothHoldsOnDeinit() {
    let fixture = PowerFixture()
    do {
        let power = fixture.makePower()
        #expect(power.set(.macAndDisplay))
        withExtendedLifetime(power) { #expect(fixture.holds.count == 2) }
    }
    #expect(fixture.holds.isEmpty)
}

@Test @MainActor func awakeSurvivesNetworkChangesAndRechecksAfterWake() async throws {
    let suite = "Power.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let fixture = PowerFixture()
    let router = Routing(tailscale: FakeProvider("ts"), netBird: FakeProvider("nb"), check: { _ in false })
    let model = TunnelModel(defaults: defaults, power: fixture.makePower(), makeRouter: { _ in router })
    #expect(!model.awake && model.awakeMode == .macAndDisplay)
    model.keepAwake(true)
    model.setVisible(true)
    model.setVisible(false)
    model.updatePath(interfaces: [], wireless: false, disconnected: true)
    model.updatePath(interfaces: ["en0"], wireless: true, disconnected: false)
    #expect(model.awake && fixture.acquisitions == 2)
    model.willSleep()
    fixture.holds = fixture.holds.filter { $0.value != kIOPMAssertPreventUserIdleDisplaySleep }
    model.wake()
    #expect(fixture.acquisitions == 3 && fixture.holds.count == 2)
    #expect(model.awake && model.powerError == nil)
    model.chooseAwakeMode(.macOnly)
    #expect(model.awake && fixture.holds.count == 1)
    try await model.stop()
    #expect(fixture.holds.isEmpty)
    let relaunched = TunnelModel(defaults: defaults, power: fixture.makePower(), makeRouter: { _ in router })
    #expect(!relaunched.awake && relaunched.awakeMode == .macOnly)
    relaunched.keepAwake(true)
    #expect(fixture.holds.count == 1)
    relaunched.chooseAwakeMode(.macAndDisplay)
    #expect(fixture.holds.count == 2)
    try await relaunched.stop()
    #expect(fixture.holds.isEmpty)
}

@Test @MainActor func awakeFailedOffNeverReactivatesAtWake() {
    let fixture = PowerFixture()
    let suite = "Power.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = TunnelModel(defaults: defaults, power: fixture.makePower())
    model.keepAwake(true)
    fixture.blockRelease = kIOPMAssertPreventUserIdleSystemSleep
    model.keepAwake(false)
    #expect(model.awake && model.powerError != nil)
    fixture.blockRelease = nil
    model.willSleep()
    model.wake()
    #expect(!model.awake && model.powerError == nil)
    #expect(fixture.holds.isEmpty && fixture.acquisitions == 2)
}

@Test func awakeSystemCanReadAndReleaseItsOwnAssertions() throws {
    let io = KeepAwake.Assertions.system()
    var created: [String: IOPMAssertionID] = [:]
    var tracked = io
    tracked.create = { type in
        let id = io.create(type)
        created[type] = id
        return id
    }
    let power = KeepAwake(assertions: tracked)
    defer { power.set(nil) }
    try #require(power.set(.macAndDisplay))
    let system = try #require(created[kIOPMAssertPreventUserIdleSystemSleep])
    let display = try #require(created[kIOPMAssertPreventUserIdleDisplaySleep])
    #expect(io.active(system, kIOPMAssertPreventUserIdleSystemSleep))
    #expect(io.active(display, kIOPMAssertPreventUserIdleDisplaySleep))
    #expect(power.set(.macAndDisplay))
    #expect(created[kIOPMAssertPreventUserIdleDisplaySleep] == display)
    #expect(power.set(.macOnly))
    #expect(!io.active(display, kIOPMAssertPreventUserIdleDisplaySleep))
    #expect(io.active(system, kIOPMAssertPreventUserIdleSystemSleep))
    #expect(power.set(nil))
    #expect(!io.active(system, kIOPMAssertPreventUserIdleSystemSleep))
}
