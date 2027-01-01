import Foundation

/// Agents run git in the same folder all the time, and whoever comes second finds the index locked. Git
/// gives up on that at once, having changed nothing, so asking again a moment later is safe.
extension GitProcess {
    /// Most commands hold the lock for milliseconds, and nobody minds a click that takes this long.
    /// Tests that wait for a lock to go give themselves more, as a busy machine is slow to remove it.
    @TaskLocal static var indexLockPatience: Duration = .seconds(2)

    static func retryingIndexLock(failsWithoutHooks: Bool = false, _ attempt: () async throws -> Output) async throws -> Output {
        func run() async throws -> Output {
            var output = try await attempt()
            output.failsWithoutHooks = failsWithoutHooks
            return output
        }
        var output = try await run()
        let deadline = ContinuousClock.now + indexLockPatience
        while output.lockedIndex != nil, ContinuousClock.now < deadline {
            // Throws once the task is cancelled, and then there is no point in going on.
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { break }
            output = try await run()
        }
        return output
    }

    /// The app's own fetch can run at the same time as the user's or an agent's. The later one finds the
    /// remote branches already moved and fails, although nothing is wrong and trying again works.
    static func retryingLostRefRace(_ fetch: () async throws -> Output) async throws -> Output {
        var output = try await fetch()
        var retries = 3
        while output.lostRefRace, retries > 0 {
            retries -= 1
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { break }
            output = try await fetch()
        }
        return output
    }
}

extension GitProcess.Output {
    /// Either the ref was already moved, or its lock was held at that moment.
    var lostRefRace: Bool {
        status != 0 && stderr.contains(/cannot lock ref '.*': (?:is at \w+ but expected|Unable to create '.*\.lock': File exists)/)
    }

    /// The lock that kept git from starting. Not one that a hook ran into, which has done half of its work
    /// by then.
    var lockedIndex: String? {
        guard status != 0, status != 1 || failsWithoutHooks,
              let match = stderr.firstMatch(of: /(?:fatal|error): Unable to create '(.*index\.lock)': File exists/)
        else { return nil }
        return String(match.1)
    }
}

extension GitError {
    init(lockedIndex lock: String) {
        self.init(message: String(localized: "Another git command is using this worktree. Try again when it's done. If none is running, one was interrupted and left its lock behind: delete \(lock)."))
    }
}
