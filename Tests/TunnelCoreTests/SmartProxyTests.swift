import Darwin
import Foundation
import Network
import Testing
@testable import TunnelCore

// Use real CONNECT, loopback TCP and private Unix sockets without DNS or
// internet access. No system proxy preferences are involved in this test.
private struct SocketFailure: Error {}
private final class TestSocket {
    let fd: Int32

    init(_ domain: Int32 = AF_INET, accepted: Int32? = nil) throws {
        let value = accepted ?? socket(domain, SOCK_STREAM, 0)
        guard value >= 0 else { throw SocketFailure() }
        fd = value
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { close(fd) }

    func listenAt(_ path: String) throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        addr.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
        }
        guard result == 0, listen(fd, 4) == 0 else { throw SocketFailure() }
    }

    func connectToProxy(_ port: UInt16) throws {
        var addr = sockaddr_in()
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        guard result == 0 else { throw SocketFailure() }
    }

    func nextConnection() throws -> TestSocket {
        var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pending, 1, 5000) > 0 else { throw SocketFailure() }
        return try TestSocket(accepted: accept(fd, nil, nil))
    }

    func waitingForData() -> Bool {
        var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&pending, 1, 60) == 0
    }

    func receive(_ text: String) throws { try receive(Data(text.utf8)) }

    func receive(_ expected: Data) throws {
        var bytes = [UInt8](repeating: 0, count: expected.count)
        let n = recv(fd, &bytes, expected.count, MSG_WAITALL)
        guard n == expected.count, bytes.elementsEqual(expected) else { throw SocketFailure() }
    }

    func write(_ text: String) throws { try write(Data(text.utf8)) }

    func write(_ bytes: Data) throws {
        let result = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard result == bytes.count else { throw SocketFailure() }
    }
}

// Synthetic TLS framing. The proxy never parses the encrypted payload.
private let clientHello = Data([22, 3, 1, 0, 45, 1, 0, 0, 41, 3, 3]) + Data(repeating: 0, count: 39)
private let serverHello = Data([22, 3, 3, 0, 42, 2, 0, 0, 38, 3, 3]) + Data(repeating: 0, count: 36)
private let earlyData = Data([23, 3, 3, 0, 3, 1, 2, 3])
private let connectRequest = "CONNECT media.example.com:443 HTTP/1.1\r\nHost: media.example.com:443\r\n\r\n"
private let established = "HTTP/1.1 200 Connection Established\r\n\r\n"

private func withListener(_ body: (TestSocket, String) async throws -> Void) async throws {
    let folder = URL(fileURLWithPath: "/tmp/ht-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("relay").path
    let server = try TestSocket(AF_UNIX)
    try server.listenAt(path)
    try await body(server, path)
}

@Test func smartProxyForwardsOnlyAfterCommitAndResetsOnNetworkChange() async throws {
    try await withListener { server, path in
        // The first direct attempt fails. Subsequent attempts would succeed,
        // so we can observe the cache and the first request after a reset.
        var directAttempts = 0
        let proxy = try SmartProxy(socket: path, stagger: 2, domainReader: { LocalDomains([]) }) { _ in
            directAttempts += 1
            return .unix(path: directAttempts == 1 ? path + ".absent" : path)
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        for index in 0..<3 {
            if index == 2 { proxy.clearCache() }
            let browser = try TestSocket()
            try browser.connectToProxy(port)
            try browser.write("CONNECT media.example.")
            try browser.write(Data("com:443 HTTP/1.1\r\nHost: media.example.com:443\r\n\r\n".utf8) + clientHello)
            let upstream = try server.nextConnection()
            if index < 2 {
                try upstream.receive("media.example.com\n")
                try upstream.write("+")
            }
            try browser.receive(established)
            try upstream.receive(clientHello)
            try upstream.write(serverHello)
            try browser.receive(serverHello)
            try browser.write("next bytes")
            try upstream.receive("next bytes")
            #expect(proxy.status.count == min(2, index + 1))
        }
        #expect(directAttempts == 2)
    }
}

@Test func openingStopsAtEndOfFragmentedClientHello() {
    let split = Data([22, 3, 1, 0, 12]) + clientHello[5..<17] +
        Data([22, 3, 3, 0, 33]) + clientHello[17...]
    for count in 0..<split.count {
        #expect(TLSOpening.inspect(split.prefix(count)) == .incomplete)
    }
    #expect(TLSOpening.inspect(split + earlyData) == .clientHello(split.count))
    #expect(TLSOpening.inspect(earlyData) == .passthrough)
    #expect(TLSOpening.inspect(serverHello) == .passthrough)
    #expect(TLSOpening.inspect(Data([22, 3, 1, 255, 255])) == .passthrough)
    var ambiguous = clientHello
    ambiguous[4] += 1
    ambiguous.append(0)
    #expect(TLSOpening.inspect(ambiguous) == .passthrough)
}

@Test(arguments: [false, true])
func retriesOnlyClientHelloWhenDirectClosesOrStalls(stall: Bool) async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in .unix(path: path) }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let direct = try server.nextConnection()
        try browser.receive(established)
        try browser.write(clientHello.prefix(7))
        try browser.write(clientHello.dropFirst(7) + earlyData)
        try direct.receive(clientHello)
        #expect(direct.waitingForData())
        if !stall { shutdown(direct.fd, SHUT_RDWR) }

        let relay = try server.nextConnection()
        try relay.receive("media.example.com\n")
        try relay.write("+")
        try relay.receive(clientHello)
        #expect(relay.waitingForData())
        #expect(proxy.status.count == 0)
        try relay.write(serverHello)
        // Any second CONNECT 200 corrupts this response.
        try browser.receive(serverHello)
        try relay.receive(earlyData)
        try browser.write("next")
        try relay.receive("next")
        #expect(proxy.status.count == 1)
        try relay.write("answer")
        try browser.receive("answer")
    }
}

@Test func failedHomeHandshakeDoesNotCountOrChangeHostPreference() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in .unix(path: path) }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let direct = try server.nextConnection()
        try browser.receive(established)
        try browser.write(clientHello)
        try direct.receive(clientHello)
        shutdown(direct.fd, SHUT_RDWR)
        let home = try server.nextConnection()
        try home.receive("media.example.com\n")
        try home.write("+")
        try home.receive(clientHello)
        shutdown(home.fd, SHUT_RDWR)
        var byte: UInt8 = 0
        #expect(recv(browser.fd, &byte, 1, 0) == 0)
        #expect(proxy.status.count == 0)
        let retry = try TestSocket()
        try retry.connectToProxy(port)
        try retry.write(connectRequest)
        let next = try server.nextConnection()
        try retry.receive(established)
        try retry.write(clientHello)
        try next.receive(clientHello)
    }
}

@Test func tlsAlertGoesToBrowserWithoutRetry() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in .unix(path: path) }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let direct = try server.nextConnection()
        try browser.receive(established)
        try browser.write(clientHello)
        try direct.receive(clientHello)
        let alert = Data([21, 3, 3, 0, 2, 2, 40])
        try direct.write(alert)
        try browser.receive(alert)
        shutdown(direct.fd, SHUT_RDWR)
        var byte: UInt8 = 0
        #expect(recv(browser.fd, &byte, 1, 0) == 0)
        #expect(server.waitingForData())
        #expect(proxy.status.count == 0)
    }
}

@Test func cachedHomeFailureFallsBackToDirectAndClearsPreference() async throws {
    try await withListener { server, path in
        var initial = true
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in
            defer { initial = false }
            return .unix(path: initial ? path + ".absent" : path)
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        for index in 0..<3 {
            let browser = try TestSocket()
            try browser.connectToProxy(port)
            try browser.write(connectRequest)
            var upstream = try server.nextConnection()
            if index < 2 {
                try upstream.receive("media.example.com\n")
                try upstream.write("+")
            }
            try browser.receive(established)
            try browser.write(clientHello)
            try upstream.receive(clientHello)
            if index == 1 {
                shutdown(upstream.fd, SHUT_RDWR)
                upstream = try server.nextConnection()
                try upstream.receive(clientHello)
            }
            try upstream.write(serverHello)
            try browser.receive(serverHello)
            try browser.write("next")
            try upstream.receive("next")
            #expect(proxy.status.count == 1)
        }
    }
}

@Test func opaqueOpeningIsForwardedOnceWithoutGuessingTLS() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in .unix(path: path) }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest + "first bytes")
        let direct = try server.nextConnection()
        try browser.receive(established)
        try direct.receive("first bytes")
        shutdown(direct.fd, SHUT_RDWR)
        var byte: UInt8 = 0
        #expect(recv(browser.fd, &byte, 1, 0) == 0)
        #expect(server.waitingForData())
    }
}

@Test func managedDomainsNeverReachHome() async throws {
    let domains = LocalDomains(["EXAMPLE.com.", ""])
    #expect(!domains.permits("example.com"))
    #expect(!domains.permits("media.example.com"))
    #expect(domains.permits("otherexample.com"))
    #expect(!LocalDomains(nil).permits("otherexample.com"))
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, stagger: 0.01, domainReader: { domains }) { _ in
            .unix(path: path + ".missing")
        }
        let browser = try TestSocket()
        let port = try await proxy.start()
        defer { proxy.stop() }
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        try browser.receive("HTTP/1.1 502 Bad Gateway")
        #expect(server.waitingForData())
    }
}

@Test func proxyDrainsResponseAfterClientHalfClose() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in .unix(path: path) }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let upstream = try server.nextConnection()
        try browser.receive(established)
        try browser.write(clientHello)
        try upstream.receive(clientHello)
        try upstream.write(serverHello)
        try browser.receive(serverHello)
        try browser.write("request")
        try upstream.receive("request")
        shutdown(browser.fd, SHUT_WR)
        var byte: UInt8 = 0
        #expect(recv(upstream.fd, &byte, 1, 0) == 0)
        try upstream.write("delayed reply")
        shutdown(upstream.fd, SHUT_WR)
        try browser.receive("delayed reply")
    }
}

@Test func homeRelayRejectsOpaqueOpening() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, domainReader: { LocalDomains([]) }) { _ in
            .unix(path: path + ".missing")
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let relay = try server.nextConnection()
        try relay.receive("media.example.com\n")
        try relay.write("+")
        try browser.receive(established)
        try browser.write("non-TLS bytes")
        var byte: UInt8 = 0
        #expect(recv(relay.fd, &byte, 1, 0) == 0)
    }
}

@Test func idleSessionsReleaseTheirSlots() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, idleTimeout: 0.4, domainReader: { LocalDomains([]) }) { _ in
            .unix(path: path)
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let direct = try server.nextConnection()
        try browser.receive(established)
        try browser.write("first")
        try direct.receive("first")
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(130))
            try browser.write("next")
            try direct.receive("next")
            #expect(proxy.sessionCount == 1)
        }
        for _ in 0..<30 where proxy.sessionCount != 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(proxy.sessionCount == 0)
    }
}

@Test func ownerCheckUsesOnlyTheClientEndAndExactAccount() {
    let rows = """
    p10
    u501
    f4
    n127.0.0.1:50124->127.0.0.1:50123
    p11
    u502
    f3
    n127.0.0.1:50123->127.0.0.1:50124
    p12
    f4
    n127.0.0.1:50125->127.0.0.1:50124
    p13
    u501
    f5
    n127.0.0.1:50126->127.0.0.1:50124
    f6
    n127.0.0.1:50127->127.0.0.1:50128
    f7
    n127.0.0.2:50129->127.0.0.1:50124

    """
    func ports(_ user: uid_t, _ output: String) -> Set<UInt16> {
        LoopbackOwner.clients(in: Data(output.utf8), listener: 50124, user: user)
    }
    #expect(ports(501, rows) == [50126])
    #expect(ports(502, rows) == [50123])
    #expect(ports(503, rows).isEmpty)
    #expect(ports(501, String(rows.dropLast())).isEmpty)
    #expect(ports(501, rows + "unknown format\n").isEmpty)
}

@Test func proxyAdmitsSeparateProcessOnSameAccount() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path)
        defer { proxy.stop() }
        let port = try await proxy.start()
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        command.arguments = ["-q", "--noproxy", "*", "--max-time", "4", "-s", "-o", "/dev/null",
                             "-w", "%{http_code}", "http://127.0.0.1:\(port)/"]
        // A plain GET reaches the CONNECT parser and gets 403. Rejection
        // before authentication instead closes the connection without a reply.
        let response = try await CommandOutput.read(command, failure: "Separate client rejected")
        #expect(response == Data("403".utf8))
        #expect(server.waitingForData())
    }
}

@Test func cannotPublishListenerWithWrongAccount() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, user: geteuid() &+ 1)
        defer { proxy.stop() }
        await #expect(throws: TunnelError.self) { try await proxy.start() }
        #expect(!proxy.status.listening && proxy.sessionCount == 0)
        #expect(server.waitingForData())
    }
}

@Test func websiteDiagnosticsOnlyAcceptPublicHostnames() {
    let domains = LocalDomains(["office.example.com"])
    #expect(Website(" EXAMPLE.com. ", domains: domains)?.host == "example.com")
    for invalid in ["localhost", "home.lan", "host.ts.net", "127.0.0.1", "[::1]", "example.com:443",
                    "name.office.example.com", "example.com/x", "https://example.com", "name@site.com",
                    "example.com\r\nurl = x", "a..com", "one.two?query", "-a.org", "0x7f.0x01",
                    "a.local", "*.org", "name.com\""] {
        #expect(Website(invalid, domains: domains) == nil)
    }
    #expect(Website("example.com", domains: LocalDomains(nil)) == nil)
}

@Test func websiteResponseSeparatesHTTPStatusFromNetworkFailure() {
    let redirect = Website.Response(path: .home, data: Data("301 0.12499".utf8))
    #expect(redirect.code == 301 && redirect.milliseconds == 125)
    #expect(Website.Response(path: .direct, data: Data("403 1.5".utf8)).code == 403)
    for output in ["", "000 12.0", "200 nan", "502 inf", "200 -0.01", "200 1.2 extra"] {
        #expect(Website.Response(path: .home, data: Data(output.utf8)).code == nil)
    }
}

@Test func websiteHomeProbeCannotFallBackToDirectOrUseAnotherHost() async throws {
    try await withListener { server, path in
        let proxy = try SmartProxy(socket: path, testHost: "media.example.com", domainReader: { LocalDomains([]) }) { _ in
            Issue.record("Home test attempted a direct connection")
            return .unix(path: path)
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let other = try TestSocket()
        try other.connectToProxy(port)
        try other.write("CONNECT other.example.com:443 HTTP/1.1\r\n\r\n")
        try other.receive("HTTP/1.1 403 ")
        let browser = try TestSocket()
        try browser.connectToProxy(port)
        try browser.write(connectRequest)
        let upstream = try server.nextConnection()
        try upstream.receive("media.example.com\n")
        try upstream.write("-")
        try browser.receive("HTTP/1.1 502 ")
        #expect(proxy.status.count == 0)
    }
}
