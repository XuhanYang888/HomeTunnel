import Foundation

// Compiled into the app and the extension. Only these values cross the
// sandbox boundary. In particular, never serialize model titles or errors.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    enum Route: String, Codable {
        case off, full, smart, checking, changing, interrupted, otherExit, unavailable, closed
    }
    enum Network: String, Codable { case tailscale = "Tailscale", netBird = "NetBird" }
    enum Power: String, Codable { case off, mac, display, unavailable }
    var route: Route
    var network: Network?
    var power: Power
    var awakeSince: Date?
    var updated: Date

    static let lifetime: TimeInterval = 30 * 60

    static func path(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/HomeTunnel/Widgets/status.json")
    }

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    static func read(from url: URL, now: Date) -> Self? {
        guard let data = try? Data(contentsOf: url), data.count <= 1024,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              (0..<lifetime).contains(now.timeIntervalSince(value.updated)),
              value.awakeSince.map({ $0 <= value.updated }) ?? true else { return nil }
        return value
    }
}

enum WidgetDestination: String {
    case controls = "hometunnel://controls"
    case diagnostics = "hometunnel://diagnostics"
    var url: URL { URL(string: rawValue)! }
}
