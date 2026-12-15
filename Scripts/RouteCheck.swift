import Foundation
@testable import TunnelCore

// Run from a debug build, with HomeTunnel closed and both providers idle.
// Use an independently obtained public IPv4 address for the home connection.
@main
struct RouteCheck {
    struct Snapshot: Equatable {
        let ipv4: String
        let ipv6: String?
        let resolvers: Set<String>

        static func read() async throws -> Self {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
            process.arguments = ["--dns"]
            let dns = try await CommandOutput.read(process, failure: "Could not read DNS.")
            let servers = DefaultResolver.defaultServers(String(decoding: dns, as: UTF8.self))
            guard !servers.isEmpty, let low = await SystemRoute.route("1.1.1.1"),
                  await SystemRoute.route("208.67.222.222") == low else {
                throw TunnelError.message("Inconclusive DNS or IPv4 route.")
            }
            let v6 = await SystemRoute.route("2606:4700:4700::1111")
            return Snapshot(ipv4: low, ipv6: v6, resolvers: servers)
        }
    }

    static func counters(_ id: String) async throws -> (Int, Int) {
        let process = Tailscale.command(["status", "--json"])
        guard let url = process.executableURL else { throw TunnelError.message("Missing Tailscale.") }
        process.executableURL = try CommandOutput.checkedExecutable(url)
        let data = try await CommandOutput.read(process, failure: "Could not read traffic counters.")
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let peers = object?["Peer"] as? [String: [String: Any]]
        guard let peer = peers?.values.first(where: { $0["ID"] as? String == id }),
              let rx = peer["RxBytes"] as? Int, let tx = peer["TxBytes"] as? Int else {
            throw TunnelError.message("Missing traffic counters.")
        }
        return (rx, tx)
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 3, validIP(args[1], family: AF_INET), validIP(args[2], family: AF_INET) else {
            throw TunnelError.message("Expected the home Tailscale IPv4 and independent home public IPv4.")
        }
        let client = Tailscale()
        let initial = try await client.status()
        guard initial.activeID == nil, let profile = initial.profileID,
              let home = initial.home(savedID: nil), home.address == args[1], home.online,
              Routing.managedNetBirdExit == nil, await SystemRoute.matches(nil) else {
            throw TunnelError.message("Start with direct routing and a single approved home device.")
        }
        if NetBird.executable != nil {
            do {
                guard try await NetBird().status().activeID == nil else {
                    throw TunnelError.message("Disconnect NetBird’s exit first.")
                }
            } catch TunnelError.inactive {}
        }
        let original = try await Snapshot.read()
        let direct = try await Tailscale.publicIP()
        guard direct != args[2] else { throw TunnelError.message("Inconclusive. Use an independent network.") }

        var failure: Error?
        do {
            let selected = try await client.set(true, id: home.id, matching: profile)
            try await Task.sleep(for: .seconds(1))
            let route = try await Snapshot.read()
            guard selected.profileID == profile, selected.activeID == home.id,
                  await Routing(peerID: nil).verified(selected),
                  route.ipv4 != original.ipv4, route.ipv6 == nil || route.ipv6 == route.ipv4 else {
                throw TunnelError.message("Unexpected exit or split IP routes.")
            }
            print(route.ipv6 == nil ? "No IPv6 route confirmed." : "IPv6 probe follows the tunnel.")
            print("Default DNS configured. Resolver set changed:", route.resolvers != original.resolvers)
            let before = try await counters(home.id)
            let routed = try await Tailscale.publicIP()
            try await Task.sleep(for: .seconds(1))
            let after = try await counters(home.id)
            guard routed == args[2], after.0 > before.0, after.1 > before.1 else {
                throw TunnelError.message("Home public IPv4 or peer traffic did not match.")
            }
        } catch TunnelError.beforeWrite(let reason) {
            throw TunnelError.beforeWrite(reason)
        } catch { failure = error }

        // On every post-dispatch path, release only this profile and exit.
        let restored = try await Routing(peerID: nil).disconnect(.tailscale, id: home.id, profile: profile)
        guard restored.activeID == nil else { throw TunnelError.message("Exit still selected.") }
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(500))
            if let snapshot = try? await Snapshot.read(), snapshot == original {
                guard try await Tailscale.publicIP() == direct else {
                    throw TunnelError.message("Direct public IP changed. Check the active network.")
                }
                if let failure { throw failure }
                print("Verified home IPv4, peer traffic and restoration of routes, default DNS and direct IPv4.")
                return
            }
        }
        throw TunnelError.message("Route or DNS restoration could not be confirmed. Check network settings.")
    }

    static func main() async {
        do { try await run() }
        catch {
            print("Integration check failed:", error.localizedDescription)
            exit(1)
        }
    }
}
