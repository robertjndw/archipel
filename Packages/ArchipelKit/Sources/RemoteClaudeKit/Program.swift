import Foundation
import Synchronization

/// A program on this Mac that is waited for.
enum Program {
    /// Standard output and error together. Status -1 when it did not start or took too long.
    static func run(_ executable: String, _ arguments: [String], in folder: URL, limit: Duration = .seconds(60)) async -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let running = Mutex(process)
        let isLate = Mutex(false)
        let timer = Task {
            try await Task.sleep(for: limit)
            isLate.withLock { $0 = true }
            running.withLock { if $0.isRunning { kill($0.processIdentifier, SIGKILL) } }
        }
        defer { timer.cancel() }
        // On a thread of its own: reading until the end blocks.
        let output = await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, String)?, Never>) in
            Thread {
                do { try running.withLock { try $0.run() } } catch { return continuation.resume(returning: nil) }
                let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
                let status = running.withLock { process in
                    process.waitUntilExit()
                    return process.terminationStatus
                }
                continuation.resume(returning: (status, String(decoding: bytes, as: UTF8.self)))
            }.start()
        }
        guard let output else { return (-1, "") }
        return (isLate.withLock { $0 } ? -1 : output.0, output.1)
    }
}
