@testable import AgentKit
import Foundation
import Testing
import TestSupport

private final class BundleToken {}

/// `swift test` builds the helper next to the test bundle, so look there.
func hookBinaryURL() throws -> URL {
    let candidates = [Bundle(for: BundleToken.self), Bundle.main].map {
        $0.bundleURL.deletingLastPathComponent().appending(path: "archipel-hook")
    }
    return try #require(
        candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
        "archipel-hook not found next to the test bundle"
    )
}

/// sun_path holds about 104 bytes and NSTemporaryDirectory is long on macOS, so use /tmp.
func shortSocketURL() -> URL {
    URL(fileURLWithPath: "/tmp/ahk-\(UUID().uuidString.prefix(8)).sock")
}

extension HookServer.Limits {
    /// For every test that isn't about the deadline. A helper that is kept waiting between connecting
    /// and closing would otherwise lose its message.
    static let patient = Self(readDeadline: 60)
}

struct HookRun {
    var status: Int32
    var stdout: Data
    var duration: Duration
}

func runHook(arguments: [String] = [], environment: [String: String], stdin: String = "") async throws -> HookRun {
    // Timed inside, so the duration is the helper's own and not how long we waited for a thread.
    try await blocking { try runHookBlocking(arguments: arguments, environment: environment, stdin: stdin) }
}

private func runHookBlocking(arguments: [String], environment: [String: String], stdin: String) throws -> HookRun {
    let process = Process()
    process.executableURL = try hookBinaryURL()
    process.arguments = arguments
    // Its own limit counts from its start and ends it with status 0 and nothing sent, which a busy
    // machine can reach before the helper has read its input.
    process.environment = environment.merging(["ARCHIPEL_HOOK_TIME_LIMIT": "60"]) { given, _ in given }
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output

    let clock = ContinuousClock()
    let start = clock.now
    try process.run()
    // On a busy runner the helper's watchdog can exit before a large stdin is written. The write
    // would then raise SIGPIPE and kill the whole test process, failing every test instead of the
    // slow one.
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    try? input.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
    try input.fileHandleForWriting.close()
    let stdout = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return HookRun(status: process.terminationStatus, stdout: stdout, duration: clock.now - start)
}

/// Collects `count` messages, or whatever arrived before the timeout.
func collect(_ count: Int, from server: HookServer, timeout: Duration = .seconds(30)) async -> [HookMessage] {
    await withTaskGroup(of: [HookMessage]?.self) { group in
        group.addTask {
            var received: [HookMessage] = []
            for await message in server.messages {
                received.append(message)
                if received.count == count { break }
            }
            return received
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? []
    }
}

/// Runs `send` again and again until the server has a message. For servers with a short deadline or
/// few slots, which may drop a sender that is slow or early.
func collectFirst(from server: HookServer, repeating send: @escaping @Sendable () async throws -> Void) async -> [HookMessage] {
    let repeats = Task {
        while !Task.isCancelled {
            try? await send()
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
    // Once only: cancelling a reader ends the stream for good.
    let messages = await collect(1, from: server)
    repeats.cancel()
    await repeats.value
    return messages
}

/// A raw client that has already sent `text`. A server with a short deadline may hang up before a
/// slow test has written it, so that is tried again.
func connectClient(to socketURL: URL, writing text: String) throws -> Int32 {
    let bytes = Array(text.utf8)
    var code: Int32 = 0
    for _ in 0..<20 {
        let client = try connectClient(to: socketURL)
        let written = write(client, bytes, bytes.count)
        if written == bytes.count { return client }
        code = errno
        close(client)
        guard written < 0, [EPIPE, ECONNRESET, ENOTCONN].contains(code) else { break }
    }
    throw HookServerError.system(call: "write", errno: code)
}

/// A raw client, for the things the helper never does. Reads give up after thirty seconds so a
/// server that fails to hang up fails the test instead of blocking it.
func connectClient(to socketURL: URL) throws -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketURL.path.utf8) }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(fd >= 0)
    var timeout = timeval(tv_sec: 30, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    // The server may hang up at any time, and SIGPIPE would end the whole test process.
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        throw HookServerError.system(call: "connect", errno: errno)
    }
    return fd
}
