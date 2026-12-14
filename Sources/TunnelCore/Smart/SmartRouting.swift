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
}

public protocol SmartRoutingService: Sendable {
    func start(destination: SmartDestination, user: String) async throws
    func stop() async throws
    func recover() async throws
    func countIfHealthy() async -> Int?
    func clearCache() async
}

/// Owns the three pieces of a session together. Publish the system setting
/// last and remove it first, including when a cancelled start races a write.
public actor SmartRouting: SmartRoutingService {
    private let settings: WiFiProxy
    private let makeProxy: (String) throws -> SmartProxy
    private var proxy: SmartProxy?
    private var relay: HomeRelay?
    private var restoring: Task<Void, Error>?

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
        if proxy == nil && settings.needsRestore { try await stop() }
    }

    public func start(destination: SmartDestination, user: String) async throws {
        try await stop()
        try Task.checkCancellation()
        let link = HomeRelay()
        do {
            try await link.start(address: destination.address, user: user, alias: destination.alias)
            try await link.verifyForward()
            try Task.checkCancellation()
            let listener = try makeProxy(link.socket)
            relay = link
            proxy = listener
            let port = try await listener.start()
            try Task.checkCancellation()
            guard link.running else { throw TunnelError.message("The home SSH session ended.") }
            try await settings.enable(port: port)
            try Task.checkCancellation()
        } catch {
            if relay == nil { link.stop() }
            try await stop()
            throw error
        }
    }

    public func stop() async throws {
        if let restoring { return try await restoring.value }
        let task = Task { try await restore() }
        restoring = task
        defer { restoring = nil }
        try await task.value
    }

    private func restore() async throws {
        try await settings.restore()
        proxy?.stop()
        proxy = nil
        relay?.stop()
        relay = nil
    }

    public func countIfHealthy() async -> Int? {
        guard let proxy, relay?.running == true, settings.isActive,
              await SystemRoute.matches(nil), proxy.status.listening else { return nil }
        return proxy.status.count
    }

    public func clearCache() { proxy?.clearCache() }
}
