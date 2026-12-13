import Foundation
import Darwin

public struct Tailscale: Sendable {
    public static let app = URL(fileURLWithPath: "/Applications/Tailscale.app")
    private let run: @Sendable ([String]) async throws -> Data

    public init() {
        run = { arguments in
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try Self.invoke(arguments) })
                }
            }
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

    private static func invoke(_ arguments: [String]) throws -> Data {
        let process = command(arguments)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            throw TunnelError.message("Install Tailscale in Applications to continue.")
        }
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        let forceStop = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 7, execute: timeout)
        DispatchQueue.global().asyncAfter(deadline: .now() + 9, execute: forceStop)
        defer { timeout.cancel(); forceStop.cancel() }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TunnelError.message(arguments.first == "set"
                ? "Tailscale couldn’t change the exit node. Check its settings."
                : "Couldn’t reach Tailscale. Check that it’s running.")
        }
        return output
    }

    public func status() async throws -> Status {
        try Status(data: await run(["status", "--json"]))
    }

    @discardableResult
    public func set(_ enabled: Bool, id: String) async throws -> Status {
        let before = try await status()
        guard let argument = try before.argument(for: id, enable: enabled) else { return before }
        _ = try await run(["set", argument])
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try Task.checkCancellation()
            if let after = try? await status(), after.activeID == (enabled ? id : nil) { return after }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw TunnelError.message("Tailscale hasn’t confirmed the change. Check the connection.")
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
