import Foundation
import Darwin

public struct Tailscale: RoutingClient {
    public static let app = URL(fileURLWithPath: "/Applications/Tailscale.app")
    private let run: @Sendable ([String]) async throws -> Data

    public init() {
        run = { arguments in
            let command = Self.command(arguments)
            command.executableURL = try CommandOutput.checkedExecutable(Self.app.appendingPathComponent("Contents/MacOS/Tailscale"))
            return try await CommandOutput.read(command, failure: arguments.first == "set"
                ? "Tailscale couldn’t change the exit node. Check its settings."
                : "Couldn’t reach Tailscale. Check that it’s running.")
        }
    }

    init(run: @escaping @Sendable ([String]) async throws -> Data) { self.run = run }

    static func command(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Process {
        let process = Process()
        process.executableURL = app.appendingPathComponent("Contents/MacOS/Tailscale")
        process.arguments = arguments
        // The macOS executable also launches the GUI. Finder and login items
        // don't supply the terminal environment it uses to infer CLI mode.
        var childEnvironment = environment
        childEnvironment["TAILSCALE_BE_CLI"] = "1"
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        return process
    }

    public func status() async throws -> Status {
        try Status(data: await run(["status", "--json"]))
    }

    func acceptsDNS() async throws -> Bool {
        struct Preferences: Decodable { let TailscaleDNS: Bool }
        let data = try await run(["dns", "status", "--json"])
        guard let prefs = try? JSONDecoder().decode(Preferences.self, from: data) else {
            throw TunnelError.message("Can’t read the DNS preference. Check your Tailscale version.")
        }
        return prefs.TailscaleDNS
    }

    func setDNS(_ enabled: Bool) async throws {
        guard (try? await run(["set", "--accept-dns=\(enabled)"])) != nil,
              (try? await acceptsDNS()) == enabled else {
            throw TunnelError.message("Tailscale couldn’t switch DNS. Check its DNS settings.")
        }
    }

    @discardableResult
    public func set(_ enabled: Bool, id: String) async throws -> Status {
        try await mutate(enabled, id: id, before: status())
    }

    public func set(_ enabled: Bool, id: String, matching profile: String?) async throws -> Status {
        let before = try await preflight(enabled, id: id, profile: profile)
        return try await mutate(enabled, id: id, before: before)
    }

    private func mutate(_ enabled: Bool, id: String, before: Status) async throws -> Status {
        guard let argument = try before.argument(for: id, enable: enabled) else { return before }
        _ = try await run(["set", argument])
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try Task.checkCancellation()
            if let after = try? await status(), after.activeID == (enabled ? id : nil) { return after }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw TunnelError.unconfirmed("Tailscale hasn’t confirmed the change. Check the connection.")
    }

    public func latency(to node: Node) async -> String? {
        guard let address = node.address, node.online,
              let data = try? await run(["ping", "--c", "1", "--timeout", "3s", address]) else { return nil }
        return Self.latency(from: String(decoding: data, as: UTF8.self))
    }

    static func latency(from output: String) -> String? {
        guard let line = output.components(separatedBy: .newlines).last(where: { $0.hasPrefix("pong from ") }),
              let time = line.components(separatedBy: " in ").last?.trimmingCharacters(in: .whitespaces),
              let match = time.firstMatch(of: #/^([0-9]+(?:\.[0-9]+)?)(ms|µs|s)$/#),
              let raw = Double(match.1) else { return nil }
        let ms = raw * (match.2 == "s" ? 1000 : match.2 == "µs" ? 0.001 : 1)
        return ms < 1 ? "<1 ms" : String(format: "%.0f ms", ms)
    }

    public static func publicIP() async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 6
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: URL(string: "https://api.ipify.org")!)
        let ip = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (response as? HTTPURLResponse)?.statusCode == 200, validIP(ip, family: AF_INET) else {
            throw TunnelError.message("Couldn’t check the public IP address.")
        }
        return ip
    }
}
