import AppKit
import ArchipelCore

extension AppModel {
    /// Only from the real model's init: previews and the UI tests leave the controller inert.
    func startLiveActivity() {
        liveActivity.isEnabled = { [weak self] in self?.settings.liveActivityEnabled ?? false }
        liveActivity.desiredState = { [weak self] previous in self?.liveActivityState(previous: previous) }
        liveActivity.watchesScreenSharing = { [weak self] in self?.settings.holdsNotificationsWhileSharingScreen ?? false }
        if #available(macOS 27.3, *) {
            AnswerWorkspaceActivityIntent.answer = { [weak self] sessionID, token, allow in
                self?.answerFromLiveActivity(sessionID: sessionID, token: token, allow: allow)
            }
        }
        liveActivity.activate()
    }

    /// Made from the menu bar panel's entries, so the activity and the panel cannot disagree.
    private func liveActivityState(previous: WorkspaceActivityState?) -> WorkspaceActivityState? {
        let summary = workspaceAttention
        // Most updates of a quiet workspace end here, before the entries are walked.
        guard summary.dominant != nil else {
            _ = liveActivity.answerToken(for: nil)
            return nil
        }
        let menuEntries = menuBarEntries
        let entries = menuEntries.map { entry in
            WorkspaceActivityState.Entry(
                id: entry.id,
                phase: Self.liveActivityPhase(of: entry.kind),
                title: entry.title,
                subtitle: "\(entry.agentName) · \(entry.location)",
                detail: entry.detail
            )
        }
        let hidesText = settings.holdsNotificationsWhileSharingScreen && ScreenSharingDetector.isSharing()
        let subject = hidesText ? nil : menuEntries.first.flatMap(answerSubject(for:))
        let token = liveActivity.answerToken(for: subject)
        let answerable = subject.flatMap { subject in
            token.map { WorkspaceActivityState.Answerable(sessionID: subject.sessionID, token: $0) }
        }
        return WorkspaceActivityState.make(
            summary: summary,
            entries: entries,
            answerable: answerable,
            hidesText: hidesText,
            previous: previous,
            now: .now
        )
    }

    private static func liveActivityPhase(of kind: MenuBarEntry.Kind) -> WorkspaceActivityState.Phase {
        switch kind {
        case .needsYou: .needsYou
        case .failed: .failed
        case .working: .working
        case .unread: .unread
        }
    }

    /// The request a press of Allow or Deny would answer: only where a notification about the same
    /// session would offer those buttons.
    private func answerSubject(for entry: MenuBarEntry) -> WorkspaceActivityAnswers.Subject? {
        guard entry.kind == .needsYou, let session = workspace.session(id: entry.id) else { return nil }
        let activity = activity(for: entry.id)
        guard notificationCategory(for: session, activity: activity) == .permission else { return nil }
        return WorkspaceActivityAnswers.Subject(
            sessionID: entry.id,
            request: activity.pendingRequest,
            status: AttentionNotifier.statusKey(activity.status)
        )
    }

    /// From the activity's buttons. A press drawn from an outdated state opens the session instead,
    /// so the user sees what is really waiting.
    func answerFromLiveActivity(sessionID: String, token: String, allow: Bool) {
        guard let id = UUID(uuidString: sessionID) else { return }
        guard let subject = liveActivity.takeSubject(answeredBy: id, token: token) else { return jump(to: id) }
        let response = AttentionNotifier.Response(
            sessionID: id,
            choice: allow ? .allow : .deny,
            status: subject.status,
            token: token
        )
        answer(response, about: subject.request)
    }

    // MARK: Clicks

    /// A click on the activity. Its views link each entry to its session; a click anywhere else
    /// (or on a view that set no link) goes to whatever needs the user most.
    func openFromLiveActivity(_ url: URL?) {
        let target = url.flatMap(WorkspaceActivityLink.sessionID(from:)) ?? menuBarEntries.first?.id
        if let target, workspace.worktree(containing: target) ?? workspace.worktree(containingRun: target) != nil {
            jump(to: target)
        } else {
            showActiveWindow()
        }
    }
}
