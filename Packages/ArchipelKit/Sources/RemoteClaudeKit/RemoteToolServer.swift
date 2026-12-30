import ACPKit
import CryptoKit
import Foundation
import RemoteFolderKit
import Synchronization

/// The project a Claude on this Mac works on.
public struct RemoteClaudeProject: Sendable {
    /// As the user calls the machine.
    public var machineName: String
    /// Such as "Linux aarch64". Reported by the machine.
    public var system: String
    public var folder: RemotePath

    public init(machineName: String, system: String, folder: RemotePath) {
        self.machineName = machineName
        self.system = system
        self.folder = folder
    }
}

/// The tools of one session, as an MCP server on this Mac that hands everything on to the machine.
///
/// HTTP and not a program Claude starts itself: that would run in Claude's sandbox, which then had
/// to allow whatever the connection needs. Lives until `stop()`, which also ends what still runs on
/// the machine.
public final class RemoteToolServer: Sendable {
    /// How Claude Code calls the server, and part of the name of every tool.
    static let name = "remote"
    static let path = "/mcp"
    /// Answers once Claude has the tools. Asked by a hook before each prompt: Claude Code connects in
    /// the background, and a prompt that is faster would be answered without any tools. Needs no token,
    /// which would be in Claude's arguments then, and tells nothing.
    static let readyPath = "/ready"
    static let readyLimit = Duration.seconds(10)
    /// Says which calls need no question, see `ToolApprovals`. Without a token for the same reason. A
    /// stranger learns nothing but what the user is asked about.
    static let approvalPath = "/approval"

    /// Where the server is. The token is what keeps other programs on this Mac, and pages in a
    /// browser, from running commands on the machine.
    public struct Endpoint: Sendable, Equatable {
        public let port: UInt16
        let token: String
    }

    public let project: RemoteClaudeProject
    let tools: RemoteTools
    private let token: String
    private let server: LoopbackServer

    /// The ids of the commands Claude has running in the background, with every change. For one reader.
    public var backgroundCommands: AsyncStream<[String]> { tools.backgroundCommands }

    /// `supportFolder` is the one the session is started with. What the user allowed for good is kept there.
    public convenience init(project: RemoteClaudeProject, commands: any RemoteCommands, supportFolder: URL) {
        self.init(project: project, commands: commands, supportFolder: supportFolder, limits: .init())
    }

    /// `delay` holds up the first answer, for tests.
    init(project: RemoteClaudeProject, commands: any RemoteCommands, supportFolder: URL? = nil, limits: LoopbackServer.Limits = .init(), delay: Duration = .zero) {
        var generator = SystemRandomNumberGenerator()
        let token = (0..<4).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
        let tools = RemoteTools(commands: commands, folder: project.folder.absolutePath)
        let session = MCPSession(tools: tools, machine: ToolText.line(project.machineName, limit: 60), folder: ToolText.line(project.folder.absolutePath, limit: 500), delay: delay)
        let approvals = ToolApprovals(tools: tools, file: supportFolder.map { RemoteClaudeLaunch.approvalsFile(in: RemoteClaudeLaunch.workingFolder(for: project.folder, in: $0)) })
        self.project = project
        self.tools = tools
        self.token = token
        server = LoopbackServer(limits: limits) { head, port in
            Self.verdict(on: head, port: port, token: token)
        } handler: { head, body, stream in
            if head.target == Self.readyPath {
                await session.waitUntilListed(atMost: Self.readyLimit)
                return .json(Data("{}".utf8))
            }
            if head.target == Self.approvalPath { return .json(approvals.answer(body)) }
            return await session.answer(body, stream)
        }
    }

    deinit { stop() }

    public func start() async throws -> Endpoint {
        Endpoint(port: try await server.start(), token: token)
    }

    public func stop() {
        server.stop()
        tools.stop()
    }

    private static func verdict(on head: HTTPHead, port: UInt16, token: String) -> LoopbackServer.Verdict {
        // A page that has its own name point to this Mac sends that name, and every page its origin.
        guard head.headers["host"] == "127.0.0.1:\(port)", head.headers["origin"] == nil else { return .refused(HTTPReply(status: 403)) }
        if [readyPath, approvalPath].contains(head.target), head.method == "POST" { return .anyone }
        guard isSame(head.headers["authorization"] ?? "", "Bearer " + token) else { return .refused(HTTPReply(status: 401)) }
        guard head.target == path else { return .refused(HTTPReply(status: 404)) }
        // GET would open a stream for messages from the server, which has none to send.
        guard head.method == "POST" else { return .refused(HTTPReply(status: 405, headers: ["Allow": "POST"])) }
        return .known
    }

    /// Takes as long for a token that is nearly right as for any other.
    static func isSame(_ a: String, _ b: String) -> Bool {
        zip(SHA256.hash(data: Data(a.utf8)), SHA256.hash(data: Data(b.utf8))).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The part of MCP that a server with nothing but tools needs. Keeps no state between messages
/// apart from what is running.
final class MCPSession: Sendable {
    private let tools: RemoteTools
    private let machine: String
    private let folder: String
    private let delay: Duration
    private let running = Mutex<[JSONValue: Task<ToolResult, any Error>]>([:])
    private let isListed = Mutex(false)

    init(tools: RemoteTools, machine: String, folder: String, delay: Duration = .zero) {
        self.delay = delay
        self.tools = tools
        self.machine = machine
        self.folder = folder
    }

    func waitUntilListed(atMost limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while !isListed.withLock({ $0 }), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func answer(_ body: Data, _ stream: HTTPStream) async -> HTTPReply? {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: body), message.objectValue != nil else {
            return Self.reply(Self.error(id: .null, -32700, "Not a JSON-RPC message"), status: 400)
        }
        let method = message["method"]?.stringValue
        let parameters = message["params"]
        guard let id = message["id"], !id.isNull else {
            if method == "notifications/cancelled", let id = parameters?["requestId"] { running.withLock { $0[id] }?.cancel() }
            return HTTPReply(status: 202)
        }
        switch method {
        case "initialize":
            if delay > .zero { try? await Task.sleep(for: delay) }
            let known = ["2025-11-25", "2025-06-18", "2025-03-26"]
            let asked = parameters?["protocolVersion"]?.stringValue
            return Self.reply(Self.result(id: id, [
                "protocolVersion": .string(known.first { $0 == asked } ?? known[0]),
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "archipel", "version": "1"],
                "instructions": .string("These tools act on \(machine), in \(folder). They are the only way to the project."),
            ]))
        case "ping":
            return Self.reply(Self.result(id: id, [:]))
        case "tools/list":
            // Claude has to take them in, too. There is no sign of when it has.
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                isListed.withLock { $0 = true }
            }
            return Self.reply(Self.result(id: id, ["tools": .array(RemoteTool.allCases.map { $0.definition(machine: machine, folder: folder) })]))
        case "tools/call":
            await call(id, parameters, stream)
            return nil
        default:
            return Self.reply(Self.error(id: id, -32601, "Method not found"))
        }
    }

    /// Answers as a stream, so that something goes back and forth while a command takes minutes.
    private func call(_ id: JSONValue, _ parameters: JSONValue?, _ stream: HTTPStream) async {
        let progress = parameters?["_meta"]?["progressToken"]
        let steps = Mutex(0)
        let task = Task { [tools] in
            try await tools.call(parameters?["name"]?.stringValue ?? "", parameters?["arguments"]) { line in
                let step = steps.withLock { $0 += 1; return $0 }
                guard let progress, !line.isEmpty else {
                    // A comment, which only keeps the connection from looking dead.
                    try? await stream.send(Data(": \n\n".utf8))
                    return
                }
                try? await stream.send(Self.event(["jsonrpc": "2.0", "method": "notifications/progress", "params": [
                    "progressToken": progress, "progress": .number(Double(step)), "message": .string(line),
                ]]))
            }
        }
        running.withLock { $0[id] = task }
        defer { running.withLock { _ = $0.removeValue(forKey: id) } }
        do {
            try await stream.begin(["Content-Type": "text/event-stream", "Cache-Control": "no-store"])
        } catch {
            task.cancel()
        }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        let answer = switch result {
        case let .success(result): Self.result(id: id, result.json)
        case .failure: Self.result(id: id, ToolResult(text: "Stopped.", isError: true).json)
        }
        try? await stream.send(Self.event(answer))
    }

    private static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(id: JSONValue, _ code: Int, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    private static func reply(_ message: JSONValue, status: Int = 200) -> HTTPReply {
        .json(encoded(message), status: status)
    }

    private static func event(_ message: JSONValue) -> Data {
        Data("event: message\ndata: ".utf8) + encoded(message) + Data("\n\n".utf8)
    }

    private static func encoded(_ message: JSONValue) -> Data {
        let encoder = JSONEncoder()
        // The tools are the start of every request to the API, which only takes one from its cache
        // when it is the same to the letter. Without this the order changes with every start.
        encoder.outputFormatting = .sortedKeys
        // Only a number that JSON does not have could fail, and none gets in from JSON.
        return (try? encoder.encode(message)) ?? Data("{}".utf8)
    }
}
