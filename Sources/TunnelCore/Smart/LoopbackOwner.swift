import Darwin
import Foundation
import Network

enum LoopbackOwner {
    static func port(_ endpoint: NWEndpoint) -> UInt16? {
        guard case let .hostPort(.ipv4(address), port) = endpoint,
              address.rawValue == IPv4Address.loopback.rawValue else { return nil }
        return port.rawValue
    }

    // The kernel TCP table can omit sockets belonging to a separate process.
    // Limit the system tool to established connections on our random port.
    // Do not retain this snapshot across batches: ephemeral ports get reused.
    static func clients(listener: UInt16, user: uid_t) throws -> Set<UInt16> {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        command.arguments = ["-nP", "-a", "-u", String(user), "-iTCP@127.0.0.1:\(listener)",
                             "-sTCP:ESTABLISHED", "-Fpun"]
        let bytes = try CommandOutput.blockingRead(command, failure: "Couldn’t verify local proxy users.",
                                                  limit: 256 * 1024, timeout: .seconds(2))
        return clients(in: bytes, listener: listener, user: user)
    }

    static func clients(in data: Data, listener: UInt16, user: uid_t) -> Set<UInt16> {
        guard let text = String(data: data, encoding: .ascii), text.hasSuffix("\n") else { return [] }
        let start = "n127.0.0.1:"
        let end = "->127.0.0.1:\(listener)"
        var owned = false
        var ports = Set<UInt16>()
        for line in text.split(separator: "\n") {
            switch line.first {
            case "p":
                guard Int32(line.dropFirst()) != nil else { return [] }
                owned = false
            case "u":
                guard let uid = uid_t(line.dropFirst()) else { return [] }
                owned = uid == user
            case "f": continue
            case "n":
                // The accepted end belongs to us, even for a foreign client.
                // Only authorize the client -> listener direction.
                guard owned, line.hasPrefix(start), line.hasSuffix(end) else { continue }
                let source = line.dropFirst(start.count).dropLast(end.count)
                guard let port = UInt16(source), source == String(port), port != 0, port != listener else { continue }
                ports.insert(port)
            default: return []
            }
        }
        return ports
    }
}
