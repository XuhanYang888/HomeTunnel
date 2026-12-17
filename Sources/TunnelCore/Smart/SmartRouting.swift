import Foundation

public enum RoutingMode: String, CaseIterable {
    case full = "Full Tunnel"
    case smart = "Smart Routing"
}

public struct SmartDestination: Sendable {
    public let provider: Provider
    public let status: Status
    let address: String
    let alias: String?
    public var dnsRepairNode: String?
}

public struct DNSRepairReport: Sendable {
    public enum Outcome: UInt8, Sendable {
        case recovered = 1, unresolved, restoreFailed
    }
    public let id = UUID()
    public let outcome: Outcome
}

public protocol SmartRoutingService: Sendable {
    func checkAccess(address: String, user: String, alias: String?) async throws
    func start(destination: SmartDestination, user: String) async throws
    func stop() async throws
    func recover() async throws
    func countIfHealthy() async -> Int?
    var homeDNS: HomeDNS { get async }
    var lastRepair: DNSRepairReport? { get async }
    func compareWebsite(_ site: Website) async throws -> [Website.Response]
    func clearCache() async
}

public extension SmartRoutingService {
    var lastRepair: DNSRepairReport? { get async { nil } }
    func compareWebsite(_ site: Website) async throws -> [Website.Response] {
        throw TunnelError.message("The home relay isn’t available.")
    }
}

/// Owns the three pieces of a session together. Publish the system setting
/// last and remove it first, including when a cancelled start races a write.
public actor SmartRouting: SmartRoutingService {
    private let settings: WiFiProxy
    private let makeProxy: (String) throws -> SmartProxy
    private var proxy: SmartProxy?
    private var relay: HomeRelay?
    public private(set) var homeDNS = HomeDNS.ready
    private var nextProbe = ContinuousClock.now
    // Actors can reenter while an SSH or proxy operation is suspended.
    // Keep lifecycle writes ordered for the entire asynchronous transaction.
    private var changing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if !changing { changing = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { changing = false }
        else { waiters.removeFirst().resume() }
    }

    public static func watchProxy(_ token: String) async {
        await WiFiProxy.watch(token)
    }

    public init() {
        settings = WiFiProxy()
        makeProxy = { try SmartProxy(socket: $0) }
    }

    init(settings: WiFiProxy, makeProxy: @escaping (String) throws -> SmartProxy) {
        self.settings = settings
        self.makeProxy = makeProxy
    }

    public func recover() async throws {
        await acquire()
        defer { release() }
        if proxy == nil && settings.needsRestore { try await restore() }
    }

    // Check both login and forwarding while Full is still in place. Keep
    // this probe independent of proxy ownership and DNS repair permission.
    public func checkAccess(address: String, user: String, alias: String?) async throws {
        let link = HomeRelay()
        defer { link.stop() }
        try await link.start(address: address, user: user, alias: alias)
        try await link.verifyForward()
    }

    public func start(destination: SmartDestination, user: String) async throws {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        try await restore()
        try Task.checkCancellation()
        let link = HomeRelay()
        do {
            try await link.start(address: destination.address, user: user, alias: destination.alias)
            homeDNS = try await link.verifyForward()
            try Task.checkCancellation()
            let listener = try makeProxy(link.socket)
            nextProbe = .now
            relay = link
            proxy = listener
            let port = try await listener.start()
            try Task.checkCancellation()
            guard link.running else { throw TunnelError.message("The home SSH session ended.") }
            try await settings.enable(port: port)
            try Task.checkCancellation()
            if let node = destination.dnsRepairNode { try link.allowDNSRepair(node: node) }
        } catch {
            if relay == nil { link.stop() }
            try await Task { try await restore() }.value
            throw error
        }
    }

    public func stop() async throws {
        await acquire()
        defer { release() }
        try await Task { try await restore() }.value
    }

    private func restore() async throws {
        try await settings.restore()
        proxy?.stop()
        proxy = nil
        relay?.stop()
        relay = nil
        homeDNS = .ready
    }

    public func countIfHealthy() async -> Int? {
        guard !changing, let proxy, let relay, relay.running, settings.isActive,
              await SystemRoute.matches(nil), proxy.status.listening else { return nil }
        // A sleeping Mac can retain a live SSH process with a dead forward.
        if ContinuousClock.now >= nextProbe {
            guard let state = try? await relay.verifyForward(),
                  self.relay === relay, relay.running else { return nil }
            homeDNS = state
            nextProbe = .now + .seconds(2)
        }
        guard !changing, self.proxy === proxy, self.relay === relay else { return nil }
        return proxy.status.count
    }

    public var lastRepair: DNSRepairReport? { relay?.lastRepair }

    public func compareWebsite(_ site: Website) async throws -> [Website.Response] {
        guard let link = relay, await countIfHealthy() != nil, relay === link else {
            throw TunnelError.message("Check the Smart Routing connection and try again.")
        }
        let test = try SmartProxy(socket: link.socket, testHost: site.host)
        defer { test.stop() }
        let port = try await test.start()
        try Task.checkCancellation()
        async let direct = site.request(path: .direct)
        async let home = site.request(path: .home, port: port)
        let results = try await [direct, home]
        guard relay === link, await countIfHealthy() != nil, relay === link else {
            throw TunnelError.message("The home connection changed. Test again.")
        }
        return results
    }

    public func clearCache() {
        nextProbe = .now
        proxy?.clearCache()
    }
}
