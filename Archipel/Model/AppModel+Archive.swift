import AppKit
import ArchipelCore
import EditorUI
import Foundation
import GitKit
import RemoteFolderKit

/// Something in the archive, for the list that restores and deletes it.
struct ArchiveEntry: Identifiable {
    enum Kind {
        /// With the live project it belongs to, which is where it comes back.
        case worktree(ArchivedWorktree, project: Project)
        case island(ArchivedIsland)
    }

    let kind: Kind

    var id: UUID {
        switch kind {
        case .worktree(let archived, _): archived.id
        case .island(let archived): archived.id
        }
    }

    var archivedAt: Date {
        switch kind {
        case .worktree(let archived, _): archived.archivedAt
        case .island(let archived): archived.archivedAt
        }
    }

    var title: String {
        switch kind {
        case .worktree(let archived, _): archived.worktree.displayName
        case .island(let archived): archived.island.name
        }
    }
}

/// An archive waiting for confirmation. The text is fixed when it is requested, so the dialog does
/// not change while it is open and agents finish.
struct ArchiveConfirmation: Identifiable {
    enum Target {
        case worktrees([Worktree.ID])
        case island(Island.ID)
    }

    let id = UUID()
    let target: Target
    let title: String
    let message: String
    let confirmLabel: String
    /// Set when confirming loses something for good. Archiving alone can be undone, so its button
    /// is not a red one.
    let isDestructive: Bool
}

/// What the line above the island switcher says about the last archive: that it is under way, that
/// it is done and can be undone, or that it is being undone.
struct ArchiveNotice: Equatable {
    enum Target: Equatable {
        case worktrees([Worktree.ID])
        case island(Island.ID)
    }

    enum Phase {
        case archiving, archived, restoring
    }

    /// Tells an archive that finishes whether the notice is still about it.
    var id = UUID()
    var phase: Phase
    var target: Target
    /// The worktree or island, or how many worktrees.
    var subject: String

    var text: String {
        switch phase {
        case .archiving: String(localized: "Archiving \(subject)…")
        case .archived: String(localized: "Archived \(subject)")
        case .restoring: String(localized: "Restoring \(subject)…")
        }
    }
}

/// Deleting something from the archive, which cannot be undone.
struct ArchiveDeletionRequest: Identifiable {
    enum Target {
        case worktree(Worktree.ID)
        case island(Island.ID)
    }

    let id = UUID()
    let target: Target
    let title: String
    let message: String
}

/// Archiving takes a worktree out of the sidebar and deletes its folder, after its uncommitted and
/// untracked files went into a ref of the repository (see `GitClient+Archive`). Everything else
/// about it stays on its project, so restoring brings it back with its sessions. An archived island
/// is only hidden; nothing on disk changes.
///
/// Archives, restores and deletions run one at a time through `archiveQueue`. They take git's
/// locks on the same repository (`git worktree` bookkeeping, packed refs), and the folder of one
/// can be the path another is about to recreate.
extension AppModel {
    // MARK: Listing

    /// Archived worktrees of live projects and archived islands, newest first. A worktree still on
    /// its way in is left out: until its folder is gone it can neither be restored nor deleted. One
    /// being deleted is left out too, and comes back if that fails.
    var archiveEntries: [ArchiveEntry] {
        let worktrees = workspace.islands.flatMap(\.projects).flatMap { project in
            project.archivedWorktrees
                .filter { !archivingWorktrees.contains($0.id) && !deletingArchivedWorktrees.contains($0.id) }
                .map { ArchiveEntry(kind: .worktree($0, project: project)) }
        }
        let islands = workspace.archivedIslands.map { ArchiveEntry(kind: .island($0)) }
        return (worktrees + islands).sorted { $0.archivedAt > $1.archivedAt }
    }

    /// `window` is the one the list opens in, nil for the active window.
    func showArchive(in window: WindowModel? = nil) {
        (window ?? activeWindow).present(.archive)
    }

    /// Called when the dialog that asks about a deletion has gone, whatever the answer was. The
    /// list had to make room for it and comes back, so several entries can go one after the other.
    func returnToArchive(in window: WindowModel) {
        guard window.returnsToArchive else { return }
        window.returnsToArchive = false
        // A turn later: AppKit still counts the dialog as attached while it says it ended.
        Task {
            if archiveEntries.isEmpty { window.focusFocusedTab() } else { showArchive(in: window) }
        }
    }

    // MARK: The notice in the sidebar

    /// How long an archive offers Undo before the notice goes. Edit > Undo still works after it.
    private static let archiveNoticeDuration = Duration.seconds(8)

    /// Shows `notice` in place of any other.
    private func show(_ notice: ArchiveNotice) {
        archiveNotice = notice
        holdArchiveNotice(false)
        // Only the outcome is worth interrupting VoiceOver for.
        if notice.phase == .archived { CommandPaletteModel.announce(notice.text) }
    }

    /// The pointer on the notice keeps it up, and starts its time over when it leaves.
    func holdArchiveNotice(_ isHeld: Bool) {
        archiveNoticeExpiry?.cancel()
        archiveNoticeExpiry = nil
        guard !isHeld, let notice = archiveNotice, notice.phase == .archived else { return }
        archiveNoticeExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.archiveNoticeDuration)
            guard !Task.isCancelled, self?.archiveNotice == notice else { return }
            self?.archiveNotice = nil
        }
    }

    /// Its Undo would find nothing once the thing was restored or deleted some other way.
    private func dropArchiveNotice(about target: ArchiveNotice.Target) {
        guard let notice = archiveNotice, notice.phase == .archived else { return }
        let isStale = switch (notice.target, target) {
        case (.worktrees(let shown), .worktrees(let gone)): !Set(shown).isDisjoint(with: gone)
        case (.island(let shown), .island(let gone)): shown == gone
        default: false
        }
        if isStale { archiveNotice = nil }
    }

    private static func noticeSubject(names: [String]) -> String {
        names.count == 1 ? names[0] : String(localized: "\(names.count) worktrees")
    }

    // MARK: Archiving worktrees

    /// True for a worktree whose branch was merged, so it is likely done with. Its row then
    /// offers Archive next to New Session.
    func suggestsArchiving(_ worktree: Worktree) -> Bool { isMerged(worktree) && canArchive(worktree) }

    func isMerged(_ worktree: Worktree) -> Bool {
        // Every row calls this. Not `gitState(for:)`, which looks the worktree up and would redraw them
        // all for any change to the workspace.
        guard let lookup = gitStates.existingState(for: worktree.id)?.pullRequestLookup, lookup.branch == worktree.branch else { return false }
        return lookup.pullRequest?.state == .merged
    }

    /// In the menus where Archive would be. It never can be there, so a dimmed Archive would only have
    /// the user try again later.
    static var noArchiveOnOtherMachines: String { String(localized: "Worktrees on Other Machines Can't Be Archived") }

    /// Archiving deletes the folder, so it needs git, a folder, and a workspace that can be saved:
    /// the entry on disk is the only thing that knows how to bring the folder back.
    func canArchive(_ worktree: Worktree) -> Bool {
        !worktree.isMain && canSave && isGitAvailable && !worktree.path.isRemote
            && !missingWorktrees.contains(worktree.id)
            && !archivingWorktrees.contains(worktree.id)
            && workspace.worktree(id: worktree.id) != nil
    }

    /// Archives the worktrees one after the other, asking first when that stops something at work,
    /// discards unsaved edits or deletes ignored files. Ones that cannot be archived are skipped.
    /// One undo brings back all that were archived. `window` is the one that asks, nil for the
    /// active window.
    func requestArchive(of worktrees: [Worktree], in window: WindowModel? = nil) {
        let archivable = worktrees.filter(canArchive)
        guard !archivable.isEmpty else { return }
        let window = window ?? activeWindow
        Task {
            var ignored: [Worktree.ID: [String]] = [:]
            for worktree in archivable { ignored[worktree.id] = await removalSurvey(of: worktree)?.ignoredFiles }
            // Git was asked meanwhile, and a second click may have archived them already.
            let archivable = archivable.filter(canArchive)
            guard !archivable.isEmpty else { return }
            let work = ongoingWork(in: archivable)
            let unsaved = archivable.flatMap { unsavedDocuments(under: $0.path) }
            let lost = Self.describe(ignored, of: archivable)
            guard !work.isEmpty || !unsaved.isEmpty || lost != nil else { return archive(archivable.map(\.id), in: window.id) }
            // The window may have been closed by now.
            let window = self.window(id: window.id) ?? activeWindow
            guard window.readyForSheet() else { return }
            window.archiveConfirmation = Self.confirmation(archiving: archivable, work: work, unsaved: unsaved, ignored: lost)
        }
    }

    /// What deleting the worktree's folder takes along. Nil without git.
    func removalSurvey(of worktree: Worktree) async -> GitRemovalSurvey? {
        guard isGitAvailable, let project = workspace.project(containingWorktree: worktree.id) else { return nil }
        return await git.removalSurvey(of: worktree.path, in: project.folderURL)
    }

    func unlock(_ worktree: Worktree) async throws {
        guard let project = workspace.project(containingWorktree: worktree.id) else { return }
        try await git.unlockWorktree(repository: project.folderURL, path: worktree.path)
    }

    /// The ignored files as a list for a sentence, the first few by name. Nil when there are none.
    static func describe(_ ignored: [Worktree.ID: [String]], of worktrees: [Worktree]) -> String? {
        let named = worktrees.flatMap { worktree in
            (ignored[worktree.id] ?? []).map { worktrees.count == 1 ? $0 : String(localized: "\($0) in \(worktree.displayName)") }
        }
        guard !named.isEmpty else { return nil }
        // One more is named rather than counted, which takes no more room.
        var shown = Array(named.prefix(named.count == 4 ? 4 : 3))
        if named.count > shown.count { shown.append(String(localized: "\(named.count - shown.count) more")) }
        return shown.formatted(.list(type: .and))
    }

    func resolve(_ confirmation: ArchiveConfirmation, in window: WindowModel) {
        switch confirmation.target {
        case .worktrees(let ids):
            archive(ids, in: window.id)
        case .island(let id):
            // Checked again, since things may have changed while the dialog was open.
            if let island = workspace.island(id: id), canArchive(island) { archiveIsland(id) }
        }
    }

    private func archive(_ ids: [Worktree.ID], in window: WindowPlace.ID) {
        let worktrees = ids.compactMap { workspace.worktree(id: $0) }.filter(canArchive)
        guard !worktrees.isEmpty else { return }
        archivingWorktrees.formUnion(worktrees.map(\.id))
        let notice = ArchiveNotice(
            phase: .archiving, target: .worktrees(worktrees.map(\.id)), subject: Self.noticeSubject(names: worktrees.map(\.displayName))
        )
        show(notice)
        Task {
            var archived: [Worktree.ID] = []
            var failures: [(name: String, reason: String)] = []
            for worktree in worktrees {
                do {
                    try await inArchiveQueue { try await self.archiveNow(worktree.id) }
                    archived.append(worktree.id)
                } catch is CancellationError {
                    // Removed, or taken along with its project or island, while it was archived.
                } catch {
                    failures.append((name: worktree.displayName, reason: error.localizedDescription))
                }
                archivingWorktrees.remove(worktree.id)
            }
            if !archived.isEmpty { registerArchiveUndo(of: archived, in: window) }
            // A later archive may have taken the line over.
            if archiveNotice?.id == notice.id {
                if archived.isEmpty {
                    archiveNotice = nil
                } else {
                    let names = worktrees.filter { archived.contains($0.id) }.map(\.displayName)
                    show(ArchiveNotice(id: notice.id, phase: .archived, target: .worktrees(archived), subject: Self.noticeSubject(names: names)))
                }
            }
            if let message = Self.archiveFailureMessage(failures) { problem = message }
        }
    }

    /// Archives one worktree without asking and without an undo. Throws, with the worktree back in
    /// the sidebar, when it could not be archived; `CancellationError` when it was removed, or
    /// went with its project or island, while git worked.
    func archiveWorktree(_ id: Worktree.ID) async throws {
        guard !archivingWorktrees.contains(id) else {
            throw GitError(message: String(localized: "The worktree is already being archived."))
        }
        archivingWorktrees.insert(id)
        defer { archivingWorktrees.remove(id) }
        try await inArchiveQueue { try await self.archiveNow(id) }
    }

    /// The app's part of what `WorktreeArchiver` puts in order.
    private func archiveNow(_ id: Worktree.ID) async throws {
        guard canSave else {
            throw GitError(message: String(localized: "This workspace can't be saved, and archiving needs to save it before the folder is deleted."))
        }
        try requireGit()
        guard let worktree = workspace.worktree(id: id), !worktree.isMain,
              let project = workspace.project(containingWorktree: id)
        else { throw CancellationError() }
        let path = worktree.path
        guard try WorktreeLocation.folderExists(path) else {
            throw GitError(message: String(localized: "The folder \(path.abbreviatedPath) is missing."))
        }
        // Read before the worktree leaves, which drops its git state. Kept so a squash-merged
        // branch can still be told merged when it is deleted from the archive.
        let mergedHead = gitState(for: id)?.pullRequestLookup.flatMap { lookup in
            lookup.branch == worktree.branch && lookup.pullRequest?.state == .merged ? lookup.pullRequest?.headCommit : nil
        }
        var unsaved: Set<URL> = []
        // The window that showed it, as the archive left it.
        var left: WindowPlace?
        let archiver = WorktreeArchiver(git: git, steps: .init(
            endSessions: {
                await self.suspendRuns(in: worktree)
                // The user may have removed it, or the repository may have moved, while the runs stopped.
                guard let current = self.workspace.worktree(id: id), current.path == path else {
                    self.reviveRuns(in: id)
                    throw CancellationError()
                }
                var entry: ArchivedWorktree?
                let shownIn = self.workspace.window(holding: id)?.id
                await self.endSessions(of: current) {
                    self.changingSelection { entry = $0.archiveWorktree(id: id, mergedHead: mergedHead) }
                    if entry != nil { self.missingWorktrees.remove(id) }
                    left = shownIn.flatMap { self.workspace.window(id: $0) }
                }
                guard entry != nil else {
                    self.reviveRuns(in: id)
                    throw CancellationError()
                }
            },
            record: { record, branch in
                self.mutate {
                    $0.updateArchivedWorktree(id: id) { archived in
                        archived.head = record.head
                        archived.snapshot = record.snapshot
                        archived.worktree.branch = branch
                    }
                }
                return self.saveNow()
            },
            repository: {
                guard self.workspace.archivedWorktree(id: id)?.worktree.path == path else { return nil }
                return self.workspace.project(containingArchivedWorktree: id)?.folderURL
            },
            isReferenced: { self.workspace.allArchivedWorktrees.contains { $0.id == id } },
            willDelete: {
                // Found while the folder is there, so a file opened through another spelling of its
                // path (`/private/var` for `/var`) still resolves to it.
                let resolvedRoot = Self.resolvedKey(path) + "/"
                unsaved = self.documents.dirtyURLs.filter { Self.resolvedKey($0).hasPrefix(resolvedRoot) }.union(self.unsavedDocuments(under: path))
            },
            putBack: {
                var restored = false
                self.mutate { restored = $0.restoreArchivedWorktree(id: id, select: false) }
                if restored {
                    self.select(worktree: id, ifStillAt: left)
                    self.refreshWorktreeDiscovery()
                    self.refreshGitStatus(of: [id], lookingUpPullRequests: false)
                }
                return restored
            }
        ))
        try await archiver.archive(id: id, at: path, in: project.folderURL)
        // Edits to files that no longer exist cannot be saved anywhere, and kept they would hold
        // up every Save All and the quit. Forgotten rather than closed, as `removeWorktree` does.
        for url in unsaved { documents.forget(url) }
        refreshWorktreeDiscovery()
    }

    /// Runs `leave`, which takes the worktree out of the sidebar and its sessions with it, and
    /// returns once their programs are gone, so that nothing writes into the folder any more.
    /// Programs on another machine are told to end, but not waited for.
    func endSessions(of worktree: Worktree, by leave: () -> Void) async {
        // Closing a terminal only hangs up its pty. The program in the foreground is the one that
        // may still be writing, so it is waited for, briefly.
        let processes = worktree.sessions.compactMap { terminal(of: $0.id)?.foregroundProcessID }
        leave()
        // Taken right away: a closed chat drops its entry by itself once its agent is gone.
        let chatStops = worktree.sessions.compactMap { stoppingChats[$0.id] }
        for stop in chatStops { await stop.value }
        await Self.waitForExit(of: processes, within: Self.terminalExitLimit)
    }

    /// Long enough for an agent to notice the hangup and exit, short enough not to hold up
    /// archiving or removing for a program that ignores it.
    private static let terminalExitLimit = Duration.seconds(2)

    private static func waitForExit(of processes: [pid_t], within limit: Duration) async {
        let own = getpid()
        var waiting = processes.filter { $0 != own }
        let deadline = ContinuousClock.now.advanced(by: limit)
        while true {
            waiting = waiting.filter(isRunning)
            guard !waiting.isEmpty, ContinuousClock.now < deadline else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A zombie counts as gone: it writes nothing, and it lingers until its parent reaps it.
    private static func isRunning(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        return Int32(info.kp_proc.p_stat) != Int32(SZOMB)
    }

    // MARK: Restoring worktrees

    /// Selects a worktree in the window slow work was started in, unless the user went somewhere else
    /// in that window meanwhile, or closed it. `place` is the window as it was then.
    func select(worktree id: Worktree.ID, ifStillAt place: WindowPlace?) {
        guard let place, workspace.window(id: place.id) != nil else { return }
        changingSelection(in: place.id) { $0.selectWorktree(id, ifStillAt: place) }
    }

    /// Brings an archived worktree back where it was and selects it in `window`, nil for the active
    /// one, unless `select` is false. Returns a note for the user when it came back without its saved
    /// changes, which says where they are. Throws, leaving it in the archive, when git refuses;
    /// `CancellationError` when its project was removed meanwhile, in which case the recreated folder
    /// is left as it is, as `createWorktree` does.
    func restoreArchivedWorktree(_ id: Worktree.ID, in window: WindowPlace.ID? = nil, select: Bool = true) async throws -> String? {
        // Now, since the user may be in another window by the time git is done.
        let window = window ?? activeWindowID
        guard !restoringWorktrees.contains(id), !archivingWorktrees.contains(id), !deletingArchivedWorktrees.contains(id) else {
            throw GitError(message: String(localized: "The worktree is already being restored or deleted."))
        }
        restoringWorktrees.insert(id)
        defer { restoringWorktrees.remove(id) }
        return try await inArchiveQueue { try await self.restoreNow(id, in: window, select: select) }
    }

    private func restoreNow(_ id: Worktree.ID, in window: WindowPlace.ID, select: Bool) async throws -> String? {
        guard let project = workspace.project(containingArchivedWorktree: id),
              let entry = project.archivedWorktrees.first(where: { $0.id == id })
        else { throw GitError(message: String(localized: "The worktree is no longer in the archive.")) }
        let path = entry.worktree.path
        try path.requireLocal()
        // Asked before git recreates anything, so a refusal leaves no folder behind.
        var trial = workspace
        guard trial.restoreArchivedWorktree(id: id) else {
            throw GitError(message: String(localized: "\(project.name) already has a worktree at \(path.abbreviatedPath)."))
        }
        let folderExisted = FileManager.default.fileExists(atPath: path.path(percentEncoded: false))

        guard let head = entry.head else {
            // The app quit before the files were saved, so they are all still in the folder.
            guard folderExisted else {
                throw GitError(message: String(localized: "The folder \(path.abbreviatedPath) was deleted before its files were saved, so the worktree can't be restored."))
            }
            // A ref the snapshot may have left before the quit is not dropped: it can just as well
            // hold changes an earlier restore kept aside.
            try putBackRestored(id, at: path, in: window, select: select)
            return nil
        }

        try requireGit()
        let restoration = try await git.restoreFromArchive(
            id: id, repository: project.folderURL, path: path, branch: entry.worktree.branch, head: head, snapshot: entry.snapshot
        )
        guard workspace.project(containingArchivedWorktree: id) != nil else { throw CancellationError() }
        try putBackRestored(id, at: path, in: window, select: select)
        // Ignored files went with the folder, and the setup script is what brings them back. Not
        // for a folder that was there all along.
        if !folderExisted, FileManager.default.fileExists(atPath: path.path(percentEncoded: false)),
           workspace.project(containingWorktree: id)?.scripts.setupCommand != nil {
            startScript(.setup, in: id, select: select)
        }
        guard case .changesKept(let commit) = restoration else { return nil }
        return Self.keptChangesNote(commit: commit, entry: entry, folderExisted: folderExisted)
    }

    private func putBackRestored(_ id: Worktree.ID, at path: URL, in window: WindowPlace.ID, select: Bool) throws {
        let sessions = workspace.archivedWorktree(id: id)?.worktree.sessions ?? []
        var restored = false
        if select {
            changingSelection(in: window) { restored = $0.restoreArchivedWorktree(id: id) }
        } else {
            mutate { restored = $0.restoreArchivedWorktree(id: id, select: false) }
        }
        guard restored else {
            throw GitError(message: String(localized: "The worktree is back at \(path.abbreviatedPath), but it couldn't be put back in the sidebar. It stays in the archive, and restoring it again picks up the folder."))
        }
        dropArchiveNotice(about: .worktrees([id]))
        handOverUnsentPrompts(of: sessions)
        missingWorktrees.remove(id)
        refreshBranches()
        refreshWorktreeDiscovery()
        refreshGitStatus(of: [id], lookingUpPullRequests: true)
    }

    private static func keptChangesNote(commit: String, entry: ArchivedWorktree, folderExisted: Bool) -> String {
        let short = String(commit.prefix(10))
        let ref = GitClient.archiveRef(entry.id)
        if folderExisted {
            return String(localized: "The worktree \(entry.worktree.displayName) was left half archived, and some of its files differ from what was saved. The saved files are in commit \(short), kept under \(ref). Run git restore --source=\(short) --worktree -- . in the worktree to bring them back.")
        }
        if commit == entry.snapshot {
            let branch = entry.worktree.branch ?? entry.worktree.displayName
            return String(localized: "The branch \(branch) has new commits since the worktree was archived, so its uncommitted changes were not put back. They are in commit \(short), kept under \(ref). Run git cherry-pick -n \(short) in the worktree to apply them.")
        }
        return String(localized: "The branch \(entry.worktree.branch ?? entry.worktree.displayName) was rewritten since the worktree was archived. The commit it was on is \(short), kept under \(ref).")
    }

    /// For undoing a batch: restores each one, and reports what went wrong and any changes that
    /// were kept aside. Only the first is selected, once all are back, and only if the user stayed
    /// where they were: opening each in turn would start its sessions and mark them as read.
    func restoreArchivedWorktrees(_ ids: [Worktree.ID]) {
        let names = ids.compactMap { workspace.archivedWorktree(id: $0)?.worktree.displayName }
        let notice = ArchiveNotice(phase: .restoring, target: .worktrees(ids), subject: Self.noticeSubject(names: names))
        show(notice)
        let place = workspace.activeWindow
        Task {
            defer { if archiveNotice?.id == notice.id { archiveNotice = nil } }
            var restored: Worktree.ID?
            var notes: [String] = []
            var failures: [(name: String, reason: String)] = []
            for id in ids {
                let name = workspace.archivedWorktree(id: id)?.worktree.displayName ?? String(localized: "Worktree")
                do {
                    let note = try await restoreArchivedWorktree(id, select: false)
                    if restored == nil { restored = id }
                    if let note { notes.append(note) }
                } catch is CancellationError {
                    // Its project was removed meanwhile.
                } catch {
                    failures.append((name: name, reason: error.localizedDescription))
                }
            }
            if let restored { select(worktree: restored, ifStillAt: place) }
            if let message = Self.restoreFailureMessage(failures) { problem = message }
            // Each in turn: `problem` queues what arrives while one is shown.
            for note in notes { problem = note }
        }
    }

    // MARK: Islands

    /// Only an island with projects, since an empty one is simply deleted, and never the last one.
    func canArchive(_ island: Island) -> Bool {
        !island.projects.isEmpty && workspace.islands.count > 1 && workspace.island(id: island.id) != nil
    }

    /// Asks first only when something in it is at work. Unsaved edits are not lost: the files stay
    /// on disk, and the edits wait for the quit prompt as for any closed tab.
    func requestArchive(of island: Island, in window: WindowModel? = nil) {
        guard canArchive(island) else { return }
        guard let stops = ongoingWork(in: island.projects.flatMap(\.worktrees)).stopWarning else { return archiveIsland(island.id) }
        let window = window ?? activeWindow
        guard window.readyForSheet() else { return }
        window.archiveConfirmation = ArchiveConfirmation(
            target: .island(island.id),
            title: String(localized: "Archive the island “\(island.name)”?"),
            message: stops + " " + String(localized: "Nothing is deleted from disk, and restoring the island brings its projects back."),
            confirmLabel: String(localized: "Archive Island"),
            isDestructive: false
        )
    }

    func archiveIsland(_ id: Island.ID) {
        var entry: ArchivedIsland?
        changingSelection { entry = $0.archiveIsland(id: id) }
        guard let entry else { return NSSound.beep() }
        registerArchiveUndo(ofIsland: id)
        show(ArchiveNotice(phase: .archived, target: .island(id), subject: entry.island.name))
    }

    /// Selects the island again. False, after saying why, when it cannot come back.
    @discardableResult
    func restoreArchivedIsland(_ id: Island.ID) -> Bool {
        guard let entry = workspace.archivedIslands.first(where: { $0.id == id }) else { return false }
        var restored = false
        changingSelection { restored = $0.restoreArchivedIsland(id: id) }
        guard restored else {
            problem = String(localized: "The island \(entry.island.name) couldn't be restored, because some of its projects or worktrees are in the sidebar again.")
            return false
        }
        dropArchiveNotice(about: .island(id))
        projectsReturned(entry.island.projects)
        return true
    }

    /// `comments` are the review comments to put back, by worktree. An archive never lost them.
    func projectsReturned(_ projects: [Project], comments: [URL: [ReviewComment]] = [:]) {
        handOverUnsentPrompts(of: projects.flatMap(\.worktrees).flatMap(\.sessions))
        for (path, comments) in comments {
            for comment in comments { reviewComments.add(comment, in: path) }
        }
        // What was kept per project went with it.
        for project in projects { loadIcon(of: project) }
        // Nobody needed their machines meanwhile.
        connectMachinesInUse()
        refreshBranches()
        refreshWorktreeDiscovery()
        refreshGitStatus(lookingUpPullRequests: true)
    }

    // MARK: Deleting from the archive

    func requestArchiveDeletion(ofWorktree id: Worktree.ID, in window: WindowModel? = nil) {
        let window = window ?? activeWindow
        guard let entry = workspace.archivedWorktree(id: id), !isBusyInArchive(id), window.readyForSheet() else { return }
        let name = entry.worktree.displayName
        var parts = [entry.snapshot == nil
            ? String(localized: "Its sessions are deleted.")
            : String(localized: "Its sessions and its saved uncommitted changes are deleted.")]
        if let branch = entry.worktree.branch {
            parts.append(String(localized: "The branch \(branch) is deleted too, unless it has commits that aren't merged."))
        }
        window.archiveDeletionRequest = ArchiveDeletionRequest(
            target: .worktree(id),
            title: String(localized: "Delete the archived worktree “\(name)”?"),
            message: parts.joined(separator: " ")
        )
    }

    func requestArchiveDeletion(ofIsland id: Island.ID, in window: WindowModel? = nil) {
        let window = window ?? activeWindow
        guard let entry = workspace.archivedIslands.first(where: { $0.id == id }), window.readyForSheet() else { return }
        window.archiveDeletionRequest = ArchiveDeletionRequest(
            target: .island(id),
            title: String(localized: "Delete the archived island “\(entry.island.name)”?"),
            message: deletionMessage(for: entry.island)
        )
    }

    func resolve(_ request: ArchiveDeletionRequest) {
        switch request.target {
        case .worktree(let id):
            Task {
                do {
                    try await deleteArchivedWorktree(id)
                } catch {
                    problem = String(localized: "The archived worktree couldn't be deleted. \(error.localizedDescription)")
                }
            }
        case .island(let id):
            deleteArchivedIsland(id)
        }
    }

    /// Drops the entry and its ref, then the branch, which git keeps when it has unmerged commits.
    /// Throws, keeping the entry so it can be tried again, when the ref cannot be deleted; an entry
    /// whose repository folder is gone is forgotten regardless. One on another machine is not gone.
    func deleteArchivedWorktree(_ id: Worktree.ID) async throws {
        guard !isBusyInArchive(id) else {
            throw GitError(message: String(localized: "The worktree is being restored or deleted already."))
        }
        dropArchiveNotice(about: .worktrees([id]))
        deletingArchivedWorktrees.insert(id)
        defer { deletingArchivedWorktrees.remove(id) }
        try await inArchiveQueue { try await self.deleteArchivedWorktreeNow(id) }
    }

    private func deleteArchivedWorktreeNow(_ id: Worktree.ID) async throws {
        guard let project = workspace.project(containingArchivedWorktree: id),
              let entry = project.archivedWorktrees.first(where: { $0.id == id })
        else { return }
        let repository = project.folderURL
        guard try WorktreeLocation.folderExists(repository) else {
            // Nothing is left to clean up, and nothing could ever be restored.
            mutate { _ = $0.deleteArchivedWorktree(id: id) }
            return
        }
        try requireGit()
        try await git.deleteArchiveRef(id: id, in: repository)
        await removeSnapshots(ofRuns: entry.worktree.orchestratorRunIDs, in: repository)
        mutate { _ = $0.deleteArchivedWorktree(id: id) }

        // A folder still there was left half archived and holds the branch checked out. It is the
        // user's to keep, and the sidebar suggests it again from now on.
        guard let branch = entry.worktree.branch,
              !FileManager.default.fileExists(atPath: entry.worktree.path.path(percentEncoded: false)),
              let branches = try? await git.localBranches(in: repository), branches.contains(branch),
              // git refuses one checked out in another worktree, which the user did not ask about.
              let checkedOut = try? await checkedOutBranches(of: project), !checkedOut.contains(branch)
        else { return }
        do {
            // A branch kept for unmerged commits is what the confirmation promised.
            _ = try await git.deleteBranch(branch, in: repository, mergedHead: entry.mergedHead)
        } catch {
            problem = String(localized: "The archived worktree was deleted, but its branch \(branch) couldn't be. \(error.localizedDescription)")
        }
    }

    /// Forgets the island. Its folders stay, and so do the refs of archived worktrees in it.
    func deleteArchivedIsland(_ id: Island.ID) {
        dropArchiveNotice(about: .island(id))
        let projects = workspace.archivedIslands.first { $0.id == id }?.island.projects ?? []
        mutate { _ = $0.deleteArchivedIsland(id: id) }
        projects.forEach(forgetRelay)
    }

    private func isBusyInArchive(_ id: Worktree.ID) -> Bool {
        restoringWorktrees.contains(id) || archivingWorktrees.contains(id) || deletingArchivedWorktrees.contains(id)
    }

    // MARK: Taken folders

    /// The archived worktree that keeps `path` for its return, from any project or archived island.
    func archivedWorktree(atPath path: URL) -> Worktree? {
        let key = Project.worktreeKey(path)
        return workspace.allArchivedWorktrees.first { Project.worktreeKey($0.path) == key }
    }

    /// The archived island with a project at `folder`, or a worktree of one there. Touches the disk.
    func archivedIsland(holding folder: URL) -> ArchivedIsland? {
        let key = Self.resolvedKey(folder)
        return workspace.archivedIslands.first { archived in
            archived.island.projects.contains { project in
                Self.resolvedKey(project.folderURL) == key || project.worktrees.contains { Self.resolvedKey($0.path) == key }
            }
        }
    }

    func reportArchivedFolder(_ folder: URL, in island: ArchivedIsland) {
        problem = String(localized: "\(folder.abbreviatedPath) is in the archived island \(island.island.name). Restore the island from the archive to get it back.")
    }

    // MARK: Helpers

    /// Runs `body` once everything queued before it is done.
    private func inArchiveQueue<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = archiveQueue
        let work = Task {
            await previous?.value
            return try await body()
        }
        archiveQueue = Task { _ = try? await work.value }
        return try await work.value
    }

    private static func confirmation(archiving worktrees: [Worktree], work: OngoingWork, unsaved: [URL], ignored: String?) -> ArchiveConfirmation {
        var parts = [work.stopWarning].compactMap(\.self)
        switch unsaved.count {
        case 0: break
        case 1: parts.append(String(localized: "Unsaved changes to \(unsaved[0].lastPathComponent) are discarded."))
        default: parts.append(String(localized: "Unsaved changes to \(unsaved.count) files are discarded."))
        }
        if let ignored { parts.append(String(localized: "Ignored files are deleted for good: \(ignored).")) }
        let single = worktrees.count == 1
        parts.append(single
            ? String(localized: "Uncommitted files are kept and come back when you restore the worktree.")
            : String(localized: "Uncommitted files are kept and come back when you restore the worktrees."))
        if work.runs + work.restingRuns > 0 { parts.append(String(localized: "You can resume an unfinished run then.")) }
        return ArchiveConfirmation(
            target: .worktrees(worktrees.map(\.id)),
            title: single
                ? String(localized: "Archive the worktree “\(worktrees[0].displayName)”?")
                : String(localized: "Archive \(worktrees.count) worktrees?"),
            message: parts.joined(separator: " "),
            confirmLabel: single ? String(localized: "Archive Worktree") : String(localized: "Archive \(worktrees.count) Worktrees"),
            isDestructive: !unsaved.isEmpty || ignored != nil
        )
    }

    private static func archiveFailureMessage(_ failures: [(name: String, reason: String)]) -> String? {
        switch failures.count {
        case 0: nil
        case 1: String(localized: "The worktree \(failures[0].name) couldn't be archived. \(failures[0].reason)")
        default: String(localized: "\(failures.count) worktrees couldn't be archived:\n\n") + Self.bulleted(failures)
        }
    }

    private static func restoreFailureMessage(_ failures: [(name: String, reason: String)]) -> String? {
        switch failures.count {
        case 0: nil
        case 1: String(localized: "The worktree \(failures[0].name) couldn't be restored. \(failures[0].reason)")
        default: String(localized: "\(failures.count) worktrees couldn't be restored:\n\n") + Self.bulleted(failures)
        }
    }

    private static func bulleted(_ failures: [(name: String, reason: String)]) -> String {
        failures.map { "• \($0.name): \($0.reason)" }.joined(separator: "\n\n")
    }
}
