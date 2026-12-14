import Foundation

/// A network name is case-sensitive. Preserve spaces and compare the original
/// bytes, even for visually identical names with different Unicode encodings.
public struct WiFiNetworks: Equatable {
    public private(set) var names: [String] = []

    public init(_ names: [String] = []) {
        for name in names { add(name) }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.names.elementsEqual(rhs.names) { $0.utf8.elementsEqual($1.utf8) }
    }

    public func contains(_ name: String) -> Bool {
        names.contains { $0.utf8.elementsEqual(name.utf8) }
    }

    public static func valid(_ name: String) -> Bool {
        (1...32).contains(name.utf8.count) &&
        name.rangeOfCharacter(from: .controlCharacters) == nil &&
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    public mutating func add(_ name: String) -> Bool {
        guard Self.valid(name), !contains(name) else { return false }
        names.append(name)
        return true
    }

    public mutating func remove(_ name: String) {
        names.removeAll { $0.utf8.elementsEqual(name.utf8) }
    }
}

public struct WiFiSettings {
    public private(set) var networks: WiFiNetworks
    public private(set) var enabled: Bool
    public private(set) var previouslyUsedAwayRule: Bool

    public init(defaults: UserDefaults) {
        // The old homeWiFi was an exclusion. It can never seed an inclusion list.
        let saved = defaults.stringArray(forKey: "selectedWiFiNetworks")
        networks = WiFiNetworks(saved ?? [])
        enabled = !networks.names.isEmpty && defaults.bool(forKey: "autoConnectSelectedWiFi")
        previouslyUsedAwayRule = saved == nil && defaults.bool(forKey: "automation")
    }

    public init(networks: WiFiNetworks, enabled: Bool) {
        self.networks = networks
        self.enabled = enabled && !networks.names.isEmpty
        previouslyUsedAwayRule = false
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(networks.names, forKey: "selectedWiFiNetworks")
        defaults.set(enabled, forKey: "autoConnectSelectedWiFi")
    }
}

/// Apply a rule once per stable network. An idle provider may be connected,
/// but only a connection started by this rule can be released automatically.
public struct WiFiPolicy {
    public enum Route { case idle, automatic, other }

    private var candidate: Data?
    private var applied: Data?
    private var suppressNext = false
    public private(set) var needsConfirmation = false

    public init() {}

    public mutating func invalidateSample() {
        candidate = nil
        needsConfirmation = false
    }

    public mutating func manualChange(on ssid: String?) {
        applied = ssid.map { Data($0.utf8) }
        suppressNext = applied == nil
        invalidateSample()
    }

    public mutating func changeSelection(from old: WiFiNetworks, to new: WiFiNetworks) {
        // Editing an unrelated row must not undo a manual override.
        if let applied, let name = String(data: applied, encoding: .utf8),
           old.contains(name) != new.contains(name) {
            self.applied = nil
        }
        invalidateSample()
    }

    public mutating func observe(ssid: String?, networks: WiFiNetworks, route: Route,
                                 routable: Bool) -> Bool? {
        guard let ssid, WiFiNetworks.valid(ssid) else { invalidateSample(); return nil }
        let key = Data(ssid.utf8)
        guard candidate == key else {
            candidate = key
            needsConfirmation = true
            return nil
        }
        needsConfirmation = false
        if suppressNext {
            suppressNext = false
            applied = key
        }
        guard applied != key else { return nil }
        applied = nil
        let connect = networks.contains(ssid)
        guard route == (connect ? .idle : .automatic) else {
            applied = key
            return nil
        }
        guard routable else { return nil }
        applied = key
        return connect
    }
}
