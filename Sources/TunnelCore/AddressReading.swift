import Foundation

/// Keep the last verified address only for the current route, briefly.
public struct AddressReading: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case waiting
        case address(String)
        case failed
    }

    public private(set) var state: State = .waiting
    private var completed: Date?

    public init() {}

    public mutating func finish(_ value: String?, now: Date = .now) {
        completed = now
        state = value.map(State.address) ?? .failed
    }

    public var value: String? {
        if case .address(let value) = state { return value }
        return nil
    }

    public func needsRefresh(now: Date = .now) -> Bool {
        guard let completed else { return true }
        let age = now.timeIntervalSince(completed)
        return age < 0 || age >= 30
    }

    public mutating func begin() {
        if state == .failed { state = .waiting }
    }
}
