import ArchipelCore
import Foundation
import RemoteFolderKit

/// The tabs of Close Other Tabs or Close Tabs to the Right that are still to close, behind the
/// tab the user is being asked about.
struct QueuedTabCloses {
    /// Tells one request from the next, for a continuation that wakes up after its request was
    /// replaced.
    let id = UUID()
    /// The tab whose question holds the rest back, nil once it was answered. Only an answer about
    /// this tab continues them.
    var asking: Tab.ID?
    var rest: [Tab.ID]
}

/// What closing asks lives in the window it was asked in, and so does the queue behind the question.
extension WindowModel {
    /// Closing a session tab ends the session. A file with unsaved edits or a session in the
    /// middle of something is not closed here; the user is asked first, in this window.
    func close(tab id: Tab.ID) {
        // Whatever was still to close after an earlier question went with that question.
        queuedTabCloses = nil
        guard let tab = app.workspace.tab(id: id) else { return }
        // Only the last tab of a file takes its buffer along. While another tab still shows it the
        // edits are not going anywhere, so there is nothing to ask.
        if case .file(let url) = tab.content, app.documents.isDirty(url), app.isLastTab(tab, showing: url) {
            tabAwaitingCloseDecision = tab
            return
        }
        if case .session(let session) = tab.content, let interruption = app.interruption(of: session, by: .close(tab)) {
            sessionAwaitingInterruptDecision = interruption
            return
        }
        if case .orchestrator(let run) = tab.content, let request = app.stopRequest(forClosing: tab, run: run) {
            runAwaitingStopDecision = request
            return
        }
        app.closeNow(tab)
    }

    /// Tabs with unsaved edits stay open so the edits aren't lost. Saving recreates the file.
    func closeFileTabs(under trashed: [URL]) {
        let roots = trashed.map { $0.standardizedFileURL.path }
        let tabs = app.workspace.allWorktrees.flatMap(\.panes).flatMap(\.tabs).filter { tab in
            guard case .file(let url) = tab.content else { return false }
            let path = url.standardizedFileURL.path
            return roots.contains { path == $0 || path.hasPrefix($0 + "/") } && !app.documents.isDirty(url)
        }
        for tab in tabs { close(tab: tab.id) }
    }

    func resolveClose(of tab: Tab, saving: Bool) {
        guard case .file(let url) = tab.content else { return }
        if saving, url.isRemote {
            Task {
                do {
                    try await app.documents.saveAndWait(url)
                } catch {
                    return keepOpen(after: error)
                }
                // Closed some other way meanwhile, or edited again, which has to be asked about.
                guard app.workspace.tab(id: tab.id) != nil else { return }
                if app.documents.isDirty(url), app.isLastTab(tab, showing: url) {
                    tabAwaitingCloseDecision = tab
                    return
                }
                app.closeNow(tab, askedIn: id)
                continueQueuedTabCloses(after: tab.id)
            }
            return
        }
        if saving {
            do {
                try app.documents.save(url)
            } catch {
                return keepOpen(after: error)
            }
        } else if app.isLastTab(tab, showing: url) {
            // The file may have been opened in another tab while the dialog was up; "Don't Save" was
            // about this tab and must not revert what that one shows.
            app.documents.discardChanges(url)
        }
        app.closeNow(tab)
        continueQueuedTabCloses(after: tab.id)
    }

    private func keepOpen(after error: any Error) {
        // The tabs queued behind this one stay open with it.
        queuedTabCloses = nil
        if case RemoteFiles.Failure.unconfirmed = error {
            app.problem = String(localized: "The machine didn't confirm the save, so the tab was kept open. Your edits are still in it, and Archipel checks again once the machine answers.")
        } else {
            app.problem = String(localized: "The file couldn't be saved, so its tab was kept open. \(error.localizedDescription)")
        }
    }

    func resolve(_ interruption: AppModel.SessionInterruption) {
        switch interruption.action {
        case .close(let tab):
            // The tab may have been closed some other way while the dialog was up.
            if app.workspace.tab(id: tab.id) != nil { app.closeNow(tab) }
            continueQueuedTabCloses(after: tab.id)
        case .restart(let fresh):
            app.restartSessionNow(interruption.sessionID, fresh: fresh)
        case .switchInterface(let interface):
            app.setInterface(interface, for: interruption.sessionID)
        }
    }

    func resolve(_ request: AppModel.RunStopRequest) {
        app.orchestrator.engine(for: request.runID)?.stop()
        app.closeNow(request.tab)
        // Close Other Tabs and the like wait behind this question, as behind any other.
        continueQueuedTabCloses(after: request.tab.id)
    }

    /// Restarts the session, asking first when that would interrupt it. One on another machine that
    /// couldn't be shown is only shown again, which interrupts nothing.
    func restartSession(_ id: Session.ID, fresh: Bool = false) {
        if app.showAgain(id, fresh: fresh) { return }
        if let interruption = app.interruption(of: id, by: .restart(fresh: fresh)) {
            sessionAwaitingInterruptDecision = interruption
            return
        }
        app.restartSessionNow(id, fresh: fresh)
    }

    /// Try Again on a session that couldn't start.
    func startAgain(_ id: Session.ID) {
        guard app.launchFailure(of: id) != nil, app.workspace.worktree(containing: id)?.path.isRemote == false else { return restartSession(id) }
        Task { await app.startAgain(id) }
    }

    /// Switches, asking first when that would stop a turn.
    func requestInterfaceSwitch(_ interface: SessionInterface, for id: Session.ID) {
        guard app.canSwitchInterface(id), app.workspace.session(id: id)?.effectiveInterface != interface else { return }
        if let interruption = app.interruption(of: id, by: .switchInterface(to: interface)) {
            sessionAwaitingInterruptDecision = interruption
            return
        }
        app.setInterface(interface, for: id)
    }

    /// Each tab goes through `close(tab:)`, so unsaved files and busy sessions still ask. The
    /// dialogs hold one question at a time, so the tabs behind the first one that raised a
    /// question wait for its answer: closing or saving goes on with them, Cancel leaves them open.
    ///
    /// Cancel is not reported to the model. The tabs it left stay queued until the next
    /// `close(tab:)`, which drops them, and nothing but an answer to the question they wait
    /// behind picks them up; that question cannot come back without a `close(tab:)` first.
    func close(tabs ids: [Tab.ID]) {
        var rest = ids[...]
        while let id = rest.popFirst() {
            // Skips a tab that went away while an earlier question was up, and drops what an
            // earlier request left queued.
            close(tab: id)
            if isAskingAboutClosing(id) {
                if !rest.isEmpty { queuedTabCloses = QueuedTabCloses(asking: id, rest: Array(rest)) }
                return
            }
        }
    }

    /// Goes on with the tabs that waited for the answer about this one. Does nothing after an
    /// answer to any other question, such as one tab closed by itself.
    func continueQueuedTabCloses(after id: Tab.ID) {
        guard var queued = queuedTabCloses, queued.asking == id else { return }
        queued.asking = nil
        queuedTabCloses = queued
        Task { [weak self] in
            // The dialog that was just answered is still on its way out, and it clears the
            // question it was shown for when it is gone. One raised before that would be lost.
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let current = self.queuedTabCloses, current.id == queued.id, current.asking == nil else { return }
            self.queuedTabCloses = nil
            // Something else is being asked by now. Closing around it would replace that question.
            guard self.tabAwaitingCloseDecision == nil, self.sessionAwaitingInterruptDecision == nil,
                  self.runAwaitingStopDecision == nil
            else { return }
            self.close(tabs: current.rest)
        }
    }

    private func isAskingAboutClosing(_ id: Tab.ID) -> Bool {
        if tabAwaitingCloseDecision?.id == id { return true }
        if case .close(let tab)? = sessionAwaitingInterruptDecision?.action { return tab.id == id }
        return runAwaitingStopDecision?.tab.id == id
    }
}
