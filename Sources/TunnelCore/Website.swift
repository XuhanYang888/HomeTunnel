import Foundation

/// An explicit, single-host reachability test. Never copy user URLs, cookies
/// or browser settings into a probe. Reuse the relay's hostname policy.
public struct Website: Sendable {
    public let host: String

    public init?(_ input: String) {
        self.init(input, domains: .current())
    }

    init?(_ input: String, domains: LocalDomains) {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= 254, name.utf8.allSatisfy({ (33...126).contains($0) }),
              let target = WebTarget(Data("CONNECT \(name):443 HTTP/1.1\r\n".utf8)),
              target.canTryHome, domains.permits(target.host),
              let suffix = target.host.split(separator: ".").last,
              suffix.count >= 2, suffix.allSatisfy(\.isLetter) else { return nil }
        host = target.host
    }

    public struct Response: Sendable {
        public enum Path: String, Sendable { case direct = "Direct", home = "Via home", full = "Full Tunnel" }
        public let path: Path
        public let code: Int?
        public let milliseconds: Int?

        init(path: Path, data: Data?) {
            self.path = path
            let fields = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
            if fields.count == 2, let status = Int(fields[0]), (100...599).contains(status),
               let seconds = Double(fields[1]), (0...60).contains(seconds) {
                code = status
                milliseconds = Int((seconds * 1000).rounded())
            } else {
                code = nil
                milliseconds = nil
            }
        }
    }

    public func checkCurrentRoute(tunnelAddress: String?) async throws -> [Response] {
        guard await SystemRoute.matches(tunnelAddress) else {
            throw TunnelError.message("Can’t confirm the current route. Check your VPN settings.")
        }
        let result = try await request(path: tunnelAddress == nil ? .direct : .full)
        guard await SystemRoute.matches(tunnelAddress) else {
            throw TunnelError.message("The network changed. Test again.")
        }
        return [result]
    }

    func request(path: Response.Path, port: UInt16? = nil) async throws -> Response {
        try Task.checkCancellation()
        guard (path == .home) == (port != nil), LocalDomains.current().permits(host) else {
            throw TunnelError.message("Enter a public website name.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        // -q goes first to ignore ~/.curlrc. No redirect following or proxy
        // inheritance. Keep the name out of the process argument list.
        var arguments = ["-q", "--silent", "--head", "--proto", "=https", "--max-time", "12",
                         "--output", "/dev/null", "--write-out", "%{response_code} %{time_total}"]
        if let port {
            arguments += ["--proxy", "http://127.0.0.1:\(port)", "--noproxy", ""]
        } else {
            arguments += ["--noproxy", "*"]
            if path == .full { arguments.append("--ipv4") }
        }
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data("url = \"https://\(host)/\"\n".utf8))
        try input.fileHandleForWriting.close()
        process.standardInput = input.fileHandleForReading
        process.arguments = arguments + ["--config", "-"]
        let data = try? await CommandOutput.read(process, failure: "No HTTPS response.", limit: 128, timeout: .seconds(14))
        try Task.checkCancellation()
        return Response(path: path, data: data)
    }
}
