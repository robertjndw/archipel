import Foundation

/// Runs blocking work, such as starting a process and waiting for it, on a thread of its own and
/// suspends the calling task until it is done.
///
/// Swift Testing runs every test of a target in one process, in parallel, on the cooperative pool,
/// which has only one thread per core (three on a CI runner). A test that waits for a process
/// right on the pool holds one of them, and enough of those at once leave no thread for the tasks
/// the code under test starts itself. A 300 ms timeout task once waited 43 s to start.
///
/// Not a GCD queue either: its pool stops at 64 threads, and with that many tests waiting on work
/// that needs another GCD thread to finish, such as draining a pipe, nothing moves again.
public func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        Thread { continuation.resume(with: Result { try work() }) }.start()
    }
}

/// Runs a program to completion, off the cooperative pool, and returns what it wrote.
public func runProcess(
    _ executable: URL,
    _ arguments: [String],
    in directory: URL? = nil,
    environment: [String: String]? = nil,
    stdin: Data = Data()
) async throws -> ProcessOutput {
    try await blocking {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        if let environment { process.environment = environment }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        // A file and not a pipe, which would need a third thread to fill it.
        let input = FileManager.default.temporaryDirectory.appending(path: "archipel-stdin-\(UUID().uuidString)")
        defer { if !stdin.isEmpty { try? FileManager.default.removeItem(at: input) } }
        if !stdin.isEmpty {
            try stdin.write(to: input)
            process.standardInput = try FileHandle(forReadingFrom: input)
        }
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        // Both pipes at once, since a child that fills one while we block reading the other
        // never exits.
        nonisolated(unsafe) var errorData = Data()
        let drained = DispatchSemaphore(value: 0)
        Thread {
            errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }.start()
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        process.waitUntilExit()
        return ProcessOutput(status: process.terminationStatus, stdout: outputData, stderr: errorData)
    }
}

public struct ProcessOutput: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    /// Standard output as text, without the trailing newline most tools end with.
    public var text: String {
        String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
