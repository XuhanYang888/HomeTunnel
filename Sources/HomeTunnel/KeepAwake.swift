import Foundation
import IOKit.pwr_mgt

/// Own only this process's idle-sleep assertions. A separate system hold
/// survives switching to Mac Only or intentionally turning the screen off.
final class KeepAwake {
    enum Mode: String, CaseIterable {
        case macAndDisplay = "Mac and Display"
        case macOnly = "Mac Only"

        var help: String {
            switch self {
            case .macAndDisplay: "Keep this Mac and its display awake until switched off or HomeTunnel quits."
            case .macOnly: "Keep this Mac awake until switched off or HomeTunnel quits. The display can sleep."
            }
        }
    }

    struct Assertions {
        var create: (String) -> IOPMAssertionID?
        var active: (IOPMAssertionID, String) -> Bool
        var release: (IOPMAssertionID) -> Bool

        static func system() -> Self {
            Self(create: { type in
                var id = IOPMAssertionID()
                let result = IOPMAssertionCreateWithName(
                    type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "HomeTunnel Keep Awake" as CFString, &id)
                return result == kIOReturnSuccess ? id : nil
            }, active: { id, type in
                let info = IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any]
                return info?[kIOPMAssertionTypeKey] as? String == type &&
                    info?[kIOPMAssertionLevelKey] as? Int == Int(kIOPMAssertionLevelOn)
            }, release: { id in
                IOPMAssertionRelease(id) == kIOReturnSuccess ||
                    IOPMAssertionCopyProperties(id)?.takeRetainedValue() == nil
            })
        }
    }

    private let assertions: Assertions
    private var holds: [String: IOPMAssertionID] = [:]
    var enabled: Bool { !holds.isEmpty }

    init(assertions: Assertions = .system()) {
        self.assertions = assertions
    }

    // Revalidate IDs on wake. An ID kept in memory isn't proof the
    // corresponding assertion still exists in the power manager.
    private func ensure(_ type: String) -> Bool {
        if let id = holds[type] {
            if assertions.active(id, type) { return true }
            guard release(type) else { return false }
        }
        guard let id = assertions.create(type) else { return false }
        holds[type] = id
        return true
    }

    private func release(_ type: String) -> Bool {
        guard let id = holds[type] else { return true }
        guard assertions.release(id) else { return false }
        holds[type] = nil
        return true
    }

    @discardableResult
    func set(_ mode: Mode?) -> Bool {
        let system = kIOPMAssertPreventUserIdleSystemSleep
        let display = kIOPMAssertPreventUserIdleDisplaySleep
        guard let mode else {
            // Always attempt both releases, even if one fails.
            let releasedDisplay = release(display)
            return release(system) && releasedDisplay
        }
        let wasEnabled = enabled
        guard ensure(system) else { return false }
        if mode == .macOnly { return release(display) }
        guard ensure(display) else {
            if !wasEnabled { _ = release(system) }
            return false
        }
        return true
    }

    deinit { set(nil) }
}
