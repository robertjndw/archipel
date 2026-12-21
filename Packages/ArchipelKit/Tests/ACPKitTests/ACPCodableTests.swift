@testable import ACPKit
import Foundation
import Testing

struct SessionUpdateDecodingTests {
    private func update(_ json: String) throws -> SessionUpdate {
        try decode(SessionUpdate.self, json)
    }

    @Test func messageChunks() throws {
        #expect(try update(UpdateSamples.userChunk) == .userMessageChunk(ContentChunk(content: .text("Fix the bug"))))
        #expect(try update(UpdateSamples.agentChunk) == .agentMessageChunk(ContentChunk(content: .text("Looking at "), messageId: "msg_1", meta: ["x": 1])))
        #expect(try update(UpdateSamples.thoughtChunk) == .agentThoughtChunk(ContentChunk(content: .text("The user wants"))))
    }

    @Test func toolCall() throws {
        let expected = ToolCall(
            toolCallId: "toolu_01",
            title: "Read src/main.swift",
            kind: .read,
            status: .pending,
            content: [.content(.text("reading"))],
            locations: [ToolCallLocation(path: "/repo/src/main.swift", line: 12)],
            rawInput: ["file_path": "/repo/src/main.swift", "limit": 40]
        )
        #expect(try update(UpdateSamples.toolCall) == .toolCall(expected))
    }

    @Test func toolCallUpdateKeepsOnlyWhatIsPresent() throws {
        let expected = ToolCallUpdate(
            toolCallId: "toolu_01",
            status: .completed,
            content: [.diff(path: "/repo/a.swift", oldText: "let a = 1", newText: "let a = 2"), .terminal(terminalId: "term-1")],
            rawOutput: ["ok": true]
        )
        #expect(try update(UpdateSamples.toolCallUpdate) == .toolCallUpdate(expected))
    }

    @Test func toolCallDefaults() throws {
        let decoded = try update(#"{"sessionUpdate":"tool_call","toolCallId":"t"}"#)
        #expect(decoded == .toolCall(ToolCall(toolCallId: "t", title: "", kind: .other, status: .pending)))
    }

    @Test func unknownToolKindAndStatus() throws {
        let decoded = try update(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"x","kind":"teleport","status":"warming_up"}"#)
        guard case let .toolCall(call) = decoded else { Issue.record("not a tool call"); return }
        #expect(call.kind == .other)
        #expect(call.status == .inProgress)

        let mistyped = try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t","kind":7,"status":null,"content":null,"locations":"nope"}"#)
        // The places it names could not be read, and it says so: they are not known to be none.
        var expected = ToolCallUpdate(toolCallId: "t", kind: .other)
        expected.hasUnreadableLocations = true
        #expect(mistyped == .toolCallUpdate(expected))
    }

    @Test func badContentElementsAreDropped() throws {
        let decoded = try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t","content":[{"type":"diff"},{"type":"content","content":{"type":"text","text":"ok"}},{"type":"hologram","x":1}]}"#)
        #expect(decoded == .toolCallUpdate(ToolCallUpdate(
            toolCallId: "t",
            content: [.content(.text("ok")), .unknown(["type": "hologram", "x": 1])]
        )))
    }

    @Test func plan() throws {
        #expect(try update(UpdateSamples.plan) == .plan([
            PlanEntry(content: "Read the code", priority: .high, status: .completed),
            PlanEntry(content: "Write the fix", priority: .medium, status: .inProgress),
            PlanEntry(content: "Run tests", priority: .low, status: .pending),
        ]))
        #expect(try update(#"{"sessionUpdate":"plan","entries":[{"content":"x","priority":"urgent","status":"blocked"}]}"#)
            == .plan([PlanEntry(content: "x", priority: .medium, status: .pending)]))
    }

    @Test func availableCommands() throws {
        #expect(try update(UpdateSamples.commands) == .availableCommands([
            AvailableCommand(name: "compact", description: "Compact the conversation"),
            AvailableCommand(name: "review", description: "Review changes", inputHint: "branch or path"),
        ]))
    }

    @Test func modeConfigInfoAndUsage() throws {
        #expect(try update(UpdateSamples.mode) == .currentMode(modeId: "plan"))
        #expect(try update(UpdateSamples.configOptions) == .configOptions([
            SessionConfigOption(
                id: "model",
                name: "Model",
                category: .model,
                type: .select,
                currentValue: "sonnet",
                options: .flat([ConfigOptionValue(value: "sonnet", name: "Sonnet"), ConfigOptionValue(value: "opus", name: "Opus", description: "Smartest")])
            ),
        ]))
        #expect(try update(UpdateSamples.sessionInfo) == .sessionInfo(SessionInfoUpdate(title: "Fix login bug", updatedAt: "2026-11-24T10:00:00Z")))
        #expect(try update(UpdateSamples.usage) == .usage(UsageUpdate(used: 53000, size: 200_000, cost: .init(amount: 0.42, currency: "USD"))))
    }

    @Test func unknownVariantIsKeptRaw() throws {
        let decoded = try update(UpdateSamples.unknown)
        #expect(decoded == .unknown(kind: "weather_report", raw: [
            "sessionUpdate": "weather_report", "phase": "started", "detail": ["tokens": 120_000],
        ]))
        #expect(decoded.kind == "weather_report")
        #expect(try self.update(jsonString(decoded)) == decoded)
    }

    @Test func everyVariantRoundTrips() throws {
        let samples = [
            UpdateSamples.userChunk, UpdateSamples.agentChunk, UpdateSamples.thoughtChunk, UpdateSamples.toolCall,
            UpdateSamples.toolCallUpdate, UpdateSamples.plan, UpdateSamples.commands, UpdateSamples.mode,
            UpdateSamples.configOptions, UpdateSamples.sessionInfo, UpdateSamples.usage, UpdateSamples.unknown,
            UpdateSamples.notice, UpdateSamples.compaction, UpdateSamples.compactionChunk, UpdateSamples.planItems,
            UpdateSamples.planMarkdown, UpdateSamples.planRemoved, UpdateSamples.subagent, UpdateSamples.sessionMessage,
            UpdateSamples.sessionMessageChunk,
            #"{"sessionUpdate":"subagent_update","sessionId":"c","title":null,"capabilities":null,"state":{"state":"idle","stopReason":"error","error":{"code":-32000,"message":"Auth"}}}"#,
            #"{"sessionUpdate":"subagent_update","sessionId":"c","state":{"state":"_paused","since":3}}"#,
            #"{"sessionUpdate":"session_message","messageId":"m","content":null,"recipientMessageId":null}"#,
            #"{"sessionUpdate":"plan_update","plan":{"type":"diagram","planId":"p3","nodes":[]}}"#,
            #"{"sessionUpdate":"compaction_update","compactionId":"c2","status":"in_progress"}"#,
            #"{"sessionUpdate":"compaction_update","compactionId":"c2","status":"failed","summary":null,"error":"Too long"}"#,
            #"{"sessionUpdate":"tool_call","toolCallId":"t","title":"Agent","name":"Agent","content":[{"type":"session","sessionId":"child-1"}]}"#,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"t","name":"Bash"}"#,
        ]
        for sample in samples {
            let decoded = try update(sample)
            let encoded = try jsonString(decoded)
            #expect(!encoded.contains("\n"))
            #expect(try update(encoded) == decoded, "\(sample)")
        }
    }

    @Test func notice() throws {
        #expect(try update(UpdateSamples.notice) == .notice(Notice(
            severity: .warning, title: "Rate limit soon", description: "80% of the hourly limit used", meta: ["x": 1]
        )))
        // The severity is open: a new one is kept, and a missing or mistyped one is only a hint lost.
        #expect(try update(#"{"sessionUpdate":"notice","severity":"_vendor_alert","title":"Hi"}"#)
            == .notice(Notice(severity: .unknown("_vendor_alert"), title: "Hi")))
        #expect(try update(#"{"sessionUpdate":"notice","severity":7,"title":"Hi","description":false}"#)
            == .notice(Notice(severity: .info, title: "Hi")))
        #expect(throws: (any Error).self) { try self.update(#"{"sessionUpdate":"notice","severity":"info"}"#) }
    }

    @Test func compactionPatchesKeepAbsentApartFromNull() throws {
        #expect(try update(UpdateSamples.compaction) == .compaction(CompactionUpdate(
            compactionId: "c1", status: .completed, summary: .set([.text("Kept the plan")]), error: .clear
        )))
        #expect(try update(#"{"sessionUpdate":"compaction_update","compactionId":"c1","status":"in_progress"}"#)
            == .compaction(CompactionUpdate(compactionId: "c1", status: .inProgress)))
        // A bad block is dropped and the rest kept; a summary or error of the wrong shape leaves
        // the stored one alone.
        #expect(try update(#"{"sessionUpdate":"compaction_update","compactionId":"c1","status":"paused","summary":[{"type":"text"},{"type":"text","text":"ok"}],"error":5}"#)
            == .compaction(CompactionUpdate(compactionId: "c1", status: .unknown("paused"), summary: .set([.text("ok")]))))
        #expect(try update(#"{"sessionUpdate":"compaction_update","compactionId":"c1","status":"failed","summary":"nope"}"#)
            == .compaction(CompactionUpdate(compactionId: "c1", status: .failed)))
        #expect(try update(UpdateSamples.compactionChunk) == .compactionSummaryChunk(CompactionSummaryChunk(compactionId: "c1", content: .text("Kept "))))
    }

    @Test func plansById() throws {
        #expect(try update(UpdateSamples.planItems) == .planUpdate(.items(
            planId: "p1", entries: [PlanEntry(content: "Read the code", priority: .high, status: .completed)]
        )))
        #expect(try update(UpdateSamples.planMarkdown) == .planUpdate(.markdown(planId: "p2", content: "# Plan\n- one", path: "/repo/PLAN.md")))
        #expect(try update(#"{"sessionUpdate":"plan_update","plan":{"type":"markdown","planId":"p2","content":"x","path":7}}"#)
            == .planUpdate(.markdown(planId: "p2", content: "x", path: nil)))
        #expect(try update(UpdateSamples.planRemoved) == .planRemoved(planId: "p1"))

        let unknown = try update(#"{"sessionUpdate":"plan_update","plan":{"type":"diagram","planId":"p3","nodes":[]}}"#)
        #expect(unknown == .planUpdate(.unknown(["type": "diagram", "planId": "p3", "nodes": []])))
        guard case let .planUpdate(content) = unknown else { return }
        #expect(content.planId == "p3")
    }

    @Test func toolNameAndSessionContent() throws {
        let call = try update(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"Agent","name":"Task","content":[{"type":"session","sessionId":"child-1"},{"type":"session"}]}"#)
        guard case let .toolCall(call) = call else { Issue.record("not a tool call"); return }
        #expect(call.toolName == "Task")
        #expect(call.startsSubagent)
        #expect(call.content == [.session(sessionId: "child-1")])

        // The protocol's name wins over Claude's own.
        let both = try update(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"x","name":"Read","_meta":{"claudeCode":{"toolName":"Other"}}}"#)
        guard case let .toolCall(both) = both else { return }
        #expect(both.toolName == "Read")

        // A null name changes nothing.
        var merged = ToolCall(toolCallId: "t", title: "x")
        merged.toolName = "Bash"
        guard case let .toolCallUpdate(change) = try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t","name":null}"#) else { return }
        merged.merge(change)
        #expect(merged.toolName == "Bash")
        guard case let .toolCallUpdate(rename) = try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t","name":"Agent"}"#) else { return }
        #expect(rename == ToolCallUpdate(toolCallId: "t", toolName: "Agent"))
        merged.merge(rename)
        #expect(merged.toolName == "Agent")
    }

    @Test func speedCategory() throws {
        #expect(try decode(ConfigOptionCategory.self, #""speed""#) == .speed)
        #expect(try jsonString(ConfigOptionCategory.speed) == #""speed""#)
    }

    @Test func notificationEnvelope() throws {
        let json = #"{"sessionId":"s1","update":\#(UpdateSamples.mode),"_meta":{"trace":"x"}}"#
        #expect(try decode(SessionNotification.self, json) == SessionNotification(sessionId: "s1", update: .currentMode(modeId: "plan")))
    }
}

struct ContentBlockTests {
    @Test func everyKind() throws {
        #expect(try decode(ContentBlock.self, #"{"type":"text","text":"hi","annotations":{"priority":1}}"#) == .text("hi"))
        #expect(try decode(ContentBlock.self, #"{"type":"image","data":"AAAA","mimeType":"image/png","uri":"file:///a.png"}"#)
            == .image(data: "AAAA", mimeType: "image/png", uri: "file:///a.png"))
        #expect(try decode(ContentBlock.self, #"{"type":"audio","data":"BBBB","mimeType":"audio/wav"}"#) == .audio(data: "BBBB", mimeType: "audio/wav"))
        #expect(try decode(ContentBlock.self, #"{"type":"resource_link","uri":"file:///repo/a.swift","name":"a.swift","mimeType":"text/x-swift","size":120}"#)
            == .resourceLink(ResourceLink(uri: "file:///repo/a.swift", name: "a.swift", mimeType: "text/x-swift", size: 120)))
        #expect(try decode(ContentBlock.self, #"{"type":"resource","resource":{"uri":"file:///a.txt","text":"body","mimeType":"text/plain"}}"#)
            == .resource(EmbeddedResource(uri: "file:///a.txt", mimeType: "text/plain", contents: .text("body"))))
        #expect(try decode(ContentBlock.self, #"{"type":"resource","resource":{"uri":"file:///a.bin","blob":"AAEC"}}"#)
            == .resource(EmbeddedResource(uri: "file:///a.bin", contents: .blob("AAEC"))))
        #expect(try decode(ContentBlock.self, #"{"type":"video","url":"x"}"#) == .unknown(["type": "video", "url": "x"]))
    }

    @Test func encodesTheWireShape() throws {
        let link = ContentBlock.resourceLink(ResourceLink(uri: "file:///repo/a.swift", name: "a.swift"))
        #expect(try decode(JSONValue.self, jsonString(link)) == ["type": "resource_link", "uri": "file:///repo/a.swift", "name": "a.swift"])
        let blocks: [ContentBlock] = [
            .text("x"), link, .image(data: "AA", mimeType: "image/png"), .audio(data: "BB", mimeType: "audio/wav"),
            .resource(EmbeddedResource(uri: "u", contents: .text("t"))), .unknown(["type": "new"]),
        ]
        for block in blocks {
            #expect(try decode(ContentBlock.self, jsonString(block)) == block)
        }
    }
}

struct MessageDecodingTests {
    @Test func initializeResponseWithMarkersAsBoolsAndObjects() throws {
        let json = #"""
        {"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"audio":false,"embeddedContext":{}},
        "mcpCapabilities":{"http":{},"sse":null},"sessionCapabilities":{"resume":{},"close":{"_meta":{}},"list":false},"auth":{"logout":{}},"future":{"x":1}},
        "agentInfo":{"name":"claude-agent-acp","title":"Claude Code","version":"0.110.0"},
        "authMethods":[{"id":"claude-login","name":"Log in with Claude","description":"Opens a browser"},
        {"id":"terminal-login","name":"Log in in a terminal","type":"terminal","args":["--login"],"env":{"FORCE":"1"}},
        {"id":"pairs","name":"Pairs","type":"terminal","env":[{"name":"A","value":"b"}]},
        {"id":"novel","name":"New kind","type":"webauthn"},{"name":"missing id"}]}
        """#
        let response = try decode(InitializeResponse.self, json)
        #expect(response.protocolVersion == 1)
        let capabilities = response.agentCapabilities
        #expect(capabilities.loadSession)
        #expect(capabilities.promptCapabilities == .init(image: true, audio: false, embeddedContext: true))
        #expect(capabilities.mcpCapabilities == .init(http: true, sse: false))
        #expect(capabilities.sessionCapabilities == .init(list: false, resume: true, close: true, delete: false))
        #expect(capabilities.auth.logout)
        #expect(response.agentInfo == Implementation(name: "claude-agent-acp", title: "Claude Code", version: "0.110.0"))
        #expect(response.authMethods == [
            AuthMethod(id: "claude-login", name: "Log in with Claude", description: "Opens a browser"),
            AuthMethod(id: "terminal-login", name: "Log in in a terminal", type: .terminal, args: ["--login"], env: ["FORCE": "1"]),
            AuthMethod(id: "pairs", name: "Pairs", type: .terminal, env: ["A": "b"]),
            AuthMethod(id: "novel", name: "New kind", type: .unknown("webauthn")),
        ])
    }

    @Test func minimalInitializeResponse() throws {
        let response = try decode(InitializeResponse.self, #"{"protocolVersion":1}"#)
        #expect(response == InitializeResponse(protocolVersion: 1))
    }

    @Test func initializeRequestShape() throws {
        let request = InitializeRequest(
            protocolVersion: 1,
            clientCapabilities: ClientCapabilities(auth: .init(terminal: true)),
            clientInfo: Implementation(name: "archipel", version: "1.0")
        )
        #expect(try decode(JSONValue.self, jsonString(request)) == [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false, "auth": ["terminal": true]],
            "clientInfo": ["name": "archipel", "version": "1.0"],
        ])
    }

    @Test func capabilityMarkersAreSentOnlyWhenOn() throws {
        let base: JSONValue = ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false, "auth": ["terminal": true]]
        func encoded(_ capabilities: ClientCapabilities) throws -> JSONValue {
            try decode(JSONValue.self, jsonString(capabilities))
        }
        // All off: no new key at all, not even an empty `session` or `elicitation`.
        #expect(try encoded(ClientCapabilities(auth: .init(terminal: true))) == base)

        let some = ClientCapabilities(
            auth: .init(terminal: true),
            session: .init(booleanConfigOptions: true),
            plan: true,
            elicitation: .init(url: true),
            meta: ["terminal_output": true]
        )
        #expect(try encoded(some) == [
            "fs": ["readTextFile": false, "writeTextFile": false], "terminal": false, "auth": ["terminal": true],
            "session": ["configOptions": ["boolean": [:]]],
            "plan": [:],
            "elicitation": ["url": [:]],
            "_meta": ["terminal_output": true],
        ])

        let all = ClientCapabilities(
            auth: .init(terminal: true),
            session: .init(compaction: true, notices: true, booleanConfigOptions: true, promptSuggestions: true),
            subagents: true, plan: true,
            elicitation: .init(form: true, url: true)
        )
        #expect(try encoded(all) == [
            "fs": ["readTextFile": false, "writeTextFile": false], "terminal": false, "auth": ["terminal": true],
            "session": ["compaction": [:], "notices": [:], "configOptions": ["boolean": [:]], "promptSuggestions": [:]],
            "subagents": [:], "plan": [:],
            "elicitation": ["form": [:], "url": [:]],
        ])
        #expect(try decode(ClientCapabilities.self, jsonString(all)) == all)
        #expect(try decode(ClientCapabilities.self, jsonString(some)) == some)
    }

    @Test func clientCapabilitiesDecodeMarkersAsBoolsOrObjects() throws {
        let json = #"""
        {"fs":{"readTextFile":true,"writeTextFile":false},"terminal":true,"auth":{"terminal":true},
        "session":{"compaction":true,"notices":false,"configOptions":{"boolean":{"_meta":{}}}},"subagents":{},"plan":null,
        "elicitation":{"form":{},"url":false},"future":{"x":1}}
        """#
        let capabilities = try decode(ClientCapabilities.self, json)
        #expect(capabilities == ClientCapabilities(
            fs: .init(readTextFile: true), terminal: true, auth: .init(terminal: true),
            session: .init(compaction: true, booleanConfigOptions: true),
            subagents: true, plan: false,
            elicitation: .init(form: true)
        ))
        #expect(try decode(ClientCapabilities.self, "{}") == ClientCapabilities())
    }

    @Test func newSessionWithModesAndGroupedConfigOptions() throws {
        let json = #"""
        {"sessionId":"sess_1","modes":{"currentModeId":"default","availableModes":[{"id":"default","name":"Default"},{"id":"plan","name":"Plan","description":"Read only"}]},
        "configOptions":[
          {"id":"model","name":"Model","type":"select","currentValue":"gpt-5","options":[
            {"group":"openai","name":"OpenAI","options":[{"value":"gpt-5","name":"GPT-5"}]},
            {"group":"local","name":"Local","options":[{"value":"llama","name":"Llama"}]}]},
          {"id":"fast","name":"Fast mode","category":"custom","type":"boolean","currentValue":false},
          {"id":"slider","name":"Temperature","type":"range","currentValue":0.5},
          {"id":"effort","name":"Effort","category":"brand_new","type":"select","currentValue":"high","options":[{"value":"high","name":"High"}]}
        ]}
        """#
        let response = try decode(NewSessionResponse.self, json)
        #expect(response.sessionId == "sess_1")
        #expect(response.modes == SessionModeState(currentModeId: "default", availableModes: [
            SessionMode(id: "default", name: "Default"), SessionMode(id: "plan", name: "Plan", description: "Read only"),
        ]))
        let options = try #require(response.configOptions)
        #expect(options.map(\.id) == ["model", "fast", "effort"])
        #expect(options[0].options == .grouped([
            ConfigOptionGroup(group: "openai", name: "OpenAI", options: [ConfigOptionValue(value: "gpt-5", name: "GPT-5")]),
            ConfigOptionGroup(group: "local", name: "Local", options: [ConfigOptionValue(value: "llama", name: "Llama")]),
        ]))
        #expect(options[0].options.allValues.map(\.value) == ["gpt-5", "llama"])
        #expect(options[1].type == .boolean)
        #expect(options[1].currentValue == false)
        #expect(options[1].category == .custom)
        #expect(options[2].category == .unknown("brand_new"))
        #expect(try decode(NewSessionResponse.self, jsonString(response)) == response)
    }

    @Test func sessionRequestsWithoutServersCarryAnEmptyList() throws {
        #expect(try decode(JSONValue.self, jsonString(NewSessionRequest(cwd: "/repo"))) == ["cwd": "/repo", "mcpServers": []])
        #expect(try decode(JSONValue.self, jsonString(ExistingSessionRequest(sessionId: "s", cwd: "/repo")))
            == ["sessionId": "s", "cwd": "/repo", "mcpServers": []])
    }

    @Test func sessionRequestsCarryTheirMetaOnlyWhenGiven() throws {
        let meta: JSONValue = ["claudeCode": ["options": [:]]]
        #expect(try decode(JSONValue.self, jsonString(NewSessionRequest(cwd: "/r", meta: meta))) == ["cwd": "/r", "mcpServers": [], "_meta": meta])
        #expect(try decode(JSONValue.self, jsonString(ExistingSessionRequest(sessionId: "s", cwd: "/r", meta: meta)))
            == ["sessionId": "s", "cwd": "/r", "mcpServers": [], "_meta": meta])
    }

    @Test func sessionRequestsCarryServers() throws {
        let servers: [MCPServer] = [.http(name: "Docs", url: "https://x.test/mcp", headers: [])]
        let expected: JSONValue = [["type": "http", "name": "Docs", "url": "https://x.test/mcp", "headers": []]]
        #expect(try decode(JSONValue.self, jsonString(NewSessionRequest(cwd: "/r", mcpServers: servers))) == ["cwd": "/r", "mcpServers": expected])
        #expect(try decode(JSONValue.self, jsonString(ExistingSessionRequest(sessionId: "s", cwd: "/r", mcpServers: servers)))
            == ["sessionId": "s", "cwd": "/r", "mcpServers": expected])
    }

    @Test func stdioServerHasNoTypeAndKeepsEmptyLists() throws {
        let server = MCPServer.stdio(name: "fs", command: "/usr/bin/fs", args: [], env: [])
        let wire = try decode(JSONValue.self, jsonString(server))
        #expect(wire == ["name": "fs", "command": "/usr/bin/fs", "args": [], "env": []])
        #expect(try decode(MCPServer.self, jsonString(server)) == server)
    }

    @Test func stdioServerWithArgumentsAndEnvironment() throws {
        let server = MCPServer.stdio(name: "fs", command: "npx", args: ["-y", "pkg"], env: [.init(name: "TOKEN", value: "abc")])
        #expect(try decode(JSONValue.self, jsonString(server))
            == ["name": "fs", "command": "npx", "args": ["-y", "pkg"], "env": [["name": "TOKEN", "value": "abc"]]])
        #expect(try decode(MCPServer.self, jsonString(server)) == server)
    }

    @Test func remoteServersEncodeTheirTypeAndEmptyHeaders() throws {
        let http = MCPServer.http(name: "A", url: "https://a.test", headers: [])
        let sse = MCPServer.sse(name: "B", url: "https://b.test", headers: [.init(name: "Authorization", value: "Bearer x")])
        #expect(try decode(JSONValue.self, jsonString(http)) == ["type": "http", "name": "A", "url": "https://a.test", "headers": []])
        #expect(try decode(JSONValue.self, jsonString(sse))
            == ["type": "sse", "name": "B", "url": "https://b.test", "headers": [["name": "Authorization", "value": "Bearer x"]]])
        #expect(try decode(MCPServer.self, jsonString(http)) == http)
        #expect(try decode(MCPServer.self, jsonString(sse)) == sse)
    }

    @Test func unrecognizedServersSurviveARoundTrip() throws {
        for json in [
            #"{"type":"websocket","name":"W","url":"wss://w.test","headers":[]}"#,
            #"{"name":"broken","args":[],"env":[]}"#,
            #"{"type":"http","name":"nourl","headers":[]}"#,
        ] {
            let server = try decode(MCPServer.self, json)
            guard case let .unknown(value) = server else { Issue.record("expected unknown for \(json)"); continue }
            #expect(value == (try decode(JSONValue.self, json)))
            #expect(try decode(JSONValue.self, jsonString(server)) == value)
            #expect(server.name == nil)
        }
    }

    @Test func supportedServersFollowTheAgentsCapabilities() {
        let stdio = MCPServer.stdio(name: "a", command: "c", args: [], env: [])
        let http = MCPServer.http(name: "b", url: "https://b.test", headers: [])
        let sse = MCPServer.sse(name: "c", url: "https://c.test", headers: [])
        let unknown = MCPServer.unknown(["type": "other"])
        let all = [stdio, http, sse, unknown]

        let none = MCPServer.supported(all, by: .init())
        #expect(none.sent == [stdio])
        #expect(none.skipped == [http, sse, unknown])
        let httpOnly = MCPServer.supported(all, by: .init(http: true))
        #expect(httpOnly.sent == [stdio, http])
        #expect(httpOnly.skipped == [sse, unknown])
        let both = MCPServer.supported(all, by: .init(http: true, sse: true))
        #expect(both.sent == [stdio, http, sse])
        #expect(both.skipped == [unknown])
    }

    @Test func serverSecretsStayOutOfDescriptions() {
        let secret = "s3cr3t-value"
        let servers: [MCPServer] = [
            .stdio(name: "a", command: "c", args: [], env: [.init(name: "K", value: secret)]),
            .http(name: "b", url: "https://b.test", headers: [.init(name: "Authorization", value: secret)]),
        ]
        let request = NewSessionRequest(cwd: "/r", mcpServers: servers)
        var dumped = ""
        dump(request, to: &dumped)
        for text in [String(describing: request), String(reflecting: request), dumped, "\(servers)", String(reflecting: servers)] {
            #expect(!text.contains(secret))
        }
    }

    @Test func stopReasons() throws {
        for (raw, reason) in [("end_turn", StopReason.endTurn), ("max_tokens", .maxTokens), ("max_turn_requests", .maxTurnRequests), ("refusal", .refusal), ("cancelled", .cancelled), ("paused", .unknown("paused"))] {
            #expect(try decode(PromptResponse.self, #"{"stopReason":"\#(raw)"}"#).stopReason == reason)
            #expect(try jsonString(reason) == "\"\(raw)\"")
        }
        #expect(try decode(PromptResponse.self, "{}").stopReason == .endTurn)
    }

    @Test func permissionRequest() throws {
        let json = #"""
        {"sessionId":"s1","toolCall":{"toolCallId":"toolu_9","title":"rm -rf build","kind":"execute","status":"pending","rawInput":{"command":"rm -rf build"}},
        "options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"always","name":"Always allow","kind":"allow_always"},
        {"optionId":"reject","name":"Reject","kind":"reject_once"},{"optionId":"never","name":"Never","kind":"reject_always"},{"optionId":"x","name":"Maybe","kind":"ask_later"}]}
        """#
        let request = try decode(RequestPermissionRequest.self, json)
        #expect(request.sessionId == "s1")
        #expect(request.toolCall == ToolCallUpdate(toolCallId: "toolu_9", title: "rm -rf build", kind: .execute, status: .pending, rawInput: ["command": "rm -rf build"]))
        #expect(request.options.map(\.kind) == [.allowOnce, .allowAlways, .rejectOnce, .rejectAlways, .unknown("ask_later")])
        #expect(request.options.map(\.kind.isAllow) == [true, true, false, false, false])
    }

    @Test func permissionOutcomes() throws {
        #expect(try decode(JSONValue.self, jsonString(RequestPermissionResponse(outcome: .selected(optionId: "allow"))))
            == ["outcome": ["outcome": "selected", "optionId": "allow"]])
        #expect(try decode(JSONValue.self, jsonString(RequestPermissionResponse(outcome: .cancelled)))
            == ["outcome": ["outcome": "cancelled"]])
        #expect(try decode(RequestPermissionResponse.self, #"{"outcome":{"outcome":"selected","optionId":"a"}}"#).outcome == .selected(optionId: "a"))
        #expect(try decode(RequestPermissionResponse.self, #"{"outcome":{"outcome":"cancelled"}}"#).outcome == .cancelled)
    }

    @Test func emptyResultsDecodeFromAnything() throws {
        #expect(try decode(EmptyResult.self, "{}") == EmptyResult())
        #expect(try decode(EmptyResult.self, #"{"_meta":{}}"#) == EmptyResult())
        #expect(try jsonString(EmptyResult()) == "{}")
    }
}

struct PatchTests {
    /// A patch-style update with one field of each kind of value.
    private struct Update: Codable, Equatable {
        var title: Patch<String>
        var count: Patch<Int>

        private enum CodingKeys: String, CodingKey { case title, count }

        init(title: Patch<String>, count: Patch<Int>) {
            self.title = title
            self.count = count
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = container.patch(String.self, forKey: .title)
            count = container.patch(Int.self, forKey: .count)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(title, forKey: .title)
            try container.encode(count, forKey: .count)
        }
    }

    @Test func missingNullValueAndUndecodable() throws {
        #expect(try decode(Update.self, "{}") == Update(title: .unchanged, count: .unchanged))
        #expect(try decode(Update.self, #"{"title":null,"count":3}"#) == Update(title: .clear, count: .set(3)))
        #expect(try decode(Update.self, #"{"title":"Fix it","count":"three"}"#) == Update(title: .set("Fix it"), count: .unchanged))
    }

    @Test func roundTripsInTheShapeItWasRead() throws {
        for update in [Update(title: .unchanged, count: .unchanged), Update(title: .clear, count: .set(3)), Update(title: .set("a"), count: .clear)] {
            #expect(try decode(Update.self, jsonString(update)) == update)
        }
        #expect(try decode(JSONValue.self, jsonString(Update(title: .clear, count: .unchanged))) == ["title": .null])
    }

    @Test func applying() {
        var title: String? = "Old"
        Patch<String>.unchanged.apply(to: &title)
        #expect(title == "Old")
        Patch.set("New").apply(to: &title)
        #expect(title == "New")
        Patch<String>.clear.apply(to: &title)
        #expect(title == nil)
        #expect(Patch.set(2).applied(to: nil) == 2)
        #expect(Patch<Int>.unchanged.applied(to: 1) == 1)
    }
}
