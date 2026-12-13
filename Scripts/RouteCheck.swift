import Foundation
import TunnelCore

// Explicitly invoked integration check. Requires an idle connection and a single approved exit node.
@main
struct RouteCheck {
    static func counters(_ id: String) throws -> (Int, Int) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = Tailscale.app.appendingPathComponent("Contents/MacOS/Tailscale")
        process.arguments = ["status", "--json"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let peers = object?["Peer"] as? [String: [String: Any]]
        guard let peer = peers?.values.first(where: { $0["ID"] as? String == id }),
              let rx = peer["RxBytes"] as? Int, let tx = peer["TxBytes"] as? Int else {
            throw TunnelError.message("Missing traffic counters.")
        }
        return (rx, tx)
    }

    static func main() async {
        let client = Tailscale()
        do {
            let initial = try await client.status()
            guard CommandLine.arguments.count == 2, initial.activeID == nil,
                  let home = initial.home(savedID: nil), home.address == CommandLine.arguments[1], home.online else {
                throw TunnelError.message("Expected an idle connection and the specified home device.")
            }
            let direct = try await Tailscale.publicIP()
            print("Direct IP lookup succeeded. Home device ping:", await client.latency(to: home) ?? "unavailable")
            do {
                let enabled = try await client.set(true, id: home.id)
                print("Exit node confirmed:", enabled.activeID == home.id)
                try await Task.sleep(for: .seconds(1))
                let before = try counters(home.id)
                let routed = try await Tailscale.publicIP()
                print("Routed IP lookup succeeded. Same address as direct:", direct == routed)
                try await Task.sleep(for: .seconds(1))
                let after = try counters(home.id)
                print("Home device traffic delta (bytes): received", after.0 - before.0, "sent", after.1 - before.1)
            } catch {
                try await client.set(false, id: home.id)
                throw error
            }
            let restored = try await client.set(false, id: home.id)
            print("Original route restored:", restored.activeID == nil)
        } catch {
            print("Integration check failed:", error.localizedDescription)
            exit(1)
        }
    }
}
