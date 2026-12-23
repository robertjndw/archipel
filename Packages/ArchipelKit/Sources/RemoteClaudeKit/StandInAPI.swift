import ACPKit
import Foundation
import Synchronization

/// Takes the place of the API when a Claude is tried out. Answers with what it is told to, and keeps
/// what Claude sent.
final class StandInAPI: Sendable {
    private final class Log: Sendable { let state = Mutex<(bodies: [Data], answered: Int)>(([], 0)) }

    private let log: Log
    private let server: LoopbackServer

    /// `answer` gets the number of the request, from 0, and returns the content of the reply. Only for
    /// those that are part of the conversation: without tools, Claude wants something like a title.
    init(answer: @escaping @Sendable (Int) -> [JSONValue] = { _ in [["type": "text", "text": "ok"]] }) {
        let log = Log()
        self.log = log
        server = LoopbackServer(limits: .init(body: 32 << 20)) { _, _ in .known } handler: { head, body, _ in
            guard head.method == "POST", head.target.split(separator: "?").first == "/v1/messages" else { return HTTPReply(status: 404) }
            let request = try? JSONDecoder().decode(JSONValue.self, from: body)
            let hasTools = request?["tools"]?.arrayValue?.isEmpty == false
            let (id, number) = log.state.withLock { state in
                state.bodies.append(body)
                if hasTools { state.answered += 1 }
                return (state.bodies.count, state.answered - 1)
            }
            let content = hasTools ? answer(number) : [["type": "text", "text": "ok"]]
            return Self.reply(content, id: id, asStream: request?["stream"]?.boolValue == true)
        }
    }

    deinit { stop() }

    var requests: [Data] { log.state.withLock { $0.bodies } }
    func start() async throws -> UInt16 { try await server.start() }
    func stop() { server.stop() }

    private static func reply(_ content: [JSONValue], id: Int, asStream: Bool) -> HTTPReply {
        let stop: JSONValue = content.contains { $0["type"] == "tool_use" } ? "tool_use" : "end_turn"
        func message(_ content: [JSONValue], _ stop: JSONValue) -> JSONValue {
            [
                "id": .string("msg_\(id)"), "type": "message", "role": "assistant", "model": "stand-in", "content": .array(content),
                "stop_reason": stop, "stop_sequence": nil, "usage": ["input_tokens": 1, "output_tokens": 1],
            ]
        }
        guard asStream else { return .json((try? JSONEncoder().encode(message(content, stop))) ?? Data()) }

        var events: [(String, JSONValue)] = [("message_start", ["message": message([], nil)])]
        for (index, block) in content.enumerated() {
            let index = JSONValue.number(Double(index))
            var empty = block.objectValue ?? [:]
            let delta: JSONValue
            if let input = block["input"] {
                empty["input"] = [:]
                let text = (try? JSONEncoder().encode(input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                delta = ["type": "input_json_delta", "partial_json": .string(text)]
            } else {
                empty["text"] = ""
                delta = ["type": "text_delta", "text": block["text"] ?? ""]
            }
            events.append(("content_block_start", ["index": index, "content_block": .object(empty)]))
            events.append(("content_block_delta", ["index": index, "delta": delta]))
            events.append(("content_block_stop", ["index": index]))
        }
        events.append(("message_delta", ["delta": ["stop_reason": stop, "stop_sequence": nil], "usage": ["output_tokens": 1]]))
        events.append(("message_stop", [:]))
        var body = Data()
        for (name, value) in events {
            var object = value.objectValue ?? [:]
            object["type"] = .string(name)
            body += Data("event: \(name)\ndata: ".utf8) + ((try? JSONEncoder().encode(JSONValue.object(object))) ?? Data()) + Data("\n\n".utf8)
        }
        return HTTPReply(status: 200, headers: ["Content-Type": "text/event-stream"], body: body)
    }
}
