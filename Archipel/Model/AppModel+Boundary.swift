import AgentKit
import ArchipelCore
import ControlKit
import Foundation
import GitKit

/// Whose process a sandbox profile bounds, which names its file and says whether a floor applies.
enum BoundaryOwner {
    case session(Session.ID)
    /// The chats one agent has in an orchestrated run. They share a worktree and an environment,
    /// so one profile serves them all, removed when the run is let go of.
    case run(UUID, agent: String)

    var profileName: String {
        switch self {
        case .session(let id): id.uuidString
        case .run(let id, let agent): "run-\(id.uuidString)-\(agent)"
        }
    }
}

/// The floor that sessions the app creates in the current task inherit as `Session.boundary`:
/// set while the app answers a request from a bounded session, so whatever that request starts,
/// down to the setup script of a worktree it creates, cannot run with more access than the caller.
enum SessionBoundaryFloor {
    @TaskLocal static var current: Boundary?
}

/// Bounding what a session's processes may write to its worktree, for worktrees whose island or
/// project asks for it.
extension AppModel {
    /// The support folder is in no profile's writable rules, so a bounded process cannot rewrite
    /// the profile its next launch reads. `BoundedLaunch.writeProfile` refuses to write one where
    /// it could, as when `ARCHIPEL_SUPPORT_DIR` points into a worktree or a temp folder.
    static var sandboxProfilesDirectory: URL {
        supportDirectory.appending(path: "Sandbox", directoryHint: .isDirectory)
    }

    /// Where the `archipel` command reaches the app with full trust. Every bounded profile denies
    /// connecting to it, whether or not it is listening, so a bounded agent that unsets or rewrites
    /// the socket variable lands on the command's fallback, this path, and is refused there.
    static var controlSocketURL: URL {
        supportDirectory.appending(path: ControlProtocol.socketName)
    }

    /// Where bounded sessions reach the app instead. Everything a request on it starts is bounded.
    static var boundedControlSocketURL: URL {
        supportDirectory.appending(path: ControlProtocol.boundedSocketName)
    }

    /// The one place that decides whether a process the app starts for the user runs bounded, for
    /// terminals, scripts, chats and the agents of a run alike: the profile to run it under, or nil
    /// when it has full access.
    ///
    /// Fails closed: for a bounded process this returns a profile or throws, never nil, so a
    /// caller that wraps whenever it gets a profile and fails the launch on a throw cannot start
    /// the process unbounded. `environment` is what the process will see, where the agent's own
    /// folder overrides live. Suspends for git only when the process is bounded, so callers check
    /// again afterwards that their launch is still wanted.
    func boundaryProfile(
        for owner: BoundaryOwner,
        in worktree: Worktree,
        adapter: any AgentAdapter,
        environment: [String: String]
    ) async throws(BoundedLaunchError) -> URL? {
        guard boundary(of: owner, in: worktree) == .worktreeOnly else { return nil }
        guard BoundedLaunch.isAvailable else { throw .sandboxUnavailable }
        // Nil for a folder that is not a repository, which then gets no git directory at all.
        let gitDirectory = await git.commonDirectory(of: worktree.path)
        let context = SandboxContext(worktree: worktree.path, environment: environment)
        let rules = try BoundedLaunch.rules(adapter: adapter, context: context, gitDirectory: gitDirectory, deniedSockets: [Self.controlSocketURL])
        return try BoundedLaunch.writeProfile(rules, to: Self.sandboxProfilesDirectory, name: owner.profileName)
    }

    /// The worktree's boundary, or the floor a session inherited from the bounded session that had
    /// it started, whichever is stricter.
    ///
    /// The one gate of the experimental setting: with Worktree Boundaries off, everything runs
    /// with full access, floors included, however islands, projects and sessions are set. Their
    /// stored boundaries are left alone so turning it on again restores them.
    private func boundary(of owner: BoundaryOwner, in worktree: Worktree) -> Boundary {
        guard settings.worktreeBoundariesEnabled else { return .fullAccess }
        let own = workspace.boundary(forWorktree: worktree.id)
        guard case .session(let id) = owner, let floor = workspace.session(id: id)?.boundary else { return own }
        return Boundary.stricter(own, floor)
    }

    /// Laid over a bounded process's environment, so `archipel` in it reaches the bounded socket.
    /// Empty without that listener, which the command reads as the app being out of reach rather
    /// than falling back to the main socket, which the sandbox refuses anyway. Package managers get
    /// caches they can write to.
    var boundedSessionEnvironment: [String: String] {
        PackageCaches.environment.merging([ControlProtocol.socketVariable: ownsBoundedControlSocket ? Self.boundedControlSocketURL.path : ""]) { $1 }
    }

    /// For a session closed for good. A relaunch writes the profile again.
    func removeBoundaryProfile(of id: Session.ID) {
        removeProfile(named: BoundaryOwner.session(id).profileName)
    }

    /// For a run that was let go of: every agent's profile of it.
    func removeBoundaryProfiles(ofRun id: UUID) {
        let prefix = BoundaryOwner.run(id, agent: "").profileName
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Self.sandboxProfilesDirectory.path)) ?? []
        for file in files where file.hasPrefix(prefix) && file.hasSuffix(".sb") {
            removeProfile(named: String(file.dropLast(3)))
        }
    }

    private func removeProfile(named name: String) {
        try? FileManager.default.removeItem(at: Self.sandboxProfilesDirectory.appending(path: name + ".sb", directoryHint: .notDirectory))
    }
}
