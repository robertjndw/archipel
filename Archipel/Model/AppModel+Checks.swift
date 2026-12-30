import AgentKit
import ArchipelCore
import Foundation
import GitKit

/// Where pull request feedback goes: a session already open in the worktree, or one started for it.
enum AgentSendTarget: Hashable {
    case session(Session.ID)
    case newSession
}

extension AppModel {
    /// True while logs download and while the text waits for an agent that is still starting.
    func isSendingPullRequestFeedback(in worktreeID: Worktree.ID) -> Bool {
        if feedbackInFlight.contains(worktreeID) { return true }
        return workspace.worktree(id: worktreeID)?.sessions.contains { session in
            if case .prompt = pendingReview(of: session.id)?.payload { true } else { false }
        } ?? false
    }

    /// Selects the worktree in `window` and opens its Pull Request tab there.
    func showPullRequest(of worktreeID: Worktree.ID, in window: WindowModel) {
        guard gitState(for: worktreeID)?.pullRequest != nil else { return }
        window.select(worktree: worktreeID)
        window.revealInspector(.pullRequest)
    }

    /// Sends every failing check of the worktree's pull request, with its unresolved review threads.
    func fixFailingChecks(in worktreeID: Worktree.ID, to target: AgentSendTarget) {
        guard settings.pullRequestFixesEnabled, let pullRequest = gitState(for: worktreeID)?.pullRequest else { return }
        let failed = pullRequest.checks.filter { $0.status == .failed }
        sendPullRequestFeedback(in: worktreeID, checks: failed, threads: nil, to: target)
    }

    /// Sends the given failing checks (their logs fetched now) and review threads to an agent.
    /// `threads` nil means fetch the PR's unresolved threads; empty means send none.
    ///
    /// The text is pasted, not submitted, through the same delivery as the diff's review comments.
    /// A new session is only started once the text is ready, so a fetch that fails leaves no
    /// empty tab behind.
    func sendPullRequestFeedback(in worktreeID: Worktree.ID, checks: [CICheck], threads: [ReviewThread]?, to target: AgentSendTarget) {
        guard let worktree = workspace.worktree(id: worktreeID), let state = gitState(for: worktreeID),
              let pullRequest = state.pullRequest, pullRequest.state == .open,
              !isSendingPullRequestFeedback(in: worktreeID),
              checks.isEmpty || settings.pullRequestFixesEnabled
        else { return }
        // Read before the logs download, like the agent below.
        let instructions = settings.fixChecksInstructions
        // Read before the logs download, so the agent that starts is the one the menu named.
        let newSessionAgent = promptAgent(on: machineID(ofWorktree: worktreeID))
        if target == .newSession, newSessionAgent == nil { return }
        feedbackInFlight.insert(worktreeID)
        // Shown at once, so the click visibly did something while the logs download.
        let startedIn = workspace.window(holding: worktreeID)?.id ?? activeWindowID
        if case .session(let id) = target { select(session: id, in: startedIn) }
        bringForwardWindow(showing: worktreeID)
        let folder = worktree.path

        Task { [weak self] in
            defer { self?.feedbackInFlight.remove(worktreeID) }
            guard let host = await state.codeHost() else {
                self?.problem = checks.isEmpty
                    ? String(localized: "Couldn't reach the pull request's host, so the review comments weren't sent. Make sure its command line tool (gh for GitHub) is installed, then try again.")
                    : String(localized: "Couldn't reach the pull request's host, so the CI failures weren't sent. Make sure its command line tool (gh for GitHub) is installed, then try again.")
                return
            }
            async let fetchedThreads = Self.threads(threads, of: pullRequest, from: host, in: folder)
            let failures = await Self.failures(of: checks, from: host, in: folder)
            let (sentThreads, threadsFailed) = await fetchedThreads
            guard let self else { return }

            // A check whose host has no log (an outside CI service) still gives the agent its name
            // and link, so only logs that failed to download count as nothing learned.
            if threadsFailed, failures.allSatisfy(\.logFailed) {
                self.problem = checks.isEmpty
                    ? String(localized: "Couldn't download the review comments of pull request \(pullRequest.displayNumber), so nothing was sent. Check your connection and try again.")
                    : String(localized: "Couldn't download the CI logs or review comments of pull request \(pullRequest.displayNumber), so nothing was sent. Check your connection and try again.")
                return
            }
            guard !failures.isEmpty || !sentThreads.isEmpty else {
                self.problem = String(localized: "There's nothing to send: pull request \(pullRequest.displayNumber) has no failing checks or unresolved review comments.")
                return
            }
            // The user may have removed the worktree or closed the session while the logs downloaded;
            // sending then would start a session they no longer want, or go nowhere.
            guard self.workspace.worktree(id: worktreeID) != nil else { return }
            let text = CIFailurePrompt.text(request: pullRequest, failures: failures, threads: sentThreads, instructions: instructions)
            let sessionID: Session.ID
            switch target {
            case .session(let id):
                guard self.workspace.session(id: id) != nil else { return }
                sessionID = id
            case .newSession:
                guard let agent = newSessionAgent,
                      let id = self.newSession(in: worktreeID, agent: agent, window: self.workspace.window(holding: worktreeID)?.id ?? startedIn)
                else { return }
                sessionID = id
            }
            self.queueDelivery(.prompt(text, kind: checks.isEmpty ? .reviewThreads : .pullRequestFeedback), to: sessionID, window: startedIn)
        }
    }

    /// Sends the files that conflict with the pull request's base branch, and how to bring the branch up to date.
    ///
    /// Like the feedback above, the text is pasted and a new session starts only once it is ready.
    /// Asking git for the files can fail, for example offline; the prompt then names the base branch
    /// alone and the agent finds the files itself, so a failure never holds the send back.
    func resolveConflicts(in worktreeID: Worktree.ID, to target: AgentSendTarget) {
        guard settings.pullRequestFixesEnabled, workspace.worktree(id: worktreeID) != nil,
              let state = gitState(for: worktreeID), let pullRequest = state.pullRequest, pullRequest.hasConflicts,
              !isSendingPullRequestFeedback(in: worktreeID)
        else { return }
        // A rebased branch needs a forced push, which Archipel never does for a machine.
        let strategy = state.root.isRemote ? .merge : settings.resolveConflictsStrategy
        let instructions = settings.resolveConflictsInstructions
        let newSessionAgent = promptAgent(on: machineID(ofWorktree: worktreeID))
        if target == .newSession, newSessionAgent == nil { return }
        feedbackInFlight.insert(worktreeID)
        // Shown at once, so the click visibly did something while the base branch downloads.
        let startedIn = workspace.window(holding: worktreeID)?.id ?? activeWindowID
        if case .session(let id) = target { select(session: id, in: startedIn) }
        bringForwardWindow(showing: worktreeID)

        Task { [weak self] in
            defer { self?.feedbackInFlight.remove(worktreeID) }
            let conflicts = try? await state.conflicts(with: pullRequest)
            guard let self else { return }
            // The user may have removed the worktree or closed the session while the base downloaded.
            guard self.workspace.worktree(id: worktreeID) != nil else { return }
            let text = ConflictPrompt.text(request: pullRequest, conflicts: conflicts, strategy: strategy, canFetch: !state.root.isRemote, instructions: instructions)
            let sessionID: Session.ID
            switch target {
            case .session(let id):
                guard self.workspace.session(id: id) != nil else { return }
                sessionID = id
            case .newSession:
                guard let agent = newSessionAgent,
                      let id = self.newSession(in: worktreeID, agent: agent, window: self.workspace.window(holding: worktreeID)?.id ?? startedIn)
                else { return }
                sessionID = id
            }
            self.queueDelivery(.prompt(text, kind: .conflicts), to: sessionID, window: startedIn)
        }
    }

    /// One download per check, side by side, in the checks' order. A log that fails to download
    /// doesn't sink the others: the agent is told it is missing instead.
    nonisolated private static func failures(of checks: [CICheck], from host: any CodeHost, in folder: URL) async -> [CIFailurePrompt.Failure] {
        await withTaskGroup(of: (Int, CIFailurePrompt.Failure).self) { group in
            for (index, check) in checks.enumerated() {
                group.addTask {
                    let command = host.fullLogCommand(for: check)
                    do {
                        let log = try await host.failedLog(of: check, in: folder)
                        return (index, CIFailurePrompt.Failure(check: check, log: log, fullLogCommand: command))
                    } catch {
                        return (index, CIFailurePrompt.Failure(check: check, fullLogCommand: command, logFailed: true))
                    }
                }
            }
            var results = [CIFailurePrompt.Failure?](repeating: nil, count: checks.count)
            for await (index, failure) in group { results[index] = failure }
            return results.compactMap { $0 }
        }
    }

    /// The threads to send, and whether fetching them failed. A failed fetch sends none rather than
    /// holding back the checks, which are usually what the user asked for.
    nonisolated private static func threads(
        _ given: [ReviewThread]?, of request: GitPullRequest, from host: any CodeHost, in folder: URL
    ) async -> (threads: [ReviewThread], failed: Bool) {
        if let given { return (given, false) }
        do {
            return (try await host.unresolvedReviewThreads(of: request, in: folder).filter { !$0.isOutdated }, false)
        } catch {
            return ([], true)
        }
    }
}
