import ArchipelCore
@testable import ChatUI
import Foundation
import GitKit
import Observation
import RemoteFolderKit
import RemoteKit
import Testing
import TestSupport

@MainActor
struct GitRunWorkspaceTests {
    @MainActor @Observable final class Presence { var isUp = true }

    private let presence = Presence()
    private let id = String(repeating: "a", count: 40)

    /// Answers with one of `script` after the other. The last one stays.
    private func workspace(_ script: [Result<RemoteCommandOutput, any Error>], asked: Locked<Int> = Locked(0), settling: Duration = .seconds(120)) -> GitRunWorkspace {
        let machine = ScriptedMachine.register { command in
            guard command.argv.contains(where: { $0.contains("command -v git") }) || command.argv.first == "git" else { throw RemoteCommandError.unexpectedAnswer }
            let number = asked.withLock { $0 += 1; return $0 }
            return try script[min(number, script.count) - 1].get()
        }
        let presence = presence
        return GitRunWorkspace(root: RemotePath(machine: machine, absolutePath: "/repo")!.url(isDirectory: true), git: GitClient(), isReachable: { presence.isUp }, settling: settling)
    }

    private func checkpoint(_ workspace: GitRunWorkspace, _ mode: CheckpointMode = .commits) async throws -> String {
        try await workspace.checkpoint(mode: mode, runID: UUID(), index: 1, message: "x")
    }

    private let locked = RemoteCommandOutput.printed("", status: 128, stderr: "fatal: Unable to create '/repo/.git/index.lock': File exists.")

    /// The command that was cut off can still be at it when the connection is back.
    @Test func aLockLeftByACutOffCommandIsWaitedFor() async throws {
        let asked = Locked(0)
        let workspace = workspace([.failure(RemoteError.disconnected("")), .success(locked), .success(locked), .success(.printed(id + "\n"))], asked: asked)
        #expect(try await checkpoint(workspace) == id)
        #expect(asked.withLock { $0 } == 4)
    }

    @Test func aFailureThatIsNotAboutTheConnectionIsReported() async throws {
        let asked = Locked(0)
        await #expect(throws: GitError.self) { _ = try await checkpoint(workspace([.success(locked)], asked: asked)) }
        #expect(asked.withLock { $0 } == 1)
        // Nor does it stay hidden for good after an outage.
        await #expect(throws: GitError.self) {
            _ = try await checkpoint(workspace([.failure(RemoteCommandError.notConnected), .success(locked)], settling: .milliseconds(200)))
        }
    }

    @Test func aQuestionNobodyWantsAnsweredIsNotAsked() async throws {
        presence.isUp = false
        let asked = Locked(0)
        let workspace = workspace([.success(.printed(id + "\n"))], asked: asked)
        let task = Task { try await checkpoint(workspace) }
        for _ in 0..<20 { await Task.yield() }
        task.cancel()
        presence.isUp = true
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(asked.withLock { $0 } == 0)
    }

    @Test func aMachineThatIsThereAndNeverAnswersInTimeIsAnError() async throws {
        let asked = Locked(0)
        await #expect(throws: RemoteCommandError.timedOut) { _ = try await checkpoint(workspace([.failure(RemoteCommandError.timedOut)], asked: asked)) }
        #expect(asked.withLock { $0 } == 3)
    }

    @Test func theBranchWaitsToo() async throws {
        presence.isUp = false
        let workspace = workspace([.failure(RemoteCommandError.timedOut), .success(.printed("refs/heads/main\n"))])
        let branch = Task { try await workspace.branch() }
        presence.isUp = true
        #expect(try await branch.value == "main")
    }
}
