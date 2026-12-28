import ACPKit
import ChatUI
import Foundation
import RemoteFolderKit
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// The machines of RemoteHelper/harness/rig.sh. `ARCHIPEL_SSH_RIG` is its folder and
/// `ARCHIPEL_SSH_MACHINES` which of them are up, such as `linux,mac`. Never touches ~/.ssh: every
/// ssh here gets a config, a key and a known_hosts file of its own.
private enum Rig {
    static let folder = ProcessInfo.processInfo.environment["ARCHIPEL_SSH_RIG"]
    static let machines = (ProcessInfo.processInfo.environment["ARCHIPEL_SSH_MACHINES"] ?? "").split(separator: ",").map(String.init)
    static func file(_ name: String) -> String { (folder ?? "") + "/state/" + name }
}

@MainActor private final class Remote {
    let name: String
    let local: ShortFolder
    let config: URL
    /// The helper's folder over there, fresh for every test.
    let folder: String?
    var helpers = Products.release
    var limits = Connector.Limits()
    var answer: SSHAnswer? = .accept
    private(set) var asked: [SSHQuestion] = []
    private(set) var phases: [RemoteMachine.Phase] = []
    private(set) var machine: RemoteMachine!

    var knownHosts: String { (try? String(contentsOf: local.url.appending(path: "known_hosts"), encoding: .utf8)) ?? "" }
    func setKnownHosts(_ text: String) throws { try local.write(text, to: "known_hosts") }

    init(_ name: String, key: String = Rig.file("id"), inDefaultFolder: Bool = false, port: Int? = nil) throws {
        self.name = name
        local = try ShortFolder()
        folder = inDefaultFolder ? nil : (name == "mac" ? Rig.folder! : "/home/dev") + "/e2e-" + local.url.lastPathComponent
        // The rig's own config knows the port and the user.
        let rig = try String(contentsOfFile: Rig.file(name + ".ssh"), encoding: .utf8).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func value(_ key: String) -> String { rig.first { $0.hasPrefix(key + " ") }.map { String($0.dropFirst(key.count + 1)) } ?? "" }
        config = try local.write("""
        Host rig
          HostName 127.0.0.1
          Port \(port.map(String.init) ?? value("Port"))
          User \(value("User"))
          IdentityFile \(key)
          IdentitiesOnly yes
          IdentityAgent none
          UserKnownHostsFile \(local.path)/known_hosts
          GlobalKnownHostsFile /dev/null
          SendEnv *
          RemoteCommand echo wrong
          RequestTTY force
        """, to: "config")
        makeMachine()
    }

    /// Starts over like another run of the app.
    func makeMachine() {
        machine?.disconnect()
        phases = []
        var connector = Connector(destination: SSHDestination("rig")!, setup: HelperSetup(helpers: helpers, folder: folder), askpass: Products.askpass!)
        connector.ssh.extraArguments = ["-F", config.path]
        connector.limits = limits
        let made = connector
        machine = RemoteMachine(
            Machine(id: UUID(uuidString: "8D6A2A9E-6C3B-4D9C-8F63-1C9E2A6B7F10")!, name: name, destination: SSHDestination("rig")!),
            timing: .init(delays: [.milliseconds(50)]), helperFolder: folder,
            onQuestion: { [unowned self] question in
                asked.append(question)
                return answer
            },
            connect: { try await made.connect(asking: $0, onInstall: $1) }
        )
    }

    /// Connects and returns where that led: connected or failed.
    ///
    /// Goes on through failures to reach the machine, the way a user presses Connect again. After
    /// the wrong key of another test, sshd refuses everything from this address for some seconds
    /// (`PerSourcePenalties`), and all tests come from the same one.
    @discardableResult
    func connect() async -> RemoteMachine.Phase {
        let end = ContinuousClock.now + .seconds(60)
        while true {
            let phase = await connectOnce()
            guard phase.isWaiting, ContinuousClock.now < end else { return phase }
            machine.disconnect()
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    func connectOnce() async -> RemoteMachine.Phase {
        machine.connect()
        for await phase in Observations({ self.machine.phase }) {
            if phases.last != phase { phases.append(phase) }
            switch phase {
            case .idle, .connecting, .installing: continue
            default: return phase
            }
        }
        return machine.phase
    }

    /// The ssh processes of this test only, found by its config file.
    func sshProcesses() async throws -> [pid_t] {
        try await runProcess(URL(filePath: "/usr/bin/pgrep"), ["-f", "^/usr/bin/ssh -F \(config.path)"]).text.split(separator: "\n").compactMap { pid_t($0) }
    }

    /// Cuts the connection and waits until it is back.
    func cut() async throws {
        let old = try await sshProcesses()
        old.forEach { kill($0, SIGKILL) }
        try await eventually("another ssh is connected", within: .seconds(60)) { [self] in
            let now = try await sshProcesses()
            return await machine.phase.isConnected && !now.isEmpty && Set(now).isDisjoint(with: old)
        }
    }

    func cleanUp() async throws {
        answer = .accept
        await connect()
        if machine.phase.isConnected { try? await machine.uninstall(force: true) }
        machine.disconnect()
        if name == "mac", let folder { try await killLeftovers(in: folder) }
    }
}

private struct Unexpected: Error { let what: String }

@MainActor private func on(_ remote: Remote, _ body: @MainActor (Remote) async throws -> Void) async throws {
    let result: Result<Void, any Error>
    do { result = .success(try await body(remote)) } catch { result = .failure(error) }
    try? await remote.cleanUp()
    try result.get()
}

@MainActor @Suite(
    .enabled(if: Rig.folder != nil && !Rig.machines.isEmpty, "Needs the machines of RemoteHelper/harness/rig.sh; see SSHTests.swift"),
    .timeLimit(.minutes(3))
)
struct SSHTests {
    @Test(arguments: Rig.machines) func installsFromNothingAfterConfirmingTheKey(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            guard case let .connected(system) = await remote.connect() else { throw Unexpected(what: "\(remote.phases)") }
            #expect(remote.phases.contains(.installing))
            #expect(system.os == (name == "mac" ? "macos" : "linux") && system.helperVersion == "0.0.1")
            let print = try await runProcess(URL(filePath: "/usr/bin/ssh-keygen"), ["-lf", Rig.file("hostkey.pub")]).text.split(separator: " ")[1]
            guard case let .hostKey(key) = remote.asked.first, remote.asked.count == 1 else { throw Unexpected(what: "\(remote.asked)") }
            #expect(key.fingerprint == print && key.algorithm == "ED25519" && key.host.contains("127.0.0.1"))
            #expect(remote.knownHosts.contains("ssh-ed25519"))

            // Agents run this file for their hooks, and as one it says nothing.
            let hook = try #require(system.hookPath)
            #expect(hook.hasSuffix(remote.folder! + "/archipel-hook"))
            let quiet = try await remote.machine.run([hook], stdin: Data("{}".utf8))
            #expect(quiet.status == 0 && quiet.stdout.isEmpty && quiet.stderr.isEmpty)

            // Nothing of ours went along, although the config sends everything.
            let environment = try await remote.machine.run(["env"]).stdoutText
            #expect(!environment.contains("ARCHIPEL") && !environment.contains("ASKPASS"), "\(environment)")

            remote.makeMachine()
            #expect(await remote.connect().isConnected)
            #expect(!remote.phases.contains(.installing) && remote.asked.count == 1)
        }
    }

    @Test(.enabled(if: Rig.machines.contains("linux"))) func theDefaultFolderIsInTheHome() async throws {
        try await on(Remote("linux", inDefaultFolder: true)) { remote in
            await remote.connect()
            try await remote.machine.uninstall()
            #expect(remote.machine.phase == .idle)
            #expect(await remote.connect().isConnected)
            #expect(remote.phases.contains(.installing))
            let listing = try await remote.machine.run(["ls", "-ld", ".archipel-remote", ".archipel-remote/archipel-remote", ".archipel-remote/run"]).stdoutText
            #expect(listing.split(separator: "\n").allSatisfy { $0.contains("rwx------") }, "\(listing)")
        }
    }

    @Test(arguments: Rig.machines) func anUpgradeLeavesSessionsRunning(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            await remote.connect()
            try await remote.machine.createSession(.init(id: "up", kind: .stdio, argv: ["sh", "-c", "echo $$; exec cat"]))
            let before = try await remote.machine.attachStdio("up")
            let pid = await before.next()
            let old = try await remote.machine.run(["cksum", remote.folder! + "/archipel-remote"]).stdoutText

            remote.helpers = remote.local.url.appending(path: "helpers")
            let platform = name == "mac" ? "macos-aarch64" : try await remote.machine.run(["uname", "-m"]).stdoutText.hasPrefix("x86") ? "linux-x86_64" : "linux-aarch64"
            let copy = remote.helpers.appending(path: "\(platform)/archipel-remote")
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = try Data(contentsOf: Products.release.appending(path: "\(platform)/archipel-remote"))
            if name != "mac" { data.append(0) }
            try data.write(to: copy)
            // A changed Mach-O file has to be signed again to run at all.
            if name == "mac" {
                let signed = try await runProcess(URL(filePath: "/usr/bin/codesign"), ["-f", "-s", "-", "-i", "another", copy.path])
                #expect(signed.status == 0)
            }

            before.detach()
            remote.makeMachine()
            #expect(await remote.connect().isConnected && remote.phases.contains(.installing))
            #expect(try await remote.machine.run(["cksum", remote.folder! + "/archipel-remote"]).stdoutText != old)
            let after = try await remote.machine.attachStdio("up")
            try await after.send(Data("still here\n".utf8))
            var text = ""
            while !text.contains("still here"), let bytes = await after.next() { text += bytes.text }
            #expect(pid != nil && text.hasSuffix("still here\n"))
            #expect(try await remote.machine.sessions().map(\.isRunning) == [true])
        }
    }

    @Test(arguments: Rig.machines) func refusingTheKeyEndsIt(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            remote.answer = nil
            #expect(await remote.connect() == .failed(.hostKeyNotAccepted))
            #expect(remote.asked.count == 1 && remote.knownHosts.isEmpty)
            let left = try await remote.sshProcesses()
            #expect(left.isEmpty)
        }
    }

    @Test(arguments: Rig.machines) func aChangedKeyIsNeverAQuestion(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            await remote.connect()
            remote.machine.disconnect()
            let path = remote.local.path + "/other"
            _ = try await runProcess(URL(filePath: "/usr/bin/ssh-keygen"), ["-q", "-t", "ed25519", "-N", "", "-f", path])
            let host = try #require(remote.knownHosts.split(separator: " ").first)
            let good = remote.knownHosts
            let other = try String(contentsOfFile: path + ".pub", encoding: .utf8).split(separator: " ")
            try remote.setKnownHosts("\(host) \(other[0]) \(other[1])\n")
            remote.makeMachine()
            guard case let .failed(.hostKeyChanged(key?)) = await remote.connect() else { throw Unexpected(what: "\(remote.phases)") }
            #expect(key.host == host && key.file == remote.local.path + "/known_hosts" && key.line == 1)
            // The command it names does what it says.
            #expect(try await runProcess(URL(filePath: "/bin/zsh"), ["-fc", key.command]).status == 0)
            #expect(remote.knownHosts.isEmpty)
            #expect(remote.asked.count == 1)
            try remote.setKnownHosts(good)
        }
    }

    @Test(arguments: Rig.machines) func theWrongKeyIsNotTriedAgain(_ name: String) async throws {
        let folder = try ShortFolder()
        _ = try await runProcess(URL(filePath: "/usr/bin/ssh-keygen"), ["-q", "-t", "ed25519", "-N", "", "-f", folder.path + "/wrong"])
        try await on(Remote(name, key: folder.path + "/wrong")) { remote in
            guard case let .failed(.authenticationFailed(detail)) = await remote.connect() else { throw Unexpected(what: "\(remote.phases)") }
            #expect(detail.contains("Permission denied"))
        }
    }

    /// A key with a passphrase and no agent: every new ssh needs the user.
    @Test(arguments: Rig.machines) func reconnectingDoesNotAskAgain(_ name: String) async throws {
        let folder = try ShortFolder()
        let key = folder.path + "/locked"
        try FileManager.default.copyItem(atPath: Rig.file("id"), toPath: key)
        #expect(try await runProcess(URL(filePath: "/usr/bin/ssh-keygen"), ["-q", "-p", "-P", "", "-N", "open sesame", "-f", key]).status == 0)
        try await on(Remote(name, key: key)) { remote in
            // The rig's known_hosts, so that the passphrase is the only question.
            try remote.setKnownHosts(String(contentsOfFile: Rig.file(name + ".known_hosts"), encoding: .utf8))
            remote.answer = .secret("open sesame")
            #expect(await remote.connect().isConnected)
            guard case let .secret(prompt) = remote.asked.first else { throw Unexpected(what: "\(remote.asked)") }
            #expect(prompt.contains("passphrase") && remote.asked.count == 1)
            try await remote.sshProcesses().forEach { kill($0, SIGKILL) }
            for await phase in Observations({ remote.machine.phase }) {
                if case .failed = phase { break }
            }
            #expect(remote.machine.phase == .failed(.needsAnswer) && remote.asked.count == 1)
            // Cleaning up answers with `.accept`, which is no passphrase, so it is done here.
            #expect(await remote.connect().isConnected && remote.asked.count == 2)
            try await remote.machine.uninstall()
            remote.answer = nil
            #expect(await remote.connect() == .failed(.questionUnanswered))
        }
    }

    @Test(arguments: Rig.machines) func comesBackWithNothingLost(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            await remote.connect()
            let script = "exec 3<&0; cat <&3 & i=0; while [ $i -lt 30000 ]; do echo \"n $i\"; i=$((i+1)); done; wait"
            try await remote.machine.createSession(.init(id: "n", kind: .stdio, argv: ["sh", "-c", script]))
            let stdio = try await remote.machine.attachStdio("n", window: 16 * 1024)
            var text = Data()
            for cut in 0..<5 {
                while text.count < cut * 40_000 + 10_000, let bytes = await stdio.next() { text += bytes }
                try await stdio.send(Data("said \(cut)\n".utf8))
                try await remote.cut()
            }
            stdio.closeInput()
            while let bytes = await stdio.next() { text += bytes }
            #expect(stdio.end == .exited(.exited(0)))
            let lines = text.text.split(separator: "\n")
            #expect(lines.filter { $0.hasPrefix("n ") } == (0..<30_000).map { "n \($0)" })
            #expect(lines.filter { $0.hasPrefix("said ") } == (0..<5).map { "said \($0)" })
        }
    }

    /// The whole way: the app is quit in the middle of a turn, the agent goes on alone, and the next
    /// run has the same chat with the same process.
    @Test(arguments: Rig.machines) func aChatGoesOnAfterTheAppWasQuit(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            await remote.connect()
            let script = try String(contentsOf: Bundle.module.url(forResource: "Fixtures/agent", withExtension: "py")!, encoding: .utf8)
            let (chat, journals, folder) = (UUID(), remote.local.url.appending(path: "journals"), remote.folder!)
            let machine = remote.machine.machine.id
            @MainActor func open() -> ChatSession {
                var configuration = ChatSession.Configuration(
                    agentName: "Agent",
                    workingDirectory: RemotePath(machine: remote.machine.machine.id, absolutePath: folder)!.url(isDirectory: true).path(percentEncoded: false),
                    clientInfo: Implementation(name: "tests", version: "1"),
                    resolveLaunch: { _ in
                        ChatLaunch(
                            executable: RemotePath(machine: machine, absolutePath: "/usr/bin/python3")!.url(isDirectory: false), arguments: ["-u", "-c", script],
                            place: ChatLaunchPlace(machine: machine)
                        )
                    }
                )
                configuration.listFiles = { _ in [] }
                RemoteChatAgent(chat: chat, on: remote.machine, journals: journals).configure(&configuration)
                return ChatSession(configuration: configuration)
            }
            let first = open()
            await first.start()
            #expect(first.phase == .ready && first.send(text: "Go"))
            try await eventually("it answers") { await first.lastAgentText?.hasPrefix("one") == true }
            let pid = try #require(first.lastAgentText?.dropFirst(4))
            first.terminateNow()
            remote.machine.disconnect()

            // Nobody is connected through the app while the agent works on.
            let ssh = ["-F", Rig.file(name + ".ssh"), name]
            _ = try await runProcess(URL(filePath: "/usr/bin/ssh"), ssh + ["touch \(folder)/go"])
            try await eventually("it goes on") {
                try await runProcess(URL(filePath: "/usr/bin/ssh"), ssh + ["test -e \(folder)/asked"]).status == 0
            }

            remote.makeMachine()
            let second = open()
            let starting = Task { await second.start() }
            try await eventually("the chat is there without the machine") { await second.phase == .ready }
            #expect(second.isWaitingForMachine && second.isTurnRunning && second.lastAgentText == first.lastAgentText)
            await remote.connect()
            await starting.value
            try await eventually("it asks") { await second.permissionRequests.count == 1 }
            #expect(!second.isWaitingForMachine)
            await second.respond(to: second.permissionRequests[0], optionId: "allow")
            try await eventually("the turn ends") { await !second.isTurnRunning }
            #expect(second.lastAgentText == "two \(pid) allow")
            #expect(second.transcript.items.count { if case .userMessage = $0 { true } else { false } } == 1)

            // Its last words are still there after it is gone.
            #expect(second.send(text: "Die"))
            try await eventually("it ended") { if case .ended = await second.phase { true } else { false } }
            guard case let .ended(ending) = second.phase else { return }
            #expect(ending.exitCode == 4 && ending.details == "no more")
            try await eventually("it is cleared away") { try await remote.machine.sessions().isEmpty }
            #expect(try FileManager.default.contentsOfDirectory(atPath: journals.path).isEmpty)
        }
    }

    /// What a Mac finds after sleeping: an ssh that looks alive and leads nowhere.
    @Test(arguments: Rig.machines) func wakingUpReplacesADeadConnection(_ name: String) async throws {
        try await on(Remote(name)) { remote in
            await remote.connect()
            let old = try await remote.sshProcesses()
            old.forEach { kill($0, SIGSTOP) }
            remote.machine.wake()
            try await eventually("another ssh is connected", within: .seconds(60)) {
                let now = try await remote.sshProcesses().filter { !old.contains($0) }
                let isConnected = await remote.machine.phase.isConnected
                return !now.isEmpty && isConnected
            }
            #expect(try await remote.machine.run(["echo", "hi"]).stdoutText == "hi\n")
            try await eventually("the dead ssh is gone") { try await Set(remote.sshProcesses()).isDisjoint(with: old) }
        }
    }

    @Test(.enabled(if: !Rig.machines.isEmpty)) func anUnreachableMachineIsTriedAgain() async throws {
        let remote = try Remote(Rig.machines[0], port: 1)
        guard case let .waiting(_, .unreachable(detail)) = await remote.connectOnce() else { throw Unexpected(what: "\(remote.phases)") }
        #expect(detail.contains("refused"))
        remote.machine.disconnect()
    }
}
