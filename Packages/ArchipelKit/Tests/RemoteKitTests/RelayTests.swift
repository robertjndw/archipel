import Darwin
import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// A mutex that threads can hold on to by themselves.
private final class Shared<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<T>(_ body: (inout Value) -> T) -> T { value.withLock { value in nonisolated(unsafe) let result = body(&value); return result } }
}

/// A pty with the relay on it, and this test in place of Ghostty.
private final class Surface: Sendable {
    private struct State {
        var shown = Data()
        var status: Int32?
        var isReading = false
        var isHungUp = false
        /// Answered markers are not part of `shown`.
        var markers = 0
    }

    /// A shell gives its programs 256 open files. The tests run at the same time and each of these
    /// takes several, so a slow Mac gets there.
    private static let hasRoomForFiles: Bool = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return false }
        limit.rlim_cur = max(limit.rlim_cur, min(limit.rlim_max, 4096))
        return setrlimit(RLIMIT_NOFILE, &limit) == 0
    }()

    let pid: pid_t
    private let master: Int32
    private let state = Shared(State())
    /// What this terminal answers.
    private let replies: [(String, String)]
    private let answersMarkers: Bool

    init(_ command: String, _ environment: [String: String], columns: UInt16 = 80, rows: UInt16 = 24, replies: [(String, String)] = [], isReading: Bool = true, answersMarkers: Bool = true) throws {
        self.replies = replies
        self.answersMarkers = answersMarkers
        _ = Self.hasRoomForFiles
        // On a busy CI machine macOS once said that a pty it had just handed out does not exist (ENXIO).
        // Nothing of ours has run by then, so another one will do.
        var attempt = 1
        while true {
            do {
                (master, pid) = try Self.open(command, environment, columns: columns, rows: rows)
                break
            } catch let error as POSIXError where error.code == .ENXIO && attempt < 5 {
                attempt += 1
            }
        }
        if isReading { startReading() }
        let child = pid
        Leftovers.watch(group: child)
        Thread { [state] in
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0, errno == EINTR {}
            state.withLock { $0.status = status & 0x7F == 0 ? (status >> 8) & 0xFF : -(status & 0x7F) }
        }.start()
    }

    /// A new pty with `command` on it.
    private static func open(_ command: String, _ environment: [String: String], columns: UInt16, rows: UInt16) throws -> (master: Int32, pid: pid_t) {
        let master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master) else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            if master >= 0 { close(master) }
            throw error
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // The first terminal a new session opens becomes its own, which is what signals and hangups need.
        posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments = ["/bin/sh", "-c", command].map { strdup($0) } + [nil]
        let variables = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        // The size has to be there before the program looks, and only sticks while someone has the pty open.
        let holder = Darwin.open(name, O_RDWR | O_NOCTTY | O_CLOEXEC)
        defer { close(holder) }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: columns * 8, ws_ypixel: rows * 16)
        _ = ioctl(master, TIOCSWINSZ, &size)
        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/bin/sh", &actions, &attributes, arguments, variables)
        guard result == 0 else {
            close(master)
            throw POSIXError(.init(rawValue: result) ?? .EIO)
        }
        return (master, pid)
    }

    deinit {
        hangUp()
        if status == nil { kill(pid, SIGKILL) }
        Leftovers.forget(group: pid)
    }

    func startReading() {
        state.withLock { $0.isReading = true }
        Thread { [master, state, replies, answersMarkers] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var pending = Data()
            while !state.withLock({ $0.isHungUp }) {
                // Closing a pty waits for whoever is reading from it, so nobody may wait in there.
                var waiting = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 10) > 0 else { continue }
                let count = read(master, &buffer, buffer.count)
                guard count > 0 else { break }
                pending.append(contentsOf: buffer[..<count])
                let answers = state.withLock { Self.show(&pending, replies, answersMarkers, &$0) }
                if !answers.isEmpty { Self.write(answers, to: master) }
            }
            while !state.withLock({ $0.isHungUp }) { usleep(10000) }
            close(master)
        }.start()
    }

    /// Takes markers out and answers questions, a sequence at a time.
    private static func show(_ pending: inout Data, _ replies: [(String, String)], _ answersMarkers: Bool, _ state: inout State) -> Data {
        var answers = Data()
        while let escape = pending.firstIndex(of: 0x1B) {
            state.shown += pending[..<escape]
            pending = Data(pending[escape...])
            let text = String(decoding: pending.prefix(64), as: UTF8.self)
            if let marker = text.prefixMatch(of: /\e\[\?(5\d{4})\$p/) {
                if answersMarkers { answers += Data("\u{1B}[?\(marker.1);0$y".utf8) }
                state.markers += 1
                pending = Data(pending.dropFirst(marker.0.utf8.count))
                continue
            }
            // Maybe one of ours, and the rest is still to come.
            if text.wholeMatch(of: /\e(\[(\?(5\d{0,4}\$?)?)?)?/) != nil { return answers }
            if let reply = replies.first(where: { text.hasPrefix($0.0) }) { answers += Data(reply.1.utf8) }
            state.shown.append(0x1B)
            pending = Data(pending.dropFirst())
        }
        state.shown += pending
        pending = Data()
        return answers
    }

    var shown: Data { state.withLock { $0.shown } }
    var markers: Int { state.withLock { $0.markers } }
    var status: Int32? { state.withLock { $0.status } }

    func type(_ text: String) { type(Data(text.utf8)) }

    func type(_ bytes: Data) { Self.write(bytes, to: master) }

    private static func write(_ bytes: Data, to master: Int32) {
        var rest = bytes[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            rest = rest.dropFirst(count)
        }
    }

    func resize(columns: UInt16, rows: UInt16) {
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    var isRaw: Bool {
        var settings = termios()
        return tcgetattr(master, &settings) == 0 && settings.c_lflag & tcflag_t(ICANON | ECHO) == 0
    }

    func hangUp() {
        let isOurs = state.withLock { state in
            defer { state.isHungUp = true }
            return !state.isHungUp && !state.isReading
        }
        if isOurs { close(master) }
    }
}

/// The app's end of the socket without anything behind it.
private final class FakeApp: Sendable {
    private let folder: ShortFolder
    private let listener: Int32
    private let connection = Mutex<Int32>(-1)
    var environment: [String: String] { [RemoteTerminalRelay.socketVariable: folder.path + "/s", RemoteTerminalRelay.tokenVariable: "tok"] }

    init() throws {
        folder = try ShortFolder()
        listener = try Askpass.listen(at: folder.path + "/s")
        _ = fcntl(listener, F_SETFL, 0)
    }

    deinit {
        close(listener)
        hangUp()
    }

    func connect() async throws {
        let fd = try await blocking { [listener] in accept(listener, nil, nil) }
        connection.withLock { $0 = fd }
    }

    func hangUp() {
        connection.withLock { fd in
            if fd >= 0 { close(fd) }
            fd = -1
        }
    }

    func send(_ type: Character, _ payload: Data) async throws {
        let fd = connection.withLock { $0 }
        var length = Data()
        length.append(littleEndian: UInt32(payload.count))
        let message = Data([type.asciiValue!]) + length + payload
        try await blocking {
            var rest = message[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                guard count > 0 else { throw POSIXError(.EPIPE) }
                rest = rest.dropFirst(count)
            }
        }
    }

    /// Nil at the end of the connection.
    func next() async throws -> (type: Character, payload: Data)? {
        let fd = connection.withLock { $0 }
        return try await blocking {
            func take(_ count: Int) -> Data? {
                var data = Data(count: count)
                guard count > 0 else { return data }
                return data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, count, MSG_WAITALL) } == count ? data : nil
            }
            guard let head = take(5), let length = head.dropFirst().littleEndian(UInt32.self), let payload = take(Int(length)) else { return nil }
            return (Character(Unicode.Scalar(head[0])), payload)
        }
    }

    func expect(_ type: Character) async throws -> Data {
        let message = try #require(try await next())
        try #require(message.type == type)
        return message.payload
    }
}

private func sizes(_ values: UInt16...) -> Data {
    values.reduce(into: Data()) { $0.append(littleEndian: $1) }
}

@Suite(.enabled(if: Products.relay != nil, "archipel-relay was not built next to the tests"), .timeLimit(.minutes(5)))
struct RelayProgramTests {
    private func start(isReading: Bool = true) async throws -> (FakeApp, Surface) {
        let app = try FakeApp()
        let surface = try Surface("exec " + Shell.quoted(try #require(Products.relay).path), app.environment, isReading: isReading)
        try await app.connect()
        #expect(try await app.expect("H").text == "tok")
        #expect(try await app.expect("S") == sizes(80, 24, 640, 384))
        return (app, surface)
    }

    @Test func copiesBothWaysUnchangedAndEndsWithTheStatus() async throws {
        let (app, surface) = try await start()
        #expect(surface.isRaw)
        let every = Data((0...255).map { UInt8($0) }.filter { $0 != 0x1B }) + Data("\n\r\u{1B}[31m\u{E9}".utf8)
        try await app.send("O", every)
        #expect(try await app.expect("W").isEmpty)
        try await eventually("all is shown") { surface.shown == every }
        try await app.send("G", .number(UInt32(1000)))
        surface.type(every)
        var typed = Data()
        while typed.count < every.count { typed += try await app.expect("I") }
        #expect(typed == every)
        surface.resize(columns: 100, rows: 30)
        #expect(try await app.expect("S") == sizes(100, 30, 0, 0))
        try await app.send("O", Data("bye".utf8))
        // The relay gives the terminal two seconds to take the last output, and then ends without the status.
        try await eventually("bye is shown") { surface.shown == every + Data("bye".utf8) }
        try await app.send("X", Data([42]))
        try await eventually("it exits") { surface.status != nil }
        #expect(surface.status == 42 && surface.shown == every + Data("bye".utf8))
        #expect(!surface.isRaw)
    }

    @Test func saysWrittenOnlyOnceItIs() async throws {
        let (app, surface) = try await start(isReading: false)
        let flood = Data(repeating: 0x61, count: 200_000)
        try await app.send("O", flood)
        try await app.send("G", .number(UInt32(10)))
        surface.type("key")
        // Overtakes the output, which nobody reads.
        #expect(try await app.expect("I").text == "key")
        surface.startReading()
        #expect(try await app.expect("W").isEmpty)
        try await eventually("all is shown") { surface.shown == flood }
    }

    @Test func takesNoMoreInputThanAllowed() async throws {
        let (app, surface) = try await start()
        try await app.send("G", .number(UInt32(3)))
        surface.type("abcdef")
        #expect(try await app.expect("I").text == "abc")
        try await app.send("O", Data("x".utf8))
        #expect(try await app.expect("W").isEmpty)
        try await app.send("G", .number(UInt32(1)))
        #expect(try await app.expect("I").text == "d")
    }

    @Test func endsWithTheApp() async throws {
        let (app, surface) = try await start()
        app.hangUp()
        try await eventually("it exits") { surface.status != nil }
        #expect(surface.status == RemoteTerminalRelay.stoppedStatus && !surface.isRaw)
    }

    @Test func endsWithTheTerminal() async throws {
        let (app, surface) = try await start()
        surface.hangUp()
        #expect(try await app.next() == nil)
        try await eventually("it exits") { surface.status != nil }
    }

    @Test func doesNotStartWithoutAnApp() async throws {
        let program = Shell.quoted(try #require(Products.relay).path)
        for environment in [[:], [RemoteTerminalRelay.socketVariable: "/nowhere", RemoteTerminalRelay.tokenVariable: "x"]] {
            let surface = try Surface("exec " + program, environment)
            try await eventually("it exits") { surface.status != nil }
            #expect(surface.status == RemoteTerminalRelay.stoppedStatus)
        }
    }
}

/// The relay on a pty, and behind it a session with a scripted machine.
private struct Shown {
    let relay: RemoteTerminalRelay
    let surface: Surface
    let terminal: RemoteTerminal
    let link: Link
    let helper: FakeHelper
    let channel: UInt32

    /// `patience` is long, since a slow Mac can take more than the usual second to answer.
    init(replies: [(String, String)] = [], answersMarkers: Bool = true, window: Int = 32 * 1024, inputLimit: Int = RemoteTerminal.inputLimit, patience: Duration = .seconds(60)) async throws {
        relay = try RemoteTerminalRelay(program: try #require(Products.relay), patience: patience)
        surface = try Surface(relay.command, relay.environment, replies: replies, answersMarkers: answersMarkers)
        let size = try await relay.size()
        #expect(size == TerminalSize(columns: 80, rows: 24, pixelWidth: 640, pixelHeight: 384))
        terminal = RemoteTerminal(id: "t", size: size, theme: nil, window: window, inputLimit: inputLimit)
        (link, helper) = try await FakeHelper.link()
        terminal.channel.attach(to: link)
        channel = try await helper.acceptTerminal()
        try await terminal.channel.attached()
    }

    func waitFor(_ text: String) async throws {
        try await eventually("shown: \(text)") { [surface] in surface.shown == Data(text.utf8) }
    }
}

private extension FakeHelper {
    func acceptTerminal() async throws -> UInt32 {
        let frame = try await next(.attach)
        send(.attachOK, frame.channel, json: #"{"kind":"terminal","window":65536,"in_next":0,"out_end":0}"#)
        return frame.channel
    }

    func typed(_ channel: UInt32) -> Data { sent(.dataAt).reduce(Data()) { $0 + $1.payload.dropFirst(8) } }
}

@Suite(.enabled(if: Products.relay != nil, "archipel-relay was not built next to the tests"), .timeLimit(.minutes(5)))
struct RemoteTerminalRelayTests {
    private static let cursor = ("\u{1B}[6n", "\u{1B}[3;4R")

    @Test func showsASessionAndEndsWithItsStatus() async throws {
        let shown = try await Shown()
        shown.surface.type("typed early")
        shown.relay.show(shown.terminal)
        try await eventually("typed") { shown.helper.typed(shown.channel).text == "typed early" }
        shown.helper.send(.data, shown.channel, Data("hello ".utf8))
        shown.helper.send(.data, shown.channel, Data("wörld".utf8))
        try await shown.waitFor("hello wörld")
        shown.surface.resize(columns: 90, rows: 40)
        try await eventually("resized") { shown.helper.sent(.resize).last?.payload == sizes(90, 40, 0, 0) }
        shown.helper.send(.exit, shown.channel, json: #"{"code":7}"#)
        try await eventually("it exits") { shown.surface.status != nil }
        #expect(shown.surface.status == 7)
        #expect(shown.helper.sent(.detach).isEmpty)
    }

    @Test func answersGoBackWithTheirQuestion() async throws {
        let shown = try await Shown(replies: [Self.cursor])
        shown.relay.show(shown.terminal)
        shown.helper.send(.data, shown.channel, Data("a\u{1B}[6n".utf8), flags: 1)
        let first = try await shown.helper.next(.data)
        #expect(first.flags == 1 && first.payload == .number(5, "\u{1B}[3;4R"))
        shown.surface.type("key")
        // The terminal knows nothing to say to this one.
        shown.helper.send(.data, shown.channel, Data("\u{1B}[=c".utf8), flags: 1)
        #expect(try await shown.helper.next(.data).payload == .number(UInt64(9)))
        // Not a question, so the answer is only typed text.
        shown.helper.send(.data, shown.channel, Data("\u{1B}[6n".utf8))
        try await eventually("typed") { shown.helper.typed(shown.channel).text == "key\u{1B}[3;4R" }
        #expect(shown.helper.sent(.data).isEmpty && shown.surface.markers == 2)
    }

    @Test func anAnswerStillComesBeforeTheEnd() async throws {
        let shown = try await Shown(replies: [Self.cursor])
        shown.relay.show(shown.terminal)
        shown.helper.send(.data, shown.channel, Data("\u{1B}[6n".utf8), flags: 1)
        shown.helper.send(.exit, shown.channel, json: #"{"code":0}"#)
        try await eventually("it exits") { shown.surface.status != nil }
        // Back in its normal state the pty would have shown them as `^[[3;4R`.
        #expect(shown.surface.shown == Data("\u{1B}[6n".utf8) && shown.surface.markers == 1)
    }

    @Test func theEndWaitsForAnswersButNotForever() async throws {
        let shown = try await Shown(answersMarkers: false, patience: AnswerSorter.patience)
        shown.relay.show(shown.terminal)
        let start = ContinuousClock.now
        shown.helper.send(.data, shown.channel, Data("?".utf8), flags: 1)
        try await eventually("it is asked") { shown.surface.markers == 1 }
        shown.helper.send(.exit, shown.channel, json: #"{"code":3}"#)
        try await eventually("it exits") { shown.surface.status != nil }
        #expect(ContinuousClock.now - start >= AnswerSorter.patience)
        #expect(shown.surface.status == 3 && shown.surface.markers == 1)
    }

    @Test func aSlowTerminalHoldsUpTheProgram() async throws {
        let relay = try RemoteTerminalRelay(program: try #require(Products.relay))
        let surface = try Surface(relay.command, relay.environment, isReading: false)
        let terminal = RemoteTerminal(id: "t", size: try await relay.size(), theme: nil, window: 32 * 1024)
        let (link, helper) = try await FakeHelper.link()
        terminal.channel.attach(to: link)
        let channel = try await helper.acceptTerminal()
        relay.show(terminal)
        let piece = Data(repeating: 0x62, count: 16 * 1024)
        helper.send(.data, channel, piece)
        helper.send(.data, channel, piece)
        try await helper.settled()
        // A round trip through the relay, so that what it can take is taken.
        surface.type("k")
        try await eventually("typed") { helper.typed(channel).text == "k" }
        #expect(terminal.channel.heldBytes == 2 * piece.count && helper.sent(.window).isEmpty)
        surface.startReading()
        _ = try await helper.next(.window)
        try await eventually("all is shown") { surface.shown == piece + piece }
        #expect(!link.isClosed)
    }

    /// More than the session, the relay and the pty hold together, into a program that only reads
    /// while its output is taken.
    @Test func aLargePasteWaitsInsteadOfBeingLost() async throws {
        let shown = try await Shown(inputLimit: 1 << 16)
        shown.relay.show(shown.terminal)
        var random = Seeded(state: 1)
        let paste = Data((0..<700_000).map { _ in UInt8.random(in: 0...255, using: &random) })
        let typing = Task { try await blocking { shown.surface.type(paste) } }
        var received = Data()
        var echoed = 0
        while received.count < paste.count {
            let piece = try await shown.helper.next(.dataAt).payload.dropFirst(8)
            received += piece
            shown.helper.send(.data, shown.channel, Data("x".utf8))
            echoed += 1
            let echoed = echoed
            try await eventually("the output is shown") { shown.surface.shown.count == echoed }
            shown.helper.send(.ack, shown.channel, .number(UInt64(received.count)))
            shown.helper.send(.window, shown.channel, .number(UInt32(piece.count)))
        }
        try await typing.value
        #expect(received == paste)
    }

    @Test func survivesALostConnection() async throws {
        let shown = try await Shown(replies: [Self.cursor])
        shown.relay.show(shown.terminal)
        shown.helper.send(.data, shown.channel, Data("before".utf8))
        try await shown.waitFor("before")
        shown.link.close(.disconnected(""))
        shown.surface.type("offline")
        let (link, helper) = try await FakeHelper.link()
        shown.terminal.channel.attach(to: link)
        let channel = try await helper.acceptTerminal()
        try await eventually("typed") { helper.typed(channel).text == "offline" }
        helper.send(.data, channel, Data("|again\u{1B}[6n".utf8), flags: 1)
        #expect(try await helper.next(.data).payload == .number(10, "\u{1B}[3;4R"))
        try await shown.waitFor("before|again\u{1B}[6n")
        #expect(shown.surface.status == nil)
    }

    @Test func closingTheSurfaceOnlyLetsGoOfTheSession() async throws {
        let shown = try await Shown()
        shown.relay.show(shown.terminal)
        shown.helper.send(.data, shown.channel, Data("x".utf8))
        try await shown.waitFor("x")
        shown.surface.hangUp()
        _ = try await shown.helper.next(.detach)
        #expect(shown.terminal.end == .detached && shown.helper.sent(.kill).isEmpty)
    }

    @Test func otherEndsHaveTheirOwnStatus() async throws {
        let taken = try await Shown()
        taken.relay.show(taken.terminal)
        taken.helper.send(.detached, taken.channel, json: #"{"reason":"taken"}"#)
        let lost = try await Shown()
        lost.relay.show(lost.terminal)
        lost.helper.send(.err, lost.channel, json: #"{"code":"SessionDied","message":""}"#)
        let stopped = try await Shown()
        stopped.relay.show(stopped.terminal)
        stopped.relay.stop()
        try await eventually("all exit") { [taken, lost, stopped].allSatisfy { $0.surface.status != nil } }
        #expect(taken.surface.status == RemoteTerminalRelay.takenOverStatus)
        #expect(lost.surface.status == RemoteTerminalRelay.lostStatus)
        #expect(stopped.surface.status == RemoteTerminalRelay.stoppedStatus)
        #expect(stopped.terminal.end == .detached)
    }

    @Test func onlyTheRightTokenGetsInAndOnlyOnce() async throws {
        let relay = try RemoteTerminalRelay(program: try #require(Products.relay))
        let path = try #require(relay.environment[RemoteTerminalRelay.socketVariable])
        let folder = (path as NSString).deletingLastPathComponent
        @Sendable func mode(_ path: String) -> mode_t? {
            var info = stat()
            return lstat(path, &info) == 0 ? info.st_mode & 0o777 : nil
        }
        #expect(mode(folder) == 0o700 && mode(path) == 0o600)
        var wrong = relay.environment
        wrong[RemoteTerminalRelay.tokenVariable] = String(repeating: "x", count: wrong[RemoteTerminalRelay.tokenVariable]!.count)
        let stranger = try Surface(relay.command, wrong)
        try await eventually("it is turned away") { stranger.status != nil }
        #expect(stranger.status == RemoteTerminalRelay.stoppedStatus)
        let surface = try Surface(relay.command, relay.environment)
        _ = try await relay.size()
        try await eventually("nobody else gets in") { mode(path) == nil }
        relay.stop()
        #expect(mode(folder) == nil)
        try await eventually("it exits") { surface.status != nil }
    }

    @Test func aSurfaceThatNeverStartsEndsTheWait() async throws {
        let relay = try RemoteTerminalRelay(program: URL(filePath: "/nowhere"))
        let size = Task { try await relay.size() }
        relay.stop()
        await #expect(throws: RemoteError.sessionEnded) { try await size.value }
        let terminal = RemoteTerminal(id: "t", size: TerminalSize(columns: 1, rows: 1), theme: nil, window: 0)
        relay.show(terminal)
        #expect(terminal.end == .detached)
    }
}
