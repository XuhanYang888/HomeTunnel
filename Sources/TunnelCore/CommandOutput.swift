import Foundation
import Darwin

enum CommandOutput {
    static func read(_ process: Process, failure: String) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try invoke(process, failure: failure) })
            }
        }
    }

    private static func invoke(_ process: Process, failure: String) throws -> Data {
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            throw TunnelError.message(failure)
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
        guard process.terminationStatus == 0 else { throw TunnelError.message(failure) }
        return output
    }
}
