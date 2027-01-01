@testable import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import RemoteFolderKit
@testable import RemoteKit
import Testing
import TestSupport

/// A conversation with everything that can be open in it.
private let conversation = ScriptedProgram(turns: [
    "Fix": [
        .update(ScriptedProgram.text("Looking")),
        .update(#"{"sessionUpdate":"session_info_update","title":"Fix it"}"#),
        .update(#"{"sessionUpdate":"usage_update","used":10,"size":100}"#),
        ScriptedProgram.permission(0, tool: "a.swift"),
        .update(#"{"sessionUpdate":"tool_call_update","toolCallId":"a.swift","status":"completed"}"#),
        .update(ScriptedProgram.text("Done")),
        .finish("end_turn"),
    ],
    "Ask": [ScriptedProgram.question(1), .update(ScriptedProgram.text("Thanks")), .finish("end_turn")],
])

@MainActor
@Suite(.timeLimit(.minutes(15)))
struct RemoteChatAgentTests {
    /// Does what is left of the conversation, wherever the chat is in it.
    private func finish(_ run: RemoteChatRig.Run) async throws {
        while true {
            // Answering sooner is fine too, but then the owner never hears that anything was asked.
            try await waitUntil("it caught up") { run.session.catchUp == nil }
            try await run.settled()
            try #require(run.session.phase == .ready)
            if let request = run.session.permissionRequests.first {
                await run.session.respond(to: request, optionId: "allow")
            } else if let question = run.session.elicitations.first {
                #expect(await run.session.submit(question, values: ["name": .string("Ada")]) == [:])
            } else {
                let prompts = run.session.transcript.items.count { $0.role == .user }
                guard prompts < 2 else { return }
                #expect(run.session.send(text: ["Fix it", "Ask me"][prompts]))
            }
        }
    }

    private enum LastLine: CaseIterable { case arrived, lost, half }

    /// The app dies after any one step: something recorded and not sent, sent, or got and not
    /// confirmed. The agent has gone on as far as it could. The next run then ends up with the same
    /// conversation, says everything once and reports everything once.
    @Test func dyingAnywhereChangesNothing() async throws {
        let whole = RemoteChatRig(conversation)
        // So that pieces end in the middle of lines.
        whole.helper.edit { $0.pieceSize = 90 }
        let run = try await whole.start()
        try await finish(run)
        let expected = run.session.transcript.readableItems
        #expect(expected == [
            "user: Fix it", "agent: Looking", "tool a.swift edit completed: Edit a.swift", "agent: Done",
            "user: Ask me", "question answered([ACPKit.ChatQuestionAnswer(label: \"Name\", value: \"Ada\")]): Which one?", "agent: Thanks",
        ])
        #expect(run.turnsFinished == 2 && run.attentions == 2)
        run.quit()
        let entries = try whole.recording().entries
        #expect(entries.count > 30)

        for count in 0...entries.count {
            for lastLine in LastLine.allCases {
                let recorded = Array(entries[..<count])
                var recording = ACPRecording()
                recording.entries = recorded
                var input = recording.sentBytes
                if lastLine != .arrived {
                    guard case let .sent(line, _)? = recorded.last else { continue }
                    input.removeLast(lastLine == .lost ? line.count : line.count / 2)
                }

                let rig = RemoteChatRig(conversation)
                let journal = try ACPJournal.create(at: rig.journalURL, agent: "from-before")
                for entry in recorded {
                    switch entry {
                    case let .received(bytes): _ = journal.received(bytes)
                    case let .sent(line, note): _ = journal.sent(line, note: note)
                    case let .note(key, data): journal.setNote(data, for: key)
                    default: Issue.record("trimmed")
                    }
                }
                journal.close()
                var session = PretendHelper.Session(program: conversation)
                session.meta = #"{"owner":"\#(RemoteChatRig.machineID.uuidString.lowercased())","note":"chat \#(rig.chat.uuidString.lowercased())"}"#
                session.hear(input)
                session.confirmed = Int(recording.receivedEnd)
                let old = session
                rig.helper.edit { $0.sessions["from-before"] = old }

                let where_: Comment = "after \(count) of \(entries.count) records, last line \(lastLine)"
                let next = try await rig.start()
                try await finish(next)
                #expect(next.session.transcript.readableItems == expected, where_)
                #expect(next.session.transcript.title == "Fix it" && next.session.transcript.usage?.used == 10, where_)
                #expect(next.session.agentSessionID == "s" && rig.knownSessionID == "s", where_)
                #expect(rig.helper.heardPrompts == ["Fix it", "Ask me"], where_)
                #expect(rig.helper.session?.program.answered == [.int(0), .int(1)], where_)
                #expect(rig.helper.edit { $0.mostAtOnce } <= 1 && rig.helper.edit { $0.sessions.count } == 1, where_)

                // What was over and heard of before is not news again.
                let text = String(decoding: recorded.reduce(into: Data()) { if case let .received(bytes) = $1 { $0 += bytes } }, as: UTF8.self)
                let finished = text.components(separatedBy: "stopReason").count - 1
                let answers = recorded.count { if case let .sent(line, _) = $0 { !String(decoding: line, as: UTF8.self).contains("method") } else { false } }
                #expect(next.turnsFinished == 2 - finished, where_)
                #expect(next.attentions == 2 - answers, where_)
                rig.tearDown()
            }
        }
    }

    /// What the test above takes for granted: at every moment the journal has all the machine has.
    @Test func nothingIsSentOrConfirmedBeforeItIsRecorded() async throws {
        let rig = RemoteChatRig(conversation)
        let url = rig.journalURL
        rig.helper.edit { state in
            state.pieceSize = 50
            state.onProgress = { confirmed, input in
                guard let recording = ACPJournal.peek(at: url) else { return "no journal" }
                if let confirmed, confirmed > recording.receivedEnd { return "confirmed \(confirmed) of \(recording.receivedEnd)" }
                if let input, !recording.sentBytes.starts(with: input) { return "sent and not recorded" }
                return nil
            }
        }
        let run = try await rig.start()
        try await finish(run)
        rig.tearDown()
    }

    /// Two copies of the app with the same chat. The newer one has the agent, and the older one
    /// neither ends it nor writes into the record any more.
    @Test func anAgentThatWasTakenOverIsLeftAlone() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        let second = try await rig.start()
        try await waitUntil("the first one ended") { first.session.phase.ending != nil }
        first.quit()
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#)
        try await second.settled()
        #expect(second.session.phase == .ready && rig.helper.edit { $0.ended.isEmpty })
        #expect(FileManager.default.fileExists(atPath: rig.journalURL.path))
        rig.tearDown()
    }

    @Test func quittingInATurnLeavesTheAgentAtWork() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        #expect(first.session.send(text: "Go"))
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.quit()
        #expect(rig.helper.session?.program.isCancelled == false)

        rig.helper.say(ScriptedProgram.update(ScriptedProgram.text(" two")))
        let second = try await rig.start()
        #expect(second.session.isTurnRunning)
        #expect(second.session.controls.map(\.currentValue) == ["ask"])
        try await waitUntil("it caught up") { second.session.lastAgentText == "One two" }
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#)
        try await second.settled()
        #expect(second.session.transcript.readableItems == ["user: Go", "agent: One two"])
        #expect(second.agentEvents == [.sessionStarted, .activity, .turnFinished(message: "One two")])
        #expect(rig.helper.edit { $0.ended.isEmpty })
        rig.tearDown()
    }

    @Test func aTurnThatEndedMeanwhileIsReportedOnce() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.quit()
        // A permission that came and went is not worth a word any more.
        guard case let .ask(_, permission) = ScriptedProgram.permission(9, tool: "x") else { return }
        rig.helper.say(
            permission, #"{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":9}}"#,
            ScriptedProgram.update(#"{"sessionUpdate":"notice","severity":"info","title":"Hello"}"#),
            #"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#
        )
        let second = try await rig.start()
        try await second.settled()
        try await waitUntil("it is reported") { second.turnsFinished == 1 }
        #expect(second.agentEvents == [.sessionStarted, .activity, .turnFinished(message: "One")])
        second.quit()
        let third = try await rig.start()
        try await waitUntil("it caught up") { third.session.catchUp == nil }
        #expect(third.agentEvents == [.sessionStarted])
        rig.tearDown()
    }

    // MARK: Replies without a prompt

    /// Starts something in the background and ends the turn, as Claude does.
    private static let leavesWork = ScriptedProgram(turns: ["Go": [
        .update(#"{"sessionUpdate":"tool_call","toolCallId":"sh","title":"npm test","kind":"execute","status":"completed","rawInput":{"command":"npm test"},"_meta":{"claudeCode":{"toolName":"Bash","toolResponse":{"backgroundTaskId":"b1"}}}}"#),
        .update(ScriptedProgram.text("Started.")), .finish("end_turn"),
    ]])
    private static let workEnds = ScriptedProgram.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sh","_meta":{"terminal_exit":{"terminal_id":"sh","exit_code":0,"signal":null}}}"#)
    private static let reply = ScriptedProgram.update(ScriptedProgram.text("It passed."))
    /// Comes with every result, and is the only sign of the end of such a reply.
    private static let cost = ScriptedProgram.update(#"{"sessionUpdate":"usage_update","used":5,"size":10,"cost":{"amount":0.01,"currency":"USD"}}"#)

    private func rigWithWork(quiet: Duration = .seconds(1), settle: Duration = .milliseconds(20)) async throws -> (RemoteChatRig, RemoteChatRig.Run) {
        var program = Self.leavesWork
        program.turns["Wait"] = []
        let rig = RemoteChatRig(program)
        rig.timing.followUpQuiet = quiet
        rig.timing.followUpSettle = settle
        let run = try await rig.start()
        run.session.send(text: "Go")
        try await waitUntil("the turn ends") { run.turnsFinished == 1 }
        return (rig, run)
    }

    /// What the owner makes of the events, which must not look finished before the last one.
    private func activity(after events: [AgentEvent]) -> SessionActivity {
        var activity = SessionActivity()
        for (index, event) in events.enumerated() {
            activity.apply(event, isBeingViewed: false)
            if index < events.count - 1 { #expect(!activity.unread, "after \(event)") }
        }
        return activity
    }

    @Test func aReplyThatCameMeanwhileIsReportedOnce() async throws {
        let (rig, first) = try await rigWithWork()
        first.quit()
        rig.helper.say(Self.workEnds, Self.reply, Self.cost)
        let second = try await rig.start()
        try await waitUntil("it is reported") { second.turnsFinished == 1 }
        #expect(second.agentEvents.last == .turnFinished(message: "It passed."))
        #expect(activity(after: second.agentEvents).unread)
        second.quit()
        let third = try await rig.start()
        try await waitUntil("it caught up") { third.session.catchUp == nil }
        #expect(third.agentEvents == [.sessionStarted])
        rig.tearDown()
    }

    /// The turn's own end is old news by the time the reply is there.
    @Test func aTurnAndTheReplyAfterItThatBothCameMeanwhileAreOneResult() async throws {
        var program = Self.leavesWork
        program.turns["Go"]?.removeLast()
        let rig = RemoteChatRig(program)
        rig.timing.followUpSettle = .milliseconds(20)
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "Started." }
        first.quit()
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#, Self.workEnds, Self.reply, Self.cost)
        let second = try await rig.start()
        try await waitUntil("it is reported") { second.turnsFinished > 0 }
        #expect(second.turnsFinished == 1 && second.agentEvents.last == .turnFinished(message: "It passed."))
        #expect(activity(after: second.agentEvents).unread)
        rig.tearDown()
    }

    /// Nothing of it was there when the app was closed, and it all comes at once.
    @Test(arguments: [false, true]) func workThatStartedAndEndedMeanwhileIsFollowed(isOver: Bool) async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        rig.timing.followUpSettle = .milliseconds(20)
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.quit()
        guard case let .update(starts) = Self.leavesWork.turns["Go"]?.first else { return }
        rig.helper.say(ScriptedProgram.update(starts), #"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#, Self.workEnds, Self.reply)
        if isOver { rig.helper.say(Self.cost) }
        let second = try await rig.start()
        try await waitUntil("it caught up") { second.session.catchUp == nil && second.session.lastAgentText == "It passed." }
        if !isOver {
            #expect(second.turnsFinished == 0 && activity(after: second.agentEvents).showsProgress)
            rig.helper.say(Self.cost)
        }
        try await waitUntil("it is reported") { second.turnsFinished > 0 }
        #expect(second.turnsFinished == 1 && second.agentEvents.last == .turnFinished(message: "It passed."))
        rig.tearDown()
    }

    /// The app is closed in the middle of the reply, or before its end was reported.
    @Test(arguments: [false, true]) func aReplyThatWasUnderWayGoesOn(isOver: Bool) async throws {
        let (rig, first) = try await rigWithWork(quiet: .seconds(30), settle: .seconds(30))
        rig.helper.say(Self.workEnds, Self.reply)
        try await waitUntil("it replies") { first.session.lastAgentText == "It passed." }
        if isOver {
            rig.helper.say(Self.cost)
            try await waitUntil("it is over") { first.session.followUpWait == .settle }
        }
        #expect(first.turnsFinished == 1)
        first.quit()
        rig.timing.followUpSettle = .milliseconds(20)
        let second = try await rig.start()
        #expect(second.agentEvents.contains(.activity))
        if !isOver { rig.helper.say(Self.cost) }
        try await waitUntil("it is reported") { second.turnsFinished == 1 }
        #expect(second.agentEvents.last == .turnFinished(message: "It passed."))
        second.quit()
        let third = try await rig.start()
        try await waitUntil("it caught up") { third.session.catchUp == nil }
        #expect(third.agentEvents == [.sessionStarted])
        rig.tearDown()
    }

    @Test func anAnswerInAReplyThatWasUnderWayPutsItBackToWork() async throws {
        let (rig, first) = try await rigWithWork(quiet: .seconds(30))
        guard case let .ask(_, permission) = ScriptedProgram.permission(9, tool: "x") else { return }
        rig.helper.say(Self.workEnds, Self.reply, permission)
        try await waitUntil("it asks") { first.session.isAwaitingUser }
        first.quit()
        let second = try await rig.start()
        try await waitUntil("it caught up") { second.session.catchUp == nil }
        let request = try #require(second.session.permissionRequests.first)
        await second.session.respond(to: request, optionId: "allow")
        try await waitUntil("it is back to work") { second.agentEvents.last == .activity }
        rig.tearDown()
    }

    /// Claude hasn't seen the end in this turn, so it starts another one right after.
    @Test func workThatEndedUnseenHoldsTheTurnsEndAlsoNextTime() async throws {
        var program = Self.leavesWork
        program.turns["Go"]?.removeLast()
        let rig = RemoteChatRig(program)
        rig.timing.followUpSettle = .milliseconds(20)
        rig.timing.followUpPickup = .seconds(120)
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "Started." }
        rig.helper.say(Self.workEnds)
        try await waitUntil("the work ends") { first.agentEvents.contains(.backgroundTasksChanged([])) }
        first.quit()
        let second = try await rig.start()
        try await waitUntil("it caught up") { second.session.catchUp == nil }
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#)
        try await second.settled()
        #expect(second.turnsFinished == 0)
        rig.helper.say(Self.reply, Self.cost)
        try await waitUntil("it is reported") { second.turnsFinished > 0 }
        #expect(second.turnsFinished == 1 && second.agentEvents.last == .turnFinished(message: "It passed."))
        rig.tearDown()
    }

    /// A subagent the turn waited for ended with it, so the end of the turn is kept back for a while. The
    /// app is closed just then.
    @Test func aTurnsEndThatWasKeptBackIsReportedNextTime() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [
            .update(#"{"sessionUpdate":"tool_call","toolCallId":"sub","title":"Look","kind":"think","status":"in_progress","_meta":{"claudeCode":{"toolName":"Agent"}}}"#),
        ]]))
        rig.timing.followUpPickup = .seconds(30)
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("the subagent runs") { first.agentEvents.contains(.subagentStarted(id: "sub")) }
        rig.helper.say(ScriptedProgram.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"sub","status":"completed"}"#))
        try await waitUntil("the subagent ends") { first.agentEvents.contains(.subagentFinished(id: "sub")) }
        rig.helper.say(ScriptedProgram.update(ScriptedProgram.text("Done.")), #"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#)
        try await waitUntil("it is kept back") { first.session.followUpWait == .pickup }
        #expect(first.turnsFinished == 0)
        first.quit()
        rig.timing.followUpPickup = .milliseconds(20)
        let second = try await rig.start()
        try await waitUntil("it is reported") { second.turnsFinished == 1 }
        #expect(second.agentEvents.last == .turnFinished(message: "Done."))
        second.quit()
        let third = try await rig.start()
        try await waitUntil("it caught up") { third.session.catchUp == nil }
        #expect(third.agentEvents == [.sessionStarted])
        rig.tearDown()
    }

    /// Whether the app noticed the short command or not.
    @Test func aTurnWithAShortCommandIsNotReportedAgain() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": []]))
        rig.timing.followUpPickup = .milliseconds(20)
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it is there") { rig.helper.heardPrompts == ["Go"] }
        guard case let .update(starts) = Self.leavesWork.turns["Go"]?.first else { return }
        rig.helper.say(ScriptedProgram.update(starts), Self.workEnds, Self.reply, #"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#)
        try await waitUntil("it is reported") { first.turnsFinished == 1 }
        first.quit()
        let second = try await rig.start()
        try await waitUntil("it caught up") { second.session.catchUp == nil }
        #expect(second.agentEvents == [.sessionStarted])
        rig.tearDown()
    }

    /// The call that started the work is no longer in a journal that was trimmed.
    @Test func aReplyGoesOnWithoutTheStartOfItsWork() async throws {
        let (rig, first) = try await rigWithWork(quiet: .seconds(30))
        rig.helper.say(Self.workEnds, Self.reply)
        try await waitUntil("it replies") { first.session.lastAgentText == "It passed." && first.session.followUpTask != nil }
        first.quit()
        let recording = try rig.recording()
        #expect(recording.trimmed(to: 1).notes.contains { $0.key == ChatSession.replyKey && $0.data == Data("open".utf8) })
        rig.tearDown()
    }

    @Test func aReplyAfterATurnThatFailedMeanwhileShowsAsWork() async throws {
        let (rig, first) = try await rigWithWork(quiet: .seconds(30))
        first.session.send(text: "Wait")
        try await waitUntil("it is there") { rig.helper.heardPrompts == ["Go", "Wait"] }
        first.quit()
        rig.helper.say(#"{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"Rate limit"}}"#, Self.workEnds, Self.reply)
        let second = try await rig.start()
        try await waitUntil("it caught up") { second.session.catchUp == nil && second.session.lastAgentText == "It passed." }
        #expect(activity(after: second.agentEvents).showsProgress)
        rig.tearDown()
    }

    /// The journal brings back the queue of a turn that failed, and so does the composer it went to.
    @Test func aComposerThatComesAlongHasTheReturnedQueueOnce() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "Queued"
        first.session.send()
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Rate limit"}}"#)
        try await waitUntil("the queue comes back") { first.session.draft == "Queued" }
        first.session.draft += "\n\nHalf typed"

        let id = Session.ID()
        var prompts = UnsentPrompts()
        prompts.take(from: first.session, of: id, keepingQueue: true)
        first.quit()
        let second = rig.launch()
        prompts.give(to: second.session, of: id)
        await second.session.start()
        #expect(second.session.draft == "Queued\n\nHalf typed")
        rig.tearDown()
    }

    /// An agent that goes on still gets what is queued, so the composer must not have it as well.
    @Test func aChatLetGoOfLeavesItsQueueToTheAgent() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "Queued"
        first.session.send()
        first.session.draft = "Half typed"

        let id = Session.ID()
        var prompts = UnsentPrompts()
        prompts.take(from: first.session, of: id, keepingQueue: true)
        first.quit()
        let second = rig.launch()
        prompts.give(to: second.session, of: id)
        await second.session.start()
        #expect(second.session.draft == "Half typed")
        #expect(second.session.queuedPrompts.map(\.text) == ["Queued"])
        rig.tearDown()
    }

    /// Quits the way the app does, and starts the chat in the next run.
    private func quit(_ run: RemoteChatRig.Run, of rig: RemoteChatRig) async -> (kept: UnsentPrompt?, next: RemoteChatRig.Run) {
        let id = Session.ID()
        let kept = UnsentPrompts().all(with: [(id, run.session)])
        run.quit(isComposerKept: true)
        let next = rig.launch()
        var prompts = UnsentPrompts(kept)
        prompts.give(to: next.session, of: id)
        await next.session.start()
        return (kept[id], next)
    }

    @Test func aQuitLeavesTheQueueToTheAgent() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "Queued"
        first.session.send()
        first.session.draft = "Half typed"

        let (kept, second) = await quit(first, of: rig)
        #expect(kept == UnsentPrompt(text: "Half typed"))
        #expect(second.session.draft == "Half typed")
        #expect(second.session.queuedPrompts.map(\.text) == ["Queued"])
        rig.tearDown()
    }

    /// The journal still has the prompt as it was before the user changed or cleared it.
    @Test(arguments: ["Fix the logout bug", ""]) func aReturnedPromptStaysAsTheUserLeftIt(draft: String) async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "Fix the login bug"
        first.session.send()
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Rate limit"}}"#)
        try await waitUntil("the queue comes back") { first.session.draft == "Fix the login bug" }
        first.session.draft = draft

        let second = await quit(first, of: rig).next
        #expect(second.session.draft == draft)
        // Once more, with nothing changed.
        let third = await quit(second, of: rig).next
        #expect(third.session.draft == draft)
        rig.tearDown()
    }

    /// The turn fails while the app is closed, so nobody has seen its queue come back.
    @Test func aQueueReturnedAfterAQuitIsNotLost() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "Queued"
        first.session.send()
        first.session.draft = "Half typed"
        let id = Session.ID()
        var prompts = UnsentPrompts(UnsentPrompts().all(with: [(id, first.session)]))
        first.quit(isComposerKept: true)
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Rate limit"}}"#)
        let second = rig.launch()
        prompts.give(to: second.session, of: id)
        await second.session.start()
        try await waitUntil("the queue comes back") { second.session.draft == "Queued\n\nHalf typed" }
        #expect(second.session.queuedPrompts.isEmpty)
        rig.tearDown()
    }

    /// The journal has the failed turn, but the app quits before the chat knows. The composer that is kept
    /// can't have the queue then.
    @Test(arguments: [false, true]) func aQueueReturnedJustAsTheAppQuitsIsNotLost(sendsAnother: Bool) async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "Queued"
        first.session.send()
        first.session.draft = "Half typed"
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Rate limit"}}"#)
        // Blocks the main thread until the journal has the error, as a quit would.
        let deadline = ContinuousClock.now + .seconds(20)
        while ACPJournal.peek(at: rig.journalURL)?.entries.contains(where: { if case let .received(bytes) = $0 { bytes.contains(Data("Rate limit".utf8)) } else { false } }) != true {
            try #require(ContinuousClock.now < deadline)
            usleep(500)
        }
        try #require(first.session.queuedPrompts.map(\.text) == ["Queued"])
        if sendsAnother {
            first.session.draft = "Another"
            #expect(first.session.send())
            first.session.draft = "Half typed"
        }

        let second = await quit(first, of: rig).next
        let returned = sendsAnother ? "Queued\n\nAnother" : "Queued"
        #expect(second.session.draft == returned + "\n\nHalf typed")
        #expect(second.session.queuedPrompts.isEmpty && !second.session.isTurnRunning)
        // Only the first prompt was ever sent, and the returned text shows up only once.
        #expect(rig.helper.heardPrompts == ["Go"])
        let third = await quit(second, of: rig).next
        #expect(third.session.draft == returned + "\n\nHalf typed")
        rig.tearDown()
    }

    /// The agent that refused the prompt is gone, and the new one has not heard of it yet.
    @Test func aRefusedPromptSurvivesAQuitDuringTheRetry() async throws {
        let rig = RemoteChatRig(ScriptedProgram(refused: [ACPMethod.sessionPrompt: JSONRPCError(code: JSONRPCError.authenticationRequired, message: "no")]))
        let first = try await rig.start()
        first.session.draft = "Hello"
        first.session.send()
        try await waitUntil("it asks for a sign-in") { first.session.phase.failure != nil }
        #expect(first.session.unsentPrompt == nil)
        rig.helper.edit { $0.program = ScriptedProgram(ignored: [ACPMethod.initialize]) }
        let retry = Task { await first.session.retry(afterSignIn: true) }
        try await waitUntil("the new agent starts") { rig.helper.session?.program.requests(ACPMethod.initialize) == 1 && rig.helper.edit { $0.ended.count } == 1 }
        rig.helper.edit { $0.program = ScriptedProgram() }
        let second = await quit(first, of: rig).next
        await retry.value
        #expect(second.session.draft == "Hello" && second.session.queuedPrompts.isEmpty)
        // By the agent that refused it, and not again.
        #expect(rig.helper.heardPrompts == ["Hello"])
        rig.tearDown()
    }

    @Test func aTurnThatFailedMeanwhileIsReported() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.quit()
        rig.helper.say(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Rate limit"}}"#)
        let second = try await rig.start()
        try await waitUntil("it is reported") { second.agentEvents.last == .turnFailed(message: second.session.turnError) }
        #expect(second.session.turnError != nil && activity(after: second.agentEvents).failedTurn)
        rig.tearDown()
    }

    /// The silence of a machine that is away is not the end of a reply.
    @Test func aReplyIsNotOverBecauseTheMachineIsAway() async throws {
        // The machine has to be away before the reply was silent for this long. On a busy Mac that can take a while.
        for quiet in [1.0, 5, 20] {
            let (rig, run) = try await rigWithWork(quiet: .seconds(quiet))
            rig.helper.say(Self.workEnds, Self.reply)
            try await waitUntil("it replies") { run.session.lastAgentText == "It passed." }
            rig.helper.goOffline()
            try await waitUntil("it knows") { run.session.isWaitingForMachine }
            guard run.session.followUpTask != nil else {
                rig.tearDown()
                continue
            }
            let finished = run.turnsFinished
            try await Task.sleep(for: .seconds(quiet * 1.5))
            #expect(run.turnsFinished == finished && run.session.followUpTask != nil)
            rig.helper.say(Self.cost)
            rig.helper.goOnline()
            try await waitUntil("it is over") { run.turnsFinished == finished + 1 }
            rig.tearDown()
            return
        }
        Issue.record("the reply was always over before the machine was away")
    }

    @Test func anOpenPermissionIsStillThere() async throws {
        let rig = RemoteChatRig(conversation)
        let first = try await rig.start()
        first.session.send(text: "Fix it")
        try await first.settled()
        let card = try #require(first.session.permissionRequests.first)
        first.quit()
        // Quitting is not an answer, neither now nor when the machine hears from us again.
        #expect(rig.helper.session?.program.answered == [])

        let second = try await rig.start()
        #expect(second.session.permissionRequests == [card])
        #expect(second.agentEvents == [.sessionStarted, .activity, .attentionRequested(.permission, message: "Edit a.swift", request: "0")])
        await second.session.respond(to: card, optionId: "reject")
        try await second.settled()
        #expect(second.attentions == 1 && rig.helper.session?.program.answered == [.int(0)])
        rig.tearDown()
    }

    @Test func anOpenQuestionIsStillThere() async throws {
        let rig = RemoteChatRig(conversation)
        let first = try await rig.start()
        first.session.send(text: "Ask me")
        try await first.settled()
        first.quit()
        let second = try await rig.start()
        let question = try #require(second.session.elicitations.first)
        #expect(second.attentions == 1 && question.message == "Which one?")
        #expect(await second.session.submit(question, values: ["name": .string("Ada")]) == [:])
        try await second.settled()
        #expect(second.session.lastAgentText == "Thanks")
        rig.tearDown()
    }

    /// A start is not worth going on with. Its agent goes before there is another one.
    @Test(arguments: [ACPMethod.initialize, ACPMethod.sessionNew, ACPMethod.sessionLoad])
    func quittingInAStartStartsAgain(_ method: String) async throws {
        var program = ScriptedProgram(history: [ScriptedProgram.text("Old")], ignored: [method])
        let rig = RemoteChatRig(program)
        if method == ACPMethod.sessionLoad { rig.knownSessionID = "s" }
        let first = rig.launch()
        let starting = Task { await first.session.start() }
        try await waitUntil("it asks") { rig.helper.session?.program.requests(method) == 1 }
        first.quit()
        await starting.value
        program.ignored = []
        let patient = program
        rig.helper.edit { $0.program = patient }
        let second = try await rig.start()
        #expect(rig.helper.edit { $0.ended.count == 1 && $0.mostAtOnce == 1 })
        #expect(second.session.transcript.readableItems == (method == ACPMethod.sessionLoad ? ["agent: Old"] : []))
        #expect(second.agentEvents == [.sessionStarted])
        rig.tearDown()
    }

    /// Quitting right after Return, before anything could be written about it but the prompt itself.
    @Test func aPromptThatDidNotGetOutGoesOutNextTime() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.session.draft = "Hello"
        #expect(first.session.send())
        first.quit()
        #expect(rig.helper.heardPrompts == [])
        let second = try await rig.start()
        try await second.settled()
        #expect(second.session.transcript.readableItems == ["user: Hello", "agent: Re: Hello"])
        #expect(rig.helper.heardPrompts == ["Hello"] && second.session.draft.isEmpty)
        rig.tearDown()
    }

    @Test func theQueueAndTheLookOfPromptsAreKept() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))], "Long": [.finish("end_turn")]]))
        let image = rig.folder.appending(path: "a.png")
        let first = try await rig.start()
        try Data("png".utf8).write(to: image)
        first.session.send(text: "Long instructions", displayedAs: "Task 1")
        try await first.settled()
        first.session.draft = "Go on"
        first.session.attachments = [image]
        first.session.send()
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        for text in ["second", "third", "fourth"] {
            first.session.draft = text
            #expect(first.session.send())
        }
        first.session.removeQueuedPrompt(first.session.queuedPrompts[1].id)
        let queue = first.session.queuedPrompts
        let shown = first.session.transcript.items
        first.quit()

        let second = try await rig.start()
        #expect(second.session.transcript.items == shown)
        #expect(second.session.queuedPrompts == queue && queue.map(\.text) == ["second", "fourth"])
        rig.helper.say(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"#)
        try await second.settled()
        #expect(rig.helper.heardPrompts == ["Long instructions", "Go on", "second", "fourth"])
        // The turn is over for the user when the queue is.
        #expect(second.turnsFinished == 1)
        rig.tearDown()
    }

    @Test func aStoppedTurnGivesTheQueueBackAlsoNextTime() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "later"
        first.session.send()
        first.quit()
        let second = try await rig.start()
        await second.session.cancel()
        try await second.settled()
        #expect(second.session.draft == "later" && second.session.queuedPrompts.isEmpty)
        #expect(second.session.transcript.lastStopReason == .cancelled)
        second.quit()
        let third = try await rig.start()
        #expect(third.session.queuedPrompts.isEmpty && !third.session.isTurnRunning)
        #expect(rig.helper.heardPrompts == ["Go"])
        rig.tearDown()
    }

    @Test func aSignInThatWasAskedForIsStillAskedFor() async throws {
        let rig = RemoteChatRig(ScriptedProgram(refused: [ACPMethod.sessionPrompt: JSONRPCError(code: JSONRPCError.authenticationRequired, message: "no")]))
        let first = try await rig.start()
        first.session.send(text: "Hello")
        try await waitUntil("it asks for a sign-in") { first.session.phase.failure != nil }
        let failure = first.session.phase.failure
        first.quit()
        let second = rig.launch()
        await second.session.start()
        #expect(second.session.phase.failure == failure && second.session.phase.failure != nil)
        #expect(second.events.count { if case .failed = $0 { true } else { false } } == 1)
        rig.helper.edit { state in for id in state.sessions.keys { state.sessions[id]?.program.refused = [:] } }
        await second.session.authenticate(methodId: "login")
        try await second.settled()
        #expect(second.session.transcript.readableItems == ["user: Hello", "agent: Re: Hello"])
        #expect(rig.helper.edit { $0.ended.isEmpty })
        rig.tearDown()
    }

    /// A mode and a title are part of how the chat was.
    @Test func settingsAreAsTheyWere() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        #expect(await first.session.setControl(ChatControl.modeFallbackID, to: "plan"))
        first.quit()
        let second = try await rig.start()
        #expect(second.session.controls.first?.currentValue == "plan")
        #expect(second.session.agentInfo?.name == "far" && second.session.promptCapabilities.image)
        rig.tearDown()
    }

    // MARK: When it can't go on

    @Test func anAgentThatIsGoneIsReplacedAndNothingTypedIsLost() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]], history: [ScriptedProgram.text("Old")]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.session.draft = "queued"
        first.session.send()
        first.quit()
        rig.helper.edit { $0.sessions = [:] }
        let second = try await rig.start()
        #expect(second.session.transcript.readableItems == ["agent: Old"])
        #expect(second.session.draft == "queued" && !second.session.isTurnRunning && !second.session.isWaitingForMachine)
        #expect(second.agentEvents == [.sessionStarted, .activity, .turnInterrupted, .sessionStarted])
        #expect(rig.helper.session?.program.requests(ACPMethod.sessionLoad) == 1)
        rig.tearDown()
    }

    @Test func aPromptFromBeforeTheAgentWasMissedComesBack() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.session.send(text: "Hello")
        try await first.settled()
        first.quit()
        rig.helper.edit { $0.sessions = [:] }
        rig.helper.goOffline()
        let second = rig.launch()
        let starting = Task { await second.session.start() }
        try await waitUntil("it is ready") { second.session.phase.isReady }
        second.session.draft = "While offline"
        second.session.send()
        rig.helper.goOnline()
        await starting.value
        #expect(second.session.phase == .ready && second.session.draft == "While offline")
        #expect(rig.helper.heardPrompts == [])
        rig.tearDown()
    }

    // MARK: Prompts are sent once or handed back

    /// The next run of the app, with the machine offline.
    private func launchOffline(_ rig: RemoteChatRig) async throws -> (run: RemoteChatRig.Run, starting: Task<Void, Never>) {
        rig.helper.goOffline()
        let run = rig.launch()
        let starting = Task { await run.session.start() }
        try await waitUntil("it is ready") { run.session.phase.isReady }
        #expect(run.session.isWaitingForMachine)
        return (run, starting)
    }

    @Test(arguments: [true, false]) func aPromptThatWasStoppedBeforeItLeftIsHandedBack(isTogether: Bool) async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.session.send(text: "Hello")
        try await first.settled()
        first.quit()
        let (second, starting) = try await launchOffline(rig)
        second.session.draft = "Delete it all"
        #expect(second.session.send())
        // Stopped once it waits to be sent, or while it is still being put together.
        if !isTogether { try await waitUntil("it waits") { second.session.runningPrompt?.isSent == true } }
        second.session.draft = "Typed since"
        await second.session.cancel()
        try await second.settled()
        #expect(second.session.draft == "Delete it all\n\nTyped since" && second.session.transcript.readableItems == ["user: Hello", "agent: Re: Hello"])
        #expect(second.agentEvents == [.sessionStarted, .promptSubmitted, .turnInterrupted])
        second.quit()
        await starting.value

        rig.helper.goOnline()
        let third = try await rig.start()
        try await third.settled()
        third.session.send(text: "Next")
        try await third.settled()
        #expect(rig.helper.heardPrompts == ["Hello", "Next"] && rig.helper.session?.program.isCancelled == false)
        #expect(third.session.transcript.readableItems == ["user: Hello", "agent: Re: Hello", "user: Next", "agent: Re: Next"])
        rig.tearDown()
    }

    /// The same without quitting: the machine comes back, and another prompt is sent instead.
    @Test func aStoppedPromptStaysBackWhenTheMachineReturns() async throws {
        let rig = RemoteChatRig()
        try await rig.start().quit()
        let (run, starting) = try await launchOffline(rig)
        run.session.draft = "Wrong"
        run.session.send()
        await run.session.cancel()
        try await run.settled()
        run.session.draft = "Right"
        run.session.send()
        rig.helper.goOnline()
        await starting.value
        try await run.settled()
        #expect(rig.helper.heardPrompts == ["Right"] && run.session.transcript.readableItems == ["user: Right", "agent: Re: Right"])
        #expect(run.session.draft.isEmpty)
        rig.tearDown()
    }

    @Test func aStopFromBeforeTheMachineWasBackIsNotLost() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [ScriptedProgram.permission(0, tool: "a.swift")]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await first.settled()
        first.quit()
        let (second, starting) = try await launchOffline(rig)
        #expect(second.session.isTurnRunning)
        await second.session.cancel()
        second.quit()
        await starting.value
        #expect(rig.helper.session?.program.isCancelled == false)

        rig.helper.goOnline()
        let third = try await rig.start()
        #expect(third.session.permissionRequests.isEmpty && third.attentions == 0)
        try await third.settled()
        #expect(third.session.transcript.lastStopReason == .cancelled)
        func stops() -> Int {
            rig.helper.session?.program.heard.count { if case .notification(ACPMethod.sessionCancel, _) = $0 { true } else { false } } ?? 0
        }
        #expect(stops() == 1 && rig.helper.session?.program.answered == [.int(0)])
        third.session.send(text: "Next")
        try await third.settled()
        third.quit()
        // It was meant for that turn only.
        let fourth = try await rig.start()
        try await fourth.settled()
        #expect(stops() == 1 && fourth.session.lastAgentText == "Re: Next")
        rig.tearDown()
    }

    /// The machine was restarted while it was away, with the prompt still here.
    @Test(arguments: [false, true]) func aPromptTheAgentNeverGotIsHandedBack(isQuit: Bool) async throws {
        let rig = RemoteChatRig(ScriptedProgram(history: [ScriptedProgram.text("Old")]))
        let first = try await rig.start()
        first.session.send(text: "Hello")
        try await first.settled()
        rig.helper.goOffline()
        try await waitUntil("it knows") { first.session.isWaitingForMachine }
        first.session.draft = "A long prompt"
        #expect(first.session.send())
        try await waitUntil("it is on its way") { first.session.runningPrompt?.isSent == true }
        first.session.draft = "queued"
        first.session.send()
        rig.helper.edit { $0.sessions = [:] }
        var last = first
        if isQuit {
            // Only the queued one is still kept as one that waits. The prompts have their ids for keys.
            let queued = first.session.queuedPrompts[0].id.uuidString
            try await waitUntil("it is recorded") { ACPJournal.peek(at: rig.journalURL)?.notes.map(\.key).filter { UUID(uuidString: $0) != nil } == [queued] }
            first.quit()
            rig.helper.goOnline()
            last = try await rig.start()
        } else {
            rig.helper.goOnline()
            try await waitUntil("it ended") { first.session.phase.ending != nil }
            #expect(first.session.transcript.readableItems == ["user: Hello", "agent: Re: Hello"])
            #expect(first.session.draft == "A long prompt\n\nqueued")
            await first.session.retry()
        }
        #expect(last.session.phase == .ready && last.session.draft == "A long prompt\n\nqueued" && last.session.queuedPrompts.isEmpty)
        #expect(last.session.transcript.readableItems == ["agent: Old"] && !last.session.isTurnRunning)
        #expect(rig.helper.heardPrompts == [])
        rig.tearDown()
    }

    /// It may have done what it was asked, and the conversation says so. Asking twice is up to the user.
    @Test(arguments: [false, true]) func aPromptTheAgentGotIsNotHandedBack(isQuit: Bool) async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": []]))
        let first = try await rig.start()
        first.session.draft = "Go"
        first.session.send()
        try await waitUntil("it got there") { first.session.runningPrompt?.isDelivered == true }
        var last = first
        if isQuit { first.quit() }
        rig.helper.goOffline()
        rig.helper.edit { $0.sessions = [:] }
        rig.helper.goOnline()
        if isQuit {
            last = try await rig.start()
        } else {
            try await waitUntil("it ended") { first.session.phase.ending != nil }
            #expect(first.session.transcript.readableItems == ["user: Go"])
        }
        #expect(last.session.draft.isEmpty && last.session.queuedPrompts.isEmpty)
        rig.tearDown()
    }

    /// The prompt waits for the user to sign in, and the agent that refused it is gone by then.
    @Test func aRefusedPromptIsHandedBackWithoutItsAgent() async throws {
        let rig = RemoteChatRig(ScriptedProgram(refused: [ACPMethod.sessionPrompt: JSONRPCError(code: JSONRPCError.authenticationRequired, message: "no")]))
        let first = try await rig.start()
        first.session.draft = "Hello"
        first.session.send()
        try await waitUntil("it asks for a sign-in") { first.session.phase.failure != nil }
        first.quit()
        rig.helper.edit { $0.sessions = [:] }
        let second = try await rig.start()
        #expect(second.session.draft == "Hello" && second.session.transcript.readableItems == [] && rig.helper.heardPrompts == [])
        rig.tearDown()
    }

    /// The journal lost its end in a power cut, wherever that was.
    @Test func aJournalThatIsBehindIsNotBelieved() async throws {
        let whole = RemoteChatRig(conversation)
        let run = try await whole.start()
        run.session.send(text: "Fix it")
        try await run.settled()
        run.quit()
        let file = try Data(contentsOf: whole.journalURL)
        let known = try #require(whole.helper.session)
        #expect(known.confirmed > 0)
        for length in stride(from: 0, to: file.count - 1, by: 97) {
            let rig = RemoteChatRig(conversation)
            rig.knownSessionID = "s"
            try FileManager.default.createDirectory(at: rig.folder, withIntermediateDirectories: true)
            try file.prefix(length).write(to: rig.journalURL)
            var old = known
            old.meta = old.meta.replacingOccurrences(of: whole.chat.uuidString.lowercased(), with: rig.chat.uuidString.lowercased())
            let id = whole.helper.edit { $0.sessions.keys.first! }
            let left = old
            rig.helper.edit { $0.sessions = [id: left] }
            let next = try await rig.start()
            // A cut that only lost what was not confirmed can still go on. Any other has a new agent.
            if rig.helper.edit({ $0.ended.isEmpty }) {
                #expect(next.session.permissionRequests.count == 1 || next.session.isTurnRunning)
            } else {
                #expect(rig.helper.session?.program.requests(ACPMethod.sessionLoad) == 1 && !next.session.isTurnRunning, "cut at \(length)")
            }
            #expect(rig.helper.edit { $0.sessions.count == 1 && $0.mostAtOnce <= 1 })
            rig.tearDown()
        }
    }

    /// The machine has input the journal doesn't, although no output is missing.
    @Test func anAgentThatHeardMoreIsNotGoneOnWith() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.quit()
        rig.helper.edit { state in for id in state.sessions.keys { state.sessions[id]?.input += Data("\n".utf8) } }
        let second = try await rig.start()
        #expect(rig.helper.edit { $0.ended.count == 1 && $0.sessions.count == 1 && $0.mostAtOnce == 1 })
        #expect(second.session.phase == .ready)
        rig.tearDown()
    }

    /// Taken for gone, it would get a second agent beside it, both at work in the same folder.
    @Test func anAgentThatDoesNotAnswerIsWaitedFor() async throws {
        let retry = RemoteChatAgent.busyRetry
        RemoteChatAgent.busyRetry = .milliseconds(20)
        defer { RemoteChatAgent.busyRetry = retry }
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.quit()
        rig.helper.edit { $0.isStuck = true }
        let second = rig.launch()
        let starting = Task { await second.session.start() }
        try await waitUntil("the user is told") { second.session.notice != nil }
        #expect(second.session.isAttaching)
        #expect(rig.helper.edit { $0.ended.isEmpty && $0.sessions.count == 1 })
        rig.helper.edit { $0.isStuck = false }
        await starting.value
        #expect(second.session.phase == .ready && !second.session.isAttaching && second.session.notice == nil)
        #expect(rig.helper.edit { $0.ended.isEmpty && $0.sessions.count == 1 && $0.mostAtOnce == 1 })
        rig.tearDown()
    }

    @Test func anAgentThatDoesNotAnswerCanBeStopped() async throws {
        let retry = RemoteChatAgent.busyRetry
        RemoteChatAgent.busyRetry = .milliseconds(20)
        defer { RemoteChatAgent.busyRetry = retry }
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        rig.timing.cancelGrace = .milliseconds(50)
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.quit()
        rig.helper.edit { $0.isStuck = true }
        let second = rig.launch()
        let starting = Task { await second.session.start() }
        try await waitUntil("the user is told") { second.session.notice != nil }
        await second.session.cancel()
        try await waitUntil("Stop can end it") { second.session.isCancelIgnored }
        await second.session.cancel()
        await starting.value
        #expect(!second.session.isTurnRunning && !second.session.isAttaching && second.session.notice == nil)
        #expect(!second.session.phase.isReady)
        // Not started again, and gone once it answers.
        rig.helper.edit { $0.isStuck = false }
        try await waitUntil("it is ended") { rig.helper.edit { $0.sessions.isEmpty && $0.mostAtOnce == 1 } }
        #expect(!second.session.phase.isReady)
        rig.tearDown()
    }

    @Test func aPromptThatWasStoppedWhileItWasPutTogetherIsHandedBack() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.session.draft = "Delete it all"
        #expect(first.session.send())
        await first.session.cancel()
        first.quit()
        let second = try await rig.start()
        try await second.settled()
        #expect(rig.helper.heardPrompts == [] && second.session.draft == "Delete it all")
        rig.tearDown()
    }

    @Test func aRecordingIsOnlyUsableWithItsSessionOpen() {
        var past = ChatSession.Past()
        func isUsable(_ unanswered: String...) -> Bool {
            past.end = ACPPastEnd(unanswered: unanswered, isComplete: true)
            return past.isUsable
        }
        #expect(!isUsable())
        past.isInitialized = true
        #expect(!isUsable())
        past.hasSession = true
        #expect(isUsable() && isUsable(ACPMethod.sessionPrompt, ACPMethod.sessionList))
        // Opened again after a sign-in.
        #expect(!isUsable(ACPMethod.sessionLoad) && !isUsable(ACPMethod.sessionResume) && !isUsable(ACPMethod.sessionNew))
    }

    @Test func aLongConversationGoesOnWithoutItsBeginning() async throws {
        var steps: [ScriptedProgram.Step] = (0..<400).map { .update(ScriptedProgram.text("w\($0) ")) }
        steps.append(ScriptedProgram.permission(0, tool: "b.swift"))
        steps.append(.finish("end_turn"))
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Long": steps]))
        rig.limits = .init(size: 30_000, kept: 10_000)
        let first = try await rig.start()
        first.session.send(text: "Early")
        try await first.settled()
        first.session.send(text: "Long one")
        try await first.settled()
        let journal = try #require(first.session.journal)
        try await waitUntil("the journal is trimmed") { !journal.isTrimming }
        first.quit()
        #expect(try Data(contentsOf: rig.journalURL).count <= 30_000)
        let second = try await rig.start()
        #expect(second.session.isHistoryUnavailable && second.session.isTurnRunning)
        #expect(second.session.transcript.items.first?.message?.text == "Long one")
        #expect(second.session.lastAgentText?.hasSuffix("w399 ") == true)
        let request = try #require(second.session.permissionRequests.first)
        await second.session.respond(to: request, optionId: "allow")
        try await second.settled()
        #expect(second.turnsFinished == 1 && rig.helper.edit { $0.ended.isEmpty })
        rig.tearDown()
    }

    @Test func aStartThatBreaksInTheMiddleStartsOneAgent() async throws {
        let rig = RemoteChatRig()
        rig.helper.edit { $0.breaksAfterCreating = true }
        _ = try await rig.start()
        #expect(rig.helper.edit { $0.sessions.count == 1 && $0.ended.isEmpty && $0.mostAtOnce == 1 })
        rig.tearDown()
    }

    /// Quitting with the machine offline the whole time.
    @Test func aRunThatNeverSawTheAgentChangesNothing() async throws {
        let rig = RemoteChatRig(conversation)
        let first = try await rig.start()
        first.session.send(text: "Fix it")
        try await first.settled()
        first.session.draft = "queued"
        first.session.send()
        first.quit()
        rig.helper.goOffline()
        let second = rig.launch()
        let starting = Task { await second.session.start() }
        try await waitUntil("it is ready") { second.session.phase.isReady }
        #expect(second.session.isWaitingForMachine && second.session.permissionRequests.count == 1)
        second.session.draft = "also queued"
        second.session.send()
        second.quit()
        await starting.value
        rig.helper.goOnline()
        let third = try await rig.start()
        #expect(third.session.permissionRequests.count == 1 && third.session.queuedPrompts.map(\.text) == ["queued", "also queued"])
        #expect(rig.helper.edit { $0.ended.isEmpty } && rig.helper.session?.program.answered == [])
        rig.tearDown()
    }

    // MARK: Ending

    @Test func whatEndsTheChatEndsTheAgent() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        await first.session.shutDown(exitWithin: .seconds(60))
        #expect(rig.helper.edit { $0.sessions.isEmpty } && !FileManager.default.fileExists(atPath: rig.journalURL.path))

        // Before it was attached as well.
        let second = try await rig.start()
        second.quit()
        rig.helper.goOffline()
        let third = rig.launch()
        let starting = Task { await third.session.start() }
        try await waitUntil("it waits") { third.session.phase.isReady && third.session.isWaitingForMachine }
        await third.session.shutDown()
        await starting.value
        rig.helper.goOnline()
        try await waitUntil("the agent is ended") { rig.helper.edit { $0.sessions.isEmpty } }

        // A start that is cancelled.
        rig.helper.edit { $0.program.ignored = [ACPMethod.initialize] }
        let fourth = rig.launch()
        let cancelled = Task { await fourth.session.start() }
        try await waitUntil("it asks") { rig.helper.session?.program.requests(ACPMethod.initialize) == 1 }
        fourth.session.cancelStart()
        await cancelled.value
        try await waitUntil("the agent is ended") { rig.helper.edit { $0.sessions.isEmpty } }
        #expect(fourth.session.phase.failure != nil)
        // Trying again starts exactly one.
        rig.helper.edit { $0.program.ignored = [] }
        await fourth.session.retry()
        #expect(fourth.session.phase == .ready && rig.helper.edit { $0.sessions.count == 1 && $0.mostAtOnce == 1 })
        rig.tearDown()
    }

    /// A tab was closed and the app quit before its agent was ended. It must not be left running.
    @Test func quittingWhileAnAgentIsBeingEndedStillEndsIt() async throws {
        let rig = RemoteChatRig(ScriptedProgram(ignored: [ACPMethod.sessionPrompt]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        let registry = first.session.agentProcesses
        let ending = Task { await first.session.shutDown() }
        try await waitUntil("it is shutting down") { first.session.isShuttingDown }
        registry.terminateAll()
        await ending.value
        try await waitUntil("the agent is ended") { rig.helper.edit { $0.sessions.isEmpty } }
        rig.tearDown()
    }

    @Test func straysAreEnded() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.quit()
        let run = rig.launch()
        try await waitUntil("it is connected") { run.machine.phase.isUp }
        try await run.machine.createSession(.init(id: "shell", kind: .stdio, note: "something else"))
        rig.helper.edit { state in
            var errand = PretendHelper.Session(program: ScriptedProgram())
            errand.meta = #"{"owner":"\#(RemoteChatRig.machineID.uuidString.lowercased())","note":"errand of-another-run"}"#
            state.sessions["errand"] = errand
        }
        try await RemoteChatAgent.endStrays(on: run.machine, keeping: nil)
        #expect(rig.helper.edit { $0.sessions["errand"] == nil && $0.sessions.count == 2 })
        try await RemoteChatAgent.endStrays(on: run.machine, keeping: [rig.chat])
        #expect(rig.helper.edit { $0.sessions.count } == 2)
        try await RemoteChatAgent.endStrays(on: run.machine, keeping: [])
        #expect(rig.helper.edit { Array($0.sessions.keys) } == ["shell"])
        RemoteChatAgent.removeJournals(in: rig.folder, keeping: [rig.chat])
        #expect(FileManager.default.fileExists(atPath: rig.journalURL.path))
        RemoteChatAgent.removeJournals(in: rig.folder, keeping: [])
        #expect(!FileManager.default.fileExists(atPath: rig.journalURL.path))
        rig.tearDown()
    }

    @Test func anErrandEndsWithTheApp() async throws {
        let rig = RemoteChatRig()
        let run = rig.launch()
        let connect = RemoteChatAgent.errand(on: run.machine)
        let connection = try await connect(RemoteChatRig.launch, run.session.configuration!.workingDirectory)
        #expect(connection.letGo == nil && connection.journal == nil && rig.helper.session != nil)
        connection.terminateNow()
        try await waitUntil("it is gone") { rig.helper.edit { $0.sessions.isEmpty } }
        rig.tearDown()
    }

    /// The machine got another address, and with it another connection.
    @Test func anErrandLeftOnAnOldConnectionIsEnded() async throws {
        let rig = RemoteChatRig()
        let folder = rig.launch().session.configuration!.workingDirectory
        let old = rig.runs[0].machine
        let first = try await RemoteChatAgent.errand(on: old)(RemoteChatRig.launch, folder)
        let left = try #require(rig.helper.edit { $0.sessions.keys.first })
        // Another agent of the same run of the app is none of its business.
        let second = try await RemoteChatAgent.errand(on: old)(RemoteChatRig.launch, folder)
        #expect(rig.helper.edit { $0.sessions.count } == 2)
        old.disconnect()

        let new = rig.launch().machine
        let third = try await RemoteChatAgent.errand(on: new)(RemoteChatRig.launch, folder)
        #expect(rig.helper.edit { $0.sessions.count == 1 && $0.sessions[left] == nil })
        withExtendedLifetime((first, second)) {}
        third.terminateNow()
        try await waitUntil("it is gone") { rig.helper.edit { $0.sessions.isEmpty } }
        rig.tearDown()
    }

    // MARK: The machine

    @Test func startsThereWithNothingFromHere() async throws {
        let rig = RemoteChatRig()
        _ = try await rig.start()
        let session = try #require(rig.helper.session)
        #expect(session.argv == RemoteChatRig.launch.machineArguments && session.argv.suffix(2) == ["/opt/agent", "--acp"] && session.folder == "/home/me/repo")
        #expect(session.environment == ["KEY": "1", "ARCHIPEL_SESSION_ID": nil, "ARCHIPEL_SOCKET": nil])
        rig.tearDown()

        let machine = rig.launch().machine
        let connect = RemoteChatAgent.errand(on: machine)
        await #expect(throws: RemoteFolderError.self) { _ = try await connect(RemoteChatRig.launch, "/Users/me/repo") }
        // A program found on this Mac, and one found on another machine.
        for launch in [
            ChatLaunch(executable: URL(filePath: "/opt/agent")),
            ChatLaunch(executable: RemoteChatRig.launch.executable, place: ChatLaunchPlace(machine: UUID())),
        ] {
            await #expect(throws: RemoteFolderError.self) { _ = try await connect(launch, rig.runs.last!.session.configuration!.workingDirectory) }
        }
        machine.disconnect()
    }

    /// Longer than every limit there is.
    @Test func anOfflineMachineIsNotAFailure() async throws {
        // The limit also runs while the machine is still there and once it is back. A busy Mac may need a longer one.
        for limit in [1, 5, 20] {
            let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]], ignored: [ACPMethod.initialize]))
            rig.timing = .init(request: .seconds(limit), cancelGrace: .milliseconds(30))
            let first = rig.launch()
            let starting = Task { await first.session.start() }
            try await waitUntil("it asks") {
                rig.helper.session?.program.requests(ACPMethod.initialize) == 1 || first.session.phase.failure != nil
            }
            rig.helper.goOffline()
            try await waitUntil("it knows") { first.session.isWaitingForMachine || first.session.phase.failure != nil }
            guard first.session.phase.failure == nil else {
                rig.tearDown()
                continue
            }
            try await waitUntil("the limit came", timeout: .seconds(60)) { first.session.heldDeadlines == 1 }
            #expect(first.session.phase == .starting(.connecting))
            rig.helper.goOnline()
            try await waitUntil("it is back") { !first.session.isWaitingForMachine }
            rig.helper.say(#"{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":1}}"#)
            await starting.value
            guard first.session.phase.failure == nil else {
                rig.tearDown()
                continue
            }
            #expect(first.session.phase == .ready)

            // In a turn, and with a cancel the agent can't hear.
            first.session.send(text: "Go")
            try await waitUntil("it answers") { first.session.lastAgentText == "One" }
            rig.helper.goOffline()
            try await waitUntil("it knows") { first.session.isWaitingForMachine }
            await first.session.cancel()
            try await waitUntil("the limit came") { first.session.heldDeadlines == 2 }
            #expect(first.session.isTurnRunning && first.session.isCancelling && !first.session.isCancelIgnored)
            rig.helper.goOnline()
            try await first.settled()
            #expect(first.session.transcript.lastStopReason == .cancelled)
            try await waitUntil("it is back") { !first.session.isWaitingForMachine }
            rig.tearDown()
            return
        }
        Issue.record("the start failed with every limit")
    }

    /// The other way round: a machine that is there keeps the limits as they were.
    @Test func aSilentAgentOnAReachableMachineStillFails() async throws {
        for _ in 0..<3 {
            let rig = RemoteChatRig(ScriptedProgram(ignored: [ACPMethod.initialize], stderr: "no config\nstuck"))
            rig.timing = .init(request: .milliseconds(200))
            let run = rig.launch()
            await run.session.start()
            let failure = try #require(run.session.phase.failure)
            rig.tearDown()
            // The error output is only waited for briefly, which can be too short on a busy Mac.
            guard let details = failure.details, !details.isEmpty else { continue }
            #expect(details == "no config\nstuck")
            return
        }
        Issue.record("the error output never came")
    }

    @Test func aStartWaitsForTheMachineAndCanBeCancelled() async throws {
        let rig = RemoteChatRig()
        rig.helper.goOffline()
        let run = rig.launch()
        let starting = Task { await run.session.start() }
        try await waitUntil("it waits") { run.session.isWaitingForMachine && run.session.phase == .starting(.connecting) }
        run.session.cancelStart()
        await starting.value
        #expect(run.session.phase.failure != nil)
        let again = Task { await run.session.retry() }
        try await waitUntil("it waits") { run.session.phase == .starting(.connecting) }
        rig.helper.goOnline()
        await again.value
        #expect(run.session.phase == .ready && rig.helper.edit { $0.mostAtOnce } == 1)
        rig.tearDown()
    }

    @Test func anExitSaysWhy() async throws {
        for _ in 0..<3 {
            let rig = RemoteChatRig(ScriptedProgram(exitsAt: [ACPMethod.sessionPrompt], stderr: "out of memory"))
            let run = try await rig.start()
            run.session.send(text: "Go")
            try await waitUntil("it ended") { run.session.phase.ending != nil }
            let ending = try #require(run.session.phase.ending)
            #expect(ending.exitCode == 3)
            try await waitUntil("it is cleared away") { rig.helper.edit { $0.sessions.isEmpty } }
            #expect(!FileManager.default.fileExists(atPath: rig.journalURL.path))
            rig.tearDown()
            // The error output is only waited for briefly, which can be too short on a busy Mac.
            guard let details = ending.details, !details.isEmpty else { continue }
            #expect(details == "out of memory")
            return
        }
        Issue.record("the error output never came")
    }

    @Test func anAgentThatExitedMeanwhileSaysSo() async throws {
        for _ in 0..<3 {
            let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
            let first = try await rig.start()
            first.session.send(text: "Go")
            try await waitUntil("it answers") { first.session.lastAgentText == "One" }
            first.quit()
            rig.helper.say(ScriptedProgram.update(ScriptedProgram.text(" more")))
            rig.helper.exit(7, stderr: "crashed")
            let second = rig.launch()
            await second.session.start()
            try await waitUntil("it ended") { second.session.phase.ending != nil }
            #expect(second.session.lastAgentText == "One more")
            #expect(second.agentEvents == [.sessionStarted, .activity, .processExited(code: 7)])
            rig.tearDown()
            // The error output is only waited for briefly, which can be too short on a busy Mac.
            guard let details = second.session.phase.ending?.details, !details.isEmpty else { continue }
            #expect(details == "crashed")
            return
        }
        Issue.record("the error output never came")
    }

    // MARK: A machine that means harm

    @Test func garbageOnlyHurtsItsOwnChat() async throws {
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [.update(ScriptedProgram.text("One"))]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await waitUntil("it answers") { first.session.lastAgentText == "One" }
        first.quit()
        rig.helper.edit { state in
            for id in state.sessions.keys { state.sessions[id]?.output += Data([0, 255, 254, 10]) + Data(repeating: 0x7B, count: 300_000) + Data([10]) }
        }
        rig.helper.say(
            #"{"id":77,"result":{}}"#, #"{"id":0,"result":{"protocolVersion":99}}"#, #"{"id":"2","result":{"stopReason":"end_turn"}}"#,
            #"{"id":-1,"method":"session/request_permission","params":{"sessionId":"other","toolCall":{"toolCallId":"x"},"options":[]}}"#,
            ScriptedProgram.update(ScriptedProgram.text("not yours"), session: "other"),
            ScriptedProgram.update(ScriptedProgram.text(" two"))
        )
        let second = try await rig.start()
        try await waitUntil("it caught up") { second.session.lastAgentText == "One two" }
        #expect(second.session.isTurnRunning && second.session.permissionRequests.isEmpty && second.session.phase == .ready)
        try await waitUntil("the stray request is refused") { rig.helper.session?.program.answered == [.int(-1)] }
        rig.tearDown()
    }

    /// What it said is in the journal by the time anything goes wrong with it, so it would go wrong in
    /// every run from then on.
    @Test func whatNobodyCouldShowDoesNoHarmInAnyRun() async throws {
        let deep = String(repeating: ">", count: 20_000), long = String(repeating: "word ", count: 500_000)
        let rig = RemoteChatRig(ScriptedProgram(turns: ["Go": [
            .update(ScriptedProgram.text(deep)),
            .update(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"Read","status":"completed"}"#),
            .update(ScriptedProgram.text(long)), .update(ScriptedProgram.text(long)),
            .finish("end_turn"),
        ]]))
        let first = try await rig.start()
        first.session.send(text: "Go")
        try await first.settled(timeout: .seconds(120))
        let items = first.session.transcript.items
        #expect(items.count == 4 && items.allSatisfy { $0.message?.text.utf8.count ?? 0 < 2 << 20 })
        first.quit()
        let second = try await rig.start()
        #expect(second.session.transcript.items == items)
        for item in items { #expect(!ChatFindSearch.fields(of: item, workingDirectory: nil).isEmpty) }
        rig.tearDown()
    }

    /// It says there is far more to come than there is. The chat works, and at worst nobody hears of it.
    @Test func claimsAboutTheBacklogDoNotStopTheChat() async throws {
        let rig = RemoteChatRig()
        let first = try await rig.start()
        first.quit()
        rig.helper.edit { $0.claimedOutput = 1 << 62 }
        let second = try await rig.start()
        second.session.send(text: "Hello")
        try await second.settled()
        #expect(second.session.lastAgentText == "Re: Hello")
        rig.tearDown()
    }
}

private extension RemoteMachine.Phase {
    var isUp: Bool { if case .connected = self { true } else { false } }
}
