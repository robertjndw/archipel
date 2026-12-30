import ArchipelCore
@testable import ControlKit
import Darwin
import Foundation
import Synchronization
import Testing
import TestSupport

/// The control socket end to end, through `ControlClient` or a raw client for what the command
/// never does.
@Suite(.serialized)
struct ControlServerTests {
    @Test func requestAndReplyRoundTrip() async throws {
        let socket = shortSocketURL()
        let seen = Mutex<ControlRequest?>(nil)
        let server = ControlServer(socketURL: socket) { request in
            seen.withLock { $0 = request }
            return ControlResponse(result: ControlResult(opened: request.workingDirectory))
        }
        try server.start()
        defer { server.stop() }

        let request = ControlRequest(workingDirectory: "/repo", command: .listWorktrees(.init(all: true)))
        let response = try await send(request, to: socket)
        #expect(response == ControlResponse(result: ControlResult(opened: "/repo")))
        #expect(seen.withLock { $0 } == request)
    }

    @Test func replySlowerThanTheReadDeadlineStillArrives() async throws {
        let socket = shortSocketURL()
        let started = Flag()
        let server = ControlServer(socketURL: socket, limits: .init(readDeadline: 0.2)) { _ in
            started.set()
            try? await Task.sleep(for: .milliseconds(800))
            return ControlResponse(result: ControlResult(opened: "late"))
        }
        try server.start()
        defer { server.stop() }

        let deadline = ContinuousClock.now + .seconds(30)
        var response: ControlResponse?
        while response == nil {
            do {
                response = try await send(.init(workingDirectory: "/", command: .status), to: socket)
            } catch ControlClientError.disconnected where !started.isSet && ContinuousClock.now < deadline {
                // The deadline passed before the request was written, so the handler never ran.
            }
        }
        #expect(response?.result?.opened == "late")
    }

    @Test func clientThatHangsUpCancelsItsHandler() async throws {
        let socket = shortSocketURL()
        let started = Flag()
        let cancelled = Flag()
        let server = ControlServer(socketURL: socket) { _ in
            started.set()
            // Never finishes on its own, so only cancellation gets out of here.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            cancelled.set()
            return ControlResponse(error: ControlError("cancelled"))
        }
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: socket)
        try writeAll(requestLine(.init(workingDirectory: "/", command: .status)), to: client)
        try await waitUntil { started.isSet }
        close(client)
        try await waitUntil { cancelled.isSet }
    }

    @Test func stopCancelsRunningHandlersAndHangsUp() async throws {
        let socket = shortSocketURL()
        let started = Flag()
        let cancelled = Flag()
        let server = ControlServer(socketURL: socket) { _ in
            started.set()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            cancelled.set()
            return ControlResponse(error: ControlError("cancelled"))
        }
        try server.start()

        let reply = Task { try await send(.init(workingDirectory: "/", command: .status), to: socket) }
        try await waitUntil { started.isSet }
        server.stop()
        try await waitUntil { cancelled.isSet }
        await #expect(throws: ControlClientError.disconnected) { try await reply.value }
    }

    @Test(arguments: [
        ("not json at all", "not a JSON object"),
        (#"["a", "list"]"#, "not a JSON object"),
        (#"{"version": 1, "workingDirectory": "/", "command": {"teleport": {}}}"#, #"does not know the command "teleport""#),
        (#"{"version": 99, "workingDirectory": "/", "command": {"teleport": {}}}"#, "newer than the running Archipel"),
        (#"{"version": 1, "command": {"status": {}}}"#, "workingDirectory is missing"),
        (#"{"version": 1, "workingDirectory": "/", "command": {"removeWorktree": {"_0": {"force": true}}}}"#, "worktree is missing"),
    ])
    func unreadableRequestsAreAnsweredInWords(line: String, expected: String) async throws {
        let socket = shortSocketURL()
        let handled = Flag()
        let server = ControlServer(socketURL: socket) { _ in
            handled.set()
            return ControlResponse(result: ControlResult())
        }
        try server.start()
        defer { server.stop() }

        let reply = try await rawExchange(Data((line + "\n").utf8), with: socket)
        let response = try JSONDecoder().decode(ControlResponse.self, from: reply)
        #expect(response.result == nil)
        let message = try #require(response.error?.message)
        #expect(message.contains(expected), "\(message)")
        #expect(!handled.isSet)
    }

    @Test func newerVersionThatStillDecodesIsHandled() async throws {
        let socket = shortSocketURL()
        let server = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult(opened: "ok")) }
        try server.start()
        defer { server.stop() }

        // Keys are only added, so a newer command that sends nothing new is understood.
        let line = #"{"version": 2, "workingDirectory": "/", "command": {"status": {}}, "later": true}"# + "\n"
        let reply = try await rawExchange(Data(line.utf8), with: socket)
        #expect(try JSONDecoder().decode(ControlResponse.self, from: reply).result?.opened == "ok")
    }

    @Test func oversizedRequestIsRefusedInWords() async throws {
        let socket = shortSocketURL()
        let server = ControlServer(socketURL: socket, limits: .init(readDeadline: 60)) { _ in
            ControlResponse(result: ControlResult())
        }
        try server.start()
        defer { server.stop() }

        // Through the real client, which has to find the answer after its write was cut off.
        let prompt = String(repeating: "x", count: ControlProtocol.maxRequestBytes + 1)
        let request = ControlRequest(workingDirectory: "/", command: .startSession(.init(agent: .init(prompt: prompt))))
        let response = try await send(request, to: socket)
        #expect(response.error?.message.contains("larger than 1 MiB") == true)
    }

    @Test func silentClientIsDroppedAtTheDeadline() async throws {
        let socket = shortSocketURL()
        let server = ControlServer(socketURL: socket, limits: .init(readDeadline: 0.2)) { _ in
            ControlResponse(result: ControlResult())
        }
        try server.start()
        defer { server.stop() }

        // Without the limit set above the deadline would be five seconds.
        let isQuick = try await isEverQuicker(than: .seconds(3)) {
            let clock = ContinuousClock()
            let start = clock.now
            // Half a request, then nothing. The server hangs up without an answer.
            let silent = try connectClient(to: socket, writing: #"{"version": 1, "workingD"#)
            defer { close(silent) }
            let answer = try await readToEnd(silent)
            #expect(answer.isEmpty)
            return clock.now - start
        }
        #expect(isQuick)
    }

    @Test func largeReplyReachesASlowReader() async throws {
        let socket = shortSocketURL()
        let opened = String(repeating: "y", count: 4 << 20)
        let server = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult(opened: opened)) }
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: socket)
        defer { close(client) }
        try writeAll(requestLine(.init(workingDirectory: "/", command: .status)), to: client)
        // Small reads with pauses, so the server finds the socket buffer full many times over.
        let reply = try await blocking {
            var reply = Data()
            var chunk = [UInt8](repeating: 0, count: 256 * 1024)
            var reads = 0
            while true {
                let count = chunk.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
                if count <= 0 { break }
                reply.append(contentsOf: chunk[..<count])
                reads += 1
                if reads.isMultiple(of: 8) { usleep(5_000) }
            }
            return reply
        }
        #expect(reply.last == UInt8(ascii: "\n"))
        #expect(try JSONDecoder().decode(ControlResponse.self, from: reply.dropLast()).result?.opened == opened)
    }

    @Test func slowHandlerDoesNotHoldUpAnother() async throws {
        let socket = shortSocketURL()
        let release = Flag()
        let server = ControlServer(socketURL: socket) { request in
            if request.workingDirectory == "/slow" {
                while !release.isSet && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            return ControlResponse(result: ControlResult(opened: request.workingDirectory))
        }
        try server.start()
        defer { server.stop() }

        async let slow = send(.init(workingDirectory: "/slow", command: .status), to: socket)
        let fast = try await send(.init(workingDirectory: "/fast", command: .status), to: socket)
        #expect(fast.result?.opened == "/fast")
        release.set()
        #expect(try await slow.result?.opened == "/slow")
    }

    @Test func connectionsBeyondTheCapAreTurnedAway() async throws {
        let socket = shortSocketURL()
        let release = Flag()
        let started = Flag()
        let server = ControlServer(socketURL: socket, limits: .init(maxConnections: 1)) { request in
            if request.workingDirectory == "/slow" {
                started.set()
                while !release.isSet && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            return ControlResponse(result: ControlResult(opened: request.workingDirectory))
        }
        try server.start()
        defer { server.stop() }

        let slow = Task { try await send(.init(workingDirectory: "/slow", command: .status), to: socket) }
        try await waitUntil { started.isSet }
        await #expect(throws: ControlClientError.disconnected) {
            try await send(.init(workingDirectory: "/turned-away", command: .status), to: socket)
        }
        release.set()
        #expect(try await slow.value.result?.opened == "/slow")
        // The slot is given back as the connection closes, which is just after the client has read.
        let deadline = ContinuousClock.now + .seconds(30)
        while (try? await send(.init(workingDirectory: "/after", command: .status), to: socket)) == nil {
            try #require(ContinuousClock.now < deadline, "the slot never came back")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func readerThatStopsReadingIsDroppedAndGivesItsSlotBack() async throws {
        let socket = shortSocketURL()
        // Far more than the socket buffers hold, so the write stalls.
        let big = String(repeating: "z", count: 4 << 20)
        let server = ControlServer(socketURL: socket, limits: .init(writeStallTimeout: 0.3, maxConnections: 1)) { request in
            ControlResponse(result: ControlResult(opened: request.workingDirectory == "/big" ? big : "small"))
        }
        try server.start()
        defer { server.stop() }

        let stuck = try connectClient(to: socket)
        defer { close(stuck) }
        try writeAll(requestLine(.init(workingDirectory: "/big", command: .status)), to: stuck)
        // Reading would count as progress, so only peek until the reply starts to arrive, which is
        // when the stall clock starts. The server ignores what comes after a request, so sending
        // more shows when it has hung up.
        try await waitUntil {
            var byte: UInt8 = 0
            return recv(stuck, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 1
        }
        try await waitUntil {
            var byte: UInt8 = 0
            return Darwin.send(stuck, &byte, 1, MSG_DONTWAIT) < 0 && errno != EAGAIN && errno != EINTR
        }
        let partial = try await readToEnd(stuck)
        #expect(partial.count < 4 << 20)
        #expect(try await send(.init(workingDirectory: "/", command: .status), to: socket).result?.opened == "small")
    }

    @Test func stoppedServerStartsAgainOnTheSamePath() async throws {
        let socket = shortSocketURL()
        let server = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult(opened: "again")) }
        try server.start()
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        await #expect(throws: ControlClientError.unreachable) {
            try await send(.init(workingDirectory: "/", command: .status), to: socket)
        }

        try server.start()
        defer { server.stop() }
        #expect(try await send(.init(workingDirectory: "/", command: .status), to: socket).result?.opened == "again")

        // A fresh server at the path of a stopped one works as well.
        server.stop()
        let replacement = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult(opened: "new")) }
        try replacement.start()
        defer { replacement.stop() }
        #expect(try await send(.init(workingDirectory: "/", command: .status), to: socket).result?.opened == "new")
    }

    @Test func secondServerLeavesARunningOneAlone() async throws {
        let socket = shortSocketURL()
        let first = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult(opened: "first")) }
        try first.start()
        defer { first.stop() }

        let second = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult(opened: "second")) }
        #expect(throws: UnixSocketError.socketInUse(path: socket.path)) { try second.start() }
        second.stop()
        #expect(try await send(.init(workingDirectory: "/", command: .status), to: socket).result?.opened == "first")
    }

    @Test func socketIsOnlyTheUsers() throws {
        let socket = shortSocketURL()
        let server = ControlServer(socketURL: socket) { _ in ControlResponse(result: ControlResult()) }
        try server.start()
        defer { server.stop() }

        let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSocket)
        #expect((attributes[.posixPermissions] as? NSNumber)?.int16Value == 0o600)
    }

    @Test func clientErrors() async throws {
        let request = ControlRequest(workingDirectory: "/", command: .status)
        await #expect(throws: ControlClientError.unreachable) { try await send(request, to: "") }
        await #expect(throws: ControlClientError.unreachable) { try await send(request, to: shortSocketURL().path) }
        await #expect(throws: ControlClientError.unreachable) {
            try await send(request, to: "/tmp/" + String(repeating: "x", count: 120) + ".sock")
        }

        // A plain file where the socket should be refuses like a socket nobody listens on.
        let file = shortSocketURL()
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { unlink(file.path) }
        await #expect(throws: ControlClientError.unreachable) { try await send(request, to: file.path) }

        // A socket the user may not write to, which is how a sandbox's refusal looks from here.
        let locked = shortSocketURL()
        let lockedServer = ControlServer(socketURL: locked) { _ in ControlResponse(result: ControlResult()) }
        try lockedServer.start()
        defer { lockedServer.stop() }
        chmod(locked.path, 0o000)
        await #expect(throws: ControlClientError.denied) { try await send(request, to: locked.path) }

        // Something that hangs up without answering, and something that answers nonsense.
        await #expect(throws: ControlClientError.disconnected) {
            try await send(request, to: try fakeServer(answering: nil))
        }
        await #expect(throws: ControlClientError.unreadableReply) {
            try await send(request, to: try fakeServer(answering: "{\"neither\": 1}\n"))
        }
        await #expect(throws: ControlClientError.unreadableReply) {
            try await send(request, to: try fakeServer(answering: "not json\n"))
        }
    }

    // MARK: Helpers

    /// A listener that reads one line, writes `answer` (or nothing) and hangs up.
    private func fakeServer(answering answer: String?) throws -> String {
        let socket = shortSocketURL()
        let listener = Mutex<UnixSocketListener?>(nil)
        let made = try UnixSocketListener(path: socket.path, queue: DispatchQueue(label: "fake-control")) { fd in
            Thread {
                var byte: UInt8 = 0
                while read(fd, &byte, 1) == 1, byte != UInt8(ascii: "\n") {}
                if let answer { try? writeAll(Data(answer.utf8), to: fd) }
                close(fd)
                listener.withLock { $0?.stop() }
            }.start()
        }
        listener.withLock { $0 = made }
        return socket.path
    }
}

/// sun_path holds about 104 bytes and NSTemporaryDirectory is long on macOS, so use /tmp.
private func shortSocketURL() -> URL {
    URL(fileURLWithPath: "/tmp/act-\(UUID().uuidString.prefix(8)).sock")
}

/// Off the cooperative pool, since the client blocks until the reply comes.
private func send(_ request: ControlRequest, to socketURL: URL) async throws -> ControlResponse {
    try await send(request, to: socketURL.path)
}

private func send(_ request: ControlRequest, to path: String) async throws -> ControlResponse {
    try await blocking { try ControlClient.send(request, to: path) }
}

private func requestLine(_ request: ControlRequest) throws -> Data {
    try JSONEncoder().encode(request) + Data("\n".utf8)
}

/// Writes a request on a raw connection and returns the reply line without its newline.
private func rawExchange(_ data: Data, with socketURL: URL) async throws -> Data {
    let client = try connectClient(to: socketURL)
    defer { close(client) }
    try writeAll(data, to: client)
    let reply = try await readToEnd(client)
    #expect(reply.last == UInt8(ascii: "\n"))
    return reply.dropLast()
}

/// Reads until the server hangs up. Reads give up after thirty seconds, so a server that fails to
/// hang up fails the test instead of blocking it.
private func readToEnd(_ fd: Int32) async throws -> Data {
    try await blocking {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: chunk[..<count])
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0 {
                throw UnixSocketError.system(call: "read", errno: errno)
            } else {
                return data
            }
        }
    }
}

/// Connects and sends `text`. A server with a short deadline may hang up before a slow test has
/// written it, so that is tried again.
private func connectClient(to socketURL: URL, writing text: String) throws -> Int32 {
    var attempts = 0
    while true {
        let client = try connectClient(to: socketURL)
        attempts += 1
        do {
            try writeAll(Data(text.utf8), to: client)
            return client
        } catch let UnixSocketError.system(_, code) where attempts < 20 && [EPIPE, ECONNRESET, ENOTCONN].contains(code) {
            close(client)
        }
    }
}

private func connectClient(to socketURL: URL) throws -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketURL.path.utf8) }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(fd >= 0)
    var timeout = timeval(tv_sec: 30, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        throw UnixSocketError.system(call: "connect", errno: errno)
    }
    return fd
}

private func writeAll(_ data: Data, to fd: Int32) throws {
    try data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { throw UnixSocketError.system(call: "write", errno: errno) }
            offset += written
        }
    }
}

/// Polls rather than sleeping a fixed time, so a slow runner only makes the test slower.
private func waitUntil(timeout: Duration = .seconds(30), _ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        try #require(ContinuousClock.now < deadline, "condition not met in time")
        try await Task.sleep(for: .milliseconds(10))
    }
}

private final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
