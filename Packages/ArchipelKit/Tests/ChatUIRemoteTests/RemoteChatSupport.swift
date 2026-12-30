@testable import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import RemoteFolderKit
@testable import RemoteKit
import Synchronization
import Testing
import TestSupport

/// A scripted agent that says the same to the same input every time.
struct ScriptedProgram: Sendable {
    enum Step: Sendable {
        /// A `session/update`, given as its `update` object.
        case update(String)
        /// A request, given as a whole line. Goes on once it is answered.
        case ask(id: Int, String)
        case finish(String)
    }

    /// What it does for a prompt that starts with this text.
    var turns: [String: [Step]] = [:]
    /// What `session/load` plays back.
    var history: [String] = []
    /// Methods it never answers.
    var ignored: Set<String> = []
    /// Methods it answers with an error.
    var refused: [String: JSONRPCError] = [:]
    /// Exits when it hears one of these.
    var exitsAt: Set<String> = []
    /// What is on its error output from the start.
    var stderr = ""

    private(set) var heard: [JSONRPCMessage] = []
    private var steps: ArraySlice<Step> = []
    private var prompt: JSONRPCID?
    private(set) var isExiting = false

    static func update(_ update: String, session: String = "s") -> String {
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(session)","update":\#(update)}}"#
    }

    static func text(_ text: String) -> String {
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}}"#
    }

    static func permission(_ id: Int, tool: String) -> Step {
        .ask(id: id, #"{"jsonrpc":"2.0","id":\#(id),"method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"\#(tool)","title":"Edit \#(tool)","kind":"edit","status":"pending"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"reject","name":"Reject","kind":"reject_once"}]}}"#)
    }

    static func question(_ id: Int) -> Step {
        .ask(id: id, #"{"jsonrpc":"2.0","id":\#(id),"method":"elicitation/create","params":{"sessionId":"s","mode":"form","message":"Which one?","requestedSchema":{"type":"object","properties":{"name":{"type":"string","title":"Name"}},"required":["name"]}}}"#)
    }

    mutating func hear(_ line: Data) -> [String] {
        guard let message = try? JSONRPCMessage.decode(line) else { return [] }
        heard.append(message)
        func answer(_ id: JSONRPCID, _ result: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"# }
        switch message {
        case let .request(id, method, params):
            if exitsAt.contains(method) { isExiting = true }
            guard !ignored.contains(method), !isExiting else { return [] }
            if let error = refused[method] {
                return [#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":\#(error.code),"message":"\#(error.message)"}}"#]
            }
            switch method {
            case ACPMethod.initialize:
                return [answer(id, #"{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}},"agentInfo":{"name":"far","version":"1"},"authMethods":[{"id":"login","name":"Log in"}]}"#)]
            case ACPMethod.sessionNew:
                return [answer(id, #"{"sessionId":"s","modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"plan","name":"Plan"}]}}"#)]
            case ACPMethod.sessionLoad:
                return history.map { Self.update($0) } + [answer(id, "{}")]
            case ACPMethod.sessionPrompt:
                let text = params?["prompt"]?[0]?["text"]?.stringValue ?? ""
                steps = (turns.first { text.hasPrefix($0.key) }?.value ?? [.update(Self.text("Re: \(text)")), .finish("end_turn")])[...]
                prompt = id
                return run()
            default:
                return [answer(id, "{}")]
            }
        case .notification(ACPMethod.sessionCancel, _):
            steps = [.finish("cancelled")]
            return run()
        case .notification:
            return []
        case .response:
            return run()
        }
    }

    private mutating func run() -> [String] {
        var said: [String] = []
        while let step = steps.popFirst() {
            switch step {
            case let .update(update): said.append(Self.update(update))
            case let .ask(_, line):
                said.append(line)
                return said
            case let .finish(reason):
                if let prompt { said.append(#"{"jsonrpc":"2.0","id":\#(prompt),"result":{"stopReason":"\#(reason)"}}"#) }
                prompt = nil
            }
        }
        return said
    }

    /// The texts of the prompts it got.
    var prompts: [String] {
        heard.compactMap { if case let .request(_, ACPMethod.sessionPrompt, params) = $0 { params?["prompt"]?[0]?["text"]?.stringValue } else { nil } }
    }

    func requests(_ method: String) -> Int {
        heard.count { if case .request(_, method, _) = $0 { true } else { false } }
    }

    /// The ids of its requests that were answered, as often as they were.
    var answered: [JSONRPCID] { heard.compactMap { if case let .response(id?, _) = $0 { id } else { nil } } }
    var isCancelled: Bool { heard.contains { if case .notification(ACPMethod.sessionCancel, _) = $0 { true } else { false } } }
}

private extension JSONValue {
    subscript(index: Int) -> JSONValue? {
        if case let .array(items) = self, items.indices.contains(index) { items[index] } else { nil }
    }
}

/// A machine with the helper on it, in memory: the real protocol, and sessions that outlive every
/// connection. Keeps count of bytes the way the helper does, and says so when the app gets it wrong.
final class PretendHelper: Sendable {
    struct Session {
        var program: ScriptedProgram
        var meta = ""
        var argv: [String] = []
        var folder: String?
        var environment: [String: String?] = [:]
        /// Everything ever said and heard.
        var output = Data()
        var input = Data()
        var confirmed = 0
        var stderr = ""
        var exit: Int?
        fileprivate var isExitSent = false
        fileprivate var client: (wire: HelperWire, channel: UInt32, sent: Int, credit: Int)?
        fileprivate var scanned = 0

        mutating func hear(_ bytes: Data) {
            input += bytes
            while let newline = input[scanned...].firstIndex(of: 0x0A) {
                let line = Data(input[scanned..<newline])
                scanned = newline + 1
                for said in program.hear(line) { output += Data((said + "\n").utf8) }
                if program.isExiting, exit == nil { exit = 3 }
            }
        }
    }

    struct State {
        var sessions: [String: Session] = [:]
        var ended: [String: Session] = [:]
        var mostAtOnce = 0
        /// The sessions are there and answer nobody.
        var isStuck = false
        var isOnline = true
        var wires: [HelperWire] = []
        /// What a program that is started is like.
        var program = ScriptedProgram()
        /// The connection breaks once, after a session was made and before the answer is out.
        var breaksAfterCreating = false
        /// Called with the output that was just confirmed and the input that just came.
        var onProgress: (@Sendable (_ confirmed: UInt64?, _ input: Data?) -> String?)?
        /// The most output sent in one piece.
        var pieceSize = Frame.dataChunk
        var violations: [String] = []
        /// What a list claims about output beyond what there is, from a machine that lies.
        var claimedOutput: UInt64 = 0
    }

    private let state: Mutex<State>
    private let queue = DispatchQueue(label: "pretend-helper")

    init(_ program: ScriptedProgram = ScriptedProgram()) {
        var state = State()
        state.program = program
        self.state = Mutex(state)
    }

    func edit<Result>(_ body: (inout sending State) -> sending Result) -> Result { state.withLock { body(&$0) } }

    /// The one session there is, dead or alive.
    var session: Session? { edit { $0.sessions.values.first } }
    var heardPrompts: [String] { edit { state in (state.ended.values.map(\.program) + state.sessions.values.map(\.program)).flatMap(\.prompts) } }

    /// The running agent says something by itself.
    func say(_ lines: String...) {
        edit { state in
            for id in state.sessions.keys {
                for line in lines { state.sessions[id]?.output += Data((line + "\n").utf8) }
                pump(id, &state)
            }
        }
    }

    func exit(_ code: Int, stderr: String = "") {
        edit { state in
            for id in state.sessions.keys {
                state.sessions[id]?.exit = code
                state.sessions[id]?.stderr = stderr
                pump(id, &state)
            }
        }
    }

    // MARK: Connections

    func goOffline() {
        let wires = edit { state in
            state.isOnline = false
            defer { state.wires = [] }
            return state.wires
        }
        wires.forEach { $0.breakOff() }
    }

    func goOnline() { edit { $0.isOnline = true } }

    func connect() async throws -> (Link, RemoteSystem) {
        let wire: HelperWire? = edit { state in
            guard state.isOnline else { return nil }
            let wire = HelperWire(self, queue)
            state.wires.append(wire)
            return wire
        }
        guard let wire else { throw RemoteError.unreachable("offline") }
        let link = Link(wire, hasSetup: false)
        try link.start()
        return (link, try await link.greet())
    }

    func lost(_ wire: HelperWire) {
        edit { state in
            for id in state.sessions.keys where state.sessions[id]?.client?.wire === wire { state.sessions[id]?.client = nil }
        }
    }

    private struct Create: Decodable {
        var id: String, argv: [String]?, cwd: String?, env: [String: String?], meta: String
    }

    private struct Attach: Decodable {
        var id: String, window: Int, resume_from: Int
    }

    private struct Name: Decodable { var id: String }

    private struct Info: Encodable {
        var id: String, kind = "stdio", running: Bool, attached: Bool, code: Int?, meta: String, out_end: UInt64, out_held: UInt64
    }

    func receive(_ frame: Frame, from wire: HelperWire) {
        edit { state in
            func refuse(_ code: String) { wire.reply(.err, frame.channel, json: #"{"code":"\#(code)","message":""}"#) }
            func parse<T: Decodable>(_: T.Type = T.self) -> T { try! JSONDecoder().decode(T.self, from: frame.payload) }
            let current = state.sessions.first { $0.value.client?.wire === wire && $0.value.client?.channel == frame.channel }?.key
            switch frame.type {
            case .hello:
                wire.reply(.helloOK, 0, json: #"{"proto":1,"version":"9","os":"linux","arch":"aarch64","home":"/home/me","shell":"/bin/sh"}"#)
            case .ping:
                wire.reply(.pong, 0, frame.payload)
            case .list:
                if state.isStuck {
                    return wire.reply(.listOK, frame.channel, json: String(decoding: try! JSONEncoder().encode(["sessions": [], "silent": Array(state.sessions.keys)]), as: UTF8.self))
                }
                let infos = state.sessions.map { id, session in
                    Info(
                        id: id, running: session.exit == nil, attached: session.client != nil, code: session.exit, meta: session.meta,
                        out_end: UInt64(session.output.count) + state.claimedOutput, out_held: UInt64(session.output.count - session.confirmed) + state.claimedOutput
                    )
                }
                wire.reply(.listOK, frame.channel, json: String(decoding: try! JSONEncoder().encode(["sessions": infos]), as: UTF8.self))
            case .create:
                let request: Create = parse()
                guard state.sessions[request.id] == nil else { return refuse("SessionExists") }
                var session = Session(program: state.program)
                session.stderr = state.program.stderr
                (session.meta, session.argv, session.folder, session.environment) = (request.meta, request.argv ?? [], request.cwd, request.env)
                state.sessions[request.id] = session
                state.mostAtOnce = max(state.mostAtOnce, state.sessions.values.count { $0.exit == nil })
                if state.breaksAfterCreating {
                    state.breaksAfterCreating = false
                    queue.async { wire.breakOff() }
                    return
                }
                wire.reply(.createOK, frame.channel, json: "{}")
            case .attach:
                let request: Attach = parse()
                guard let session = state.sessions[request.id] else { return refuse("NoSuchSession") }
                guard (session.confirmed...session.output.count).contains(request.resume_from) else { return refuse("BadOffset") }
                if let old = session.client { old.wire.reply(.detached, old.channel, json: #"{"reason":"taken"}"#) }
                state.sessions[request.id]?.client = (wire, frame.channel, request.resume_from, request.window)
                state.sessions[request.id]?.isExitSent = false
                wire.reply(.attachOK, frame.channel, json: #"{"kind":"stdio","window":4194304,"in_next":\#(session.input.count)}"#)
                pump(request.id, &state)
            case .kill:
                let request: Name = parse()
                guard let session = state.sessions.removeValue(forKey: request.id) else { return refuse("NoSuchSession") }
                state.ended[request.id] = session
                wire.reply(.exit, frame.channel, json: #"{"signal":15,"out_end":\#(session.output.count)}"#)
            case .dataAt:
                guard let current, let at = frame.payload.littleEndian(UInt64.self) else { return }
                let bytes = frame.payload.dropFirst(8)
                guard let known = state.sessions[current]?.input.count, Int(at) <= known else {
                    state.violations.append("a gap in the input")
                    return
                }
                state.sessions[current]?.hear(Data(bytes.dropFirst(known - Int(at))))
                if let violation = state.onProgress?(nil, state.sessions[current]!.input) { state.violations.append(violation) }
                var next = Data()
                next.append(littleEndian: UInt64(state.sessions[current]!.input.count))
                wire.reply(.ack, frame.channel, next)
                pump(current, &state)
            case .ack:
                guard let current, let next = frame.payload.littleEndian(UInt64.self) else { return }
                if Int(next) > state.sessions[current]!.output.count { state.violations.append("confirmed what was never said") }
                if let violation = state.onProgress?(next, nil) { state.violations.append(violation) }
                state.sessions[current]!.confirmed = max(state.sessions[current]!.confirmed, Int(next))
            case .window:
                guard let current, let bytes = frame.payload.littleEndian(UInt32.self) else { return }
                state.sessions[current]?.client?.credit += Int(bytes)
                pump(current, &state)
            case .stderrTail:
                if let current { wire.reply(.stderrTail, frame.channel, Data(state.sessions[current]!.stderr.utf8)) }
            case .detach:
                if let current { state.sessions[current]?.client = nil }
            default:
                break
            }
        }
    }

    private func pump(_ id: String, _ state: inout State) {
        guard var session = state.sessions[id], var client = session.client else { return }
        while client.credit > 0, client.sent < session.output.count {
            let piece = session.output[client.sent..<min(client.sent + min(client.credit, state.pieceSize), session.output.count)]
            var payload = Data()
            payload.append(littleEndian: UInt64(client.sent))
            client.wire.reply(.dataAt, client.channel, payload + piece)
            client.sent += piece.count
            client.credit -= piece.count
        }
        if let code = session.exit, client.sent == session.output.count, !session.isExitSent {
            session.isExitSent = true
            client.wire.reply(.exit, client.channel, json: #"{"code":\#(code),"out_end":\#(session.output.count)}"#)
        }
        session.client = client
        state.sessions[id] = session
    }
}

/// One connection to a `PretendHelper`.
final class HelperWire: Wire {
    private struct State {
        var onBytes: (@Sendable (Data) -> Void)?
        var onEnd: (@Sendable (WireEnd) -> Void)?
        var decoder = FrameDecoder()
    }

    private let helper: PretendHelper
    private let queue: DispatchQueue
    private let state = Mutex(State())

    init(_ helper: PretendHelper, _ queue: DispatchQueue) {
        (self.helper, self.queue) = (helper, queue)
    }

    func start(onBytes: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (WireEnd) -> Void) {
        state.withLock { ($0.onBytes, $0.onEnd) = (onBytes, onEnd) }
        queue.async { onBytes(MarkerScanner.preamble) }
    }

    func send(_ data: Data, done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            let frames: [Frame] = state.withLock { state in
                guard state.onBytes != nil else { return [] }
                state.decoder.feed(data)
                var frames: [Frame] = []
                while let frame = try? state.decoder.next() { frames.append(frame) }
                return frames
            }
            frames.forEach { helper.receive($0, from: self) }
            done()
        }
    }

    func reply(_ type: FrameType, _ channel: UInt32, _ payload: Data = Data()) {
        let bytes = try! Frame(type: type, channel: channel, payload: payload).encoded()
        queue.async { [self] in state.withLock { $0.onBytes }?(bytes) }
    }

    func reply(_ type: FrameType, _ channel: UInt32, json: String) { reply(type, channel, Data(json.utf8)) }

    func breakOff() { end(WireEnd(status: 255, stderr: "gone")) }
    func stop() { end(WireEnd(status: 0)) }

    private func end(_ end: WireEnd) {
        let onEnd = state.withLock { state in
            defer { (state.onBytes, state.onEnd) = (nil, nil) }
            return state.onEnd
        }
        helper.lost(self)
        guard let onEnd else { return }
        queue.async { onEnd(end) }
    }
}

/// One chat with its folder of journals, over several runs of the app.
@MainActor
final class RemoteChatRig {
    let helper: PretendHelper
    let chat = UUID()
    let folder = FileManager.default.temporaryDirectory.appending(path: "remote-chat-\(UUID().uuidString)")
    var limits = ACPJournal.Limits()
    /// What the app remembers of the chat.
    var knownSessionID: String?
    var timing = ChatSession.Timing(request: .seconds(20), loadSession: .seconds(20), cancelGrace: .seconds(20))
    private(set) var runs: [Run] = []

    nonisolated static let machineID = UUID()

    var journalURL: URL { folder.appending(path: "\(chat.uuidString.lowercased()).journal") }
    func recording() throws -> ACPRecording { try #require(ACPJournal.open(at: journalURL)).recording }

    init(_ program: ScriptedProgram = ScriptedProgram()) { helper = PretendHelper(program) }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// The app is started and shows the chat. `start()` is up to the test.
    func launch(connecting: Bool = true) -> Run {
        let run = Run(self)
        runs.append(run)
        if connecting { run.machine.connect() }
        return run
    }

    /// Starts and expects the chat to be ready.
    func start(sourceLocation: SourceLocation = #_sourceLocation) async throws -> Run {
        let run = launch()
        await run.session.start()
        #expect(run.session.phase == .ready, sourceLocation: sourceLocation)
        return run
    }

    func tearDown() {
        for run in runs { run.quit() }
        #expect(helper.edit { $0.violations } == [])
    }

    nonisolated static let launch = ChatLaunch(
        executable: RemotePath(machine: machineID, absolutePath: "/opt/agent")!.url(isDirectory: false), arguments: ["--acp"], environment: ["KEY": "1"],
        place: ChatLaunchPlace(machine: machineID)
    )

    @MainActor final class Run {
        let machine: RemoteMachine
        let session: ChatSession
        private(set) var events: [ChatSession.Event] = []
        private let processes = AgentProcessRegistry()

        fileprivate init(_ rig: RemoteChatRig) {
            let helper = rig.helper
            machine = RemoteMachine(
                Machine(id: RemoteChatRig.machineID, name: "far", destination: SSHDestination("far")!),
                timing: .init(delays: [.milliseconds(5)]), onQuestion: { _ in nil }, connect: { _, _ in try await helper.connect() }
            )
            var configuration = ChatSession.Configuration(
                agentName: "Far Agent",
                workingDirectory: RemotePath(machine: RemoteChatRig.machineID, absolutePath: "/home/me/repo")!.url(isDirectory: true).path(percentEncoded: false),
                existingAgentSessionID: rig.knownSessionID,
                clientInfo: Implementation(name: "archipel-tests", version: "1"),
                resolveLaunch: { _ in RemoteChatRig.launch },
                timing: rig.timing
            )
            configuration.features = .chat
            configuration.listFiles = { _ in [] }
            RemoteChatAgent(chat: rig.chat, on: machine, journals: rig.folder, limits: rig.limits).configure(&configuration)
            session = ChatSession(configuration: configuration)
            session.agentProcesses = processes
            session.onEvent = { [weak self, weak rig] event in
                self?.events.append(event)
                if case let .agentSessionIDConfirmed(id) = event { rig?.knownSessionID = id }
            }
        }

        /// What the app does when the user quits it.
        func quit(isComposerKept: Bool = false) {
            session.terminateNow(isComposerKept: isComposerKept)
            processes.terminateAll()
            machine.disconnect()
        }

        /// Without the updates that only say that something is going on.
        var agentEvents: [AgentEvent] {
            events.compactMap { if case let .agent(event) = $0 { event } else { nil } }.reduce(into: []) { events, event in
                if event != .activity || events.last != .activity { events.append(event) }
            }
        }

        var turnsFinished: Int { agentEvents.count { if case .turnFinished = $0 { true } else { false } } }
        var attentions: Int { agentEvents.count { if case .attentionRequested = $0 { true } else { false } } }

        /// Waits until it is the user's turn: something is asked or nothing runs.
        func settled(timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await waitUntil("the chat waits for the user", timeout: timeout, sourceLocation: sourceLocation) {
                session.isAwaitingUser || (!session.isTurnRunning && session.queuedPrompts.isEmpty) || !session.phase.isReady
            }
        }
    }
}

extension ChatSession.Phase {
    var failure: ChatFailure? {
        if case let .failed(failure) = self { failure } else { nil }
    }

    var ending: ChatEnding? {
        if case let .ended(ending) = self { ending } else { nil }
    }
}
