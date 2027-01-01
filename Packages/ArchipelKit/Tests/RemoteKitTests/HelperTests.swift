import ACPKit
@testable import ChatUI
import Foundation
import RemoteFolderKit
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// The real helper on this Mac, without ssh: its bridge is a child process, and killing that is
/// what a dropped connection looks like to the sessions.
@MainActor final class LocalHelper {
    nonisolated static let program: URL? = {
        let url = Products.release.appending(path: "macos-aarch64/archipel-remote")
        #if arch(arm64)
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        #else
        return nil
        #endif
    }()

    /// Where these tests have to run, a helper that was not built is a failure.
    nonisolated static let isExpected = ProcessInfo.processInfo.environment["ARCHIPEL_EXPECTS_HELPER"] != nil

    let folder: ShortFolder
    let machine: RemoteMachine
    final class WireSlot: Sendable {
        let wire = Mutex<ProcessWire?>(nil)
        let isHeld = Mutex(false)
        /// The most bytes that ever waited for a slow uplink.
        let longestLine = Mutex(0)
    }
    private let slot: WireSlot
    nonisolated var longestLine: Int { slot.longestLine.withLock { $0 } }

    /// `uplink` is how many bytes a second get from here to the helper, and otherwise as many as can.
    init(uplink: Int? = nil) throws {
        let program = try #require(LocalHelper.program, "Build it with `zig build release`")
        folder = try ShortFolder()
        try FileManager.default.createDirectory(at: folder.url.appending(path: "bin"), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: program, to: folder.url.appending(path: "bin/archipel-remote"))
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/bin/archipel-hook", withDestinationPath: "archipel-remote")
        let folder = folder.path
        let slot = WireSlot()
        self.slot = slot
        machine = RemoteMachine(
            Machine(name: "local", destination: SSHDestination("local")!),
            timing: .init(delays: [.milliseconds(1)]), helperFolder: folder + "/helper",
            onQuestion: { _ in nil }
        ) { _, _ in
            guard !slot.isHeld.withLock({ $0 }) else { throw RemoteError.unreachable("held") }
            let wire = ProcessWire(Launch(
                executable: folder + "/bin/archipel-remote", arguments: ["bridge", "--dir", folder + "/run"],
                environment: ["HOME": folder, "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "MACHINE_ONLY": "yes"]
            ))
            let link = Link(uplink.map { SlowWire(wire, rate: $0, slot) } ?? wire, hasSetup: false)
            try link.start()
            let system = try await link.greet()
            slot.wire.withLock { $0 = wire }
            return (link, system)
        }
    }

    /// Ends every session afterwards, since they would outlive the tests. Doesn't go through the helper,
    /// because requests to it fail once the test was cancelled at its time limit.
    static func run(uplink: Int? = nil, _ body: @MainActor (LocalHelper) async throws -> Void) async throws {
        let helper = try LocalHelper(uplink: uplink)
        defer {
            helper.machine.disconnect()
            Leftovers.end(in: helper.folder.path)
        }
        try await helper.connected()
        try await body(helper)
    }

    func connected() async throws {
        machine.connect()
        for await phase in Observations({ self.machine.phase }) where phase.isConnected { return }
    }

    /// Kills the connection the hard way and waits for the next one, which comes after `meanwhile`.
    func cut(_ meanwhile: () async throws -> Void = {}) async throws {
        let old = slot.wire.withLock { $0?.pid }
        slot.isHeld.withLock { $0 = true }
        if let old { kill(old, SIGKILL) }
        let result: Result<Void, any Error>
        do { result = .success(try await meanwhile()) } catch { result = .failure(error) }
        slot.isHeld.withLock { $0 = false }
        try result.get()
        let slot = slot
        try await eventually("a new connection") { slot.wire.withLock { $0?.pid } != old }
        try await connected()
    }

    func file(_ name: String) -> String { folder.path + "/" + name }
    func lines(of name: String) throws -> [String] {
        try String(contentsOfFile: file(name), encoding: .utf8).split(separator: "\n").map(String.init)
    }
}

/// Sends one thing after the other at `rate` bytes a second, so that whatever is queued is in the way
/// of what comes after it.
private final class SlowWire: Wire {
    private let wire: ProcessWire
    private let rate: Int
    private let slot: LocalHelper.WireSlot
    private let waiting = Mutex(0)
    private let queue = DispatchQueue(label: "slow-wire")

    init(_ wire: ProcessWire, rate: Int, _ slot: LocalHelper.WireSlot) { (self.wire, self.rate, self.slot) = (wire, rate, slot) }

    func start(onBytes: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (WireEnd) -> Void) throws {
        try wire.start(onBytes: onBytes, onEnd: onEnd)
    }

    func send(_ data: Data, done: @escaping @Sendable () -> Void) {
        let line = waiting.withLock { $0 += data.count; return $0 }
        slot.longestLine.withLock { $0 = max($0, line) }
        queue.async { [self] in
            Thread.sleep(forTimeInterval: Double(data.count) / Double(rate))
            waiting.withLock { $0 -= data.count }
            wire.send(data, done: done)
        }
    }

    func stop() { wire.stop() }
}

/// Collects a session's output in the background.
private final class Reader: Sendable {
    private let received = Mutex(Data())
    let task: Task<Void, Never>

    init(_ next: @escaping @Sendable () async -> Data?) {
        let sink = Promise<@Sendable (Data) -> Void>()
        task = Task {
            guard let add = try? await sink.value() else { return }
            while let bytes = await next() { add(bytes) }
        }
        sink.settle(.success { [self] bytes in received.withLock { $0 += bytes } })
    }

    var bytes: Data { received.withLock { $0 } }
    var count: Int { received.withLock { $0.count } }
}

@MainActor @Suite(
    .enabled(if: LocalHelper.program != nil || LocalHelper.isExpected, "RemoteHelper/zig-out/release/macos-aarch64/archipel-remote is missing, or this Mac cannot run it. Build it with `zig build release`."),
    .timeLimit(.minutes(5))
)
struct HelperTests {
    /// Numbered lines both ways through 20 kills at random places in the stream.
    @Test func stdioLosesAndRepeatsNothing() async throws {
        try await LocalHelper.run { helper in
            let count = 60_000
            let script = "exec 3<&0; cat <&3 >\"$1\" & i=0; while [ $i -lt \(count) ]; do echo \"n $i\"; i=$((i+1)); done; wait; echo bye >&2; exit 7"
            try await helper.machine.createSession(.init(id: "s", kind: .stdio, argv: ["sh", "-c", script, "sh", helper.file("in")]))
            let stdio = try await helper.machine.attachStdio("s", window: 16 * 1024)
            let reader = Reader { await stdio.next() }
            let expected = (0..<count).map { "n \($0)\n" }.joined()
            let cuts = (0..<20).map { _ in Int.random(in: 0..<expected.utf8.count * 9 / 10) }.sorted()
            var said = 0
            for cut in cuts {
                try await eventually("output goes on") { reader.count >= cut }
                for _ in 0..<Int.random(in: 1...30) {
                    try await stdio.send(Data("said \(said)\n".utf8))
                    said += 1
                }
                try await helper.cut()
            }
            stdio.closeInput()
            await reader.task.value
            #expect(stdio.end == .exited(.exited(7)))
            #expect(reader.bytes == Data(expected.utf8))
            #expect(try helper.lines(of: "in") == (0..<said).map { "said \($0)" })
        }
    }

    @Test func keysArriveOnceAndInOrder() async throws {
        try await LocalHelper.run { helper in
            try await helper.machine.createSession(.init(id: "k", kind: .terminal, argv: ["sh", "-c", "stty -echo; echo ready; exec cat >\"$1\"", "sh", helper.file("keys")]))
            let terminal = try await helper.machine.attachTerminal("k", size: TerminalSize(columns: 80, rows: 24))
            let reader = Reader { await terminal.next()?.bytes }
            try await eventually("the program runs") { reader.bytes.text.contains("ready") }
            var typed = 0
            func type() throws {
                try terminal.send(Data("key \(typed)\n".utf8))
                typed += 1
            }
            for _ in 0..<20 {
                for _ in 0..<Int.random(in: 1...5) { try type() }
                async let cut: Void = helper.cut()
                for _ in 0..<Int.random(in: 0...5) {
                    try type()
                    await Task.yield()
                }
                try await cut
            }
            try terminal.send(Data("\u{4}".utf8))
            await reader.task.value
            #expect(terminal.end == .exited(.exited(0)))
            #expect(try helper.lines(of: "keys") == (0..<typed).map { "key \($0)" })
        }
    }

    @Test(arguments: [RemoteSession.Kind.terminal, .stdio]) func hooksReportOnceAndInOrder(_ kind: RemoteSession.Kind) async throws {
        try await LocalHelper.run { helper in
            guard case let .connected(system) = helper.machine.phase else { throw RemoteError.notConnected }
            let hook = try #require(system.hookPath)
            #expect(hook.hasSuffix("/bin/archipel-hook"))
            let count = 300
            let script = "i=0; while [ $i -lt \(count) ]; do echo \"{\\\"n\\\":$i}\" | \"$1\" event test; echo line; i=$((i+1)); done"
            try await helper.machine.createSession(.init(
                id: "h", kind: kind, argv: ["sh", "-c", script, "sh", hook], environment: ["ARCHIPEL_REMOTE_REPORTS": "/elsewhere"]
            ))
            let taken = Mutex<[Int]>([])
            let next: @Sendable () async -> RemoteReport?
            let output: Task<RemoteSessionEnd?, Never>
            switch kind {
            case .terminal:
                let terminal = try await helper.machine.attachTerminal("h", size: TerminalSize(columns: 80, rows: 24))
                next = { await terminal.nextReport() }
                output = Task {
                    while await terminal.next() != nil {}
                    return terminal.end
                }
            case .stdio:
                let stdio = try await helper.machine.attachStdio("h")
                next = { await stdio.nextReport() }
                output = Task {
                    while await stdio.next() != nil {}
                    return stdio.end
                }
            }
            let reader = Task {
                while let report = await next() {
                    let payload = try? JSONSerialization.jsonObject(with: report.payload) as? [String: Any]
                    taken.withLock { $0.append(report.source == "test" ? payload?["n"] as? Int ?? -1 : -2) }
                }
            }
            for cut in 1...8 {
                try await eventually("reports go on") { taken.withLock { $0.count } >= cut * 30 }
                try await helper.cut()
            }
            #expect(await output.value == .exited(.exited(0)))
            await reader.value
            #expect(taken.withLock { $0 } == Array(0..<count))
        }
    }

    /// The window keeps what it has, and gets what the program wrote in the meantime. Questions in
    /// there were answered by the session, so what the terminal says to them goes nowhere.
    @Test func aTerminalGoesOnAfterABreak() async throws {
        try await LocalHelper.run { helper in
            let script = """
            stty raw -echo; echo first; read x; while [ ! -e "$1" ]; do sleep 0.01; done
            printf 'second\\033[6n'; head -c 7 >"$2.part"; mv "$2.part" "$2"; head -c 4 >"$3"
            while [ ! -e "$1.on" ]; do sleep 0.01; done; printf third; >"$2.on"; exec cat
            """
            try await helper.machine.createSession(.init(id: "g", kind: .terminal, argv: ["sh", "-c", script, "sh", helper.file("go"), helper.file("answer"), helper.file("typed")]))
            let terminal = try await helper.machine.attachTerminal("g", size: TerminalSize(columns: 80, rows: 24))
            let output = Mutex("")
            let reader = Task {
                while let next = await terminal.next() {
                    output.withLock { $0 += next.bytes.text }
                    if let question = next.question { try? terminal.answer(question, with: Data("\u{1B}[9;9R".utf8)) }
                }
            }
            defer { reader.cancel() }
            try await eventually("it runs") { output.withLock { $0.contains("first") } }
            try terminal.send(Data("\n".utf8))
            #expect(await terminal.channel.delivered())
            try await helper.cut {
                try helper.folder.write("", to: "go")
                let answer = helper.file("answer")
                try await eventually("the session answered") { FileManager.default.fileExists(atPath: answer) }
            }
            try await eventually("the rest came") { output.withLock { $0.contains("second") } }
            let shown = output.withLock { $0 }
            #expect(shown.components(separatedBy: "\u{1B}c").count == 2, "\(shown.debugDescription)")
            #expect(shown.components(separatedBy: "first").count == 2 && shown.hasSuffix("second\u{1B}[6n"))
            try terminal.send(Data("keys".utf8))
            let typed = helper.file("typed")
            try await eventually("the keys arrive") { (try? String(contentsOfFile: typed, encoding: .utf8).hasSuffix("keys")) == true }
            #expect(try String(contentsOfFile: typed, encoding: .utf8) == "keys")

            // Another size needs everything drawn for it.
            try await helper.cut {
                terminal.resize(to: TerminalSize(columns: 60, rows: 24))
                try helper.folder.write("", to: "go.on")
                let done = helper.file("answer.on")
                try await eventually("the program went on") { FileManager.default.fileExists(atPath: done) }
            }
            try await eventually("the screen is drawn again") { output.withLock { $0.components(separatedBy: "\u{1B}c").count == 3 && $0.contains("third") } }
        }
    }

    /// The end of the first frame falls between a question and what was written along with it.
    @Test func aQuestionAtTheEndOfAFrameIsNotAnsweredTwice() async throws {
        try await LocalHelper.run { helper in
            let script = """
            stty raw -echo; printf first; while [ ! -e "$1" ]; do sleep 0.01; done
            printf '%16284s' ' '; sleep 0.3; printf '\\033[6n%700s' ' '
            IFS= read -r -d R answer; : >"$2"; head -c 4 >"$3"
            """
            try await helper.machine.createSession(.init(id: "f", kind: .terminal, argv: ["/bin/bash", "-c", script, "sh", helper.file("go"), helper.file("answered"), helper.file("typed")]))
            let terminal = try await helper.machine.attachTerminal("f", size: TerminalSize(columns: 80, rows: 24))
            let output = Mutex("")
            let reader = Task {
                while let next = await terminal.next() {
                    let text = next.bytes.text
                    // As the relay does it: without a question it takes this for something typed.
                    if text.contains("\u{1B}[6n"), output.withLock({ $0.contains("first") }) {
                        let answer = Data("\u{1B}[9;9R".utf8)
                        if let question = next.question { try? terminal.answer(question, with: answer) } else { try? terminal.send(answer) }
                    }
                    output.withLock { $0 += text }
                }
            }
            defer { reader.cancel() }
            try await eventually("it runs") { output.withLock { $0.contains("first") } }
            try await helper.cut {
                try helper.folder.write("", to: "go")
                let answered = helper.file("answered")
                try await eventually("the session answered") { FileManager.default.fileExists(atPath: answered) }
            }
            try await eventually("the rest came") { output.withLock { $0.hasSuffix("\u{1B}[6n" + String(repeating: " ", count: 700)) } }
            try terminal.send(Data("keys".utf8))
            let typed = helper.file("typed")
            try await eventually("the keys arrive") { (try? Data(contentsOf: URL(filePath: typed)).count) == 4 }
            #expect(try String(contentsOfFile: typed, encoding: .utf8) == "keys")
        }
    }

    /// The program goes on asking through 20 breaks. It would hang without an answer, and finds one that
    /// came twice at the end.
    @Test func aTerminalLosesAndRepeatsNothing() async throws {
        try await LocalHelper.run { helper in
            let count = 600
            let script = """
            stty raw -echo; read go; i=0
            while [ $i -lt \(count) ]; do printf "n $i\\n\\033[6n"; IFS= read -r -d R answer; i=$((i+1)); done
            IFS= read -r -t 1 -n 1 more && printf 'too many'
            """
            try await helper.machine.createSession(.init(id: "n", kind: .terminal, argv: ["/bin/bash", "-c", script]))
            let terminal = try await helper.machine.attachTerminal("n", size: TerminalSize(columns: 80, rows: 24))
            let output = Mutex("")
            let reader = Task {
                while let next = await terminal.next() {
                    output.withLock { $0 += next.bytes.text }
                    if let question = next.question { try? terminal.answer(question, with: Data("\u{1B}[9;9R".utf8)) }
                }
            }
            try terminal.send(Data("\n".utf8))
            for cut in 1...20 {
                try await eventually("it goes on") { output.withLock { $0.contains("n \(cut * count / 25)\n") } }
                try await helper.cut { try await Task.sleep(for: .milliseconds(.random(in: 0...10))) }
            }
            await reader.value
            #expect(terminal.end == .exited(.exited(1)))
            let shown = output.withLock { $0 }
            #expect(shown.components(separatedBy: "\u{1B}c").count == 2)
            let first = try #require(shown.firstRange(of: "n 0\n"))
            #expect(shown[first.lowerBound...] == (0..<count).map { "n \($0)\n\u{1B}[6n" }.joined())
        }
    }

    /// An agent gets to clean up once its input ends, and what it leaves behind goes with it, even if
    /// that ignores being asked.
    @Test func endingAnAgentTakesAlongWhatItStarted() async throws {
        try await LocalHelper.run { helper in
            let script = "(trap '' TERM; echo ready; while :; do sleep 0.1; done) & echo $! >\"$1\"; trap 'echo cut >>\"$1\"; exit 1' TERM; while read -r x; do :; done; sleep 0.5; echo cleaned >>\"$1\""
            try await helper.machine.createSession(.init(id: "e", kind: .stdio, argv: ["sh", "-c", script, "sh", helper.file("log")]))
            let stdio = try await helper.machine.attachStdio("e")
            #expect(await stdio.next()?.text == "ready\n")
            let log = helper.file("log")
            try await eventually("its number is written") { (try? String(contentsOfFile: log, encoding: .utf8))?.hasSuffix("\n") == true }
            let child = try #require(pid_t(helper.lines(of: "log")[0]))
            try await helper.machine.endSession("e")
            #expect(stdio.end == .exited(.exited(0)))
            #expect(try helper.lines(of: "log").dropFirst() == ["cleaned"])
            try await eventually("nothing is left") { kill(child, 0) != 0 }
        }
    }

    /// A chat gives its agent less time than the session does, and what comes next, such as removing the
    /// folder it works in, counts on it being gone.
    @Test func stoppingAChatEndsAnAgentThatIgnoresTheEndOfItsInput() async throws {
        try await LocalHelper.run { helper in
            let id = helper.machine.machine.id
            let launch = ChatLaunch(
                executable: RemotePath(machine: id, absolutePath: "/bin/sh")!.url(isDirectory: false),
                arguments: ["-c", "echo ready; while :; do sleep 0.05; done"], place: ChatLaunchPlace(machine: id)
            )
            let folder = RemotePath(machine: id, absolutePath: helper.folder.path)!.url(isDirectory: true).path
            let connection = try await RemoteChatAgent.errand(on: helper.machine)(launch, folder)
            let client = ACPClient(transport: connection.transport)
            await connection.stop(client, exitWithin: .milliseconds(300))
            // That it doesn't take the session's own five seconds is for the next test, without a clock.
            #expect(await connection.waitForExit(.seconds(30)))
            #expect(try await helper.machine.sessions().isEmpty)
        }
    }

    @Test func stoppingAChatCutsTheTimeOfItsAgentShort() async throws {
        let helper = FakeHelper()
        let machine = RemoteMachine(Machine(name: "m", destination: SSHDestination("m")!), onQuestion: { _ in nil }) { _, _ in
            let link = Link(helper, hasSetup: false)
            try link.start()
            return (link, try await link.greet())
        }
        defer { machine.disconnect() }
        machine.connect()
        try await eventually("connected") { await machine.phase.isConnected }

        let place = machine.machine.id
        let launch = ChatLaunch(executable: RemotePath(machine: place, absolutePath: "/bin/agent")!.url(isDirectory: false), place: ChatLaunchPlace(machine: place))
        let folder = RemotePath(machine: place, absolutePath: "/home/me")!.url(isDirectory: true).path
        let starting = Task { try await RemoteChatAgent.errand(on: machine)(launch, folder) }
        helper.send(.listOK, try await helper.next(.list).channel, json: #"{"sessions":[]}"#)
        let create = try await helper.next(.create)
        let id = try #require((try JSONSerialization.jsonObject(with: create.payload) as? [String: Any])?["id"] as? String)
        helper.send(.createOK, create.channel, json: "{}")
        helper.send(.listOK, try await helper.next(.list).channel, json: #"{"sessions":[{"id":"\#(id)","kind":"stdio","running":true,"attached":false,"meta":"","out_end":0,"out_held":0}]}"#)
        helper.send(.attachOK, try await helper.next(.attach).channel, json: #"{"kind":"stdio","window":1000,"in_next":0}"#)
        let connection = try await starting.value

        let client = ACPClient(transport: connection.transport)
        let stopping = Task { await connection.stop(client, exitWithin: .milliseconds(1)) }
        // A request to end in its own time can come before this one, and gets no answer.
        try await eventually("it has to end now") { helper.sent(.kill).contains { $0.payload.text.contains(#""now":true"#) } }
        helper.watch { [weak helper] frame in
            if frame.type == .kill { helper?.send(.exit, frame.channel, json: #"{"signal":15}"#) }
        }
        for request in helper.sent(.kill) { helper.send(.exit, request.channel, json: #"{"signal":15}"#) }
        await stopping.value
        #expect(await connection.waitForExit(.seconds(30)))
    }

    /// Quitting the app doesn't wait for that.
    @Test func quittingEndsAnAgentAtOnce() async throws {
        try await LocalHelper.run { helper in
            try await helper.machine.createSession(.init(id: "w", kind: .stdio, argv: ["sh", "-c", "echo ready; while read -r x; do :; done; echo eof >\"$1\"; while :; do sleep 0.05; done", "sh", helper.file("eof")]))
            let stdio = try await helper.machine.attachStdio("w")
            #expect(await stdio.next()?.text == "ready\n")
            helper.machine.endSessionsBlocking(["w"], limit: .seconds(30))
            #expect(try await helper.machine.sessions().isEmpty)
            // One that gets its time sees the end of its input first.
            #expect(!FileManager.default.fileExists(atPath: helper.file("eof")))
        }
    }

    /// Ghostty shows these, so they have to arrive the way the program wrote them.
    @Test func titlesAndNotificationsArriveUntouched() async throws {
        try await LocalHelper.run { helper in
            let script = "read x; printf '\\033]2;Title\\007\\033]9;Done\\033\\\\'"
            try await helper.machine.createSession(.init(id: "o", kind: .terminal, argv: ["sh", "-c", script]))
            let terminal = try await helper.machine.attachTerminal("o", size: TerminalSize(columns: 80, rows: 24))
            try terminal.send(Data("\n".utf8))
            var bytes = Data()
            while let output = await terminal.next() { bytes += output.bytes }
            #expect(bytes.text.contains("\u{1B}]2;Title\u{7}\u{1B}]9;Done\u{1B}\\"))
        }
    }

    /// While the output isn't read the program has to wait, and nothing is lost.
    @Test func aSlowReaderSlowsTheProgramDown() async throws {
        try await LocalHelper.run { helper in
            let total = 40 << 20
            try await helper.machine.createSession(.init(id: "b", kind: .stdio, argv: ["head", "-c", "\(total)", "/dev/zero"]))
            let stdio = try await helper.machine.attachStdio("b")
            try await eventually("the program is stopped by the full buffer") {
                try await helper.machine.sessions().first?.isBlocked == true
            }
            // The last of it can still be on its way.
            try await eventually("the window is full") { stdio.channel.heldBytes == 128 * 1024 }
            var count = 0
            while let bytes = await stdio.next() { count += bytes.count }
            #expect(count == total && stdio.end == .exited(.exited(0)))
        }
    }

    @Test func aTerminalFloodStopsAtTheWindow() async throws {
        try await LocalHelper.run { helper in
            try await helper.machine.createSession(.init(id: "y", kind: .terminal, argv: ["yes"]))
            let terminal = try await helper.machine.attachTerminal("y", size: TerminalSize(columns: 80, rows: 24), window: 64 * 1024)
            try await eventually("the window is full") { terminal.channel.heldBytes == 64 * 1024 }
            // The connection stays free for others.
            #expect(try await helper.machine.run(["echo", "hi"]).stdoutText == "hi\n")
            var count = 0
            while count < 1 << 20, let output = await terminal.next() { count += output.bytes.count }
            #expect(terminal.channel.heldBytes <= 64 * 1024)
        }
    }

    /// The program waits for a key first, or it could ask before we are there to answer.
    @Test func questionsAreAnsweredByTheTerminal() async throws {
        try await LocalHelper.run { helper in
            let script = "stty raw -echo; echo ready; head -c 1 >\"$1\"; for i in 1 2 3; do printf 'where?\\033[6n'; head -c 6 >>\"$1\"; done"
            try await helper.machine.createSession(.init(id: "q", kind: .terminal, argv: ["sh", "-c", script, "sh", helper.file("answers")]))
            let terminal = try await helper.machine.attachTerminal("q", size: TerminalSize(columns: 80, rows: 24))
            var shown = ""
            var asked = 0
            while let output = await terminal.next() {
                if asked == 0, !shown.contains("ready") {
                    shown += output.bytes.text
                    if shown.contains("ready") { try terminal.send(Data("g".utf8)) }
                }
                guard let question = output.question else { continue }
                asked += 1
                let reply = Data("\u{1B}[7;\(asked)R".utf8)
                Task { try? terminal.answer(question, with: reply) }
            }
            let answers = try String(contentsOfFile: helper.file("answers"), encoding: .utf8)
            #expect(answers == "g\u{1B}[7;1R\u{1B}[7;2R\u{1B}[7;3R")
        }
    }

    @Test func commands() async throws {
        try await LocalHelper.run { helper in
            let machine = helper.machine
            let all = try await machine.run(
                ["sh", "-c", "echo out; echo err >&2; pwd; echo \"$A|$MACHINE_ONLY|$HOME\"; exit 3"], in: "/", environment: ["A": "x y", "HOME": nil]
            )
            #expect(all.stdoutText == "out\n/\nx y|yes|\n" && all.stderrText == "err\n" && all.status == 3)
            let names = try await machine.run(["/usr/bin/env"]).stdoutText.split(separator: "\n").map { $0.prefix { $0 != "=" } }
            #expect(Set(names).isSubset(of: ["HOME", "PATH", "SHELL", "MACHINE_ONLY", "__CF_USER_TEXT_ENCODING"]), "\(names)")

            for word in ShellTests.nasty { #expect(try await machine.run(["printf", "%s", word]).stdoutText == word) }
            let blob = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
            #expect(try await machine.run(["cat"], stdin: blob).stdout == blob)
            #expect(try await machine.run(["cat"], stdin: blob, window: 1 << 20).stdout == blob)
            // Its input is on the way before anyone knows that there is nobody to read it.
            await #expect(throws: RemoteError.refused(code: "SpawnFailed", message: "exec: NOENT")) { try await machine.run(["no-such-program"], stdin: blob) }
            #expect(try await machine.run(["wc", "-c"], stdin: Data("four".utf8)).stdoutText.contains("4"))
            await #expect(throws: RemoteError.refused(code: "SpawnFailed", message: "exec: NOENT")) { try await machine.run(["no-such-program"]) }
            await #expect(throws: RemoteError.tooLarge) { try await machine.run(["echo", String(repeating: "a", count: 300_000)]) }
            await #expect(throws: RemoteError.outputTooLarge(limit: 1 << 20)) { try await machine.run(["yes"], outputLimit: 1 << 20) }

            let task = Task { try await machine.run(["sh", "-c", "echo $$ >\"$1\"; sleep 1000", "sh", helper.file("pid")]) }
            let path = helper.file("pid")
            try await eventually("it runs") { (try? String(contentsOfFile: path, encoding: .utf8).isEmpty == false) ?? false }
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            let pid = try #require(Int32(helper.lines(of: "pid")[0]))
            try await eventually("it is stopped") { kill(pid, 0) != 0 }
        }
    }

    @Test func sessionsAreListedTakenOverAndEnded() async throws {
        try await LocalHelper.run { helper in
            let machine = helper.machine
            try await machine.createSession(.init(id: "a", kind: .terminal, argv: ["sh", "-c", "printf '\\033]2;Title\\007'; exec cat"], size: TerminalSize(columns: 90, rows: 30), theme: TerminalTheme(background: [1, 2, 3], dark: true), note: "tab 1"))
            await #expect(throws: RemoteError.self) { try await machine.createSession(.init(id: "a", kind: .terminal)) }
            await #expect(throws: RemoteError.self) { try await machine.createSession(.init(id: "../a", kind: .terminal)) }
            try await eventually("the title is known") { try await machine.sessions().first?.title == "Title" }
            let session = try #require(try await machine.sessions().first)
            #expect(session.id == "a" && session.isRunning && session.isOurs && session.note == "tab 1" && !session.isAttached)

            let first = try await machine.attachTerminal("a", size: TerminalSize(columns: 80, rows: 24))
            let second = try await machine.attachTerminal("a", size: TerminalSize(columns: 80, rows: 24))
            while await first.next() != nil {}
            #expect(first.end == .takenOver)
            await #expect(throws: RemoteError.self) { try await machine.attachStdio("a") }
            // Mixing up the kinds let go of it, or it was refused. Either way it still runs.
            let third = try await machine.attachTerminal("a", size: TerminalSize(columns: 80, rows: 24))
            _ = second
            try await machine.endSession("a")
            while await third.next() != nil {}
            if case .exited = third.end {} else { Issue.record("\(String(describing: third.end))") }
            #expect(try await machine.sessions().isEmpty)
            await #expect(throws: RemoteError.refused(code: "NoSuchSession", message: "")) { try await machine.attachStdio("a") }
        }
    }

    /// Like the app after a restart: it gets the output that was not read before.
    @Test func anotherReaderStartsWithWhatWasNotTaken() async throws {
        try await LocalHelper.run { helper in
            try await helper.machine.createSession(.init(id: "r", kind: .stdio, argv: ["sh", "-c", "echo first; read line; echo \"second $line\"; read line"]))
            let one = try await helper.machine.attachStdio("r")
            #expect(await one.next()?.text == "first\n")
            let done = Task { await one.next() }
            try await one.send(Data("x\n".utf8))
            #expect(await done.value?.text == "second x\n")
            one.detach()
            #expect(await one.next() == nil && one.end == .detached)
            let two = try await helper.machine.attachStdio("r")
            #expect(await two.next()?.text == "second x\n")
        }
    }

    /// A dev server left in the background writes for as long as it runs. It has the output of the shell
    /// that is gone, which must not keep the tab or a command open.
    @Test func aChattyBackgroundJobDoesNotKeepItOpen() async throws {
        try await LocalHelper.run { helper in
            // More than a pipe holds, so the end is still unread when the program exits.
            // The job goes on for ten minutes, longer than the time limit, or until its file is gone.
            let script = "(i=0; while [ -e \"$1\" ] && [ $i -lt 3000 ]; do sleep 0.2; echo tick; i=$((i+1)); done) & head -c 60000 /dev/zero | tr '\\0' x; echo last"
            let argv = ["sh", "-c", script, "sh", helper.file("go")]
            let go = try helper.folder.write("", to: "go")
            defer { try? FileManager.default.removeItem(at: go) }
            async let command = helper.machine.run(argv)
            try await helper.machine.createSession(.init(id: "p", kind: .stdio, argv: argv))
            try await helper.machine.createSession(.init(id: "t", kind: .terminal, argv: argv))
            let stdio = try await helper.machine.attachStdio("p")
            let terminal = try await helper.machine.attachTerminal("t", size: TerminalSize(columns: 80, rows: 24))
            async let shown: Void = { while await terminal.next() != nil {} }()
            var text = ""
            while let bytes = await stdio.next() { text += bytes.text }
            await shown
            #expect(stdio.end == .exited(.exited(0)) && terminal.end == .exited(.exited(0)))
            // The job may get a word in before the end.
            func isWhole(_ text: String) -> Bool { text.count { $0 == "x" } == 60_000 && text.contains("last\n") }
            #expect(isWhole(text))
            let output = try await command
            #expect(output.status == 0 && isWhole(output.stdout.text))
        }
    }

    /// Cancelled as at a time limit. Nothing could reach these sessions once their folder is gone.
    @Test func aTestThatIsCancelledLeavesNothingRunning() async throws {
        let pids = Mutex<[pid_t]>([])
        let test = Task {
            try await LocalHelper.run { helper in
                for kind in [RemoteSession.Kind.stdio, .terminal] {
                    let script = "sleep 1000 & echo $! >\"$1\"; echo $$ >>\"$1\"; wait"
                    let file = helper.file(kind.rawValue)
                    try await helper.machine.createSession(.init(id: kind.rawValue, kind: kind, argv: ["sh", "-c", script, "sh", file]))
                    try await eventually("\(kind) runs") { (try? String(contentsOfFile: file, encoding: .utf8))?.split(separator: "\n").count == 2 }
                    let started = try helper.lines(of: kind.rawValue).compactMap { pid_t($0) }
                    pids.withLock { $0 += started }
                }
                try await Task.sleep(for: .seconds(1000))
            }
        }
        try await eventually("both run") { pids.withLock { $0.count } == 4 }
        test.cancel()
        await #expect(throws: CancellationError.self) { try await test.value }
        try await eventually("all are gone") { pids.withLock { $0.allSatisfy { kill($0, 0) != 0 } } }
    }

    @Test func leavingTakesTheHelperAlong() async throws {
        let helper = try LocalHelper()
        try await helper.connected()
        try await helper.machine.createSession(.init(id: "u", kind: .stdio, argv: ["cat"]))
        for name in ["archipel-remote", "archipel-hook"] { try helper.folder.write("x", to: "helper/\(name)") }
        try await helper.machine.uninstall()
        #expect(helper.machine.phase == .idle)
        #expect(!FileManager.default.fileExists(atPath: helper.file("helper")))
    }
}
