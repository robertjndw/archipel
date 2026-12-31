import ACPKit
import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import RemoteClaudeKit

/// Bytes over a connection, since these tests are about requests no client library would send.
final class RawClient: Sendable {
    private let fd: Int32

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        var limit = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &target.sin_addr)
        let result = withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        // deinit runs after this too. Closing it here as well could hit a file another test has just opened.
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
    }

    deinit { Darwin.close(fd) }

    func send(_ text: String) { send(Data(text.utf8)) }
    func send(_ data: Data) {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count, case let count = write(fd, bytes.baseAddress! + offset, bytes.count - offset), count > 0 { offset += count }
        }
    }

    func close() { shutdown(fd, SHUT_RDWR) }

    /// Reads until `marker` has come or the connection ends.
    func receive(until marker: String? = nil) async throws -> String {
        try await blocking { [fd] in
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while marker.map({ data.range(of: Data($0.utf8)) == nil }) ?? true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0, errno == EAGAIN { throw POSIXError(.ETIMEDOUT) }
                guard count > 0 else { break }
                data.append(contentsOf: buffer[..<count])
            }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

struct ServerTests {
    let machine: Folder
    let server: RemoteToolServer
    let endpoint: RemoteToolServer.Endpoint

    init() async throws {
        machine = try Folder("machine")
        server = RemoteToolServer(
            project: RemoteClaudeProject(machineName: "box", system: "Linux", folder: RemotePath(machine: UUID(), absolutePath: machine.path)!),
            commands: LocalCommands()
        )
        endpoint = try await server.start()
    }

    func head(_ changes: [String: String?] = [:], method: String = "POST", target: String = "/mcp", length: Int = 0) -> String {
        var headers: [String: String?] = ["Host": "127.0.0.1:\(endpoint.port)", "Authorization": "Bearer \(endpoint.token)", "Content-Length": "\(length)"]
        for (name, value) in changes { headers[name] = value }
        return "\(method) \(target) HTTP/1.1\r\n" + headers.compactMap { name, value in value.map { "\(name): \($0)\r\n" } }.joined() + "\r\n"
    }

    func post(_ message: JSONValue, on client: RawClient? = nil, until marker: String) async throws -> String {
        let client = try client ?? RawClient(port: endpoint.port)
        let body = try JSONEncoder().encode(message)
        client.send(Data(head(length: body.count).utf8) + body)
        return try await client.receive(until: marker)
    }

    @Test func `only a request with the token, for this address and from no page is answered`() async throws {
        let refused: [(String, [String: String?])] = [
            ("401", ["Authorization": nil]), ("401", ["Authorization": "Bearer "]), ("401", ["Authorization": "Bearer \(endpoint.token.dropLast())"]),
            ("401", ["Authorization": "Bearer \(endpoint.token)x"]), ("401", ["Authorization": endpoint.token]),
            ("403", ["Host": "evil.example:\(endpoint.port)"]), ("403", ["Host": "localhost:\(endpoint.port)"]), ("403", ["Host": nil]),
            ("403", ["Origin": "https://evil.example"]), ("403", ["Origin": "null"]), ("403", ["Origin": "http://127.0.0.1:\(endpoint.port)"]),
        ]
        for (status, changes) in refused {
            let client = try RawClient(port: endpoint.port)
            client.send(head(changes))
            #expect(try await client.receive().hasPrefix("HTTP/1.1 \(status) "), "\(changes)")
        }
        #expect(try await post(["jsonrpc": "2.0", "id": 1, "method": "ping"], until: "}").hasPrefix("HTTP/1.1 200 "))
        #expect(endpoint.token.count == 64)
        #expect(RemoteToolServer.isSame("a", "a") && !RemoteToolServer.isSame("a", "b") && !RemoteToolServer.isSame("", "b"))
    }

    @Test func `nothing but loopback reaches it`() async throws {
        // Not from Host, which looks up the name of every address and takes half a minute for it.
        let addresses = try await runProcess(URL(filePath: "/sbin/ifconfig"), ["-a", "inet"]).text.matches(of: /inet ([0-9.]+)/).map { String($0.output.1) }.filter { !$0.hasPrefix("127.") }
        func reaches(_ address: String) async throws -> Bool {
            try await runProcess(URL(filePath: "/usr/bin/nc"), ["-z", "-G", "1", address, "\(endpoint.port)"]).status == 0
        }
        #expect(try await reaches("127.0.0.1"))
        for address in addresses { #expect(try await !reaches(address)) }
    }

    @Test func `malformed and oversized requests are refused`() async throws {
        let requests: [(String, String)] = [
            ("400", "nonsense\r\n\r\n"), ("400", "POST /mcp HTTP/1.0\r\n\r\n"), ("400", "POST /mcp HTTP/1.1\r\nno colon\r\n\r\n"),
            ("413", head(["Content-Length": "999999999"])), ("400", head(["Content-Length": "-1"])), ("400", head(["Content-Length": "99999999999999999999999"])),
            ("411", head(["Transfer-Encoding": "chunked"])), ("405", head(method: "GET")), ("405", head(method: "DELETE")), ("404", head(target: "/other")),
            ("400", head(["Content-Length": "3\r\nContent-Length: 4"])),
        ]
        for (status, request) in requests {
            let client = try RawClient(port: endpoint.port)
            client.send(request)
            #expect(try await client.receive().hasPrefix("HTTP/1.1 \(status) "), "\(request)")
        }
        let client = try RawClient(port: endpoint.port)
        client.send("POST /mcp HTTP/1.1\r\nX: " + String(repeating: "x", count: 40_000))
        #expect(try await client.receive() == "")
        #expect(try await post("text", until: "\r\n\r\n").hasPrefix("HTTP/1.1 400 "))
        #expect(try await post(["jsonrpc": "2.0", "id": 1, "method": "server/discover"], until: "\"2.0\"}").contains("-32601"))
    }

    @Test func `a connection too many is ended at once`() async throws {
        let server = LoopbackServer(limits: .init(connections: 0), check: { _, _ in .known }, handler: { _, _, _ in nil })
        let port = try await server.start()
        for _ in 0..<50 { #expect(try await RawClient(port: port).receive() == "") }
        server.stop()
    }

    @Test func `strangers cannot hold on to connections`() async throws {
        let server = LoopbackServer(limits: .init(connections: 4, patience: .milliseconds(400)), check: { _, _ in .known }, handler: { _, _, _ in HTTPReply(status: 200) })
        defer { server.stop() }
        let port = try await server.start()
        // Slow ones are let go, so that a real client gets in again.
        let slow = try (0..<4).map { _ in try RawClient(port: port) }
        slow[0].send("POST /mcp")
        slow[1].send(head(length: 10) + "half")
        try await eventually("a place is free") {
            let client = try RawClient(port: port)
            client.send(head())
            return try await client.receive(until: "\r\n\r\n").hasPrefix("HTTP/1.1 200 ")
        }
        for client in slow { #expect(try await client.receive() == "") }
    }

    @Test func `asking whether the tools are ready does not hold on to a connection`() async throws {
        /// What went wrong, if anything did.
        func problem(patience: Duration) async throws -> String? {
            let server = RemoteToolServer(project: self.server.project, commands: LocalCommands(), limits: .init(connections: 4, patience: patience))
            defer { server.stop() }
            let endpoint = try await server.start()
            func request(_ target: String, _ headers: String = "", _ message: String = "") -> String {
                "POST \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(endpoint.port)\r\n\(headers)Content-Length: \(message.utf8.count)\r\n\r\n\(message)"
            }
            let key = "Authorization: Bearer \(endpoint.token)\r\n"
            let claude = try RawClient(port: endpoint.port)
            claude.send(request("/mcp", key, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#))
            _ = try await claude.receive(until: "]}}")
            for _ in 0..<3 {
                let stranger = try RawClient(port: endpoint.port)
                stranger.send(request("/ready"))
                // To its end, which would never come.
                let reply = try await stranger.receive()
                guard reply.hasPrefix("HTTP/1.1 200 "), reply.contains("Connection: close") else { return "stranger: \(reply)" }
            }
            // The one with the token stays for as long as it likes.
            try await Task.sleep(for: patience + .milliseconds(100))
            claude.send(request("/mcp", key, #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
            let reply = try await claude.receive(until: "\"id\":2")
            return reply.hasPrefix("HTTP/1.1 200 ") ? nil : "Claude: \(reply)"
        }
        // A slow Mac can need longer than the first to bring a request through.
        var found: String? = "not tried"
        for patience in [Duration.milliseconds(400), .seconds(5), .seconds(15)] where found != nil { found = try await problem(patience: patience) }
        #expect(found == nil)
    }

    @Test func `Claude can ask which calls need no question`() async throws {
        for (path, isApproved) in [("a", true), ("/etc/passwd", false)] {
            let client = try RawClient(port: endpoint.port)
            let body = try JSONEncoder().encode(["tool_name": "mcp__remote__Read", "tool_input": ["file_path": .string(path)]] as JSONValue)
            client.send(Data(head(["Authorization": nil], target: "/approval", length: body.count).utf8) + body)
            let reply = try await client.receive()
            #expect(reply.hasPrefix("HTTP/1.1 200 ") && reply.contains(#""permissionDecision":"allow""#) == isApproved)
        }
    }

    @Test func `one connection serves many requests, and a call is answered as a stream`() async throws {
        let client = try RawClient(port: endpoint.port)
        let hello = try await post(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], on: client, until: #""version":"1"}"#)
        #expect(hello.contains(#""protocolVersion":"2025-06-18""#))
        #expect(try await post(["jsonrpc": "2.0", "method": "notifications/initialized"], on: client, until: "\r\n\r\n").hasPrefix("HTTP/1.1 202 "))
        let list = try await post(["jsonrpc": "2.0", "id": "a", "method": "tools/list"], on: client, until: "]}}")
        for tool in RemoteTool.allCases { #expect(list.contains("\"\(tool.rawValue)\"")) }
        for number in 1...3 {
            let answer = try await post(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "Bash", "arguments": ["command": .string("echo n$((\(number)+1))")]]], on: client, until: "\r\n0\r\n\r\n")
            #expect(answer.contains("text/event-stream") && answer.contains("n\(number + 1)\\n"))
        }
    }

    @Test func `hanging up, a cancel message and the end of the session all stop the command`() async throws {
        defer { server.stop() }
        func begin(_ name: String) async throws -> (RawClient, pid_t) {
            let client = try RawClient(port: endpoint.port)
            let body = try JSONEncoder().encode(["jsonrpc": "2.0", "id": .string(name), "method": "tools/call", "params": ["name": "Bash", "arguments": ["command": .string("echo $$ >\(name); sleep 300")]]] as JSONValue)
            client.send(Data(head(length: body.count).utf8) + body)
            try await eventually("\(name) runs") { machine.pid(name) != nil }
            return (client, try #require(machine.pid(name)))
        }
        let (first, firstPID) = try await begin("hangup")
        let (second, secondPID) = try await begin("cancel")
        let (third, thirdPID) = try await begin("session")
        first.close()
        try await eventually("the first is gone") { kill(firstPID, 0) != 0 }
        #expect(kill(secondPID, 0) == 0)
        _ = try await post(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": "cancel"]], until: "\r\n\r\n")
        try await eventually("the second is gone") { kill(secondPID, 0) != 0 }
        #expect(try await second.receive(until: "\r\n0\r\n\r\n").contains("Stopped."))
        #expect(kill(thirdPID, 0) == 0)
        server.stop()
        try await eventually("the third is gone") { kill(thirdPID, 0) != 0 }
        _ = try await third.receive()
        try await eventually("nobody listens") {
            do {
                _ = try RawClient(port: endpoint.port)
                return false
            } catch { return true }
        }
    }

    @Test func `a long command reports its last line`() async throws {
        defer { server.stop() }
        let client = try RawClient(port: endpoint.port)
        var answer = try await post(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [
            "name": "Bash", "arguments": ["command": .string("echo step one; \(untilGo)")], "_meta": ["progressToken": "t"],
        ]], on: client, until: "step one")
        answer += try await client.receive(until: "\n\n")
        #expect(answer.contains("step one") && answer.contains(#"notifications\/progress"#) && answer.contains(#""progressToken":"t""#))
        try machine.write("", to: "go")
    }

    @Test func `only tools that change nothing are marked and allowed as such`() {
        #expect(Set(RemoteTool.allCases.filter(\.isReadOnly)) == [.read, .glob, .grep, .list, .taskOutput])
        for tool in RemoteTool.allCases {
            let annotations = tool.definition(machine: "m", folder: "/f")["annotations"]
            #expect(annotations?["readOnlyHint"] == .bool(tool.isReadOnly))
            #expect(annotations?["destructiveHint"] == .bool(!tool.isReadOnly))
        }
    }
}
