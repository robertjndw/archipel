import AgentKit
import ArchipelCore
import Foundation

/// A project script running as a session's process.
struct ScriptRun: Equatable {
    typealias Kind = ScriptKind

    var kind: Kind
    var command: String
}

extension ScriptKind {
    var title: String {
        switch self {
        case .setup: String(localized: "Setup")
        case .run: String(localized: "Run")
        }
    }
}

extension AppModel {
    func project(ofWorktree id: Worktree.ID?) -> Project? {
        id.flatMap { workspace.project(containingWorktree: $0) }
    }


    /// The Run command: restarts the worktree's Run session if it has one, otherwise starts a new
    /// one. Without a run script there is nothing to start, so the settings open instead.
    func runProject(in worktreeID: Worktree.ID) {
        guard let project = project(ofWorktree: worktreeID) else { return }
        guard project.scripts.runCommand != nil else {
            activeWindow.openProjectSettings(project.id, showingScripts: true)
            return
        }
        startScript(.run, in: worktreeID)
        bringForwardWindow(showing: worktreeID)
    }

    /// Run Setup Script, as opposed to the run a new worktree starts by itself.
    func runSetupScript(in worktreeID: Worktree.ID) {
        startScript(.setup, in: worktreeID)
        bringForwardWindow(showing: worktreeID)
    }

    /// Reuses the worktree's session of that kind so repeated runs do not pile up tabs (and a
    /// second dev server does not fight the first over its port). That includes a tab restored
    /// after a relaunch, which is a plain shell until the script is run in it again. The script is
    /// read again each time, so edits in the settings apply on the next run.
    ///
    /// With `select` false the script runs without its tab being brought forward, for a worktree
    /// made from the command line.
    func startScript(_ kind: ScriptRun.Kind, in worktreeID: Worktree.ID, select: Bool = true) {
        guard let worktree = workspace.worktree(id: worktreeID), let project = project(ofWorktree: worktreeID) else { return }
        let command = switch kind {
        case .setup: project.scripts.setupCommand
        case .run: project.scripts.runCommand
        }
        guard let command else { return }
        let run = ScriptRun(kind: kind, command: command)

        // In the window that shows the worktree. A setup script starts right after its worktree was
        // made, which may have been in a window other than the active one.
        let window = workspace.window(holding: worktreeID)?.id ?? activeWindowID
        if let existing = worktree.sessions.first(where: { $0.script == kind }) {
            ensureLive(existing.id).script = run
            if select { self.select(session: existing.id, in: window) }
            // No confirmation: running the script again is itself the request to stop the last run.
            restartSessionNow(existing.id)
            return
        }

        // A custom title, because the terminal title of a script is whatever the script prints there.
        let session = Session(title: kind.title, hasCustomTitle: true, agent: .shell, script: kind, boundary: SessionBoundaryFloor.current)
        // Registered before the session exists in the workspace, since selecting it starts it.
        ensureLive(session.id).script = run
        guard select else {
            addSessionInBackground(session, to: worktreeID)
            return
        }
        changingSelection(in: window, keyboard: .wentToTab) {
            _ = $0.addSession(session, to: worktreeID)
            $0.selectSession(session.id)
        }
    }
}

extension WindowModel {
    func openProjectSettings(_ id: Project.ID, showingScripts: Bool = false) {
        guard readyForSheet() else { return }
        projectSettingsShowsScripts = showingScripts
        projectSettingsID = id
    }
}
