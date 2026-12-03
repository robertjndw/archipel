@testable import ACPKit
import Foundation
import Testing

/// Wire types and the validator.
struct ElicitationCodableTests {
    private func request(_ params: String) throws -> CreateElicitationRequest {
        let compact = params.replacingOccurrences(of: "\n", with: "")
        return try CreateElicitationRequest(line: Data(#"{"jsonrpc":"2.0","id":1,"method":"elicitation/create","params":\#(compact)}"#.utf8))
    }

    private func schema(_ properties: String, required: String = "[]") throws -> ElicitationSchema {
        let request = try request(#"{"sessionId":"s","mode":"form","message":"m","requestedSchema":{"type":"object","properties":\#(properties),"required":\#(required)}}"#)
        guard case let .form(schema) = request.mode else { throw UnexpectedMessage(description: "not a form") }
        return schema
    }

    @Test func everyPropertyKindIsRead() throws {
        let schema = try schema(#"""
        {"name":{"type":"string","title":"Name","description":"Yours","minLength":2,"maxLength":40,"pattern":"^[A-Z]","default":"Ann"},
         "mail":{"type":"string","format":"email"},
         "when":{"type":"string","format":"date-time"},
         "odd":{"type":"string","format":"phone"},
         "size":{"type":"string","enum":["s","m"],"enumNames":["Small","Medium"],"default":"m"},
         "plain":{"type":"string","enum":["x","y"]},
         "fruit":{"type":"string","oneOf":[{"const":"apple","title":"Apple","description":"Red"},{"const":"pear"},{"title":"No value"}]},
         "ratio":{"type":"number","minimum":0.5,"maximum":2,"default":1.5},
         "count":{"type":"integer","minimum":1,"maximum":9,"default":3},
         "ok":{"type":"boolean","default":true},
         "tags":{"type":"array","items":{"type":"string","enum":["a","b"]},"minItems":1,"maxItems":2,"default":["a"]},
         "picks":{"type":"array","items":{"anyOf":[{"const":"p","title":"P"}]}},
         "alt":{"type":"array","items":{"oneOf":[{"const":"q","title":"Q"}]}}}
        """#, required: #"["name","count"]"#)

        func kind(_ name: String) -> ElicitationField.Kind? { schema.field(named: name)?.kind }
        let name = try #require(schema.field(named: "name"))
        #expect(name.title == "Name" && name.description == "Yours" && name.isRequired)
        #expect(name.kind == .text(.init(minLength: 2, maxLength: 40, pattern: "^[A-Z]", defaultValue: "Ann")))
        #expect(kind("mail") == .text(.init(format: .email)))
        #expect(kind("when") == .text(.init(format: .dateTime)))
        #expect(kind("odd") == .text(.init(format: .unknown("phone"))))
        #expect(kind("size") == .singleChoice(.init(options: [.init(value: "s", title: "Small"), .init(value: "m", title: "Medium")], defaultValue: "m")))
        #expect(kind("plain") == .singleChoice(.init(options: [.init(value: "x", title: "x"), .init(value: "y", title: "y")])))
        #expect(kind("fruit") == .singleChoice(.init(options: [.init(value: "apple", title: "Apple", description: "Red"), .init(value: "pear", title: "pear")])))
        #expect(kind("ratio") == .number(.init(minimum: 0.5, maximum: 2, defaultValue: 1.5)))
        #expect(kind("count") == .integer(.init(minimum: 1, maximum: 9, defaultValue: 3)))
        #expect(kind("ok") == .boolean(default: true))
        #expect(kind("tags") == .multipleChoice(.init(options: [.init(value: "a", title: "a"), .init(value: "b", title: "b")], minItems: 1, maxItems: 2, defaultValue: ["a"])))
        #expect(kind("picks") == .multipleChoice(.init(options: [.init(value: "p", title: "P")])))
        #expect(kind("alt") == .multipleChoice(.init(options: [.init(value: "q", title: "Q")])))
        #expect(schema.field(named: "count")?.defaultValue == .integer(3))
        #expect(schema.isAnswerable)
    }

    @Test func unknownPropertyTypesStayUnknown() throws {
        let schema = try schema(#"""
        {"pic":{"type":"image"},"none":{"title":"No type"},"weird":"not an object",
         "arr":{"type":"array","items":{"type":"number","enum":[1]}},"bare":{"type":"array"}}
        """#)
        #expect(schema.field(named: "pic")?.kind == .unknown(type: "image"))
        #expect(schema.field(named: "none")?.kind == .unknown(type: ""))
        #expect(schema.field(named: "weird")?.kind == .unknown(type: ""))
        #expect(schema.field(named: "arr")?.kind == .unknown(type: "array"))
        #expect(schema.field(named: "bare")?.kind == .unknown(type: "array"))
        // Optional, so the rest of the form can still be answered.
        #expect(schema.isAnswerable)
        #expect(try !self.schema(#"{"pic":{"type":"image"}}"#, required: #"["pic"]"#).isAnswerable)
    }

    @Test func fieldsKeepTheOrderTheyWereWrittenIn() throws {
        let schema = try schema(#"{"zebra":{"type":"string"},"apple":{"type":"boolean"},"mango":{"type":"integer"}}"#, required: #"["mango"]"#)
        #expect(schema.fields.map(\.name) == ["zebra", "apple", "mango"])
    }

    @Test func withoutTheLineFieldsComeRequiredFirstThenByName() throws {
        let params: JSONValue = [
            "sessionId": "s", "mode": "form", "message": "m",
            "requestedSchema": ["properties": ["zebra": ["type": "string"], "apple": ["type": "boolean"], "mango": ["type": "integer"]], "required": ["mango"]],
        ]
        let request = try params.decode(as: CreateElicitationRequest.self)
        guard case let .form(schema) = request.mode else { Issue.record("not a form"); return }
        #expect(schema.fields.map(\.name) == ["mango", "apple", "zebra"])
    }

    @Test func scopesAndModes() throws {
        let url = try request(#"{"requestId":12,"mode":"url","elicitationId":"e1","url":"https://example.com/a?b=1","message":"Sign in"}"#)
        #expect(url.scope == .request(.int(12)))
        #expect(url.mode == .url(elicitationId: "e1", url: "https://example.com/a?b=1"))
        #expect(url.message == "Sign in")

        let tool = try request(#"{"sessionId":"s","toolCallId":"t","mode":"form","message":"m","requestedSchema":{}}"#)
        #expect(tool.scope == .session(sessionId: "s", toolCallId: "t"))
        #expect(tool.mode == .form(ElicitationSchema(fields: [])))

        let future = try request(#"{"sessionId":"s","mode":"_vendor_wizard","message":"m","steps":[1]}"#)
        #expect(future.mode == .unknown("_vendor_wizard"))
        #expect(future.raw["steps"] == [1])
    }

    @Test func requestsWithoutWhatTheyNeedDoNotDecode() {
        #expect(throws: (any Error).self) { try request(#"{"sessionId":"s","message":"m","requestedSchema":{}}"#) }
        #expect(throws: (any Error).self) { try request(#"{"mode":"form","message":"m","requestedSchema":{}}"#) }
        #expect(throws: (any Error).self) { try request(#"{"sessionId":"s","mode":"form","requestedSchema":{}}"#) }
        #expect(throws: (any Error).self) { try request(#"{"sessionId":"s","mode":"form","message":"m"}"#) }
        #expect(throws: (any Error).self) { try request(#"{"sessionId":"s","mode":"url","message":"m","url":"https://a.b"}"#) }
    }

    @Test func responsesEncodeTheWireShape() throws {
        #expect(try JSONValue(encoding: ElicitationResponse.accept(content: ["a": .string("x"), "n": .integer(3), "r": .number(1.5), "b": .bool(false), "l": .strings(["p", "q"])]))
            == ["action": "accept", "content": ["a": "x", "n": 3, "r": 1.5, "b": false, "l": ["p", "q"]]])
        #expect(try JSONValue(encoding: ElicitationResponse.accept(content: nil)) == ["action": "accept"])
        #expect(try JSONValue(encoding: ElicitationResponse.decline) == ["action": "decline"])
        #expect(try JSONValue(encoding: ElicitationResponse.cancel) == ["action": "cancel"])
        #expect(try decode(ElicitationResponse.self, #"{"action":"accept","content":{"a":"x"}}"#) == .accept(content: ["a": .string("x")]))
        #expect(try decode(ElicitationResponse.self, #"{"action":"_later"}"#) == .cancel)
    }

    // MARK: Validation

    private let form = ElicitationSchema(fields: [
        ElicitationField(name: "name", isRequired: true, kind: .text(.init(minLength: 2, maxLength: 5, pattern: "^[A-Z]"))),
        ElicitationField(name: "mail", kind: .text(.init(format: .email))),
        ElicitationField(name: "site", kind: .text(.init(format: .uri))),
        ElicitationField(name: "day", kind: .text(.init(format: .date))),
        ElicitationField(name: "at", kind: .text(.init(format: .dateTime))),
        ElicitationField(name: "size", kind: .singleChoice(.init(options: [.init(value: "s", title: "Small")]))),
        ElicitationField(name: "ratio", kind: .number(.init(minimum: 0, maximum: 1))),
        ElicitationField(name: "count", kind: .integer(.init(minimum: 1, maximum: 3))),
        ElicitationField(name: "ok", kind: .boolean(default: nil)),
        ElicitationField(name: "tags", kind: .multipleChoice(.init(options: [.init(value: "a", title: "A"), .init(value: "b", title: "B"), .init(value: "c", title: "C")], minItems: 2, maxItems: 2))),
        ElicitationField(name: "pic", kind: .unknown(type: "image")),
    ])

    @Test func validValuesHaveNoProblems() {
        let values: [String: ElicitationValue] = [
            "name": .string("Ann"), "mail": .string("a@b.co"), "site": .string("https://x.y/z"), "day": .string("2024-02-29"),
            "at": .string("2026-12-03T10:00:00Z"), "size": .string("s"), "ratio": .integer(1), "count": .number(2),
            "ok": .bool(true), "tags": .strings(["a", "c"]), "stray": .string("ignored"),
        ]
        #expect(form.problems(in: values) == [:])
        #expect(form.problems(in: ["name": .string("Bo"), "at": .string("2026-12-03T10:00:00.250+01:00")]) == [:])
        #expect(form.content(for: values) == [
            "name": .string("Ann"), "mail": .string("a@b.co"), "site": .string("https://x.y/z"), "day": .string("2024-02-29"),
            "at": .string("2026-12-03T10:00:00Z"), "size": .string("s"), "ratio": .number(1), "count": .integer(2),
            "ok": .bool(true), "tags": .strings(["a", "c"]),
        ])
    }

    @Test func eachRuleHasItsProblem() {
        let cases: [(String, ElicitationValue?, ElicitationProblem)] = [
            ("name", nil, .required),
            ("name", .string(""), .required),
            ("name", .integer(1), .wrongType),
            ("name", .string("A"), .tooShort(minimum: 2)),
            ("name", .string("Abcdef"), .tooLong(maximum: 5)),
            ("name", .string("abc"), .patternMismatch(pattern: "^[A-Z]")),
            ("mail", .string("not mail"), .invalidFormat(.email)),
            ("site", .string("no scheme"), .invalidFormat(.uri)),
            ("day", .string("2023-02-29"), .invalidFormat(.date)),
            ("day", .string("2023-2-1"), .invalidFormat(.date)),
            ("at", .string("tomorrow"), .invalidFormat(.dateTime)),
            ("size", .string("xl"), .notAnOption("xl")),
            ("ratio", .number(-0.5), .belowMinimum(0)),
            ("ratio", .number(1.5), .aboveMaximum(1)),
            ("ratio", .string("1"), .wrongType),
            ("count", .number(1.5), .notAnInteger),
            ("count", .integer(0), .belowMinimum(1)),
            ("count", .integer(4), .aboveMaximum(3)),
            ("ok", .string("yes"), .wrongType),
            ("tags", .strings(["a"]), .tooFewItems(minimum: 2)),
            ("tags", .strings(["a", "b", "c"]), .tooManyItems(maximum: 2)),
            ("tags", .strings(["a", "z"]), .notAnOption("z")),
            ("pic", .string("x"), .unsupported),
        ]
        for (name, value, problem) in cases {
            var values: [String: ElicitationValue] = ["name": .string("Ann")]
            values[name] = value
            #expect(form.problems(in: values) == [name: problem], "\(name) = \(String(describing: value))")
        }
    }

    @Test func lengthsCountUnicodeScalars() {
        let field = ElicitationField(name: "f", kind: .text(.init(maxLength: 2)))
        #expect(field.problem(with: .string("é")) == nil)
        #expect(field.problem(with: .string("abc")) == .tooLong(maximum: 2))
    }

    @Test func aPatternThatDoesNotCompileChecksNothing() {
        let field = ElicitationField(name: "f", kind: .text(.init(pattern: "([")))
        #expect(field.problem(with: .string("anything")) == nil)
    }

    @Test func aRequiredUnknownFieldCannotBeAnswered() {
        let schema = ElicitationSchema(fields: [ElicitationField(name: "pic", isRequired: true, kind: .unknown(type: "image"))])
        #expect(!schema.isAnswerable)
        #expect(schema.problems(in: [:]) == ["pic": .unsupported])
    }
}

/// `elicitation/create` and `elicitation/complete` over a connection.
@Suite(.timeLimit(.minutes(1)))
struct ElicitationClientTests {
    private static let info = Implementation(name: "archipel", version: "1")

    /// A client that advertised `features`.
    private func initialized(_ features: ClientFeatures) async throws -> (ACPClient, FakeAgent, AsyncStream<JSONRPCMessage>.Iterator) {
        let (client, agent) = makeClient()
        var inbox = agent.inbox.makeAsyncIterator()
        async let response = client.initialize(clientInfo: Self.info, features: features)
        let (id, _) = try await inbox.request("initialize")
        try agent.respond(to: id, result: ["protocolVersion": 1])
        _ = try await response
        return (client, agent, inbox)
    }

    private static let form = #"{"jsonrpc":"2.0","id":7,"method":"elicitation/create","params":{"sessionId":"s1","toolCallId":"t1","mode":"form","message":"Pick","requestedSchema":{"type":"object","properties":{"b":{"type":"boolean"},"a":{"type":"string"}},"required":["a"]}}}"#
    private static let link = #"{"jsonrpc":"2.0","id":8,"method":"elicitation/create","params":{"sessionId":"s1","mode":"url","elicitationId":"e1","url":"https://example.com/auth","message":"Sign in"}}"#

    @Test func aFormIsSurfacedAndAnswered() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationForm])
        var replies = inbox
        var events = client.events.makeAsyncIterator()
        try agent.send(Self.form)
        guard case let .elicitationRequest(id, request) = await events.next() else { Issue.record("expected an elicitation"); return }
        #expect(id == .int(7))
        #expect(request.scope == .session(sessionId: "s1", toolCallId: "t1"))
        guard case let .form(schema) = request.mode else { Issue.record("expected a form"); return }
        #expect(schema.fields.map(\.name) == ["b", "a"])
        #expect(await client.connection.openAgentRequests == [OpenAgentRequest(id: .int(7), kind: .elicitation, sessionId: "s1")])

        #expect(await client.respond(toElicitation: id, with: .accept(content: ["a": .string("x"), "b": .bool(true)])))
        let response = try await replies.response()
        #expect(response.id == .int(7))
        #expect(response.result == .success(["action": "accept", "content": ["a": "x", "b": true]]))
        #expect(await !client.respond(toElicitation: id, with: .decline))
        await client.shutdown()
    }

    @Test func withoutTheCapabilityTheMethodIsNotFound() async throws {
        let (client, agent, inbox) = try await initialized([])
        var replies = inbox
        try agent.send(Self.form)
        let response = try await replies.response()
        #expect(response.id == .int(7))
        #expect(response.result.failure?.code == JSONRPCError.methodNotFound)
        await client.shutdown()
    }

    @Test func aModeThatWasNotAdvertisedIsInvalid() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationForm])
        var replies = inbox
        try agent.send(Self.link)
        let response = try await replies.response()
        #expect(response.id == .int(8))
        #expect(response.result.failure?.code == JSONRPCError.invalidParams)
        #expect(await client.connection.openAgentRequests.isEmpty)
        await client.shutdown()
    }

    @Test func malformedParamsAndUnknownModesAreInvalid() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationForm, .elicitationURL])
        var replies = inbox
        try agent.send(#"{"jsonrpc":"2.0","id":1,"method":"elicitation/create","params":{"sessionId":"s1","mode":"form","message":"no schema"}}"#)
        try agent.send(#"{"jsonrpc":"2.0","id":2,"method":"elicitation/create","params":{"sessionId":"s1","mode":"_wizard","message":"m"}}"#)
        try agent.send(#"{"jsonrpc":"2.0","id":3,"method":"elicitation/create","params":{"mode":"form","message":"no scope","requestedSchema":{}}}"#)
        for expected in [1, 2, 3] {
            let response = try await replies.response()
            #expect(response.id == .int(expected))
            #expect(response.result.failure?.code == JSONRPCError.invalidParams)
        }
        #expect(await client.connection.openAgentRequests.isEmpty)
        await client.shutdown()
    }

    @Test func cancellingASessionAnswersItsElicitations() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationForm, .elicitationURL])
        var replies = inbox
        var events = client.events.makeAsyncIterator()
        try agent.send(Self.form)
        try agent.send(#"{"jsonrpc":"2.0","id":9,"method":"elicitation/create","params":{"sessionId":"other","mode":"form","message":"m","requestedSchema":{}}}"#)
        try agent.send(Self.link)
        for _ in 0..<3 {
            guard case .elicitationRequest = await events.next() else { Issue.record("expected an elicitation"); return }
        }

        await client.cancel(sessionId: "s1")
        #expect(try await replies.notification(ACPMethod.sessionCancel) == ["sessionId": "s1"])
        for expected in [7, 8] {
            let response = try await replies.response()
            #expect(response.id == .int(expected))
            #expect(response.result == .success(["action": "cancel"]))
        }
        #expect(await client.connection.openAgentRequests == [OpenAgentRequest(id: .int(9), kind: .elicitation, sessionId: "other")])
        #expect(await client.answerAsCancelled(.int(9)))
        #expect(try await replies.response().result == .success(["action": "cancel"]))
        await client.shutdown()
    }

    @Test func theAgentCanWithdrawAnElicitation() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationForm])
        var replies = inbox
        var events = client.events.makeAsyncIterator()
        try agent.send(Self.form)
        guard case .elicitationRequest = await events.next() else { Issue.record("expected an elicitation"); return }
        try agent.send(#"{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":7}}"#)
        #expect(await events.next() == .elicitationWithdrawn(id: .int(7)))
        let response = try await replies.response()
        #expect(response.id == .int(7))
        #expect(response.result == .success(["action": "cancel"]))
        #expect(await !client.respond(toElicitation: .int(7), with: .decline))
        await client.shutdown()
    }

    @Test func aRequestScopedElicitationEndsWithItsRequest() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationURL])
        var replies = inbox
        var events = client.events.makeAsyncIterator()
        let started = Task { try await client.newSession(cwd: "/repo") }
        let (newID, _) = try await replies.request(ACPMethod.sessionNew)
        let scope = try jsonString(newID)
        try agent.send(#"{"jsonrpc":"2.0","id":"q","method":"elicitation/create","params":{"requestId":\#(scope),"mode":"url","elicitationId":"e","url":"https://example.com","message":"Connect"}}"#)
        guard case let .elicitationRequest(id, request) = await events.next() else { Issue.record("expected an elicitation"); return }
        #expect(id == .string("q"))
        #expect(request.scope == .request(newID))
        #expect(await client.connection.openAgentRequests == [OpenAgentRequest(id: .string("q"), kind: .elicitation, sessionId: nil)])

        try agent.respond(to: newID, result: ["sessionId": "s-new"])
        #expect(await events.next() == .elicitationWithdrawn(id: .string("q")))
        let response = try await replies.response()
        #expect(response.id == .string("q"))
        #expect(response.result == .success(["action": "cancel"]))
        #expect(try await started.value.sessionId == "s-new")
        #expect(await client.connection.openAgentRequests.isEmpty)
        await client.shutdown()
    }

    @Test func anElicitationTiedToNoOpenRequestIsCancelledAtOnce() async throws {
        let (client, agent, inbox) = try await initialized([.elicitationForm])
        var replies = inbox
        try agent.send(#"{"jsonrpc":"2.0","id":4,"method":"elicitation/create","params":{"requestId":999,"mode":"form","message":"m","requestedSchema":{}}}"#)
        let response = try await replies.response()
        #expect(response.id == .int(4))
        #expect(response.result == .success(["action": "cancel"]))
        await client.shutdown()
    }

    @Test func completionIsSurfaced() async throws {
        let (client, agent, _) = try await initialized([.elicitationURL])
        var events = client.events.makeAsyncIterator()
        try agent.send(#"{"jsonrpc":"2.0","method":"elicitation/complete","params":{"elicitationId":"e1"}}"#)
        try agent.send(#"{"jsonrpc":"2.0","method":"elicitation/complete","params":{}}"#)
        try agent.update("s1", UpdateSamples.mode)
        #expect(await events.next() == .elicitationCompleted(elicitationId: "e1"))
        #expect(await events.next()?.update == .currentMode(modeId: "plan"))
        await client.shutdown()
    }
}

extension Result {
    var failure: Failure? {
        if case let .failure(error) = self { error } else { nil }
    }
}
