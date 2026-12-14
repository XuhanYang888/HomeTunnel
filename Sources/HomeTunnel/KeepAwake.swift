import Foundation
import IOKit.pwr_mgt

/// Equivalent to caffeinate -i. The assertion belongs to this process only.
final class KeepAwake {
    private var assertion: IOPMAssertionID?
    var enabled: Bool { assertion != nil }

    @discardableResult
    func set(_ enabled: Bool) -> Bool {
        guard enabled != self.enabled else { return true }
        if let assertion {
            guard IOPMAssertionRelease(assertion) == kIOReturnSuccess else { return false }
            self.assertion = nil
        } else {
            var id = IOPMAssertionID()
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "HomeTunnel Keep Awake" as CFString, &id)
            guard result == kIOReturnSuccess else { return false }
            assertion = id
        }
        return true
    }

    deinit { set(false) }
}
