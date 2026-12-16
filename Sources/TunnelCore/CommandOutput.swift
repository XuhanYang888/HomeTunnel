import Foundation
import Darwin

enum CommandOutput {
    /// Only accept provider tools installed by root or this login. Resolve
    /// package-manager symlinks before checking and executing the same path.
    static func checkedExecutable(_ file: URL) throws -> URL {
        let resolved = file.resolvingSymlinksInPath()
        var info = stat()
        guard resolved.isFileURL, stat(resolved.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_uid == 0 || info.st_uid == geteuid(),
              FileManager.default.isExecutableFile(atPath: resolved.path) else {
            throw TunnelError.message("Check the provider installation and executable permissions.")
        }
        return resolved
    }

    static func read(_ process: Process, failure: String, limit: Int = 16 * 1024 * 1024,
                     timeout: Duration = .seconds(9)) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try blockingRead(process, failure: failure, limit: limit, timeout: timeout) })
            }
        }
    }

    /// Only for a background dispatch queue, never the Swift cooperative pool.
    static func blockingRead(_ process: Process, failure: String, limit: Int, timeout: Duration) throws -> Data {
        if process.standardInput == nil { process.standardInput = FileHandle.nullDevice }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            throw TunnelError.message(failure)
        }
        let handle = pipe.fileHandleForReading
        defer { try? handle.close() }
        let deadline = ContinuousClock.now + timeout
        var output = Data()
        // A descendant may inherit stdout after the immediate process exits.
        // Bound both EOF and process completion, even with a continuously busy pipe.
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 32_768)
        var eof = false
        while ContinuousClock.now < deadline {
            if eof {
                if !process.isRunning { break }
                usleep(10_000)
                continue
            }
            let ready = poll(&descriptor, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { break }
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= limit - output.count else { break }
            if count == 0 { eof = true }
            else { output.append(buffer, count: count) }
        }
        guard eof, !process.isRunning, process.terminationStatus == 0 else {
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            throw TunnelError.message(failure)
        }
        return output
    }
}
