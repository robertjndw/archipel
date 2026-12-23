import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import GitKit
import RemoteFolderKit
import RemoteKit
import Testing
import TestSupport

/// A stand-in agent that does what a run asks of it: works in the folder it was started in, edits
/// files, and reads the diff it is told to review. In every turn it waits for `~/go`, and takes it.
private let standIn = #"""
import json, os, re, subprocess, sys, time

def say(message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)

def text(words):
    say({"method": "session/update", "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": words}}}})

def block(kind, value):
    return "```archipel-" + kind + "\n" + json.dumps(value) + "\n```"

def log(line):
    with open(os.path.expanduser("~/log"), "a") as file:
        file.write(line + "\n")

for line in sys.stdin:
    message = json.loads(line)
    method, number = message.get("method"), message.get("id")
    if method == "initialize":
        say({"id": number, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method == "session/new":
        log("new " + message["params"]["cwd"] + " " + os.getcwd() + " " + json.dumps(message["params"]["mcpServers"]))
        say({"id": number, "result": {"sessionId": "s", "modes": {"currentModeId": "ask", "availableModes": [{"id": "ask", "name": "Ask"}, {"id": "plan", "name": "Plan"}]}}})
    elif method == "session/prompt":
        prompt = message["params"]["prompt"][0]["text"]
        role = re.match(r"\[archipel:(\w+)\]", prompt).group(1)
        place = re.search(r"(?:Repository|Worktree): (.*)", prompt).group(1)
        log(role + " " + place)
        while not os.path.exists(os.path.expanduser("~/go")):
            time.sleep(0.02)
        os.remove(os.path.expanduser("~/go"))
        if role == "planner":
            tasks = [{"id": f"T{n}", "title": f"t{n}", "instructions": f"i{n}", "kind": "write", "dependsOn": [], "acceptanceChecks": ["c"]} for n in (1, 2)]
            text(block("plan", {"summary": "s", "milestones": [{"id": "M1", "title": "m", "goal": "g", "tasks": tasks}]}))
        elif role == "worker":
            name = "file " + re.search(r"Your task: (T\d)", prompt).group(1)
            with open(os.path.join(place, name), "w") as file:
                file.write("work\n")
            text(block("handoff", {"status": "done", "summary": "ok", "filesTouched": [name], "checks": [{"check": "c", "outcome": "pass"}]}))
        else:
            first, second = re.search(r"git diff (\w+) (\w+)", prompt).groups()
            names = subprocess.run(["git", "diff", "--name-only", first, second], capture_output=True, text=True).stdout.split("\n")
            log("reviewed " + ",".join(name for name in names if name))
            text(block("findings", {"verdict": "pass", "summary": "ok", "findings": []}))
        say({"id": number, "result": {"stopReason": "end_turn"}})
    elif number is not None and method:
        say({"id": number, "result": {}})
"""#

/// A whole run over a real ssh connection on a machine of RemoteHelper/harness/rig.sh, which has to be
/// `linux` or named by `ARCHIPEL_CHAT_MACHINE`. By hand: `ARCHIPEL_SSH_RIG` is the rig's folder.
@MainActor
@Suite(.serialized, .enabled(if: Rig.folder != nil), .timeLimit(.minutes(3)))
struct RemoteRunRigTests {
    private func setUp(_ remote: Remote) async throws {
        try await remote.connect()
        let script = Data(standIn.utf8).base64EncodedString()
        _ = try await remote.sh(#"""
            rm -rf ~/run-repo ~/run-tree ~/log ~/go; echo '\#(script)' | base64 -d > ~/standin.py
            mkdir ~/run-repo; cd ~/run-repo; git init -q; git symbolic-ref HEAD refs/heads/main; git config user.name x; git config user.email x@example.invalid
            echo ignored > .gitignore; echo one > a; git add .; git commit -q -m first; git worktree add -q ../run-tree -b run; echo mine > ../run-tree/mine; echo x > ../run-tree/ignored
            """#)
    }

    private func run(on remote: Remote, mode: CheckpointMode) async throws -> (RunEngine, ChatRunRuntime, URL) {
        let home = try await remote.sh("printf %s \"$HOME\"")
        let id = remote.id, machine = remote.machine!
        let runtime = ChatRunRuntime(makeChat: { _, folder, resuming in
            var configuration = ChatSession.Configuration(
                agentName: "Stand-in", workingDirectory: ChatHistory.agentFolder(folder.path(percentEncoded: false)), existingAgentSessionID: resuming,
                clientInfo: Implementation(name: "archipel-rig", version: "1"),
                resolveLaunch: { _ in
                    ChatLaunch(
                        executable: RemotePath(machine: id, absolutePath: "/usr/bin/python3")!.url(isDirectory: false), arguments: [home + "/standin.py"],
                        place: ChatLaunchPlace(machine: id)
                    )
                }
            )
            configuration.listFiles = { _ in [] }
            RemoteChatAgent.configureErrand(&configuration, on: machine)
            return ChatSession(configuration: configuration)
        }, modes: AccessModes(["fake": [.explore: ["plan"], .readOnly: ["plan"], .edit: ["ask"]]]))
        let root = RemotePath(machine: id, absolutePath: home + "/run-tree")!.url(isDirectory: true)
        let role = RoleAssignment(agent: AgentKind(rawValue: "fake"))
        let engine = RunEngine(
            run: OrchestratorRun(
                goal: "", settings: RunSettings(autonomy: .handsOff, requiresPlanApproval: false, roles: [.planner: role, .worker: role, .reviewer: role], checkpointMode: mode),
                workspaceRoot: root
            ),
            runtime: runtime,
            workspace: GitRunWorkspace(root: root, git: GitClient(), isReachable: { if case .connected = machine.phase { true } else { false } }),
            store: RunStore(root: remote.directory.appending(path: "runs"))
        )
        return (engine, runtime, root)
    }

    /// As when the network goes: nothing says goodbye. The app registers its commands with every
    /// connection.
    private func cut(_ remote: Remote, _ engine: RunEngine) async throws {
        _ = try? await remote.sh("pkill -u \"$(id -u)\" sshd")
        try await waitUntil("the engine knows", timeout: .seconds(30)) { engine.isWaitingForMachine }
        try await waitUntil("it is back", timeout: .seconds(60)) { !engine.isWaitingForMachine }
    }

    @Test(arguments: [CheckpointMode.snapshots, .commits]) func aRunWorksThereAndSurvivesLostConnections(_ mode: CheckpointMode) async throws {
        let remote = try Remote()
        defer { remote.close() }
        try await setUp(remote)
        if mode == .commits { _ = try await remote.sh("rm ~/run-tree/mine") }
        let (engine, runtime, root) = try await run(on: remote, mode: mode)
        engine.submitGoal("Build it")
        for role in [RunRole.planner, .worker, .worker, .reviewer] {
            try await waitUntil("a \(role) works", timeout: .seconds(30)) { engine.run.agentSessions.last?.role == role && runtime.chats.values.contains(where: \.isTurnRunning) }
            try await cut(remote, engine)
            let sessions = engine.run.agentSessions.count
            _ = try await remote.sh("touch ~/go")
            try await waitUntil("the \(role) is done", timeout: .seconds(30)) { engine.run.agentSessions.count > sessions || !engine.run.isActive || engine.run.hold != nil }
            #expect(engine.run.hold == nil)
        }
        try await waitUntil("the run completes", timeout: .seconds(30)) { engine.run.phase == .completed }
        #expect(engine.run.attempts.count == 2 && engine.run.attempts.allSatisfy { $0.failure == nil })

        let place = RemotePath(root)!.absolutePath
        let log = try await remote.sh("cat ~/log")
        let new = "new \(place) \(place) []\n"
        #expect(log == "\(new)planner \(place)\n\(new)worker \(place)\n\(new)worker \(place)\n\(new)reviewer \(place)\nreviewed file T1,file T2\n")
        let state = try await remote.sh("cd ~/run-tree; git status --porcelain; git rev-list --count HEAD; git diff --cached --name-only; cat ignored")
        #expect(state == (mode == .commits ? "3\nx\n" : "?? \"file T1\"\n?? \"file T2\"\n?? mine\n1\nx\n"))
        try await GitClient().deleteRefs(under: GitClient.checkpointRefPrefix(runID: engine.run.id), in: root)
        #expect(try await remote.sh("cd ~/run-repo; git for-each-ref refs/archipel") == "")
        try await waitUntil("the agents are ended") { runtime.chats.keys.allSatisfy { !runtime.isOpen($0) } }
        #expect(try await remote.sh("pgrep -f '[s]tandin.py' || echo none") == "none\n")
    }

    /// Nothing asynchronous runs any more once the app quits.
    @Test func quittingEndsTheAgents() async throws {
        let remote = try Remote()
        defer { remote.close() }
        try await setUp(remote)
        let (engine, runtime, _) = try await run(on: remote, mode: .snapshots)
        engine.submitGoal("Build it")
        try await waitUntil("the planner works", timeout: .seconds(30)) { runtime.chats.values.contains(where: \.isTurnRunning) }
        #expect(try await remote.sh("pgrep -f '^/usr/bin/python3.*standin.py' | wc -l | tr -d ' '") == "1\n")
        runtime.terminateAll()
        let took = ContinuousClock().measure { RemoteChatAgent.endErrands(on: remote.machine, limit: .seconds(1)) }
        remote.machine.disconnect()
        print("quitting took", took)
        try await remote.connect()
        #expect(try await remote.sh("pgrep -f '^/usr/bin/python3.*standin.py' || echo none") == "none\n")
        #expect(try await remote.machine.sessions().isEmpty)
    }
}
