import Foundation
import SystemConfiguration

/// Compare the default resolver macOS actually uses with the all-domain DNS
/// service installed by NetBird. Split DNS and interface-scoped entries don't
/// determine where an ordinary public hostname is sent.
enum DefaultResolver: Equatable {
    case netBird, tailscale, other

    static func current() async throws -> Self {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        command.arguments = ["--dns"]
        let data = try await CommandOutput.read(command, failure: "Couldn’t check macOS DNS settings.")
        let services = SCDynamicStoreCopyMultiple(nil, nil, ["State:/Network/Service/NetBird-.*/DNS"] as CFArray)
            as? [String: [String: Any]]
        let addresses = (services ?? [:]).values.flatMap { service -> [String] in
            guard let domains = service["SupplementalMatchDomains"] as? [String],
                  domains.contains("") else { return [] }
            return service["ServerAddresses"] as? [String] ?? []
        }
        return identify(String(decoding: data, as: UTF8.self), netBird: Set(addresses))
    }

    static func identify(_ output: String, netBird: Set<String>) -> Self {
        let servers = defaultServers(output)
        guard !servers.isEmpty, !netBird.isEmpty else { return .other }
        if servers.isSubset(of: netBird) { return .netBird }
        if servers.isSubset(of: ["100.100.100.100", "fd7a:115c:a1e0::53"]) { return .tailscale }
        return .other
    }

    static func defaultServers(_ output: String) -> Set<String> {
        for block in output.components(separatedBy: "\n\n") {
            if block.hasPrefix("DNS configuration (for ") { break }
            guard block.hasPrefix("resolver #") else { continue }
            let fields = block.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
            guard !fields.contains(where: { $0.first == "domain" }) else { continue }
            let servers = Set(fields.compactMap { line -> String? in
                guard line.count == 3, line[0].hasPrefix("nameserver["), line[1] == ":" else { return nil }
                return String(line[2])
            })
            return servers
        }
        return []
    }
}

/// Only change Tailscale's local DNS preference for a HomeTunnel-selected
/// NetBird exit. Never write Wi-Fi settings or replace a third-party resolver.
actor NetBirdDNS {
    static let shared = NetBirdDNS()
    static let exitKey = "managedNetBirdDNSExit"
    private let exitProfileKey = "managedNetBirdProfile"
    private let restoreKey = "restoreTailscaleDNSFor"
    private let defaults: UserDefaults
    private let tailscale: Tailscale
    private let resolver: @Sendable () async throws -> DefaultResolver
    private var pending: Task<Void, Error>?
    private var needsReconnect = false

    init(suite: String? = nil, tailscale: Tailscale = Tailscale(),
         resolver: @escaping @Sendable () async throws -> DefaultResolver = { try await DefaultResolver.current() }) {
        self.defaults = suite.map { UserDefaults(suiteName: $0)! } ?? .standard
        self.tailscale = tailscale
        self.resolver = resolver
    }

    enum Action {
        case begin(Status)
        case refresh(Status, verified: Bool)
        case suspend
        case finish
    }

    // A network notification can cancel a refresh or start another one while
    // a CLI write is in progress. Finish and verify each write before the next.
    func update(_ action: Action) async throws {
        let prior = pending
        let task = Task {
            _ = await prior?.result
            try await perform(action)
        }
        pending = task
        try await task.value
    }

    private func perform(_ action: Action) async throws {
        switch action {
        case .begin(let status):
            guard let id = status.activeID else { throw CancellationError() }
            defaults.set(status.profileID, forKey: exitProfileKey)
            defaults.set(id, forKey: Self.exitKey)
            guard defaults.synchronize() else { throw conflict }
            try await useNetBird(status)
        case let .refresh(status, verified):
            guard let managed = defaults.string(forKey: Self.exitKey) else { return }
            guard status.activeID == managed else { return try await restore(ending: true) }
            if let original = defaults.string(forKey: exitProfileKey), original != status.profileID {
                try await restore(ending: true)
                throw TunnelError.message("NetBird account changed. Verify DNS before reconnecting.")
            }
            guard verified else { return try await restore(ending: false) }
            do {
                try await useNetBird(status)
            } catch {
                // DNS can disappear while the exit is still up, for example
                // if the admin removes the group’s all-domain nameserver.
                try await restore(ending: false)
                throw error
            }
        case .suspend:
            try await restore(ending: false)
        case .finish:
            try await restore(ending: true)
        }
    }

    static func requireDefault(_ status: Status) throws {
        switch status.defaultDNS {
        case .ready: return
        case .missing: throw TunnelError.message("Assign an all-domain nameserver to this Mac in NetBird.")
        case .unavailable: throw TunnelError.message("NetBird DNS is unavailable. Check the nameserver status in NetBird and try again.")
        }
    }

    private let conflict = TunnelError.message("macOS isn’t using NetBird DNS. Check your VPN and DNS settings.")

    private func useNetBird(_ status: Status) async throws {
        try Self.requireDefault(status)
        switch try await resolver() {
        case .netBird: return
        case .other: throw conflict
        case .tailscale: break
        }
        // Do not keep undoing a manual change made during a session.
        if needsReconnect || defaults.string(forKey: restoreKey) != nil {
            needsReconnect = true
            throw TunnelError.message("Tailscale DNS is active. Reconnect to use NetBird DNS.")
        }
        let state = try await tailscale.status()
        guard state.activeID == nil, let profile = state.localID, !profile.isEmpty,
              try await tailscale.acceptsDNS(),
              try await tailscale.status().localID == profile else { throw conflict }

        // Record ownership BEFORE the write, including the identity of the
        // Tailscale profile. A failed command may still have changed the setting.
        defaults.set(profile, forKey: restoreKey)
        guard defaults.synchronize() else { throw conflict }
        // A failed write or verification must not trigger a write/restore
        // loop on the resulting macOS network notifications.
        needsReconnect = true
        try await writeDNS(false, profile: profile)
        for _ in 0..<12 {
            if try await resolver() == .netBird {
                needsReconnect = false
                return
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw conflict
    }

    // The CLI targets the current profile. Bracket each write, including
    // restoration, and keep the original marker if the account changes.
    private func writeDNS(_ enabled: Bool, profile: String) async throws {
        let preference = try await tailscale.acceptsDNS()
        let current = try await tailscale.status()
        guard current.localID == profile, enabled || current.activeID == nil else { throw TunnelError.dnsRestore }
        if preference == enabled {
            // A concurrent opt-out before our write belongs to the user.
            if !enabled {
                defaults.removeObject(forKey: restoreKey)
                throw conflict
            }
            return
        }
        try await tailscale.setDNS(enabled)
        guard try await tailscale.status().localID == profile else { throw TunnelError.dnsRestore }
    }

    private func restore(ending: Bool) async throws {
        if let profile = defaults.string(forKey: restoreKey) {
            do {
                guard try await tailscale.status().localID == profile else {
                    throw TunnelError.message("Tailscale account changed.")
                }
                if try await !tailscale.acceptsDNS() { try await writeDNS(true, profile: profile) }
                guard try await tailscale.status().localID == profile else { throw TunnelError.dnsRestore }
            } catch {
                // Keep the record for the next refresh or launch.
                throw TunnelError.dnsRestore
            }
            defaults.removeObject(forKey: restoreKey)
        }
        if ending, defaults.string(forKey: Self.exitKey) != nil {
            needsReconnect = false
            defaults.removeObject(forKey: Self.exitKey)
            defaults.removeObject(forKey: exitProfileKey)
        }
    }
}
