import Foundation
import Darwin

public enum Provider: String, CaseIterable, Sendable {
    case tailscale = "Tailscale"
    case netBird = "NetBird"

    public var other: Self { self == .tailscale ? .netBird : .tailscale }
    public var app: URL { self == .tailscale ? Tailscale.app : NetBird.app }
    public var installed: Bool {
        self == .tailscale ? FileManager.default.fileExists(atPath: app.path) : NetBird.executable != nil
    }
}

public protocol RoutingClient: Sendable {
    func status() async throws -> Status
    func prepare(id: String) async throws -> Status
    func set(_ enabled: Bool, id: String) async throws -> Status
    func set(_ enabled: Bool, id: String, matching profile: String?) async throws -> Status
}

public extension RoutingClient {
    func set(_ enabled: Bool, id: String, matching profile: String?) async throws -> Status {
        try await set(enabled, id: id)
    }

    func prepare(id: String) async throws -> Status { try await status() }
}

extension RoutingClient {
    func preflight(_ enabled: Bool, id: String, profile: String?) async throws -> Status {
        do {
            let before = try await status()
            guard before.profileID == profile, before.activeID == (enabled ? nil : id) else {
                if !enabled, before.activeID == nil, before.profileID == profile { return before }
                throw TunnelError.message("The provider account or exit changed.")
            }
            if enabled {
                guard let home = before.home(savedID: id), home.online, home.available else {
                    throw TunnelError.message("Check the home exit and peer.")
                }
            }
            return before
        } catch {
            throw TunnelError.beforeWrite(error.localizedDescription)
        }
    }
}

public struct Connection: Sendable {
    public let provider: Provider
    public let status: Status
}

/// Keep a fixed provider/peer configuration for the duration of a transition.
/// TunnelModel serializes transitions from the switch, hotkey and automation.
public struct Routing: Sendable {
    private let tailscale: any RoutingClient
    private let netBird: any RoutingClient
    private let dns: NetBirdDNS?
    private let check: @Sendable (String?) async -> Bool
    public let ipv6OutsideTunnel: @Sendable () async -> Bool
    private let installed: @Sendable (Provider) -> Bool

    public init(peerID: String?) {
        self.init(tailscale: Tailscale(), netBird: NetBird(peerID: peerID), dns: .shared,
                  installed: { $0.installed }, ipv6OutsideTunnel: { await SystemRoute.ipv6OutsideTunnel() },
                  check: { await SystemRoute.matches($0) })
    }

    init(tailscale: any RoutingClient, netBird: any RoutingClient, dns: NetBirdDNS? = nil,
         installed: @escaping @Sendable (Provider) -> Bool = { _ in true },
         ipv6OutsideTunnel: @escaping @Sendable () async -> Bool = { false },
         check: @escaping @Sendable (String?) async -> Bool) {
        self.tailscale = tailscale
        self.netBird = netBird
        self.dns = dns
        self.installed = installed
        self.ipv6OutsideTunnel = ipv6OutsideTunnel
        self.check = check
    }

    public func client(_ provider: Provider) -> any RoutingClient {
        provider == .tailscale ? tailscale : netBird
    }

    public func verified(_ status: Status) async -> Bool {
        guard let active = status.activeID, let local = status.localAddress,
              status.home(savedID: active)?.online == true else { return false }
        return await check(local)
    }

    private func requireIdle(_ provider: Provider) async throws {
        guard installed(provider) else { return }
        do {
            guard try await client(provider).status().activeID == nil else {
                throw TunnelError.message("Disconnect the exit in \(provider.rawValue) before switching.")
            }
        } catch TunnelError.inactive { return }
    }

    public func smartHostAlias(_ provider: Provider, trustedPrimary: String?) async -> String? {
        guard provider == .netBird, let trustedPrimary,
              let ts = try? await tailscale.status() else { return nil }
        return ts.home(savedID: trustedPrimary)?.address
    }

    /// Smart Routing uses only the mesh peer. Never select, release or
    /// replace an exit here. Require two offline reports before falling back.
    public func smartDestination(_ provider: Provider, id: String, backupID: String?,
                                 trustedPrimary: String?, profile: String? = nil) async throws -> SmartDestination {
        let primary = client(provider)
        let first = try await primary.prepare(id: id)
        guard profile == nil || first.profileID == profile, first.activeID == nil, let home = first.home(savedID: id), home.available,
              let address = home.address else {
            throw TunnelError.message("Disconnect other exits and check your home device.")
        }
        try await requireIdle(provider.other)
        try await waitForDirectRoute()
        if home.online {
            let alias = await smartHostAlias(provider, trustedPrimary: trustedPrimary)
            return SmartDestination(provider: provider, status: first, address: address, alias: alias)
        }
        guard provider == .tailscale, let backupID else { throw TunnelError.message("Your home device is offline.") }
        try await Task.sleep(for: .milliseconds(450))
        let second = try await primary.status()
        guard second.profileID == first.profileID, second.activeID == nil, let same = second.home(savedID: id), same.available,
              same.address == address else { throw CancellationError() }
        if same.online { return SmartDestination(provider: provider, status: second, address: address, alias: nil) }
        let spare = try await netBird.prepare(id: backupID)
        guard spare.activeID == nil, let peer = spare.home(savedID: backupID), peer.online,
              peer.available, let ip = peer.address else {
            throw TunnelError.message("Check the backup home peer in NetBird.")
        }
        return SmartDestination(provider: .netBird, status: spare, address: ip, alias: address)
    }

    public func disconnect(_ provider: Provider, id: String, profile: String? = nil) async throws -> Status {
        let target = client(provider)
        let before = try await target.status()
        guard profile == nil || before.profileID == profile else {
            throw TunnelError.message("The provider account changed. Check the original account.")
        }
        guard before.activeID == nil || before.activeID == id else {
            throw TunnelError.message("Another exit is selected. Check the provider.")
        }
        let result: Status
        do {
            result = try await target.set(false, id: id, matching: before.profileID)
        } catch {
            // A lost command reply can still mean that the daemon committed Off.
            guard let current = await Task.detached(operation: { try? await target.status() }).value,
                  current.profileID == before.profileID, current.activeID == nil else { throw error }
            result = current
        }
        guard result.profileID == before.profileID, result.activeID == nil else {
            throw TunnelError.unconfirmed("Check the exit in \(provider.rawValue).")
        }
        if provider == .netBird { try await dns?.update(.finish) }
        return result
    }

    public static var managedNetBirdExit: String? {
        UserDefaults.standard.string(forKey: NetBirdDNS.exitKey)
    }

    /// Reconcile on launch, wake, network changes and provider-side disconnects.
    public func refreshDNS(_ provider: Provider, status: Status, verified: Bool) async throws {
        try Task.checkCancellation()
        try await dns?.update(provider == .netBird ? .refresh(status, verified: verified) : .finish)
    }

    /// Preserve the selected exit across Quit, but never leave a preference
    /// override unattended. Resume only after verifying that exit on launch.
    public func suspendDNS() async throws {
        try await dns?.update(.suspend)
    }

    private func requireDNS(_ status: Status) throws {
        if dns != nil { try NetBirdDNS.requireDefault(status) }
    }

    /// Fallback is one-way and only follows two explicit offline reports.
    /// Login errors, malformed data, slow probes and lost API access propagate.
    public func connect(_ provider: Provider, id: String, backupID: String? = nil,
                        replacingOwned: Bool = false, profile: String? = nil) async throws -> Connection {
        let primary = client(provider)
        let first = try await primary.prepare(id: id)
        guard profile == nil || profile == first.profileID else {
            throw TunnelError.beforeWrite("The provider account changed. Check the current account.")
        }
        guard first.activeID == nil || (replacingOwned && first.activeID == id) else {
            throw TunnelError.message("An exit is already selected in \(provider.rawValue).")
        }
        guard let home = first.home(savedID: id), home.available else {
            throw TunnelError.message("Choose an available exit in Settings.")
        }
        if home.online {
            if replacingOwned {
                guard first.activeID == id else { throw CancellationError() }
                if await verified(first) { return Connection(provider: provider, status: first) }
                // The provider may still list our exit after wake while the
                // kernel has already reverted to a direct route. Never cycle
                // an exit when a different VPN is carrying the traffic.
                try await requireIdle(provider.other)
                guard first.localAddress != nil, await check(nil) else { throw CancellationError() }
                if provider == .netBird { try requireDNS(first) }
                try Task.checkCancellation()
                guard try await primary.status().activeID == id else { throw CancellationError() }
                _ = try await disconnect(provider, id: id, profile: first.profileID)
                try Task.checkCancellation()
                try await requireIdle(provider.other)
                return try await activate(provider, id: id, profile: first.profileID)
            }
            try await requireIdle(provider.other)
            if provider == .netBird { try requireDNS(first) }
            return try await activate(provider, id: id, profile: first.profileID)
        }
        guard provider == .tailscale, let backupID else {
            throw TunnelError.message("Your home device is offline.")
        }

        try await Task.sleep(for: .milliseconds(450))
        let backup = try await netBird.prepare(id: backupID)
        guard backup.activeID == nil, let candidate = backup.home(savedID: backupID),
              candidate.available, candidate.online else {
            throw TunnelError.message("Check the backup exit and home peer in NetBird.")
        }
        let latest = try await primary.status()
        guard latest.profileID == first.profileID, latest.activeID == (replacingOwned ? id : nil),
              let target = latest.home(savedID: id), target.available else { throw CancellationError() }
        if target.online {
            if replacingOwned {
                guard await verified(latest) else { throw CancellationError() }
                return Connection(provider: provider, status: latest)
            }
            try await requireIdle(provider.other)
            return try await activate(provider, id: id, profile: first.profileID)
        }
        try Task.checkCancellation()
        try requireDNS(backup)
        if replacingOwned {
            _ = try await disconnect(provider, id: id, profile: first.profileID)
        }
        do {
            try await requireIdle(provider)
            return try await activate(.netBird, id: backupID, profile: backup.profileID)
        } catch {
            // Restore a recovered primary only if neither client has since
            // selected an exit. Respect manual Off and cancelled transitions.
            if case TunnelError.gatewayMismatch = error { throw error }
            if replacingOwned, !Task.isCancelled,
               let now = try? await primary.status(), now.activeID == nil,
               now.home(savedID: id)?.online == true,
               (try? await requireIdle(.netBird)) != nil, await check(nil) {
                return try await activate(provider, id: id, profile: first.profileID)
            }
            throw error
        }
    }

    private func waitForDirectRoute() async throws {
        // A just-released tunnel can take a moment to disappear from the kernel.
        for retry in 0...4 {
            try Task.checkCancellation()
            if await check(nil) { break }
            guard retry < 4 else { throw TunnelError.message("Another tunnel is routing traffic. Check your VPN settings.") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    private func activate(_ provider: Provider, id: String, profile: String?) async throws -> Connection {
        let target = client(provider)
        let before = try await target.status()
        guard before.activeID == nil, before.profileID == profile else {
            throw TunnelError.message("The exit changed. Check \(provider.rawValue) before trying again.")
        }
        if provider == .netBird { try requireDNS(before) }
        try await waitForDirectRoute()
        try await dns?.update(.finish)
        try Task.checkCancellation()
        do {
            // Finish the bounded provider command even if the enclosing request
            // is cancelled, so we know whether it needs to be undone.
            let result = try await Task.detached {
                try await target.set(true, id: id, matching: profile)
            }.value
            guard result.profileID == profile, result.activeID == id else { throw CancellationError() }
            try Task.checkCancellation()
            try await requireIdle(provider.other)
            for _ in 0..<8 {
                try Task.checkCancellation()
                let current = try await target.status()
                guard current.activeID == id, current.profileID == profile else { throw TunnelError.message("The selected exit changed.") }
                if provider == .netBird, current.gateway == .wrongPeer || current.gateway == .multiple {
                    throw TunnelError.gatewayMismatch
                }
                if await verified(current) {
                    try Task.checkCancellation()
                    if provider == .netBird, let dns {
                        try await dns.update(.begin(current))
                        try Task.checkCancellation()
                        let after = try await target.status()
                        if after.gateway == .multiple || after.gateway == .wrongPeer { throw TunnelError.gatewayMismatch }
                        try requireDNS(after)
                        guard after.activeID == id, after.profileID == profile, await verified(after) else {
                            throw TunnelError.message("The NetBird route changed while switching DNS.")
                        }
                        try await requireIdle(.tailscale)
                        try Task.checkCancellation()
                        return Connection(provider: provider, status: after)
                    }
                    return Connection(provider: provider, status: current)
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw TunnelError.message("Couldn’t verify the home route. Check your VPN settings.")
        } catch {
            // Only roll back after dispatch. An exit already selected by another
            // controller at the final preflight never belongs to this attempt.
            if case TunnelError.beforeWrite = error { throw error }
            let cleaned = await Task.detached {
                guard let current = try? await target.status(), current.profileID == profile else { return false }
                guard current.activeID == id else { return true }
                _ = try? await target.set(false, id: id, matching: profile)
                guard let after = try? await target.status() else { return false }
                return after.profileID == profile && after.activeID == nil
            }.value
            if provider == .netBird { try await dns?.update(.finish) }
            if !cleaned { throw TunnelError.unconfirmed("Check \(provider.rawValue). The exit may still be selected.") }
            throw error
        }
    }
}

enum SystemRoute {
    // Probe both halves of IPv4 without sending packets. A tunnel may install
    // two /1 routes instead of replacing the default route.
    static func matches(_ address: String?) async -> Bool {
        async let low = route("1.1.1.1")
        async let high = route("208.67.222.222")
        guard let first = await low, let second = await high, first == second else { return false }
        guard let address else { return !first.hasPrefix("utun") && !first.hasPrefix("ppp") && !first.hasPrefix("ipsec") }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let start = list else { return false }
        defer { freeifaddrs(start) }
        for entry in sequence(first: start, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            guard let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                  String(cString: item.ifa_name) == first else { continue }
            var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &ip, socklen_t(ip.count), nil, 0, NI_NUMERICHOST) == 0,
               String(cString: ip) == address { return true }
        }
        return false
    }

    // Compare only after the IPv4 exit has been verified. A missing IPv6
    // route is inconclusive, while a different interface warrants a warning.
    static func ipv6OutsideTunnel() async -> Bool {
        async let ipv6 = route("2606:4700:4700::1111")
        async let ipv4 = route("1.1.1.1")
        guard let v6 = await ipv6, let v4 = await ipv4 else { return false }
        return v6 != v4 && v6 != "lo0"
    }

    static func route(_ ip: String) async -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/route")
        process.arguments = ["-n", "get"] + (ip.contains(":") ? ["-inet6"] : []) + [ip]
        guard let data = try? await CommandOutput.read(process, failure: "Can’t check the system route.") else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2 && fields[0] == "interface:" { return String(fields[1]) }
        }
        return nil
    }
}
