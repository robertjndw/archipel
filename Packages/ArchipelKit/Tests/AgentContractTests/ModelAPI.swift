import ACPKit
import Foundation
import Synchronization
import Testing
@testable import RemoteClaudeKit

/// Takes the place of the model's API: the first answer makes a call, and the one after its result
/// ends the turn.
final class ModelAPI: Sendable {
    static let lastWords = "All done."

    /// A tool the model asks the agent to run.
    struct Call: Sendable, CustomTestStringConvertible {
        var tool: String
        var input: JSONValue
        var testDescription: String { tool }
    }

    /// How a provider writes a call and a text.
    struct Format: Sendable {
        let path: String
        /// Whether the request already has the result of a call.
        let hasResult: @Sendable (JSONValue) -> Bool
        let call: @Sendable (_ tool: String, _ input: JSONValue) -> [(event: String?, data: JSONValue)]
        let text: @Sendable (String) -> [(event: String?, data: JSONValue)]
        var end = ""
    }

    private final class Requests: Sendable { let paths = Mutex<[String]>([]) }

    private let requests: Requests
    private let server: LoopbackServer

    /// `mayCall` is asked before the call goes out, and holds it back until it returns.
    init(_ format: Format, call: Call, mayCall: @escaping @Sendable () async -> Void) {
        let requests = Requests()
        self.requests = requests
        server = LoopbackServer(limits: .init(body: 32 << 20)) { _, _ in .known } handler: { head, body, _ in
            let path = String(head.target.split(separator: "?").first ?? "")
            let request = (try? JSONDecoder().decode(JSONValue.self, from: body)) ?? [:]
            requests.paths.withLock { $0.append("\(head.method) \(path)") }
            guard head.method == "POST", path == format.path else { return HTTPReply(status: 404) }
            // Without tools it wants something like a title.
            let isTurn = request["tools"]?.arrayValue?.isEmpty == false
            var pieces = format.text(Self.lastWords)
            if isTurn, !format.hasResult(request) {
                await mayCall()
                pieces = format.call(call.tool, call.input)
            }
            var text = ""
            for piece in pieces {
                if let event = piece.event { text += "event: \(event)\n" }
                text += "data: \(Self.text(piece.data))\n\n"
            }
            return HTTPReply(status: 200, headers: ["Content-Type": "text/event-stream"], body: Data((text + format.end).utf8))
        }
    }

    deinit { server.stop() }

    static func text(_ value: JSONValue) -> String { String(decoding: (try? JSONEncoder().encode(value)) ?? Data(), as: UTF8.self) }

    /// Every request so far, for the message of a failed test.
    var paths: [String] { requests.paths.withLock { $0 } }
    func start() async throws -> UInt16 { try await server.start() }
}

private func json(_ value: JSONValue) -> JSONValue { .string(ModelAPI.text(value)) }

extension ModelAPI.Format {
    /// Claude Code.
    static let anthropic = Self(
        path: "/v1/messages",
        hasResult: { $0["messages"]?.arrayValue?.contains { $0["content"]?.arrayValue?.contains { $0["type"] == "tool_result" } == true } == true },
        call: { tool, input in
            message(["type": "tool_use", "id": "toolu_1", "name": .string(tool), "input": [:]], delta: ["type": "input_json_delta", "partial_json": json(input)], stop: "tool_use")
        },
        text: { message(["type": "text", "text": ""], delta: ["type": "text_delta", "text": .string($0)], stop: "end_turn") }
    )

    private static func message(_ block: JSONValue, delta: JSONValue, stop: JSONValue) -> [(event: String?, data: JSONValue)] {
        let start: JSONValue = [
            "id": "msg_1", "type": "message", "role": "assistant", "model": "stand-in", "content": [], "stop_reason": nil, "stop_sequence": nil,
            "usage": ["input_tokens": 1, "output_tokens": 1],
        ]
        return [
            ("message_start", ["type": "message_start", "message": start]),
            ("content_block_start", ["type": "content_block_start", "index": 0, "content_block": block]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": delta]),
            ("content_block_stop", ["type": "content_block_stop", "index": 0]),
            ("message_delta", ["type": "message_delta", "delta": ["stop_reason": stop, "stop_sequence": nil], "usage": ["output_tokens": 1]]),
            ("message_stop", ["type": "message_stop"]),
        ]
    }

    /// Codex.
    static let responses = Self(
        path: "/v1/responses",
        hasResult: { $0["input"]?.arrayValue?.contains { $0["type"] == "function_call_output" } == true },
        call: { response(["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": .string($0), "arguments": json($1)]) },
        text: { response(["type": "message", "id": "msg_1", "role": "assistant", "content": [["type": "output_text", "text": .string($0)]]]) }
    )

    private static func response(_ item: JSONValue) -> [(event: String?, data: JSONValue)] {
        let usage: JSONValue = ["input_tokens": 1, "input_tokens_details": nil, "output_tokens": 1, "output_tokens_details": nil, "total_tokens": 2]
        return [
            ("response.created", ["type": "response.created", "response": ["id": "resp_1"]]),
            ("response.output_item.done", ["type": "response.output_item.done", "output_index": 0, "item": item]),
            ("response.completed", ["type": "response.completed", "response": ["id": "resp_1", "usage": usage]]),
        ]
    }

    /// OpenCode, with a provider that speaks like OpenAI's older API.
    static let chatCompletions = Self(
        path: "/v1/chat/completions",
        hasResult: { $0["messages"]?.arrayValue?.contains { $0["role"] == "tool" } == true },
        call: { tool, input in
            let call: JSONValue = ["index": 0, "id": "call_1", "type": "function", "function": ["name": .string(tool), "arguments": json(input)]]
            return [chunk(["role": "assistant", "tool_calls": [call]]), chunk([:], finish: "tool_calls")]
        },
        text: { [chunk(["role": "assistant", "content": .string($0)]), chunk([:], finish: "stop")] },
        end: "data: [DONE]\n\n"
    )

    private static func chunk(_ delta: JSONValue, finish: JSONValue = nil) -> (event: String?, data: JSONValue) {
        (nil, ["id": "c1", "object": "chat.completion.chunk", "created": 1, "model": "stand-in", "choices": [["index": 0, "delta": delta, "finish_reason": finish]]])
    }
}
