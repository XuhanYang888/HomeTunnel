import Foundation
import Darwin

public struct Node: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let address: String?
    public let online: Bool
    public let available: Bool
}

public struct Status: Equatable, Sendable {
    public let nodes: [Node]
    public let activeID: String?

    public let localAddress: String?
    public let peers: [NetBirdPeer]
    let localID: String?
    let hasDefaultDNS: Bool

    init(nodes: [Node], activeID: String?, localAddress: String?, peers: [NetBirdPeer] = [],
         hasDefaultDNS: Bool = false) {
        self.nodes = nodes
        self.activeID = activeID
        self.localAddress = localAddress
        self.peers = peers
        self.localID = nil
        self.hasDefaultDNS = hasDefaultDNS
    }

    public init(data: Data) throws {
        let status: Report
        do {
            status = try JSONDecoder().decode(Report.self, from: data)
        } catch is DecodingError {
            throw TunnelError.message("Couldn’t read Tailscale’s status. Open Tailscale and check your connection.")
        }
        guard status.BackendState == "Running" else {
            switch status.BackendState {
            case "NeedsLogin": throw TunnelError.inactive("Sign in to Tailscale to continue.")
            case "Stopped": throw TunnelError.inactive("Connect Tailscale to continue.")
            default: throw TunnelError.message("Waiting for Tailscale to connect.")
            }
        }
        localAddress = status.Self?.TailscaleIPs?.first(where: { validIP($0, family: AF_INET) })
            ?? status.TailscaleIPs?.first(where: { validIP($0, family: AF_INET) })
        self.peers = []
        localID = status.Self?.ID
        hasDefaultDNS = false
        let peers = Array(status.Peer?.values ?? [:].values)
        activeID = status.ExitNodeStatus?.ID ?? peers.first(where: { $0.ExitNode == true })?.ID
        nodes = peers.compactMap { peer -> Node? in
            guard peer.ExitNodeOption == true || peer.ExitNode == true || peer.ID == status.ExitNodeStatus?.ID else { return nil }
            let ipv4 = peer.TailscaleIPs?.first(where: { validIP($0, family: AF_INET) })
            let name = peer.HostName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let online = (peer.ID == status.ExitNodeStatus?.ID ? status.ExitNodeStatus?.Online : nil) ?? peer.Online
            return Node(id: peer.ID, name: name.isEmpty ? ipv4 ?? peer.ID : name,
                        address: ipv4, online: online == true && peer.Expired != true,
                        available: peer.ExitNodeOption == true && ipv4 != nil && peer.Expired != true && online != nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // Pin a stable node ID. Never silently move home routing to another device.
    public func home(savedID: String?) -> Node? {
        if let savedID { return nodes.first { $0.id == savedID } }
        let candidates = nodes.filter(\.available)
        return candidates.count == 1 ? candidates.first : nil
    }

    public func argument(for id: String, enable: Bool) throws -> String? {
        if let activeID, activeID != id {
            throw TunnelError.message("Another exit node is in use. Turn it off in Tailscale first.")
        }
        if !enable { return activeID == nil ? nil : "--exit-node=" }
        if activeID == id { return nil }
        guard let target = nodes.first(where: { $0.id == id }), target.available, let ip = target.address else {
            throw TunnelError.message("Check the exit node in Settings.")
        }
        guard target.online else { throw TunnelError.message("Your home device is offline.") }
        return "--exit-node=\(ip)"
    }
}

private struct Report: Decodable {
    let BackendState: String
    let `Self`: PeerInfo?
    let TailscaleIPs: [String]?
    let Peer: [String: PeerInfo]?
    let ExitNodeStatus: Exit?
    struct Exit: Decodable {
        let ID: String
        let Online: Bool?
    }
    struct PeerInfo: Decodable {
        let ID: String
        let HostName: String?
        let Online, ExitNode, ExitNodeOption, Expired: Bool?
        let TailscaleIPs: [String]?
    }
}

func validIP(_ string: String, family: Int32) -> Bool {
    var address = in6_addr()
    return !string.utf8.contains(0) && inet_pton(family, string, &address) == 1
}

public enum TunnelError: LocalizedError {
    case message(String)
    case inactive(String)
    case unconfirmed(String)
    case dnsRestore
    public var errorDescription: String? {
        switch self {
        case .message(let description), .inactive(let description), .unconfirmed(let description): return description
        case .dnsRestore: return "Couldn’t restore DNS. Reconnect the original Tailscale account to retry."
        }
    }
}

/// Debounce Wi-Fi changes. After a manual override, wait for a different network.
public struct WiFiPolicy {
    private var candidate: String?
    private var applied: String?
    public init() {}

    public mutating func observe(ssid: String?, home: String, routable: Bool) -> Bool? {
        guard let ssid, !ssid.isEmpty, !home.isEmpty else { candidate = nil; return nil }
        guard candidate == ssid else { candidate = ssid; return nil }
        guard applied != ssid, routable else { return nil }
        applied = ssid
        return ssid != home
    }

    public mutating func manualChange(on ssid: String?) {
        if let ssid { applied = ssid }
    }
}
