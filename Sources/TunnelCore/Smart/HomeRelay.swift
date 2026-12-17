import Foundation
import Darwin

/// A private stream-local SSH forward. Neither end exposes a SOCKS port or
/// installs a persistent service. The helper exits on EOF from its parent.
final class HomeRelay {
    let socket: String
    private let folder: URL
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var closed = false
    private var sequence: UInt8 = 0
    private(set) var lastRepair: DNSRepairReport?
    var running: Bool { !closed && process.isRunning }

    init() {
        folder = URL(fileURLWithPath: "/tmp/ht-" + UUID().uuidString)
        socket = folder.appendingPathComponent("relay").path
    }

    static func arguments(address: String, user: String, alias: String?, local: String, remote: String,
                          identity: String? = dedicatedIdentity) throws -> [String] {
        guard validIP(address, family: AF_INET), alias.map({ validIP($0, family: AF_INET) }) ?? true,
              (1...64).contains(user.utf8.count), user.first != "-",
              user.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45,46,95].contains($0) }) else {
            throw TunnelError.message("Check the home Mac’s account name and address in Settings.")
        }
        var args = ["-F", "/dev/null", "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                    "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=10",
                    "-o", "ServerAliveCountMax=2", "-o", "ForwardAgent=no", "-o", "UpdateHostKeys=no"]
        // -F /dev/null intentionally bypasses ssh_config. Let Apple's SSH
        // unlock a saved key even after login starts an empty agent.
        args += ["-o", "UseKeychain=yes"]
        if let identity { args += ["-i", identity, "-o", "IdentitiesOnly=yes"] }
        if let alias { args += ["-o", "HostKeyAlias=" + alias] }
        // Only the fixed program and generated path reach the remote shell.
        let program = helper.replacingOccurrences(of: "'", with: "'\\''")
        return args + ["-L", local + ":" + remote, "-l", user, address,
                       "exec /usr/bin/python3 -I -u -c '" + program + "' " + remote]
    }

    private static var dedicatedIdentity: String? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/hometunnel_ed25519").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    // Don't expose SSH output (hostnames, local paths or remote text) in
    // the menu. Keep only a bounded diagnostic until the relay is ready.
    static func startupError(_ diagnostic: Data) -> TunnelError {
        let text = String(decoding: diagnostic, as: UTF8.self)
        if text.contains("Host key verification failed") || text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return .message("Verify the home Mac’s SSH host key before using Smart Routing.")
        }
        if text.contains("Permission denied (") || text.contains("Too many authentication failures") {
            return .message("SSH login failed. Check the home username and unlock your SSH key.")
        }
        if text.contains("Connection timed out") || text.contains("Connection refused") {
            return .message("Can’t reach SSH. Check Remote Login on your home Mac.")
        }
        return .message("Check Remote Login, the SSH key and Python 3 on your home Mac.")
    }

    struct Greeting {
        private static let expected = Data("ready\n".utf8)
        private var received = 0

        mutating func receive(_ bytes: Data) throws -> Bool {
            guard !bytes.isEmpty, Self.expected.dropFirst(received).starts(with: bytes) else {
                throw TunnelError.message("The home Mac sent an unexpected relay response.")
            }
            received += bytes.count
            return received == Self.expected.count
        }
    }

    func start(address: String, user: String, alias: String?, isolation: isolated (any Actor)? = #isolation) async throws {
        let remote = "/tmp/ht-" + UUID().uuidString + "/relay"
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try Self.arguments(address: address, user: user, alias: alias, local: socket, remote: remote)
        process.standardInput = input
        process.standardOutput = output
        let errors = Pipe()
        process.standardError = errors
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try process.run()
            let deadline = ContinuousClock.now + .seconds(10)
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var greeting = Greeting()
            var diagnostic = Data()
            var stderr = pollfd(fd: errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let running = process.isRunning
                if poll(&stderr, 1, 0) > 0 {
                    let bytes = errors.fileHandleForReading.availableData
                    diagnostic.append(bytes.prefix(8192 - diagnostic.count))
                }
                guard running else { break }
                if poll(&descriptor, 1, 0) > 0 {
                    let bytes = output.fileHandleForReading.availableData
                    if bytes.isEmpty {
                        // EOF may race the final SSH error and exit status.
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    if try greeting.receive(bytes) {
                        // Drain later warnings so a busy relay can't block SSH.
                        errors.fileHandleForReading.readabilityHandler = { handle in
                            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
                        }
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Self.startupError(diagnostic)
        } catch {
            stop()
            throw error
        }
    }

    // Authorize only a successfully published session. The private SSH
    // stdin is separate from every browser connection and health probe.
    func allowDNSRepair(node: String) throws {
        let output = input.fileHandleForWriting
        guard running, (1...128).contains(node.utf8.count),
              node.utf8.allSatisfy({ (33...126).contains($0) }),
              fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw TunnelError.message("Couldn’t enable DNS repair for this home Mac.")
        }
        try output.write(contentsOf: Data((node + "\n").utf8))
    }

    // An SSH session can authenticate even when stream forwarding is denied.
    // Exercise both Unix sockets before changing any system proxy setting.
    @discardableResult
    func verifyForward(isolation: isolated (any Actor)? = #isolation) async throws -> HomeDNS {
        let path = socket
        let response = await Task.detached { () -> [UInt8]? in
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let size = MemoryLayout<sockaddr_un>.size
            address.sun_len = UInt8(size)
            guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in
                bytes.copyBytes(from: path.utf8)
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(size)) }
            }
            var one: Int32 = 1
            guard result == 0, setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0,
                  Darwin.send(fd, "?\n", 2, 0) == 2 else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            // Read the state, repair sequence and last result even if SSH
            // splits the response. Short repairs can finish between polls.
            var bytes = [UInt8]()
            let deadline = ContinuousClock.now + .seconds(4)
            while bytes.count < 3 {
                var byte: UInt8 = 0
                let remaining = ContinuousClock.now.duration(to: deadline).components
                let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
                guard ms > 0, poll(&descriptor, 1, Int32(ms)) > 0,
                      Darwin.recv(fd, &byte, 1, 0) == 1 else { return nil }
                bytes.append(byte)
            }
            return bytes
        }.value
        guard let response, let state = HomeDNS(rawValue: response[0]) else {
            throw TunnelError.message("The home Mac didn’t accept SSH forwarding. Check Remote Login.")
        }
        if response[1] != sequence, let outcome = DNSRepairReport.Outcome(rawValue: response[2]) {
            sequence = response[1]
            lastRepair = DNSRepairReport(outcome: outcome)
        }
        return state
    }

    func stop() {
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        let child = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if child.isRunning { child.terminate() }
        }
        try? FileManager.default.removeItem(atPath: socket)
        _ = rmdir(folder.path)
    }

    deinit { stop() }

    // Resolve on the home Mac and dial the exact checked IP. Never let a
    // public name (including a rebinding name) reach private home services.
    static let helper = #"""
import asyncio, concurrent.futures, ipaddress, os, socket, sys
path = sys.argv[1]

repair_node = None
repair_program = r'''\#(dnsRepair)'''

class DNSMonitor:
    def __init__(self):
        self.state = b'?'
        self.pending = None
        self.next_check = 0
        self.next_repair = 0
        self.sequence = 0
        self.outcome = 0
        self.closing = False
        # A wave of stuck browser requests can occupy the default executor.
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=6)
        self.retry_pool = concurrent.futures.ThreadPoolExecutor(max_workers=4)

    async def healthy(self):
        def lookup(name):
            try:
                answers = socket.getaddrinfo(name, 443, type=socket.SOCK_STREAM)
                return any(ipaddress.ip_address(a[4][0]).is_global for a in answers)
            except OSError:
                return False
        loop = asyncio.get_running_loop()
        checks = [loop.run_in_executor(self.pool, lookup, name)
                  for name in ('www.apple.com.', 'www.wikipedia.org.')]
        done, pending = await asyncio.wait(checks, timeout=2)
        for future in pending:
            future.cancel()
        return any(f.result() for f in done)

    async def check(self):
        loop = asyncio.get_running_loop()
        if self.state == b'!' or self.closing:
            return False
        if await self.healthy():
            self.state = b'+'
            return False
        self.state = b'?'
        await asyncio.sleep(0.5)
        if await self.healthy():
            self.state = b'+'
            return False
        self.state = b'-'
        if not repair_node or self.closing or loop.time() < self.next_repair:
            return False
        self.next_repair = loop.time() + 60
        self.state = b'~'
        try:
            worker = await asyncio.create_subprocess_exec(
                '/usr/bin/python3', '-I', '-c', repair_program, repair_node,
                start_new_session=True, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
            result = await worker.wait()
        except OSError:
            result = 1
        if result not in (0, 1):
            self.sequence = (self.sequence + 1) % 256
            self.outcome = 3
            self.state = b'!'
            return False
        ok = result == 0 and await self.healthy()
        self.sequence = (self.sequence + 1) % 256
        self.outcome = 1 if ok else 2
        self.state = b'+' if ok else b'-'
        return ok

    async def request(self):
        if self.pending is not None and not self.pending.done():
            return await asyncio.shield(self.pending)
        now = asyncio.get_running_loop().time()
        if self.closing or now < self.next_check:
            return False
        # Recheck soon after startup if the first actual destination stalls.
        self.next_check = now + (2 if self.pending is None else 10)
        self.pending = asyncio.create_task(self.check())
        return await asyncio.shield(self.pending)

    async def monitor(self):
        while not self.closing:
            await self.request()
            for _ in range(8):
                await asyncio.sleep(15)
                if self.state != b'+':
                    break

dns = DNSMonitor()

async def resolve(name):
    loop = asyncio.get_running_loop()
    async def addresses():
        return await loop.getaddrinfo(name, 443, type=socket.SOCK_STREAM)
    # Only retry DNS before any server connection is established. Cancelling
    # one browser request must not cancel other clients' shared recovery.
    first = asyncio.create_task(addresses())
    try:
        done, _ = await asyncio.wait([first], timeout=2)
        if done:
            try:
                return first.result()
            except socket.gaierror:
                pass
        if await dns.request():
            # Stalled calls may still be occupying all default worker threads.
            return await loop.run_in_executor(dns.retry_pool, socket.getaddrinfo,
                                              name, 443, 0, socket.SOCK_STREAM)
        return await asyncio.wait_for(first, 4)
    finally:
        if first.done() and not first.cancelled():
            first.exception()
        first.cancel()

async def connect(name):
    addresses = await resolve(name)
    for family, _, _, _, target in addresses:
        ip = ipaddress.ip_address(target[0])
        if not ip.is_global or ip.is_multicast or ip.is_reserved or ip.is_loopback or ip.is_link_local:
            continue
        if ip.version == 6 and (ip.ipv4_mapped or ip.sixtofour or ip.teredo or ip not in ipaddress.ip_network('2000::/3')):
            continue
        try:
            return await asyncio.wait_for(asyncio.open_connection(str(ip), 443, family=family), 2.5)
        except (OSError, asyncio.TimeoutError):
            pass
    raise OSError()

async def copy(reader, writer):
    while True:
        data = await reader.read(65536)
        if not data:
            if writer.can_write_eof():
                writer.write_eof()
            return
        writer.write(data)
        await writer.drain()

async def serve(reader, writer):
    remote = None
    tasks = []
    try:
        line = await asyncio.wait_for(reader.readline(), 5)
        if line == b'?\n':
            writer.write(dns.state + bytes((dns.sequence, dns.outcome)))
            await writer.drain()
            return
        name = line.rstrip(b'\n').decode('ascii')
        if len(name) > 253 or '.' not in name or not all(c.isalnum() or c in '.-' for c in name):
            return
        upstream, remote = await asyncio.wait_for(connect(name + '.'), 22)
        writer.write(b'+')
        await writer.drain()
        tasks = [asyncio.create_task(copy(reader, remote)), asyncio.create_task(copy(upstream, writer))]
        await asyncio.gather(*tasks)
    except (ValueError, OSError, asyncio.TimeoutError):
        pass
    finally:
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        if remote:
            remote.close()
        writer.close()

async def main():
    directory = os.path.dirname(path)
    os.mkdir(directory, 0o700)
    try:
        server = await asyncio.start_unix_server(serve, path=path, limit=1024)
        done = asyncio.Event()
        loop = asyncio.get_running_loop()
        authorization = bytearray()
        def control():
            global repair_node
            data = os.read(0, 256)
            authorization.extend(data)
            if not data or repair_node or len(authorization) > 129:
                dns.closing = True
                done.set()
            elif authorization.endswith(b'\n'):
                repair_node = authorization[:-1].decode('ascii')
        loop.add_reader(0, control)
        monitor = asyncio.create_task(dns.monitor())
        print('ready')
        await done.wait()
        dns.closing = True
        monitor.cancel()
        dns.pool.shutdown(wait=False)
        dns.retry_pool.shutdown(wait=False)
        loop.remove_reader(0)
        server.close()
        await server.wait_closed()
    finally:
        if os.path.exists(path):
            os.unlink(path)
        os.rmdir(directory)
asyncio.run(main())
"""#
}
