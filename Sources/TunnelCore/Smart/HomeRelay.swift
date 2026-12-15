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
    var running: Bool { !closed && process.isRunning }

    init() {
        folder = URL(fileURLWithPath: "/tmp/ht-" + UUID().uuidString)
        socket = folder.appendingPathComponent("relay").path
    }

    static func arguments(address: String, user: String, alias: String?, local: String, remote: String) throws -> [String] {
        guard validIP(address, family: AF_INET), alias.map({ validIP($0, family: AF_INET) }) ?? true,
              (1...64).contains(user.utf8.count), user.first != "-",
              user.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45,46,95].contains($0) }) else {
            throw TunnelError.message("Check the home Mac’s account name and address in Settings.")
        }
        var args = ["-F", "/dev/null", "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                    "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=10",
                    "-o", "ServerAliveCountMax=2", "-o", "ForwardAgent=no", "-o", "UpdateHostKeys=no"]
        if let alias { args += ["-o", "HostKeyAlias=" + alias] }
        // Only the fixed program and generated path reach the remote shell.
        let program = helper.replacingOccurrences(of: "'", with: "'\\''")
        return args + ["-L", local + ":" + remote, "-l", user, address,
                       "exec /usr/bin/python3 -I -u -c '" + program + "' " + remote]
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
        process.standardError = FileHandle.nullDevice
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try process.run()
            let deadline = ContinuousClock.now + .seconds(10)
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var greeting = Greeting()
            while process.isRunning && ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if poll(&descriptor, 1, 0) > 0 {
                    let bytes = output.fileHandleForReading.availableData
                    if try greeting.receive(bytes) { return }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw TunnelError.message("Check Remote Login, the SSH key and Python 3 on your home Mac.")
        } catch {
            stop()
            throw error
        }
    }

    // An SSH session can authenticate even when stream forwarding is denied.
    // Exercise both Unix sockets before changing any system proxy setting.
    func verifyForward(isolation: isolated (any Actor)? = #isolation) async throws {
        let path = socket
        let ok = await Task.detached { () -> Bool in
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let size = MemoryLayout<sockaddr_un>.size
            address.sun_len = UInt8(size)
            guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in
                bytes.copyBytes(from: path.utf8)
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(size)) }
            }
            var one: Int32 = 1
            guard result == 0, setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0,
                  Darwin.send(fd, "?\n", 2, 0) == 2 else { return false }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var byte: UInt8 = 0
            return poll(&descriptor, 1, 4000) > 0 && Darwin.recv(fd, &byte, 1, 0) == 1 && byte == 43
        }.value
        if !ok { throw TunnelError.message("The home Mac didn’t accept SSH forwarding. Check Remote Login.") }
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
import asyncio, ipaddress, os, socket, sys
path = sys.argv[1]

async def connect(name):
    addresses = await asyncio.get_running_loop().getaddrinfo(name, 443, type=socket.SOCK_STREAM)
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
            writer.write(b'+')
            await writer.drain()
            return
        name = line.rstrip(b'\n').decode('ascii')
        if len(name) > 253 or '.' not in name or not all(c.isalnum() or c in '.-' for c in name):
            return
        upstream, remote = await asyncio.wait_for(connect(name + '.'), 7)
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
        loop.add_reader(0, done.set)
        print('ready')
        await done.wait()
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
