import Foundation
import Darwin

public struct NetBirdPeer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let address: String
    public let online: Bool
    public let onDemand: Bool
    public let carriesExit: Bool
    public let latency: String?
}

private struct Overview: Decodable {
    let daemonStatus: String
    let lazyConnectionEnabled: Bool?
    let netbirdIp: String?
    let publicKey: String?
    let dnsServers: [Nameservers]?
    struct Nameservers: Decodable {
        let availability: Status.DefaultDNS

        private enum Keys: String, CodingKey { case enabled, servers, domains, error }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            let enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled)
            let servers = try fields.decodeIfPresent([String].self, forKey: .servers)
            let domains = try fields.decodeIfPresent([String].self, forKey: .domains)
            let error = try fields.decodeIfPresent(String.self, forKey: .error)
            // NetBird emits null or [] for all domains. An unknown schema
            // that omits the field supplies no evidence of a global resolver.
            guard servers?.contains(where: { !$0.isEmpty }) == true,
                  fields.contains(.domains), domains?.isEmpty != false else {
                availability = .missing
                return
            }
            availability = enabled == true && error?.isEmpty != false ? .ready : .unavailable
        }
    }
    let peers: Peers?
    struct Peers: Decodable { let details: [Peer]? }
    struct Peer: Decodable {
        let publicKey: String
        let fqdn: String
        let netbirdIp: String
        let status: String
        let networks: [String]?
        let latency: Int64?
    }
}

struct ExitNetwork: Equatable {
    let id: String
    let selected: Bool

    // 'networks ls' has no JSON mode. Reject unfamiliar or ambiguous output
    // instead of mistaking a parse error for permission to replace a route.
    static func parse(_ data: Data) throws -> [Self] {
        let invalid = TunnelError.message("Can’t read NetBird routes. Check the NetBird version and exit nodes.")
        guard let text = String(data: data, encoding: .utf8) else { throw invalid }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines == ["No networks available."] { return [] }
        guard lines.first == "Available Networks:", lines.count > 1 else { throw invalid }
        var exits: [Self] = []
        var ids = Set<String>()
        var i = 1
        while i < lines.count {
            guard lines[i].hasPrefix("- ID: "), i + 2 < lines.count else { throw invalid }
            let id = String(lines[i].dropFirst(6))
            let network = lines[i + 1]
            let state = lines[i + 2]
            guard !id.isEmpty, ids.insert(id).inserted,
                  state == "Status: Selected" || state == "Status: Not Selected" else { throw invalid }
            i += 3
            if network.hasPrefix("Domains: ") {
                while i < lines.count && (lines[i].hasPrefix("Resolved IPs:") || lines[i].hasPrefix("[")) { i += 1 }
                continue
            }
            guard network.hasPrefix("Network: ") else { throw invalid }
            let prefixes = network.dropFirst(9).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !prefixes.isEmpty else { throw invalid }
            if prefixes.contains("0.0.0.0/0") {
                guard id.lowercased() != "all", !id.hasPrefix("-"), !id.contains("\0"),
                      prefixes.allSatisfy({ $0 == "0.0.0.0/0" || $0 == "::/0" }) else { throw invalid }
                exits.append(Self(id: id, selected: state == "Status: Selected"))
            } else if prefixes.contains("::/0") && state == "Status: Selected" {
                throw TunnelError.message("Disconnect the separate IPv6 exit in NetBird first.")
            }
        }
        guard exits.filter(\.selected).count <= 1 else {
            throw TunnelError.message("Multiple NetBird exits are selected. Choose just one in NetBird.")
        }
        return exits
    }
}

public struct NetBird: RoutingClient {
    public static let app = URL(fileURLWithPath: "/Applications/NetBird.app")
    public static var executable: URL? {
        [app.appendingPathComponent("Contents/MacOS/netbird"),
         URL(fileURLWithPath: "/opt/homebrew/bin/netbird"),
         URL(fileURLWithPath: "/usr/local/bin/netbird")].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private let peerID: String?
    private let wake: @Sendable (String) async throws -> Void
    private let run: @Sendable ([String]) async throws -> Data

    public init(peerID: String? = nil) {
        self.init(peerID: peerID, wake: { try await Self.ping($0) }) { args in
            guard let url = Self.executable else { throw TunnelError.message("Install NetBird on this Mac to continue.") }
            let process = Process()
            process.executableURL = try CommandOutput.checkedExecutable(url)
            process.arguments = args
            return try await CommandOutput.read(process, failure: args.count > 2
                ? "NetBird couldn’t change that exit. Check network selection permissions."
                : "Open NetBird and check that it’s connected.")
        }
    }

    init(peerID: String? = nil, wake: @escaping @Sendable (String) async throws -> Void = { _ in },
         run: @escaping @Sendable ([String]) async throws -> Data) {
        self.peerID = peerID
        self.wake = wake
        self.run = run
    }

    public func status() async throws -> Status {
        let data = try await run(["status", "--json"])
        guard let info = try? JSONDecoder().decode(Overview.self, from: data) else {
            throw TunnelError.message("Can’t read NetBird status. Check your NetBird version.")
        }
        switch info.daemonStatus {
        case "Connected": break
        case "SessionExpired", "NeedsLogin", "LoginFailed":
            throw TunnelError.inactive("Sign in to NetBird to continue.")
        case "Idle": throw TunnelError.inactive("Connect NetBird to continue.")
        default: throw TunnelError.message("Waiting for NetBird to connect.")
        }
        guard let local = info.netbirdIp?.components(separatedBy: "/").first, validIP(local, family: AF_INET) else {
            throw TunnelError.message("Check the active NetBird profile.")
        }
        let exits = try ExitNetwork.parse(await run(["networks", "ls"]))
        let active = exits.first(where: \.selected)?.id
        let peers = (info.peers?.details ?? []).compactMap { item -> NetBirdPeer? in
            let address = item.netbirdIp.components(separatedBy: "/")[0]
            guard !item.publicKey.isEmpty, validIP(address, family: AF_INET) else { return nil }
            let name = item.fqdn.split(separator: ".").first.map(String.init) ?? address
            let ns = item.latency ?? 0
            return NetBirdPeer(id: item.publicKey, name: name, address: address,
                               online: item.status == "Connected",
                               onDemand: info.lazyConnectionEnabled == true && item.status == "Idle",
                               carriesExit: item.networks?.contains("0.0.0.0/0") == true,
                               latency: ns > 0 ? (ns < 1_000_000 ? "<1 ms" : "\(Int((Double(ns) / 1e6).rounded())) ms") : nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard Set(peers.map(\.id)).count == peers.count,
              Set(peers.map(\.address)).count == peers.count else {
            throw TunnelError.message("NetBird reported duplicate peers. Check the home device.")
        }
        // The list only names networks. Peer status identifies the actual
        // gateway once selected. Never infer an unselected gateway by name.
        let peer = peerID.map { id in peers.first { $0.id == id } } ?? (peers.count == 1 ? peers.first : nil)
        let carriers = peers.filter(\.carriesExit)
        let gateway: Status.Gateway
        if active == nil { gateway = .unknown }
        else if carriers.isEmpty { gateway = .missing }
        else if carriers.count > 1 { gateway = .multiple }
        else { gateway = carriers.first?.id == peer?.id ? .matched : .wrongPeer }
        let nodes = exits.map { route in
            let matches = !route.selected || gateway == .matched
            return Node(id: route.id, name: route.id, address: peer?.address,
                        online: peer?.online == true && matches, available: true)
        }
        let groups = info.dnsServers?.map(\.availability) ?? []
        let dns: Status.DefaultDNS = groups.contains(.ready) ? .ready :
            (groups.contains(.unavailable) ? .unavailable : .missing)
        return Status(nodes: nodes, activeID: active, localAddress: local, peers: peers,
                      defaultDNS: dns,
                      localID: info.publicKey, gateway: gateway)
    }

    private static func ping(_ address: String) async throws {
        let ping = Process()
        ping.executableURL = URL(fileURLWithPath: "/sbin/ping")
        ping.arguments = ["-n", "-q", "-c", "2", "-W", "1500", address]
        // Contact only the configured peer. Use the daemon's fresh state
        // to decide readiness even if the peer ignores ICMP replies.
        _ = try? await CommandOutput.read(ping, failure: "The NetBird peer didn’t reply.")
    }

    public func prepare(id: String) async throws -> Status {
        let current = try await status()
        guard current.activeID == nil, let address = current.home(savedID: id)?.address,
              let peer = current.peers.first(where: { $0.address == address }), peer.onDemand else {
            return current
        }
        try Task.checkCancellation()
        try await wake(address)
        for _ in 0..<6 {
            try Task.checkCancellation()
            let refreshed = try await status()
            guard refreshed.activeID == nil, refreshed.home(savedID: id)?.address == address,
                  refreshed.peers.contains(where: { $0.id == peer.id && $0.address == address }) else {
                throw TunnelError.message("The NetBird peer or exit changed. Check Settings.")
            }
            if refreshed.home(savedID: id)?.online == true { return refreshed }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw TunnelError.message("NetBird couldn’t reach your home peer. Check the Mac mini and try again.")
    }

    public func set(_ enabled: Bool, id: String) async throws -> Status {
        try await mutate(enabled, id: id, before: status())
    }

    public func set(_ enabled: Bool, id: String, matching profile: String?) async throws -> Status {
        let before = try await preflight(enabled, id: id, profile: profile)
        return try await mutate(enabled, id: id, before: before)
    }

    private func mutate(_ enabled: Bool, id: String, before: Status) async throws -> Status {
        guard before.activeID == nil || before.activeID == id else {
            throw TunnelError.message("Another NetBird exit is in use.")
        }
        if enabled == (before.activeID == id) { return before }
        guard let target = before.home(savedID: id), !enabled || target.online else {
            throw TunnelError.message("Check the NetBird exit and home peer in Settings.")
        }
        // A resolver can drop out between route preparation and the final
        // provider status read. Never block deselection on DNS health.
        if enabled {
            do { try NetBirdDNS.requireDefault(before) }
            catch { throw TunnelError.beforeWrite(error.localizedDescription) }
        }
        try Task.checkCancellation()
        // Selection replaces every route by default. Always append one ID.
        _ = try await run(enabled ? ["networks", "select", "--append", "--", id]
                                  : ["networks", "deselect", "--", id])
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try Task.checkCancellation()
            if let result = try? await status(), result.activeID == (enabled ? id : nil) {
                if enabled && (result.gateway == .multiple || result.gateway == .wrongPeer) {
                    throw TunnelError.gatewayMismatch
                }
                if !enabled || result.home(savedID: id)?.online == true { return result }
            }
            try await Task.sleep(for: .milliseconds(220))
        } while ContinuousClock.now < deadline
        throw TunnelError.unconfirmed("NetBird couldn’t confirm the selected home peer. Check the exit in NetBird.")
    }
}
