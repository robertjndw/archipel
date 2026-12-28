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
        struct State {
            var isRunning = false
            var isLate = false
            var waiting: CheckedContinuation<(status: Int32, output: String), Never>?

            /// Only the first answer counts.
            mutating func answer(_ status: Int32, _ output: String) {
                waiting?.resume(returning: (status, output))
                waiting = nil
            }
        }
        // Never held while waiting for the program, or the timer could not get to it.
        let state = Mutex(State())
        let timer = Task {
            try await Task.sleep(for: limit)
            state.withLock { state in
                state.isLate = true
                if state.isRunning, process.isRunning { kill(process.processIdentifier, SIGKILL) }
                // Not left to the thread below: what the program has started can still hold the pipe
                // open, and it reads until that ends as well.
                state.answer(-1, "")
            }
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            state.withLock { $0.waiting = continuation }
            // On a thread of its own: reading until the end blocks.
            Thread {
                let hasStarted = state.withLock { state in
                    state.isRunning = !state.isLate && (try? process.run()) != nil
                    if !state.isRunning { state.answer(-1, "") }
                    return state.isRunning
                }
                guard hasStarted else { return }
                let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                state.withLock { $0.answer(process.terminationStatus, String(decoding: bytes, as: UTF8.self)) }
            }.start()
        }
    }
}
