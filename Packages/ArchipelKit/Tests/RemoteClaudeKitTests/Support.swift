import ACPKit
import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import RemoteClaudeKit

/// Runs the commands right here, or in a container, the way the helper does on a machine: in a
/// group of their own that is killed as a whole.
final class LocalCommands: RemoteCommands {
    private let prefix: [String]
    private let environment: [String: String]
    private let path: String?
    /// Every program that was started, with its arguments.
    let calls = Mutex<[[String]]>([])
    /// Bytes that went to them.
    let sent = Mutex(0)

    init(prefix: [String] = [], environment: [String: String] = [:], path: String? = nil) {
        self.prefix = prefix
        self.path = path
        self.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/empty", "SHELL": "/bin/zsh", "LANG": "en_US.UTF-8"].merging(environment) { $1 }
    }

    func searchPATH() async -> String? { path }

    func run(_ argv: [String], stdin: Data, onOutput: @escaping @Sendable (RemoteCommandStream, Data) async -> Void) async throws -> Int32 {
        calls.withLock { $0.append(argv) }
        sent.withLock { $0 += stdin.count }
        let argv = prefix + argv
        let process = GroupProcess()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let (chunks, continuation) = AsyncStream.makeStream(of: (RemoteCommandStream, Data).self)
            async let status = blocking { [environment] in
                defer { continuation.finish() }
                return try process.run(argv, environment: environment, stdin: stdin) { continuation.yield(($0, $1)) }
            }
            for await (stream, bytes) in chunks { await onOutput(stream, bytes) }
            let result = try await status
            try Task.checkCancellation()
            return result
        } onCancel: {
            process.kill()
        }
    }
}

/// Foundation's Process cannot make a process group.
final class GroupProcess: Sendable {
    private let pid = Mutex<(pid: pid_t, isKilled: Bool)>((0, false))

    func kill() {
        pid.withLock { state in
            state.isKilled = true
            if state.pid > 0 { Darwin.kill(-state.pid, SIGKILL) }
        }
    }

    func run(_ argv: [String], environment: [String: String], stdin: Data, onOutput: (RemoteCommandStream, Data) -> Void) throws -> Int32 {
        var pipes = (stdin: [Int32](repeating: 0, count: 2), stdout: [Int32](repeating: 0, count: 2), stderr: [Int32](repeating: 0, count: 2))
        for end in [pipe(&pipes.stdin), pipe(&pipes.stdout), pipe(&pipes.stderr)] where end != 0 { throw POSIXError(.EMFILE) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipes.stdin[0], 0)
        posix_spawn_file_actions_adddup2(&actions, pipes.stdout[1], 1)
        posix_spawn_file_actions_adddup2(&actions, pipes.stderr[1], 2)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)

        let arguments = argv.map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { for pointer in arguments + variables { free(pointer) } }
        let failure = pid.withLock { state -> Int32 in
            guard !state.isKilled else { return ECANCELED }
            return posix_spawnp(&state.pid, argv[0], &actions, &attributes, arguments, variables)
        }
        for end in [pipes.stdin[0], pipes.stdout[1], pipes.stderr[1]] { close(end) }
        guard failure == 0 else {
            for end in [pipes.stdin[1], pipes.stdout[0], pipes.stderr[0]] { close(end) }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        let child = pid.withLock { $0.pid }
        Leftovers.watch(group: child)
        // Something the program started may still be running, and then the group stays watched.
        defer { if Darwin.kill(-child, 0) != 0 { Leftovers.forget(group: child) } }
        let input = pipes.stdin[1]
        _ = fcntl(input, F_SETNOSIGPIPE, 1)
        Thread {
            stdin.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = write(input, bytes.baseAddress! + offset, bytes.count - offset)
                    guard count > 0 else { break }
                    offset += count
                }
            }
            close(input)
        }.start()

        var status: Int32 = 0
        var end: ContinuousClock.Instant?
        var open: [(fd: Int32, stream: RemoteCommandStream)] = [(pipes.stdout[0], .stdout), (pipes.stderr[0], .stderr)]
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while !open.isEmpty {
            // Like the helper, which gives output a second once the program itself is over. Something it
            // left behind can hold on to the pipes for good.
            if end == nil, waitpid(child, &status, WNOHANG) == child {
                pid.withLock { $0.pid = 0 }
                end = .now + .seconds(1)
            }
            var waiting = open.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&waiting, nfds_t(waiting.count), 50)
            // Not while there is something to read, unless that never stops.
            if let end, (ready == 0 && end < .now) || end + .seconds(30) < .now { break }
            for (index, item) in waiting.enumerated().reversed() where item.revents != 0 {
                let count = Darwin.read(item.fd, &buffer, buffer.count)
                if count > 0 {
                    onOutput(open[index].stream, Data(buffer[..<count]))
                } else {
                    close(item.fd)
                    open.remove(at: index)
                }
            }
        }
        for item in open { close(item.fd) }
        if end == nil {
            while waitpid(child, &status, 0) < 0, errno == EINTR {}
            pid.withLock { $0.pid = 0 }
        }
        return status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
    }
}

final class Folder: Sendable {
    let path: String

    /// Below the real path of the temp folder, since the sandbox and `pwd` go by that one.
    init(_ name: String = "Remote Claude's") throws {
        let base = realpath(NSTemporaryDirectory(), nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }!
        path = base + "/\(name)-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    var url: URL { URL(filePath: path, directoryHint: .isDirectory) }

    @discardableResult
    func write(_ text: String, to name: String, mode: Int? = nil) throws -> String {
        let file = path + "/" + name
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(filePath: file))
        if let mode { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file) }
        return file
    }

    func read(_ name: String) -> String? {
        FileManager.default.contents(atPath: path + "/" + name).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The process id in a file, once all of it is there.
    func pid(_ name: String) -> pid_t? {
        read(name).flatMap { $0.hasSuffix("\n") ? pid_t($0.dropLast()) : nil }
    }

    func mode(_ name: String) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: path + "/" + name)[.posixPermissions] as? Int) ?? -1
    }

    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: path).sorted() }
}

/// For a command that waits until the test writes the file "go". It gives up after a while, since a test
/// that fails never writes it.
let untilGo = "i=0; until [ -e go ] || [ $i -ge 6000 ]; do sleep 0.02; i=$((i+1)); done"

func eventually(_ what: Comment, within limit: Duration = .seconds(30), _ isTrue: () async throws -> Bool) async throws {
    let end = ContinuousClock.now + limit
    while try await !isTrue() {
        guard ContinuousClock.now < end else {
            Issue.record("never happened: \(what)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// A program on a terminal of its own.
final class TerminalProgram: Sendable {
    /// Of the terminal, as the program sees it.
    let path: String
    private let master: Int32
    private let pid: pid_t
    private let output = Mutex(Data())

    init(_ launch: RemoteClaudeLaunch, columns: UInt16 = 200, rows: UInt16 = 60) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw POSIXError(.ENXIO) }
        let path = String(cString: ptsname(master))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Opened by the new session itself, which makes it the terminal it is controlled by.
        posix_spawn_file_actions_addopen(&actions, 0, path, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        posix_spawn_file_actions_addchdir(&actions, launch.workingFolder.path(percentEncoded: false))
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments = ([launch.executable] + launch.arguments).map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        // What Ghostty and the app would have in there, none of which may arrive.
        let variables = [strdup("LEAKED=from-the-app"), strdup("ANTHROPIC_AUTH_TOKEN=from-the-app"), nil]
        defer { variables.forEach { free($0) } }
        var pid: pid_t = 0
        let failure = posix_spawn(&pid, launch.executable, &actions, &attributes, arguments, variables)
        close(slave)
        guard failure == 0 else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        Leftovers.watch(group: pid)
        self.path = path
        self.master = master
        self.pid = pid
        Thread { [self, master] in
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = read(master, &buffer, buffer.count)
                guard count > 0 else { return }
                output.withLock { $0.append(contentsOf: buffer[..<count]) }
            }
        }.start()
    }

    var raw: Data { output.withLock { $0 } }
    var isRunning: Bool { kill(pid, 0) == 0 }

    func type(_ text: String) {
        let bytes = Array(text.utf8)
        _ = write(master, bytes, bytes.count)
    }

    func clear() { output.withLock { $0.removeAll() } }

    /// Without spaces and escape sequences: programs like this one move the cursor instead of
    /// printing a space.
    var text: String { Self.squeezed(String(decoding: raw, as: UTF8.self)) }

    static func squeezed(_ text: String) -> String { ToolText.clean(text).filter { !$0.isWhitespace } }

    func shows(_ needle: String, within limit: Duration = .seconds(30)) async throws {
        try await eventually("the terminal shows \(needle): \(text.suffix(1500))", within: limit) { text.contains(Self.squeezed(needle)) }
    }

    /// Waits until nothing has been drawn for a moment. Keys that come while Claude still sets itself
    /// up are shown, but a Return among them is lost.
    func settles() async throws {
        var last = -1
        var since = ContinuousClock.now
        try await eventually("the terminal is quiet") {
            let count = raw.count
            if count != last { (last, since) = (count, .now) }
            return ContinuousClock.now - since > .milliseconds(400)
        }
    }

    func end() {
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        Leftovers.forget(group: pid)
        close(master)
    }
}

/// The app's end of the hook socket.
final class HookListener: Sendable {
    let path: String
    private let received = Received()

    private final class Received: Sendable {
        let messages = Mutex<[JSONValue]>([])
        let isOver = Mutex(false)
    }

    init() throws {
        path = "/private/tmp/arc-\(String(UInt32.random(in: .min ... .max), radix: 36)).sock"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard Self.withAddress(path, { bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        // Only this thread closes the socket. Closed under it, the number could be another test's by the
        // next accept.
        Thread { [received] in
            defer { close(fd) }
            while case let client = accept(fd, nil, nil), client >= 0 {
                guard !received.isOver.withLock({ $0 }) else {
                    close(client)
                    return
                }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1 << 16)
                while case let count = read(client, &buffer, buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
                close(client)
                if let message = try? JSONDecoder().decode(JSONValue.self, from: data) { received.messages.withLock { $0.append(message) } }
            }
        }.start()
    }

    var messages: [JSONValue] { received.messages.withLock { $0 } }
    var events: [String] { messages.compactMap { $0["payload"]?["hook_event_name"]?.stringValue } }

    private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    }

    deinit {
        received.isOver.withLock { $0 = true }
        // Wakes the thread up.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = Self.withAddress(path) { connect(fd, $0, $1) }
        close(fd)
        unlink(path)
    }
}

private final class BundleToken {}

enum Products {
    static let hook = [Bundle(for: BundleToken.self), Bundle.main]
        .map { $0.bundleURL.deletingLastPathComponent().appending(path: "archipel-hook") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}
