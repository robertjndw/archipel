import AgentKit
import AppKit
import ArchipelCore
import ControlKit
import EditorUI
import GitKit
import RemoteFolderKit

/// The app's side of the `archipel` command. Each command goes through what the UI already uses,
/// with two differences. Nothing moves the user's selection or brings the app forward unless the
/// command asks with `--focus`, since the user may be in the middle of something else. And nothing
/// ends up in an alert: whatever goes wrong is the caller's to read, in a terminal or as an agent,
/// so it is said in plain English rather than in the app's localized words.
extension AppModel {
    /// `bounded` for a request that came in on the bounded socket, which only sessions bounded to
    /// their worktree are given and whose sandboxes deny them the other one. Such a request is
    /// handled like any other, except that every session it starts, setup scripts included, is
    /// bounded whatever its worktree allows, and that `ControlResolver.refusal(ofBounded:)` turns
    /// away what the app can't keep inside a boundary.
    func respond(to request: ControlRequest, bounded: Bool) async -> ControlResponse {
        guard bounded else { return await respond(to: request) }
        let resolver = ControlResolver(workspace: workspace, workingDirectory: request.workingDirectory)
        if let refusal = resolver.refusal(ofBounded: request.command) { return ControlResponse(error: refusal) }
        return await SessionBoundaryFloor.$current.withValue(.worktreeOnly) {
            await respond(to: request)
        }
    }

    private func respond(to request: ControlRequest) async -> ControlResponse {
        let resolver = ControlResolver(workspace: workspace, workingDirectory: request.workingDirectory)
        switch request.command {
        case .status: return status(resolver)
        case .listWorktrees(let command): return listWorktrees(command, resolver)
        case .createWorktree(let command): return await createWorktree(command, resolver)
        case .removeWorktree(let command): return await removeWorktree(command, resolver)
        case .listSessions(let command): return listSessions(command, resolver)
        case .startSession(let command): return await startSession(command, resolver)
        case .open(let command): return open(command, resolver)
        }
    }

    // MARK: Status and lists

    private func status(_ resolver: ControlResolver) -> ControlResponse {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        // Counts what goes on now, as the menu bar does, so what was last seen of a machine that is away is left out.
        let states = workspace.allAttentionIDs.map { activity(for: $0) }.filter { !$0.isLastKnown }.map(ControlResult.SessionInfo.State.init)
        let defaultID = defaultAgent.id
        let agents = enabledAgents.filter { isInstalled($0) }.map { agent in
            ControlResult.AgentInfo(
                id: agent.id,
                name: agent.displayName,
                isDefault: agent.id == defaultID,
                presets: settings.launchPresets.filter { $0.agentID == agent.id }.map(\.title)
            )
        }
        let current = resolver.currentWorktree
        return ControlResponse(result: ControlResult(status: ControlResult.Status(
            appVersion: version,
            project: resolver.currentProject?.name,
            worktree: current.flatMap { worktreeInfo($0) },
            workingSessions: states.count { $0 == .working },
            waitingSessions: states.count { $0 == .needsInput },
            failedSessions: states.count { $0 == .failed },
            agents: agents
        )))
    }

    private func listWorktrees(_ command: ControlCommand.ListWorktrees, _ resolver: ControlResolver) -> ControlResponse {
        let projects: [Project]
        if command.all {
            projects = workspace.islands.flatMap(\.projects)
        } else {
            do throws(ControlError) {
                projects = [try resolver.project(command.project)]
            } catch {
                return ControlResponse(error: error)
            }
        }
        let worktrees = projects.flatMap { project in project.worktrees.map { worktreeInfo($0, in: project) } }
        return ControlResponse(result: ControlResult(worktrees: worktrees))
    }

    private func listSessions(_ command: ControlCommand.ListSessions, _ resolver: ControlResolver) -> ControlResponse {
        let worktrees: [Worktree]
        if command.all {
            worktrees = workspace.allWorktrees
        } else {
            do throws(ControlError) {
                worktrees = [try resolver.worktree(command.worktree)]
            } catch {
                return ControlResponse(error: error)
            }
        }
        let sessions = worktrees.flatMap { worktree in worktree.sessions.map { sessionInfo($0, in: worktree) } }
        return ControlResponse(result: ControlResult(sessions: sessions))
    }

    // MARK: Creating worktrees

    private func createWorktree(_ command: ControlCommand.CreateWorktree, _ resolver: ControlResolver) async -> ControlResponse {
        let project: Project
        do throws(ControlError) {
            project = try resolver.project(command.project)
            // Everything that can be checked is checked before git makes anything, so a bad agent
            // name never leaves a worktree behind.
            if let launch = command.agent { _ = try agentStart(for: launch, on: project.folderURL.machineID) }
        } catch {
            return ControlResponse(error: error)
        }

        let creation: WorktreeCreation
        do {
            try requireGit()
            creation = try await makeWorktree(command, in: project)
        } catch let error as ControlError {
            return ControlResponse(error: error)
        } catch let error as LeftoverWorktreeError {
            // Releasing the branch drops whatever is left of that worktree, which only the user
            // may decide, in the app.
            return ControlResponse(error: ControlError(error.question))
        } catch is CancellationError {
            return ControlResponse(error: ControlError("No worktree was created: the command was canceled, or the project was removed from Archipel meanwhile."))
        } catch {
            return ControlResponse(error: ControlError(error.localizedDescription))
        }

        var warnings: [String] = []
        if let failure = creation.baseFetchFailure {
            warnings.append("The starting point couldn't be fetched first, so the worktree starts from what the last fetch brought. \(failure)")
        }
        guard workspace.worktree(id: creation.worktreeID) != nil else {
            return ControlResponse(error: ControlError("The worktree was created but was removed from Archipel right after."))
        }
        // The setup script, if the project has one, is already running in its own tab. The agent
        // starts beside it at once, as it does when the user opens a session in a new worktree.
        var session: ControlResult.SessionInfo?
        if let launch = command.agent {
            // Asked again: the settings can have changed while git worked.
            do throws(ControlError) {
                session = try await startAgent(agentStart(for: launch, on: project.folderURL.machineID), in: creation.worktreeID, focus: command.focus)
            } catch {
                warnings.append("The worktree was created, but the agent wasn't started. \(error.message)")
            }
        }
        // createWorktree selected it in the window that was active then, which may not be the one now.
        if command.focus, session == nil { controlWindow(for: creation.worktreeID).bringForward() }
        let worktree = workspace.worktree(id: creation.worktreeID).flatMap { worktreeInfo($0) }
        return ControlResponse(result: ControlResult(worktree: worktree, session: session, warnings: warnings.isEmpty ? nil : warnings))
    }

    /// The same rules as the Add Worktree sheet: a typed name gets the branch prefix, must be one git
    /// accepts, and must not be or collide with a branch that exists, here or on a remote.
    private func makeWorktree(_ command: ControlCommand.CreateWorktree, in project: Project) async throws -> WorktreeCreation {
        let select = command.focus
        guard let typed = command.branch?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty else {
            if command.existing { throw ControlError("--existing needs the name of the branch to check out.") }
            return try await createPlaceholderWorktree(in: project, select: select)
        }
        let folder = project.folderURL
        guard try await git.checkIsRepository(folder) else {
            throw ControlError("\(project.name) isn't a git repository, so it can't have worktrees.")
        }
        let local = Set(try await git.localBranches(in: folder))
        if command.existing { return try await checkOutExisting(typed, local: local, in: project, select: select) }

        guard let name = newBranchName(fromTyped: typed), await git.isValidBranchName(name, in: folder) else {
            throw ControlError("\"\(typed)\" isn't a valid branch name.")
        }
        if local.contains(name) {
            throw ControlError("A branch named \(name) already exists. Pass --existing to make a worktree for it.")
        }
        let taken = try await takenBranchNames(in: project)
        // Someone who types the name of a pushed branch, with or without the prefix, means that
        // branch and not a new one off the base.
        let remoteOnly = taken.subtracting(local)
        let bare = typed.split(whereSeparator: \.isWhitespace).joined(separator: "-")
        if let pushed = [name, bare].first(where: { remoteOnly.contains($0) }) {
            throw ControlError("A branch named \(pushed) already exists on a remote. Pass --existing to make a worktree that tracks it.")
        }
        if GitClient.branchNameConflicts(name, with: taken) {
            throw ControlError("\(name) clashes with an existing branch. git keeps branches as paths, so a/b can't exist next to a branch named a.")
        }
        return try await createWorktree(in: project, branch: name, createBranch: true, select: select)
    }

    /// A local branch first, else `remote/name` as given, else `name` on exactly one remote.
    private func checkOutExisting(_ branch: String, local: Set<String>, in project: Project, select: Bool) async throws -> WorktreeCreation {
        let folder = project.folderURL
        if local.contains(branch) {
            // git refuses a branch that is checked out elsewhere. A worktree whose folder was deleted
            // does not count here; `createWorktree` asks about that one through LeftoverWorktreeError.
            if let holder = try await git.worktrees(of: folder).first(where: { $0.branch == branch && !Self.isLeftover($0) }) {
                throw ControlError("The branch \(branch) is already checked out at \(place(of: holder.path)).")
            }
            return try await createWorktree(in: project, branch: branch, createBranch: false, select: select)
        }
        let remoteBranches = try await git.remoteBranches(in: folder)
        if remoteBranches.contains(branch) { return try await createWorktree(in: project, tracking: branch, select: select) }
        let remotes = await git.remoteNames(in: folder)
        let matches = remoteBranches.filter { remoteBranch in remotes.contains { remoteBranch == "\($0)/\(branch)" } }
        switch matches.count {
        case 1:
            return try await createWorktree(in: project, tracking: matches[0], select: select)
        case 0:
            throw ControlError("No branch named \(branch) exists here or on a remote. Leave out --existing to create it.")
        default:
            throw ControlError("More than one remote has a branch named \(branch). Pass one of these instead:", candidates: matches.sorted())
        }
    }

    // MARK: Removing worktrees

    private func removeWorktree(_ command: ControlCommand.RemoveWorktree, _ resolver: ControlResolver) async -> ControlResponse {
        let selected: Worktree
        do throws(ControlError) {
            selected = try resolver.worktree(command.worktree)
        } catch {
            return ControlResponse(error: error)
        }
        let path = place(of: selected.path)
        let selector = command.worktree.trimmingCharacters(in: .whitespacesAndNewlines)
        // Elsewhere a path inside a worktree stands for it. Deleting is different: a typo in a
        // path to some subfolder must not take the whole worktree with it.
        if selector.hasPrefix("/"), Self.resolvedKey(URL(fileURLWithPath: selector)) != Self.resolvedKey(selected.path) {
            return ControlResponse(error: ControlError("\(selector) is inside the worktree at \(path), not its folder. Pass the worktree's own path, branch or id to remove it."))
        }
        // Not even with --force: the main checkout is the repository itself.
        guard !selected.isMain else {
            return ControlResponse(error: ControlError("\(path) is the project's main checkout, which can't be removed."))
        }
        // Not even with --force: the folder the command, and most likely the agent that ran it,
        // works in would vanish underneath them.
        guard !resolver.isCurrent(selected) else {
            return ControlResponse(error: ControlError("Not removing \(path), because the command runs inside it. Run it from another folder."))
        }
        do {
            try requireGit()
        } catch {
            return ControlResponse(error: ControlError(error.localizedDescription))
        }

        // What waits on git comes first, so everything read from the app afterwards is current
        // when the removal starts.
        // One on a machine counts as there until git, or the removal itself, says otherwise.
        let folderExists = selected.path.isRemote || FileManager.default.fileExists(atPath: selected.path.path)
        var changes = WorktreeRemovalCheck.Changes.clean
        if !command.force, folderExists {
            do {
                // Counted now and not taken from the sidebar, which can be a poll behind.
                let changed = try await git.summary(in: selected.path).changedFiles
                changes = changed > 0 ? .changed(files: changed) : .clean
            } catch {
                changes = .unknown(reason: error.localizedDescription)
            }
        }
        var branch: String?
        if command.deleteBranch, folderExists {
            branch = await git.currentBranch(in: selected.path)
        } else if command.deleteBranch {
            branch = workspace.worktree(id: selected.id)?.branch
        }

        guard let worktree = workspace.worktree(id: selected.id) else {
            return ControlResponse(error: ControlError("\(path) was removed from Archipel meanwhile."))
        }
        if !command.force, let refusal = removalCheck(of: worktree, changes: changes).refusal(path: path) {
            return ControlResponse(error: refusal)
        }

        let removal: BranchRemoval
        do {
            removal = try await removeWorktree(worktree.id, deleteFolder: true, deleteBranch: branch, force: command.force)
        } catch {
            return ControlResponse(error: ControlError(error.localizedDescription))
        }
        var warnings: [String] = []
        var deleted = false
        switch removal {
        case .notRequested:
            if command.deleteBranch { warnings.append("The worktree had no branch checked out, so no branch was deleted.") }
        case .deleted:
            deleted = true
        case .keptUnmerged(let name):
            warnings.append("The branch \(name) was kept because it isn't merged. Delete it with git branch -D \(name) if you are sure.")
        case .failed(let name, let reason):
            warnings.append("The branch \(name) wasn't deleted: \(reason)")
        }
        return ControlResponse(result: ControlResult(
            removed: ControlResult.Removed(
                path: selected.path.pathOnItsMachine, machine: selected.path.machineID.map(machineName), branch: branch ?? worktree.branch, branchDeleted: deleted
            ),
            warnings: warnings.isEmpty ? nil : warnings
        ))
    }

    /// Everything but the uncommitted changes, which the caller counted with git beforehand.
    private func removalCheck(of worktree: Worktree, changes: WorktreeRemovalCheck.Changes) -> WorktreeRemovalCheck {
        var check = WorktreeRemovalCheck(changes: changes)
        // Resolved, since a file can be open under another spelling of the worktree's path.
        let root = Self.resolvedKey(worktree.path) + "/"
        check.unsavedFiles = documents.dirtyURLs.filter { Self.resolvedKey($0).hasPrefix(root) }.map(\.pathOnItsMachine).sorted()
        let work = ongoingWork(in: worktree)
        for session in work.sessions {
            switch session.kind {
            case .agent: check.busySessions.append(session.title)
            case .command(let command): check.runningCommands.append((session: session.title, command: command))
            case .unseen: check.unseenSessions.append(session.title)
            }
        }
        // A session still starting may be about to take its first prompt.
        check.busySessions += worktree.sessions.filter { activity(for: $0.id).status == .starting && !activity(for: $0.id).hasWorkInFlight }.map(\.displayTitle)
        check.activeRuns = work.runs + work.restingRuns
        return check
    }

    // MARK: Sessions

    private func startSession(_ command: ControlCommand.StartSession, _ resolver: ControlResolver) async -> ControlResponse {
        do throws(ControlError) {
            let worktree = try resolver.worktree(command.worktree)
            let session = try await startAgent(agentStart(for: command.agent, on: worktree.path.machineID), in: worktree.id, focus: command.focus)
            return ControlResponse(result: ControlResult(session: session))
        } catch {
            return ControlResponse(error: error)
        }
    }

    /// An agent to start and how, checked against the settings.
    private struct AgentStart {
        var adapter: any AgentAdapter
        var preset: LaunchPreset?
        var prompt: String?
    }

    /// Only names the user's own settings know: an agent that can reach the socket must not be able
    /// to start another with arguments the user never chose.
    private func agentStart(for launch: ControlCommand.AgentLaunch, on machine: UUID?) throws(ControlError) -> AgentStart {
        let adapter: any AgentAdapter
        if let name = launch.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            guard let found = agentRegistry.adapters.first(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw ControlError("No agent is called \"\(name)\". Pass one of these:", candidates: agentRegistry.adapters.map(\.id))
            }
            adapter = found
        } else {
            adapter = defaultAgent
        }
        guard settings.isEnabled(adapter.id) else {
            throw ControlError("\(adapter.displayName) is turned off in Archipel's settings.")
        }
        guard isInstalled(adapter, on: machine) else {
            if let machine = home(of: adapter, workingOn: machine) { throw ControlError("\(adapter.displayName) isn't installed on \(machineName(machine)).") }
            throw ControlError("\(adapter.displayName) isn't installed, or Archipel can't find it on your PATH.")
        }

        var preset: LaunchPreset?
        if let name = launch.preset?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let presets = settings.launchPresets.filter { $0.agentID == adapter.id }
            if let id = UUID(uuidString: name), let byID = presets.first(where: { $0.id == id }) {
                preset = byID
            } else {
                let named = presets.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
                if named.count > 1 {
                    throw ControlError("More than one preset of \(adapter.displayName) is called \"\(name)\". Pass its id instead:", candidates: named.map(\.id.uuidString))
                }
                guard let found = named.first else {
                    if presets.isEmpty { throw ControlError("\(adapter.displayName) has no presets.") }
                    throw ControlError("\(adapter.displayName) has no preset called \"\(name)\". Its presets are:", candidates: presets.map(\.title))
                }
                preset = found
            }
        }

        var prompt: String?
        if let text = launch.prompt {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ControlError("The prompt is empty.") }
            guard text.utf8.count <= ControlProtocol.maxPromptBytes else {
                throw ControlError("The prompt is longer than \(ControlProtocol.maxPromptBytes / 1024) KB.")
            }
            // A shell would run the prompt as a command line.
            guard !adapter.initialPromptArguments(text).isEmpty else {
                throw ControlError(adapter.capabilities.acceptsPrompts ? "\(adapter.displayName) can't be started with a prompt." : "A shell can't be started with a prompt.")
            }
            prompt = text
        }
        return AgentStart(adapter: adapter, preset: preset, prompt: prompt)
    }

    /// A preset makes it a terminal, as it does for New Session with Preset. Throws when the session
    /// is known not to have started, so that nobody reports a task as handed over that nobody has.
    private func startAgent(_ start: AgentStart, in worktreeID: Worktree.ID, focus: Bool) async throws(ControlError) -> ControlResult.SessionInfo {
        let target = controlWindow(for: worktreeID)
        guard let id = newSession(in: worktreeID, agent: start.adapter, preset: start.preset, initialPrompt: start.prompt, select: focus, window: target.id)
        else { throw ControlError("The worktree is no longer in Archipel.") }
        if focus { target.bringForward() }
        await waitForStart(of: id)
        guard let session = workspace.session(id: id), let worktree = workspace.worktree(id: worktreeID)
        else { throw ControlError("The session was closed in Archipel while it started.") }
        let info = sessionInfo(session, in: worktree)
        if let error = SessionStart(info).error { throw error }
        return info
    }

    /// Returns once the session runs, failed to, or is taking longer than whoever ran the command
    /// should wait, as when a chat's agent is being installed. It then counts as starting.
    private func waitForStart(of id: Session.ID) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while workspace.session(id: id) != nil, isStillStarting(id), ContinuousClock.now < deadline {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
    }

    private func isStillStarting(_ id: Session.ID) -> Bool {
        if launchFailure(of: id) != nil || isWaitingForMachine(id) { return false }
        // A remote session has its terminal here before anything runs on the machine.
        if let remote = remote(of: id), !remote.isChat { return remote.stage == .connecting }
        if terminal(of: id) != nil { return false }
        guard let chat = chat(of: id) else { return true }
        if case .starting = chat.phase { return true }
        return false
    }

    /// Why a session is not running, nil while it runs or when it simply ended.
    private func problem(of id: Session.ID) -> String? {
        if let failure = launchFailure(of: id) { return failure }
        switch chat(of: id)?.phase {
        case .failed(let failure): return failure.message
        case .ended(let ending) where !ending.isClean: return ending.message
        case .starting, .ready, .ended, nil: break
        }
        if case .exited(let code) = activity(for: id).status, code != 0 { return "Exited with code \(code)." }
        return nil
    }

    /// Same pick as a jump from a notification: the window showing the worktree, then one on its
    /// island, then the active one. Always using the active window would yank the worktree out of
    /// whatever window the user has it open in.
    private func controlWindow(for worktreeID: Worktree.ID) -> WindowModel {
        window(id: workspace.windowForJump(to: worktreeID)) ?? activeWindow
    }

    // MARK: Opening

    private func open(_ command: ControlCommand.Open, _ resolver: ControlResolver) -> ControlResponse {
        do throws(ControlError) {
            switch command.target {
            case .web(let address):
                guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = url.host(), !host.isEmpty
                else { throw ControlError("Only http and https addresses with a host can be opened.") }
                let worktree = try resolver.worktree(command.worktree)
                // Always a tab, whatever the setting for links says: the agent asked for Archipel.
                let target = controlWindow(for: worktree.id)
                open(.web(url), in: worktree.id, window: target.id, preview: false, select: command.focus)
                if command.focus { target.bringForward() }
                return ControlResponse(result: ControlResult(opened: url.absoluteString))

            case .file(let path, let line, let column):
                let url = URL(fileURLWithPath: path).standardizedFileURL
                let isFile = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                guard isFile else {
                    throw ControlError(FileManager.default.fileExists(atPath: url.path) ? "\(url.path) isn't a file." : "There is no file at \(url.path).")
                }
                let worktree: Worktree
                if let selector = command.worktree {
                    worktree = try resolver.worktree(selector)
                } else if let holder = ControlResolver(workspace: workspace, workingDirectory: url.deletingLastPathComponent().path).currentWorktree {
                    // Where the file sits, a link included: its folder is resolved, the link itself not.
                    worktree = holder
                } else {
                    worktree = try resolver.worktree(nil)
                }
                // Asked before opening: an editor already showing the file answers at once, a new one
                // picks the request up when its text view is built.
                if let line { EditorReveal.request(url, line: line, column: column) }
                let target = controlWindow(for: worktree.id)
                open(.file(url), in: worktree.id, window: target.id, preview: false, select: command.focus)
                if command.focus { target.bringForward() }
                return ControlResponse(result: ControlResult(opened: url.path))
            }
        } catch {
            return ControlResponse(error: error)
        }
    }

    // MARK: Results

    private func machineName(_ id: UUID) -> String { remoteMachines.machine(id)?.name ?? "another machine" }

    /// A folder as the messages name it.
    private func place(of folder: URL) -> String {
        guard let machine = folder.machineID else { return folder.path }
        return CommandOutput.place(folder.pathOnItsMachine, on: machineName(machine))
    }

    private func worktreeInfo(_ worktree: Worktree) -> ControlResult.WorktreeInfo? {
        workspace.project(containingWorktree: worktree.id).map { worktreeInfo(worktree, in: $0) }
    }

    /// The change count is whatever the status poll last found, and only where it has looked:
    /// listing is no reason to start git in every worktree.
    private func worktreeInfo(_ worktree: Worktree, in project: Project) -> ControlResult.WorktreeInfo {
        ControlResult.WorktreeInfo(
            id: worktree.id,
            project: project.name,
            path: worktree.path.pathOnItsMachine,
            machine: worktree.path.machineID.map(machineName),
            branch: worktree.branch,
            isMain: worktree.isMain,
            sessions: worktree.sessions.count,
            changes: gitStates.existingState(for: worktree.id)?.summary?.changedFiles
        )
    }

    private func sessionInfo(_ session: Session, in worktree: Worktree) -> ControlResult.SessionInfo {
        ControlResult.SessionInfo(
            id: session.id,
            title: session.displayTitle,
            agent: session.agent.rawValue,
            worktree: worktree.id,
            worktreePath: worktree.path.pathOnItsMachine,
            machine: worktree.path.machineID.map(machineName),
            state: ControlResult.SessionInfo.State(activity(for: session.id)),
            detail: problem(of: session.id)
        )
    }
}
