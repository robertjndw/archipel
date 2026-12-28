import CryptoKit
import Foundation
import TestSupport
import Testing
@testable import RemoteKit

/// A dev server in a session on the machine, reached through a forwarded port.
@MainActor private struct Served {
    let machine: RemoteMachine
    let session = "server-" + String(UInt32.random(in: .min ... .max), radix: 36)
    let output: RemoteStdio
    let there: Int
    let here: Int
    let owner = UUID()

    /// `beforeOpening` gets the port over there while nothing here listens on it yet.
    init(_ machine: RemoteMachine, on hosts: [String] = ["127.0.0.1"], argv: [String] = ["python3", "-u", "-c"], beforeOpening: (Int) throws -> Void = { _ in }) async throws {
        self.machine = machine
        let script = try String(contentsOf: Bundle.module.url(forResource: "Fixtures/server", withExtension: "py")!, encoding: .utf8)
        try await machine.createSession(.init(id: session, kind: .stdio, argv: argv + [script, "0"] + hosts))
        output = try await machine.attachStdio(session)
        var said = ""
        while !said.contains("\n") {
            guard let bytes = await output.next() else { throw Unexpected(what: "the server ended: \(said) \(String(describing: output.end))") }
            said += bytes.text
        }
        there = try #require(said.split(whereSeparator: \.isWhitespace).last.flatMap { Int($0) })
        try beforeOpening(there)
        here = try await machine.ports.open(there, for: owner)
    }

    func url(_ path: String, scheme: String = "http", host: String = "localhost") -> URL { URL(string: "\(scheme)://\(host):\(here)\(path)")! }

    func text(_ path: String, host: String = "localhost") async throws -> String {
        try await Self.session.data(from: url(path, host: host)).0.text
    }

    /// Without the cache, cookies and proxies of whoever runs this.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 200
        return URLSession(configuration: configuration)
    }()

    /// Downloads that go on for as long as someone reads them.
    func endless(_ count: Int) async throws -> [Visitor] {
        var visitors: [Visitor] = []
        for _ in 0..<count {
            let visitor = try await Visitor(here)
            try await visitor.send("GET /bytes?n=40000000000 HTTP/1.1\r\n\r\n")
            visitors.append(visitor)
        }
        return visitors
    }

    /// Uploads that go on until their connections are stopped.
    func endlessUploads(_ count: Int) async throws -> [(visitor: Visitor, work: Task<Void, any Error>)] {
        var uploads: [(Visitor, Task<Void, any Error>)] = []
        for _ in 0..<count {
            let visitor = try await Visitor(here)
            try await visitor.send("POST /upload HTTP/1.1\r\n\r\n")
            uploads.append((visitor, Task { while true { try await visitor.send(Data(count: 1 << 20)) } }))
        }
        return uploads
    }

    /// Reads the whole response to a plain request and returns the length and hash of its body.
    func download(_ size: Int) async throws -> (count: Int, sha256: String) {
        let visitor = try await Visitor(here)
        try await visitor.send("GET /bytes?n=\(size) HTTP/1.1\r\n\r\n")
        var head = Data()
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            let next = try await visitor.read(1024)
            guard !next.isEmpty else { throw Unexpected(what: "no response") }
            head += next
        }
        let body = head[head.range(of: Data("\r\n\r\n".utf8))!.upperBound...]
        return try await blocking {
            var hash = SHA256()
            hash.update(data: body)
            var count = body.count
            while let next = try visitor.readNow(), !next.isEmpty {
                hash.update(data: next)
                count += next.count
            }
            return (count, hash.finalize().hex)
        }
    }
}

private extension SHA256.Digest {
    var hex: String { map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined() }
}

/// What has to work through any connection, here and on the machines of the rig.
@MainActor private enum Checks {
    static func pages(_ machine: RemoteMachine, on hosts: [String]) async throws {
        let served = try await Served(machine, on: hosts)
        #expect(served.here == served.there)
        for host in ["localhost", "127.0.0.1", "[::1]"] {
            #expect(try await served.text("/a%20b/?q=1&r=%2F", host: host) == "/a%20b/?q=1&r=%2F for \(host):\(served.here)")
        }
    }

    static func webSocket(_ machine: RemoteMachine) async throws {
        let served = try await Served(machine)
        let socket = Served.session.webSocketTask(with: served.url("/ws", scheme: "ws"))
        socket.maximumMessageSize = 4 << 20
        socket.resume()
        for size in [1, 200, 70_000, 1 << 20] {
            let message = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            try await socket.send(.data(message))
            guard case let .data(answer) = try await socket.receive() else { throw Unexpected(what: "text") }
            #expect(answer == message)
        }
        socket.cancel(with: .normalClosure, reason: nil)
    }

    static func events(_ machine: RemoteMachine, count: Int) async throws {
        let served = try await Served(machine)
        let (bytes, _) = try await Served.session.bytes(from: served.url("/events?n=\(count)&every=0.1"))
        var seen: [String] = []
        var times: [ContinuousClock.Instant] = []
        for try await line in bytes.lines where line.hasPrefix("data: ") {
            seen.append(String(line.dropFirst(6)))
            times.append(.now)
        }
        #expect(seen == (0..<count).map(String.init))
        // As they were sent, not collected on the way and handed out at the end.
        #expect(try #require(times.last) - #require(times.first) > .milliseconds(100) * count / 2)
    }

    static func largeOnes(_ machine: RemoteMachine, size: Int) async throws {
        let served = try await Served(machine)
        let start = ContinuousClock.now
        let got = try await served.download(size)
        print("downloaded \(size >> 20) MB in \(ContinuousClock.now - start)")
        #expect(got.count == size)
        #expect(try await served.text("/sum?n=\(size)") == got.sha256)

        let visitor = try await Visitor(served.here)
        let body = Data((0..<size / 8).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try await visitor.send("POST /upload HTTP/1.1\r\n\r\n")
        try await visitor.send(body)
        visitor.finish()
        #expect(try await visitor.rest().text.hasSuffix("\r\n\r\n\(body.count) \(SHA256.hash(data: body).hex)"))
    }

    static func manyAtOnce(_ machine: RemoteMachine) async throws {
        let served = try await Served(machine, on: ["::1"])
        // All of them wait for a while, so they really are open together.
        let answers = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<100 { group.addTask { try await served.text("/wait?for=1") } }
            var answers: [String] = []
            for try await answer in group { answers.append(answer) }
            return answers
        }
        #expect(answers == Array(repeating: "waited", count: 100))
    }

    /// More than fit at once, each left in the middle of a download, as when a page is reloaded.
    static func abandonedOnes(_ machine: RemoteMachine) async throws {
        let served = try await Served(machine)
        for _ in 0..<PortForwarder.limit * 2 {
            for visitor in try await served.endless(1) { _ = try await visitor.read() }
        }
        #expect(try await served.text("/x").hasPrefix("/x"))
    }

    static func aPortTakenHere(_ machine: RemoteMachine) async throws {
        var occupant: Occupant?
        let served = try await Served(machine) { occupant = Occupant("0.0.0.0", port: $0) }
        // On a machine that is this Mac, the server itself has it.
        #expect(served.here != served.there)
        #expect(try await served.text("/x").hasPrefix("/x for "))
        withExtendedLifetime(occupant) {}
    }

    static func aBreak(_ machine: RemoteMachine, cut: () async throws -> Void) async throws {
        let served = try await Served(machine)
        let visitor = try await Visitor(served.here)
        try await visitor.send("GET /bytes?n=2000000000 HTTP/1.1\r\n\r\n")
        for _ in 0..<50 { _ = try await visitor.read() }
        let endless = Task { try await visitor.rest() }
        try await cut()
        await #expect(throws: Visitor.End.reset) { try await endless.value }
        // The session with the server went on, and so does its port.
        #expect(try await served.text("/again").hasPrefix("/again"))
        #expect(try await machine.ports.open(served.there, for: served.owner) == served.here)
    }

    static func owners(_ machine: RemoteMachine) async throws {
        let served = try await Served(machine)
        // Its shell is between it and the session.
        let inShell = try await Served(machine, argv: ["sh", "-c", "python3 -u -c \"$@\"; true", "sh"])
        // Cut loose from its session, like what a tmux server or docker starts.
        let loose = try await Served(machine, argv: ["python3", "-u", "-c", "import os, sys\nif os.fork(): os.wait(); sys.stdin.read(); sys.exit()\nif os.fork(): os._exit(0)\nos.setsid(); os.execvp('python3', ['python3', '-u', '-c'] + sys.argv[1:])"])
        let nobody = Occupant.freePort()
        let asked: Set = [served.there, inShell.there, loose.there, nobody]
        try await eventually("the loose one is adopted") { try await machine.listeningPorts([loose.there], owners: true)[loose.there] == [] }
        #expect(try await machine.listeningPorts(asked, owners: true) == [served.there: [served.session], inShell.there: [inShell.session], loose.there: []])
        #expect(try await machine.listeningPorts(asked, owners: false) == [served.there: [], inShell.there: [], loose.there: []])
        let start = ContinuousClock.now
        for _ in 0..<20 { _ = try await machine.listeningPorts(asked, owners: true) }
        print("asking for owners took \((ContinuousClock.now - start) / 20)")
        try await machine.endSession(served.session)
        #expect(try await machine.listeningPorts([served.there], owners: true).isEmpty)
        // Nothing else would end this one.
        _ = try? await loose.text("/quit")
    }

    /// Whoever speaks to the helper can only ever reach loopback.
    static func refusals(_ machine: RemoteMachine) async throws {
        let link = try machine.liveLink()
        func ask(_ request: String) async -> String {
            do {
                _ = try await link.ask(.dial, Data(request.utf8), expecting: .dialOK)
                return "connected"
            } catch let RemoteError.refused(code, _) { return code } catch { return "\(error)" }
        }
        for host in ["10.0.0.1", "0.0.0.0", "::", "localhost", "::ffff:10.0.0.1", "example.com", ""] {
            #expect(await ask(#"{"port":22,"host":"\#(host)","window":1}"#) == "NotLoopback", "\(host)")
        }
        #expect(await ask(#"{"port":0,"window":1}"#) == "InvalidPort")
        #expect(await ask(#"{"port":65536,"window":1}"#) == "Overflow")
        #expect(await ask(#"{"port":80,"window":99999999}"#) == "WindowOverflow")
        #expect(await ask(#"{"window":1}"#) == "MissingField")
        #expect(await ask("{\"port\":\(Occupant.freePort()),\"window\":1}") == "ConnectionRefused")
        #expect(!link.isClosed)
    }
}

@MainActor @Suite(
    .enabled(if: LocalHelper.program != nil || LocalHelper.isExpected, "Needs RemoteHelper/zig-out/release; see HelperTests.swift"),
    .timeLimit(.minutes(3))
)
struct PortServerTests {
    /// The server and its page are on the same Mac here, so the page always gets another port.
    @Test(arguments: ["127.0.0.1", "::1", "0.0.0.0"]) func pagesWork(_ host: String) async throws {
        try await LocalHelper.run { helper in
            let served = try await Served(helper.machine, on: [host])
            #expect(served.here != served.there)
            #expect(try await served.text("/a%20b/?q=1") == "/a%20b/?q=1 for localhost:\(served.here)")
        }
    }

    @Test func webSocketsWork() async throws { try await LocalHelper.run { try await Checks.webSocket($0.machine) } }
    @Test func eventsArriveOneByOne() async throws { try await LocalHelper.run { try await Checks.events($0.machine, count: 20) } }
    @Test func largeOnesArriveWhole() async throws { try await LocalHelper.run { try await Checks.largeOnes($0.machine, size: 40 << 20) } }
    @Test func aHundredAtOnce() async throws { try await LocalHelper.run { try await Checks.manyAtOnce($0.machine) } }
    @Test func abandonedOnesLeaveRoom() async throws { try await LocalHelper.run { try await Checks.abandonedOnes($0.machine) } }
    @Test func aBreakEndsOnlyWhatWasOpen() async throws { try await LocalHelper.run { helper in try await Checks.aBreak(helper.machine) { try await helper.cut() } } }
    @Test func knowsWhoseServerItIs() async throws { try await LocalHelper.run { try await Checks.owners($0.machine) } }
    @Test func onlyLoopbackCanBeReached() async throws { try await LocalHelper.run { try await Checks.refusals($0.machine) } }

    /// The six uploads of one page over 10 Mbit/s.
    @Test func typingStaysQuickDuringUploads() async throws {
        try await LocalHelper.run(uplink: 1_250_000) { helper in
            let served = try await Served(helper.machine)
            try await helper.machine.createSession(.init(id: "echo", kind: .stdio, argv: ["cat"]))
            let echo = try await helper.machine.attachStdio("echo")
            let uploads = try await served.endlessUploads(6)
            // Until the windows are full.
            try await Task.sleep(for: .seconds(1))
            var times: [Duration] = []
            for _ in 0..<9 {
                let start = ContinuousClock.now
                try await echo.send(Data("x".utf8))
                _ = await echo.next()
                times.append(ContinuousClock.now - start)
            }
            times.sort()
            print("typing with 6 uploads: median \(times[4]), slowest \(times[8])")
            // 1.7 s without the shared window, 0.25 with it, and more on a busy machine.
            #expect(times[4] < .seconds(1))
            uploads.forEach { $0.visitor.stop() }
            for upload in uploads { _ = await upload.work.result }
        }
    }
}

@MainActor @Suite(
    .enabled(if: Rig.folder != nil && Rig.machines.contains("linux"), "Needs the Linux machine of RemoteHelper/harness/rig.sh; see SSHTests.swift"),
    .timeLimit(.minutes(5))
)
struct PortSSHTests {
    private func onLinux(_ body: @MainActor (Remote) async throws -> Void) async throws {
        try await on(Remote("linux")) { remote in
            guard await remote.connect().isConnected else { throw Unexpected(what: "\(remote.phases)") }
            try await body(remote)
        }
    }

    @Test(arguments: [["127.0.0.1"], ["::1"], ["0.0.0.0"], ["127.0.0.1", "::1"]]) func pagesWork(_ hosts: [String]) async throws {
        try await onLinux { try await Checks.pages($0.machine, on: hosts) }
    }

    @Test func webSocketsWork() async throws { try await onLinux { try await Checks.webSocket($0.machine) } }
    @Test func eventsArriveOneByOne() async throws { try await onLinux { try await Checks.events($0.machine, count: 200) } }
    @Test func largeOnesArriveWhole() async throws { try await onLinux { try await Checks.largeOnes($0.machine, size: 200 << 20) } }
    @Test func aHundredAtOnce() async throws { try await onLinux { try await Checks.manyAtOnce($0.machine) } }
    @Test func abandonedOnesLeaveRoom() async throws { try await onLinux { try await Checks.abandonedOnes($0.machine) } }
    @Test func aPortTakenHere() async throws { try await onLinux { try await Checks.aPortTakenHere($0.machine) } }
    @Test func aBreakEndsOnlyWhatWasOpen() async throws { try await onLinux { remote in try await Checks.aBreak(remote.machine) { try await remote.cut() } } }
    @Test func knowsWhoseServerItIs() async throws { try await onLinux { try await Checks.owners($0.machine) } }
    @Test func onlyLoopbackCanBeReached() async throws { try await onLinux { try await Checks.refusals($0.machine) } }

    /// Typing while pages load.
    @Test func typingStaysQuickDuringDownloads() async throws {
        try await onLinux { remote in
            let served = try await Served(remote.machine)
            try await remote.machine.createSession(.init(id: "echo", kind: .stdio, argv: ["cat"]))
            let echo = try await remote.machine.attachStdio("echo")
            func times() async throws -> [Duration] {
                var result: [Duration] = []
                for _ in 0..<60 {
                    let start = ContinuousClock.now
                    try await echo.send(Data("x".utf8))
                    _ = await echo.next()
                    result.append(ContinuousClock.now - start)
                    try await Task.sleep(for: .milliseconds(20))
                }
                return result.sorted()
            }
            func show(_ what: String, _ times: [Duration]) { print("\(what): median \(times[30]), 95% \(times[56])") }
            show("typing alone", try await times())
            for count in [1, 8] {
                let visitors = try await served.endless(count)
                let readers = visitors.map { visitor in Task { try await blocking { while let next = try visitor.readNow(), !next.isEmpty {} } } }
                let during = try await times()
                show("typing with \(count) downloads", during)
                #expect(during[30] < .seconds(1))
                visitors.forEach { $0.stop() }
                for reader in readers { _ = await reader.result }
            }
            // Among many large ones a small one gets its turn.
            let many = try await served.endless(60)
            let readers = many.map { visitor in Task { try await blocking { while let next = try visitor.readNow(), !next.isEmpty {} } } }
            let start = ContinuousClock.now
            #expect(try await served.download(1 << 20).count == 1 << 20)
            print("1 MB next to 60 downloads took \(ContinuousClock.now - start), typing:")
            show("typing with 60 downloads", try await times())
            many.forEach { $0.stop() }
            for reader in readers { _ = await reader.result }
            // One that nobody reads takes nothing from the others.
            let stalled = try await served.endless(20)
            #expect(try await served.download(1 << 20).count == 1 << 20)
            show("typing with 20 stalled ones", try await times())
            withExtendedLifetime(stalled) {}
        }
    }
}
