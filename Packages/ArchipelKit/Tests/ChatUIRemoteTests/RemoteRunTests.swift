@testable import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import GitKit
import RemoteFolderKit
@testable import RemoteKit
import Testing
import TestSupport

/// Whole runs in a worktree on another machine, from the engine down to the frames of the connection
/// and a real git, with that connection breaking at every possible moment.
@MainActor
@Suite(.aFewAtATime, .timeLimit(.minutes(20)))
struct RemoteRunTests {
    // MARK: Losing the connection

    /// Breaks once at each thing any agent is sent. No step may fail or be done twice for it.
    @Test func aConnectionThatBreaksInAnyTurnCostsNothing() async throws {
        let whole = try await RunRig()
        try await whole.finish()
        let count = whole.heard.withLock { $0 }
        #expect(count >= 9, "\(count)")
        for moment in 1...count {
            let rig = try await RunRig(breakingAtInput: moment)
            try await rig.finish("input \(moment) of \(count)")
            // At the last input the run can be over before the break.
            try await waitUntil("it broke") { rig.outages.withLock { $0 } > 0 }
            #expect(rig.outages.withLock { $0 } == 1, "input \(moment)")
        }
    }

    enum Loss: CaseIterable { case question, answer }

    /// The same for each git command, which has either not begun or already done its work.
    @Test(arguments: [CheckpointMode.snapshots, .commits], Loss.allCases)
    func aConnectionThatBreaksInAnyCheckpointCostsNothing(_ mode: CheckpointMode, _ loss: Loss) async throws {
        let whole = try await RunRig(mode: mode)
        try await whole.finish()
        let count = whole.commands.withLock { $0 }
        #expect(count >= 3)
        for moment in 1...count {
            let rig = try await RunRig(mode: mode, breakingAtCommand: moment, losing: loss)
            try await rig.finish("command \(moment) of \(count)")
            #expect(rig.outages.withLock { $0 } == 1, "command \(moment)")
        }
    }

    @Test func aRunStartedOfflineWaits() async throws {
        let rig = try await RunRig()
        rig.goOffline()
        rig.engine.submitGoal("Build it")
        try await waitUntil("it waits") { rig.engine.isWaitingForMachine && rig.runtime.chats.values.first?.isWaitingForMachine == true }
        #expect(rig.engine.run.hold == nil && rig.helper.edit { $0.sessions.isEmpty })
        rig.goOnline()
        try await rig.finish()
    }

    @Test func aStoppedRunLeavesNothingWhenItsMachineIsBack() async throws {
        let rig = try await RunRig(holdingWorker: true)
        rig.engine.submitGoal("Build it")
        try await waitUntil("the worker asks") { !rig.engine.pendingPermissions.isEmpty }
        rig.goOffline()
        try await waitUntil("it knows") { rig.engine.isWaitingForMachine }
        rig.engine.stop()
        #expect(rig.engine.run.phase == .stopped)
        rig.goOnline()
        try await waitUntil("the agents are ended") { rig.helper.edit { $0.sessions.isEmpty } }
    }

    // MARK: Leaving

    /// Quitting blocks the main actor until the process is gone, so there is no later.
    @Test func quittingEndsTheAgentsAndTheNextRunGoesOn() async throws {
        let rig = try await RunRig(holdingWorker: true)
        rig.engine.submitGoal("Build it")
        try await waitUntil("the worker asks") { !rig.engine.pendingPermissions.isEmpty }
        #expect(rig.helper.edit { $0.sessions.count } > 0)
        rig.runtime.terminateAll()
        // Not all of them, which would be those of the tests beside this one too.
        RemoteChatAgent.endErrands(on: rig.machine, limit: .seconds(60))
        rig.machine.disconnect()
        #expect(rig.helper.edit { $0.sessions.isEmpty })

        // An agent the app never got to end, as after a crash. It must not work beside the new one.
        rig.helper.edit { state in
            var stray = PretendHelper.Session(program: ScriptedProgram())
            stray.meta = #"{"owner":"\#(rig.id.uuidString.lowercased())","note":"errand of-another-run"}"#
            state.sessions["stray"] = stray
        }
        try rig.relaunch()
        #expect(rig.engine.run.hold == .interrupted)
        rig.engine.resume()
        try await waitUntil("the worker asks again") { !rig.engine.pendingPermissions.isEmpty }
        #expect(rig.helper.edit { $0.sessions["stray"] == nil && $0.ended["stray"] != nil })
        rig.engine.answer(rig.engine.pendingPermissions[0].id, optionID: "allow")
        try await rig.finish(prompts: nil)
    }

    @Test func quittingWithoutAConnectionDoesNotHang() async throws {
        let rig = try await RunRig(holdingWorker: true)
        rig.engine.submitGoal("Build it")
        try await waitUntil("the worker asks") { !rig.engine.pendingPermissions.isEmpty }
        rig.goOffline()
        rig.runtime.terminateAll()
        #expect(ContinuousClock().measure { RemoteChatAgent.endErrands(on: rig.machine, limit: .seconds(1)) } < .seconds(60))
    }

    // MARK: Permissions

    /// The agent asks about a file by its path over there, which means nothing on this Mac.
    @Test func anEditInsideTheWorktreeIsAllowedWithoutAsking() async throws {
        let rig = try await RunRig(asking: "/home/repo/new.txt")
        try await rig.finish()
        #expect(rig.helper.edit { $0.ended.values.contains { $0.program.answered == [.int(7)] } })
        let outside = try await RunRig(asking: "/home/elsewhere.txt")
        outside.engine.submitGoal("Build it")
        try await waitUntil("the user is asked") { !outside.engine.pendingPermissions.isEmpty }
    }
}

/// A run, its machine and what goes wrong with that.
@MainActor
private final class RunRig {
    let place: PretendMachine
    let helper = PretendHelper()
    let id: UUID
    let machine: RemoteMachine
    let store: RunStore
    let folder = FileManager.default.temporaryDirectory.appending(path: "remote-run-\(UUID().uuidString)")
    private(set) var runtime: ChatRunRuntime
    private(set) var engine: RunEngine
    let heard = Locked(0), commands = Locked(0), outages = Locked(0)
    private let isOnline: Locked<Bool>
    private let breakOff: @Sendable () -> Void
    private let makeRuntime: @MainActor () -> ChatRunRuntime
    private let workspace: GitRunWorkspace

    /// `/home` in `asking` stands for the machine's.
    init(
        mode: CheckpointMode = .snapshots, breakingAtInput: Int? = nil, breakingAtCommand: Int? = nil, losing loss: RemoteRunTests.Loss = .question,
        holdingWorker: Bool = false, asking: String? = nil
    ) async throws {
        place = try await PretendMachine()
        try await place.sh("mkdir repo; cd repo; git init -q; git symbolic-ref HEAD refs/heads/main; git config user.name x; git config user.email x@example.invalid; echo one > a; git add .; git commit -q -m first")
        let (home, real) = (place.home, place.id)
        let (helper, heard, commands, outages, online) = (helper, heard, commands, outages, Locked(true))
        isOnline = online
        let breakOff: @Sendable () -> Void = {
            online.withLock { $0 = false }
            outages.withLock { $0 += 1 }
            helper.goOffline()
        }
        self.breakOff = breakOff

        let id = ScriptedMachine.register { command in
            guard online.withLock({ $0 }) else { throw RemoteCommandError.notConnected }
            // The login shell is asked about once and at no fixed moment.
            let isGit = command.argv.contains { $0.contains("git") } && !command.argv.contains { $0.contains("\u{1}") }
            let number = isGit ? commands.withLock { $0 += 1; return $0 } : 0
            if number == breakingAtCommand, loss == .question {
                breakOff()
                throw RemoteError.disconnected("")
            }
            let output = try await RemoteCommandRunners.run(command, on: real)
            if number == breakingAtCommand {
                breakOff()
                throw RemoteError.disconnected("")
            }
            return output
        }
        self.id = id
        let root = RemotePath(machine: id, absolutePath: home + "/repo")!.url(isDirectory: true)

        func says(_ text: String) -> ScriptedProgram.Step {
            .update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":\#(String(decoding: try! JSONEncoder().encode(text), as: UTF8.self))}}"#)
        }
        let plan = #"{"summary":"s","milestones":[{"id":"M1","title":"m","goal":"g","tasks":[{"id":"T1","title":"t","instructions":"i","kind":"write","dependsOn":[],"acceptanceChecks":["c"]}]}]}"#
        let handoff = #"{"status":"done","summary":"did it","filesTouched":["new.txt"],"checks":[{"check":"c","outcome":"pass"}]}"#
        let findings = #"{"verdict":"pass","summary":"fine","findings":[]}"#
        var work: [ScriptedProgram.Step] = [says("```archipel-handoff\n\(handoff)\n```"), .finish("end_turn")]
        let path = asking.map { $0.replacing("/home", with: home) }
        if holdingWorker || path != nil {
            let kind = holdingWorker ? "execute" : "edit"
            work.insert(.ask(id: 7, #"{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"t","title":"Edit","kind":"\#(kind)","status":"pending","locations":[{"path":"\#(path ?? "/x")"}]},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"}]}}"#), at: 0)
        }
        helper.edit { state in
            state.program = ScriptedProgram(turns: [
                "[archipel:planner]": [says("```archipel-plan\n\(plan)\n```"), .finish("end_turn")],
                "[archipel:worker]": work,
                "[archipel:reviewer]": [says("```archipel-findings\n\(findings)\n```"), .finish("end_turn")],
            ])
            state.onProgress = { _, input in
                guard let input else { return nil }
                if input.range(of: Data("[archipel:worker]".utf8)) != nil { try? "new\n".write(toFile: home + "/repo/new.txt", atomically: true, encoding: .utf8) }
                // Not from here, where the helper is in the middle of it.
                if heard.withLock({ $0 += 1; return $0 }) == breakingAtInput { Task { breakOff() } }
                return nil
            }
        }

        let machine = RemoteMachine(
            Machine(id: id, name: "far", destination: SSHDestination("far")!), timing: .init(delays: [.milliseconds(5)]), onQuestion: { _ in nil },
            connect: { _, _ in try await helper.connect() }
        )
        self.machine = machine
        makeRuntime = {
            ChatRunRuntime(makeChat: { _, folder, resuming in
                var configuration = ChatSession.Configuration(
                    agentName: "Far Agent", workingDirectory: ChatHistory.agentFolder(folder.path(percentEncoded: false)), existingAgentSessionID: resuming,
                    clientInfo: Implementation(name: "archipel-tests", version: "1"),
                    resolveLaunch: { _ in
                        ChatLaunch(executable: RemotePath(machine: id, absolutePath: "/opt/agent")!.url(isDirectory: false), place: ChatLaunchPlace(machine: id))
                    },
                    timing: ChatSession.Timing(request: .seconds(20), loadSession: .seconds(20), cancelGrace: .seconds(20))
                )
                configuration.listFiles = { _ in [] }
                RemoteChatAgent.configureErrand(&configuration, on: machine)
                return ChatSession(configuration: configuration)
            }, modes: AccessModes(["fake": [.explore: ["plan"], .readOnly: ["plan"], .edit: ["ask"]]]))
        }
        workspace = GitRunWorkspace(root: root, git: GitClient(), isReachable: { if case .connected = machine.phase { true } else { false } }, settling: .seconds(120))
        store = RunStore(root: folder)
        let role = RoleAssignment(agent: AgentKind(rawValue: "fake"))
        let run = OrchestratorRun(
            goal: "", settings: RunSettings(autonomy: .handsOff, requiresPlanApproval: false, roles: [.planner: role, .worker: role, .reviewer: role], checkpointMode: mode),
            workspaceRoot: root
        )
        runtime = makeRuntime()
        engine = RunEngine(run: run, runtime: runtime, workspace: workspace, store: store)
        machine.connect()
        try await waitUntil("it is connected") { if case .connected = machine.phase { true } else { false } }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func goOffline() { breakOff() }

    func goOnline() {
        isOnline.withLock { $0 = true }
        helper.goOnline()
    }

    /// The app is started again.
    func relaunch() throws {
        runtime = makeRuntime()
        engine = RunEngine(run: try store.load(engine.run.id), runtime: runtime, workspace: workspace, store: store)
        machine.connect()
        engine.relaunched()
    }

    /// Lets the run finish, with the machine back whenever the engine has noticed that it was gone.
    func finish(_ what: Comment = "", prompts: Int? = 3, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        engine.submitGoal("Build it")
        try await waitUntil("the run completes, \(what)", timeout: .seconds(180), sourceLocation: sourceLocation) {
            if !isOnline.withLock({ $0 }), engine.isWaitingForMachine { goOnline() }
            return engine.run.phase == .completed || engine.run.hold != nil
        }
        let run = engine.run
        #expect(run.phase == .completed && run.hold == nil, what, sourceLocation: sourceLocation)
        if let prompts {
            #expect(run.attempts.allSatisfy { $0.failure == nil }, what, sourceLocation: sourceLocation)
            #expect(run.attempts.count == 1 && run.agentSessions.count == prompts && helper.heardPrompts.count == prompts, what, sourceLocation: sourceLocation)
        }
        #expect(helper.edit { $0.violations } == [], what, sourceLocation: sourceLocation)
        try await waitUntil("the agents are ended, \(what)", sourceLocation: sourceLocation) {
            // The connection can also break right after the last word.
            if !isOnline.withLock({ $0 }) { goOnline() }
            return helper.edit { $0.sessions.isEmpty }
        }

        // The user's index, branch and commits are as the mode promises, and the run's points are right.
        let end = try #require(run.attempts.last?.endCheckpoint), base = try #require(run.baseCheckpoint)
        let state = try await place.sh("cd repo; git diff --name-only \(base) \(end); git rev-list --count HEAD; git diff --cached --name-only; git for-each-ref refs/archipel | wc -l | tr -d ' '; git status --porcelain")
        #expect(state == (run.settings.checkpointMode == .commits ? "new.txt\n2\n1\n" : "new.txt\n1\n2\n?? new.txt\n"), what, sourceLocation: sourceLocation)
        machine.disconnect()
    }
}
