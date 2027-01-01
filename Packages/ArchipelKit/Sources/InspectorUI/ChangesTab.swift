import GitKit
import RemoteFolderKit
import SwiftUI
import UISupport

struct ChangeID: Hashable {
    var path: String
    var staged: Bool
}

/// Whether a list, the Changes list to begin with, should animate from one set of rows to the next.
/// Staging or unstaging a file or two should fold the row out of one section and into the other, but
/// a branch switch or an agent rewriting half the tree can change thousands of rows at once, and
/// animating those in a List costs far more than it shows.
enum ChangeListMotion {
    /// Above this many rows, before or after, the list changes without animation.
    static let maxRows = 200
    /// Rows that appear or disappear, counting a file that moves between sections twice.
    static let maxChangedRows = 10

    /// `old` is nil before the list has shown anything, which never animates.
    static func animates<ID: Hashable>(from old: [ID]?, to new: [ID], maxChanged: Int = maxChangedRows) -> Bool {
        guard let old, old.count <= maxRows, new.count <= maxRows else { return false }
        return Set(old).symmetricDifference(new).count <= maxChanged
    }

    static func listing(of status: GitStatus) -> [ChangeID] {
        status.staged.map { ChangeID(path: $0.path, staged: true) }
            + status.unstaged.map { ChangeID(path: $0.path, staged: false) }
    }
}

extension Set {
    /// What is left of a list's selection after rows went away, or nil when all are still listed.
    /// Empty when only one of several is left: a single selected row opens its file or diff, and the user
    /// didn't pick that one.
    func remaining(where isListed: (Element) -> Bool) -> Set? {
        let listed = filter(isListed)
        guard listed.count != count else { return nil }
        return count > 1 && listed.count == 1 ? [] : listed
    }
}

/// The rows the list last showed, for `ChangeListMotion` to compare the next ones against. A
/// reference so that recording them does not invalidate the view a second time.
private final class ShownListing {
    var ids: [ChangeID]?
}

private struct ListedChange: Identifiable {
    var change: GitFileChange
    var staged: Bool
    var id: ChangeID { ChangeID(path: change.path, staged: staged) }
}

/// The Changes tab's own state: what is selected, the message being written, errors to show and the
/// queue of git commands started here. Everything git says about the worktree, and whether a push,
/// pull, fetch or commit runs in it, is in the shared `GitWorktreeState`, which the sidebar and the
/// menus read too.
@MainActor @Observable
final class ChangesModel {
    enum Phase { case loading, notRepository, ready }

    let state: GitWorktreeState
    var root: URL { state.root }
    var actionError: String? {
        didSet { updateRetention() }
    }
    var selection: Set<ChangeID> = []
    private let git = GitClient()

    /// Kept outside the view so switching inspector tabs does not lose a half-written message, and
    /// in `CommitMessageDrafts` rather than in the model so switching worktrees does not either.
    /// Read from there every time instead of copied once: a commit can finish in a model that the
    /// inspector has already replaced, and its successor must not keep showing the committed text.
    var message: String {
        get { CommitMessageDrafts.shared.draft(for: root) }
        set { CommitMessageDrafts.shared.set(newValue, for: root) }
    }
    /// Set while the operation in `state` is one this model started, which is the one whose error
    /// it has to deliver.
    @ObservationIgnored private var runsOperation = false {
        didSet { updateRetention() }
    }
    /// Bumped when a push or pull lands, so its arrow can fly off before the label changes.
    private(set) var syncCompletion = SyncCompletion(count: 0, direction: .up)
    /// Bumped when a commit lands, for the commit button's checkmark.
    private(set) var commitCompletions = 0
    /// The newest git command started from here: a stage, unstage or discard, and the git part of a
    /// commit, push, pull or fetch. Each one waits for the one before, since two git processes
    /// writing the index at once make the second fail on index.lock.
    private var pendingChange: Task<Void, Never>?
    /// Stages, unstages and discards that have not finished. They show no progress of their own,
    /// but one that fails has an error to deliver, see `ChangesModelStore`.
    @ObservationIgnored private var changesInFlight = 0
    /// What the last stage, unstage or discard left in `actionError`: its failure or its notice.
    /// The next one that works takes only that away again. Anything put there since, such as the
    /// reason a discard was turned down, was never its to clear.
    @ObservationIgnored private var changeMessage: String?
    /// Set when the worktree is gone. Git may still be running for it, and what that ends with
    /// must not put the model back in the store for the next worktree at the same path to find.
    @ObservationIgnored fileprivate var isRetired = false
    /// The folder this model was made for, see `ChangesModelStore.model(for:)`.
    @ObservationIgnored fileprivate let folder: FolderIdentity?
#if DEBUG
    /// Set on preview samples, which have no repository behind them and must never run git.
    @ObservationIgnored fileprivate var isPreviewSample = false
#endif

    typealias Activity = GitOperation

    init(state: GitWorktreeState) {
        self.state = state
        folder = FolderIdentity(of: state.root)
    }

    /// What the tab lists. Empty until the first read.
    var status: GitStatus { state.status ?? .empty }

    var phase: Phase {
        if state.status != nil { return .ready }
        return state.isRepository == false ? .notRepository : .loading
    }

    var refreshError: String? { state.refreshError }

    /// Whatever runs in the worktree, also when the Project menu or the palette started it.
    var activity: Activity? { state.operation }

    var commitControl: CommitControl {
        CommitControl(status: status, message: message, isBusy: activity != nil)
    }

    var syncState: SyncState { state.syncState }

    /// While git still runs for this model, or it holds an error nobody dismissed, the store keeps
    /// it for the inspector to pick up again. Otherwise the inspector's reference is the only one.
    private func updateRetention() {
#if DEBUG
        if isPreviewSample { return }
#endif
        if isRetired { return }
        if runsOperation || changesInFlight > 0 || actionError != nil {
            ChangesModelStore.shared.keep(self)
        } else {
            ChangesModelStore.shared.release(self)
        }
    }

    var primaryAction: PrimaryAction {
        PrimaryAction(commit: commitControl, sync: syncState)
    }

    /// The current branch's pull request, see `GitWorktreeState.pullRequest`.
    var pullRequest: GitPullRequest? { state.pullRequest }

    /// Reads into the shared state, so the sidebar row moves with the list. With a status already
    /// on screen a failed read keeps the list, and without one the tab shows that loading failed,
    /// see `ChangesTab.content`.
    func refresh() async {
#if DEBUG
        if isPreviewSample { return }
#endif
        await state.refresh()
    }

    /// The remotes and the branch's pull request, which change slowly. Driven by tab appearance,
    /// app activation and branch or upstream changes; the poll leaves the remotes alone while the
    /// branch has an upstream. An answer younger than half a minute is not asked again, the same
    /// as when the app comes forward.
    func refreshRemoteInfo() async {
#if DEBUG
        if isPreviewSample { return }
#endif
        await state.refresh(GitRefreshRequest(readsRemotes: true, pullRequestAge: .seconds(30)))
    }

    func stage(_ changes: [GitFileChange]) {
        let paths = changes.map(\.path)
        perform { try await $0.stage(paths, in: $1) }
    }

    func unstage(_ changes: [GitFileChange]) {
        // Unstaging only the new name of a rename would leave the old name's deletion staged.
        let paths = changes.flatMap { [$0.path] + [$0.originalPath].compactMap(\.self) }
        perform { try await $0.unstage(paths, in: $1) }
    }

    func stageAll() {
        perform { git, root in
            // Asked now rather than read off the screen, where a merge an agent started a moment
            // ago may not have arrived yet.
            let paths = Self.pathsToStageAll(try await git.status(in: root).unstaged)
            guard !paths.isEmpty else { return }
            try await git.stage(paths, in: root)
        }
    }

    /// What Stage All and Commit All stage: every unstaged entry except submodules `git add` takes
    /// nothing from, and two kinds that `git add -A` would get wrong. An unmerged file would be
    /// marked resolved with its conflict markers still in it, which is what `CommitControl` keeps
    /// Commit All from doing. A folder is a nested repository or linked worktree (see
    /// `isDiscardable`), and would go in as an embedded repository that clones cannot check out.
    /// Staging either stays a deliberate click on its own row.
    nonisolated static func pathsToStageAll(_ unstaged: [GitFileChange]) -> [String] {
        unstaged
            .filter { $0.kind != .conflicted && $0.isStagedWithAll }
            .flatMap { [$0.path] + [$0.originalPath].compactMap(\.self) }
    }

    func unstageAll() {
        perform { try await $0.unstageAll(in: $1) }
    }

    /// What the files of some changes look like on disk right now, to hand back to `discard` or
    /// `discardAll` once the user has answered.
    func stamps(of changes: [GitFileChange]) -> [String: FileStamp] {
        Dictionary(changes.flatMap(\.discardedPaths).map { ($0, FileStamp(of: root.appending(path: $0))) }) { first, _ in first }
    }

    /// The same for a worktree on another machine, which has to be asked.
    func remoteStamps(of changes: [GitFileChange]) async throws -> [String: FileStamp] {
        let paths = Set(changes.flatMap(\.discardedPaths))
        let stamps = try await RemoteFiles.stamps(of: paths.map { root.appending(path: $0) })
        return Dictionary(uniqueKeysWithValues: paths.compactMap { path in stamps[root.appending(path: path)].map { (path, FileStamp($0)) } })
    }

    /// `discard` or `discardAll` for a worktree on another machine. `seen` was asked for when the
    /// question went up and can still be on its way.
    func discardRemotely(_ request: DiscardRequest, seen: Task<[String: FileStamp], any Error>?) async {
        do {
            guard let seen = try await seen?.value else { return }
            let now = try await remoteStamps(of: request.changes)
            switch request {
            case .file(let change, let staged, _): discard(change, staged: staged, seen: seen, now: now)
            case .several(let changes, let staged): discardAll(changes, staged: staged, seen: seen, now: now)
            case .allUnstaged(let changes): discardAll(changes, seen: seen, now: now)
            }
        } catch {
            // Without knowing what is there now nothing gets thrown away.
            actionError = String(localized: "Nothing was discarded. \(error.localizedDescription)")
        }
    }

    /// An agent can rewrite a file while the confirmation is open without its entry changing at
    /// all, and what it wrote was never agreed to. `now` is what another machine said just before.
    private func isUntouched(_ change: GitFileChange, since seen: [String: FileStamp]?, now: [String: FileStamp]?) -> Bool {
        guard let seen else { return true }
        return change.discardedPaths.allSatisfy { path in
            if root.isRemote { return seen[path] != nil && seen[path] == now?[path] }
            return seen[path] == FileStamp(of: root.appending(path: path))
        }
    }

    func discard(_ change: GitFileChange, staged: Bool, seen: [String: FileStamp]? = nil, now: [String: FileStamp]? = nil) {
        // The poll keeps running while the confirmation is open. An entry that has since gone or
        // changed kind is not the one that was agreed to, as in `discardAll`.
        guard change.isDiscardable else { return }
        let listed = staged ? status.staged : status.unstaged
        guard listed.contains(change), isUntouched(change, since: seen, now: now) else {
            // Otherwise the dialog closes and nothing says why the file is as it was.
            let name = (change.path as NSString).lastPathComponent
            if listed.contains(where: { $0.path == change.path }) {
                actionError = String(localized: "Nothing was discarded: \(name) changed while the question was open. Look at it again before you discard it.")
            } else {
                // Committed, staged or reverted behind the dialog, by an agent as a rule.
                actionError = staged
                    ? String(localized: "Nothing was discarded: \(name) is no longer staged.")
                    : String(localized: "Nothing was discarded: \(name) has no unstaged changes any more.")
            }
            return
        }
        let changes = [change]
        perform { git, root in
            if staged {
                try await git.discardStaged(changes, in: root)
            } else {
                try await git.discardUnstaged(changes, in: root)
            }
        }
    }

    /// `staged` only for files picked one by one: staged work is never thrown away as a whole section.
    ///
    /// `confirmed` is the list the dialog asked about. The poll keeps running while the dialog is
    /// open, so the section may have grown since; anything new was never agreed to. Entries that
    /// went away or changed kind in the meantime are dropped rather than discarded blind, and so
    /// are files written to since `seen` was taken.
    func discardAll(_ confirmed: [GitFileChange], staged: Bool = false, seen: [String: FileStamp]? = nil, now: [String: FileStamp]? = nil) {
        let current = Dictionary((staged ? status.staged : status.unstaged).map { ($0.path, $0) }) { first, _ in first }
        let agreed = confirmed.filter(\.isDiscardable)
        let changes = agreed.filter { current[$0.path] == $0 && isUntouched($0, since: seen, now: now) }
        let gone = agreed.count { current[$0.path] == nil }
        let notice = Self.skippedNotice(changed: agreed.count - changes.count - gone, gone: gone, discardedAny: !changes.isEmpty, staged: staged)
        guard !changes.isEmpty else {
            if let notice { actionError = notice }
            return
        }
        perform(notice: notice) { git, root in
            if staged {
                try await git.discardStaged(changes, in: root)
            } else {
                try await git.discardUnstaged(changes, in: root)
            }
        }
    }

    /// What to say about the files a Discard All left out. `changed` are still listed but are not
    /// what the dialog asked about; `gone` left the section altogether, typically because the
    /// agent committed them, and saying that they "changed" would send the user looking for edits.
    nonisolated static func skippedNotice(changed: Int, gone: Int, discardedAny: Bool, staged: Bool = false) -> String? {
        let skipped = changed + gone
        guard skipped > 0 else { return nil }
        // Whole sentences, so they can be translated.
        if discardedAny {
            return switch (changed, gone) {
            case (1, 0): String(localized: "1 file changed while the question was open and wasn't discarded.")
            case (_, 0): String(localized: "\(skipped) files changed while the question was open and weren't discarded.")
            case (0, 1) where staged: String(localized: "1 file is no longer staged and wasn't discarded.")
            case (0, 1): String(localized: "1 file has no unstaged changes any more and wasn't discarded.")
            case (0, _) where staged: String(localized: "\(skipped) files are no longer staged and weren't discarded.")
            case (0, _): String(localized: "\(skipped) files have no unstaged changes any more and weren't discarded.")
            case _ where staged: String(localized: "\(skipped) files changed or are no longer staged and weren't discarded.")
            case _: String(localized: "\(skipped) files changed or lost their unstaged changes while the question was open and weren't discarded.")
            }
        }
        return switch (changed, gone) {
        case (1, 0): String(localized: "Nothing was discarded: the file changed while the question was open. Look at it again before you discard it.")
        case (_, 0): String(localized: "Nothing was discarded: the files changed while the question was open. Look at them again before you discard them.")
        case (0, 1) where staged: String(localized: "Nothing was discarded: the file is no longer staged.")
        case (0, 1): String(localized: "Nothing was discarded: the file has no unstaged changes any more.")
        case (0, _) where staged: String(localized: "Nothing was discarded: the files are no longer staged.")
        case (0, _): String(localized: "Nothing was discarded: the files have no unstaged changes any more.")
        case _ where staged: String(localized: "Nothing was discarded: the files changed or are no longer staged. Look at them again before you discard them.")
        case _: String(localized: "Nothing was discarded: the files changed or lost their unstaged changes while the question was open. Look at them again before you discard them.")
        }
    }

    /// Whether the entry stands for a folder. A staged nested repository is listed without the
    /// trailing slash that marks an untracked one, so only the disk can tell.
    func isFolder(_ change: GitFileChange) -> Bool {
        if change.isDirectory { return true }
        // Not followed: a link to a folder is a file as far as git and the Trash are concerned.
        let type = try? FileManager.default.attributesOfItem(atPath: url(for: change).path)[.type] as? FileAttributeType
        return type == .typeDirectory
    }

    /// The question to ask about discarding `change` on another machine. Only the kind of entry whose
    /// wording depends on whether it is a folder waits for the answer.
    func remoteDiscardRequest(for change: GitFileChange, staged: Bool) async throws -> DiscardRequest {
        guard staged, !change.isDirectory, change.kind == .added || change.kind == .copied else {
            return .file(change, staged: staged, isFolder: change.isDirectory)
        }
        let item = url(for: change)
        return .file(change, staged: staged, isFolder: try await RemoteFiles.stamps(of: [item])[item]?.kind == .folder)
    }

    func commit() {
        let control = commitControl
        guard control.isEnabled else { return }
        let text = message
        let offered = control.mode
        run(.commit) { [git, root] progress in
            // Asked now, with the stages queued before this commit done. The status on screen can
            // still be the one from before a stage click, with nothing staged, and going by that
            // would turn "commit the file I just staged" into "commit everything".
            let status = try await git.status(in: root)
            let fresh = CommitControl(status: status, message: text, isBusy: false)
            // A merge an agent started since the click would otherwise be staged, markers and all.
            // And the other way round from the stage click above: the button said Commit for what
            // was staged, the agent has since committed or reset it, and staging everything now
            // would commit files the user never offered, untracked ones included.
            // The same goes for a merge that began or ended meanwhile, since the commit would conclude it.
            guard fresh.isEnabled, fresh.concludesMerge == control.concludesMerge, !(offered == .commit && fresh.mode == .commitAll) else {
                throw GitError(message: String(localized: "The changes are no longer what the list showed, so nothing was committed. Look at them again before you commit."))
            }
            let stagesFirst = fresh.mode == .commitAll
            if stagesFirst { try await git.stage(Self.pathsToStageAll(status.unstaged), in: root) }
            do {
                try await git.commit(message: text, in: root, progress: progress)
            } catch let error as GitError where stagesFirst {
                // Only what git itself said is a failure. A machine that stopped answering may have
                // made the commit, and that error says so in its own words.
                // Without this the user would see only the hook output and not know the files moved to staged.
                throw GitError(message: String(localized: "All changes were staged, but the commit failed. They remain staged.") + "\n\(error.localizedDescription)")
            }
        } onSuccess: { [self] in
            commitCompletions += 1
            // The user may have kept typing while git ran.
            if message == text { message = "" }
        }
    }

    /// Puts the message git prepared for a merge into the field and takes it back out when the merge is
    /// over, see `CommitMessageDrafts.offer`. Called whenever the status changes.
    func offerMergeMessage() {
        guard let status = state.status else { return }
        CommitMessageDrafts.shared.offer(status.mergeMessage, for: root)
    }

    /// True from the press of the suggest button until its answer is in or it is cancelled.
    private(set) var isSuggestingMessage = false
    /// Bumped when a press ends without a message to show, so the button can wiggle.
    private(set) var suggestionMisses = 0
    /// Bumped when a suggestion is put into the field, so the field can reveal it. Typing and
    /// restoring a draft set `message` too, and must not look like this.
    private(set) var suggestionArrivals = 0
    /// What the last suggestion replaced in the field, and with what.
    @ObservationIgnored private var replacement: (draft: String, suggestion: String)?
    /// Tells a running suggestion from one that was cancelled or replaced: cancelling the task does
    /// not stop a host closure that ignores it, so its late answer is dropped by this instead.
    @ObservationIgnored private var suggestionGeneration = 0
    @ObservationIgnored private var suggestionTask: Task<Void, Never>?

    /// Starts a suggestion, or cancels the running one. It replaces the field only if the field
    /// still holds what it held now, and the root is taken now: this model can already have been
    /// replaced when the answer arrives, and the draft it lands in is still the right worktree's.
    func suggestMessage(using suggest: @escaping (_ root: URL, _ staged: Bool) async -> String?) {
        if isSuggestingMessage {
            cancelSuggestion()
            return
        }
        let control = commitControl
        guard control.hasChanges, activity != .commit else { return }
        let text = message
        let root = root
        let staged = control.mode == .commit
        suggestionGeneration += 1
        let generation = suggestionGeneration
        isSuggestingMessage = true
        suggestionTask = Task { [weak self] in
            let suggestion = await suggest(root, staged)
            guard let self, generation == suggestionGeneration else { return }
            isSuggestingMessage = false
            suggestionTask = nil
            let clean = suggestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !clean.isEmpty, !Task.isCancelled, message == text, activity != .commit else {
                suggestionMisses += 1
                return
            }
            replacement = (text, clean)
            message = clean
            suggestionArrivals += 1
        }
    }

    /// Makes Undo bring back the draft the last suggestion replaced. The field only records what is
    /// typed into it, not text set from here.
    func registerSuggestionUndo(with undoManager: UndoManager?) {
        guard let undoManager, let replacement, !replacement.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        CommitMessageDrafts.shared.registerUndo(to: replacement.draft, from: replacement.suggestion, for: root, with: undoManager)
        undoManager.setActionName(String(localized: "Suggestion", comment: "Undo menu item: Undo Suggestion"))
    }

    /// For typing in the field: a suggestion that lands after the user has started on their own
    /// message is no longer wanted, and unlike a late answer it should not wiggle the button.
    func cancelSuggestion() {
        suggestionGeneration += 1
        suggestionTask?.cancel()
        suggestionTask = nil
        isSuggestingMessage = false
    }

    func performPrimaryAction() {
        switch primaryAction {
        case .commit: commit()
        case .pull: pull()
        case .push, .publish: push()
        }
    }

    func push() {
        guard syncState.canPush else { return }
        let expected = GitPushExpectation(status)
        run(.push) { [git, root] in try await git.push(in: root, expecting: expected, progress: $0) } onSuccess: { [self] in
            // A push can create the remote branch a pull request is opened from.
            await sendOffArrow(.up) { await state.refresh(GitRefreshRequest(readsRemotes: true, pullRequestAge: .zero)) }
        }
    }

    func pull() {
        guard syncState.canPull else { return }
        run(.pull) { [git, root] in try await git.pull(in: root, progress: $0) } onSuccess: { [self] in
            await sendOffArrow(.down) {}
        }
    }

    /// Returns once the arrow has flown off. The refresh afterwards usually removes the arrow, and
    /// with a fast remote that would cut the flight short.
    private func sendOffArrow(_ direction: SyncDirection, while work: () async -> Void) async {
        syncCompletion = SyncCompletion(count: syncCompletion.count + 1, direction: direction)
        async let flight: Void? = try? Task.sleep(for: SyncArrow.sendOffDuration)
        await work()
        _ = await flight
    }

    func fetch() {
        guard syncState.canFetch else { return }
        run(.fetch) { [git, root] in try await git.fetch(in: root, userInitiated: true, progress: $0) } onSuccess: {}
    }

    /// One action at a time per worktree, counting those started from the menus; the checks and
    /// the work share a single task so nothing can interleave.
    private func run(
        _ activity: Activity,
        work: @escaping @Sendable (@escaping @Sendable (GitRelayProgress) -> Void) async throws -> Void,
        onSuccess: @escaping () async -> Void
    ) {
#if DEBUG
        if isPreviewSample { return }
#endif
        guard state.begin(activity) else { return }
        runsOperation = true
        actionError = nil
        let previous = pendingChange
        let outcome = Task { [state] () -> (any Error)? in
            // A commit right after a quick stage click would otherwise race it for the index.
            await previous?.value
            do {
                switch activity {
                // On another machine nothing stops it, see `GitProcess.run`.
                case .commit where state.root.isRemote: try await work { _ in }
                // Most hooks are done by then, and a commit that is about to be needs no way out.
                case .commit: try await state.runTransfer(showingAfter: .seconds(5), work)
                case .push, .pull, .fetch: try await state.runTransfer(work)
                }
                return nil
            } catch {
                return error
            }
        }
        // Only the git command is a link in the chain, so a stage clicked while a pre-commit hook
        // runs waits for the commit. What follows (the arrow's flight, the pull request lookup)
        // leaves the index alone and need not hold anything up.
        pendingChange = Task { _ = await outcome.value }
        Task {
            if let error = await outcome.value {
                if !(error is CancellationError) {
                    actionError = error.localizedDescription
                } else if activity == .commit {
                    actionError = String(localized: "The commit was stopped, so nothing was committed. Its changes are still staged.")
                }
                // Any other was stopped, or is a no to the question whether to sign in at an address.
            } else {
                await onSuccess()
            }
            // Refresh before going idle: the other order briefly offers the action that just ran again,
            // which after a push would also bring the sent-off arrow back for a moment.
            await refresh()
            state.end(activity)
            runsOperation = false
        }
    }

    func change(for id: ChangeID) -> GitFileChange? {
        (id.staged ? status.staged : status.unstaged).first { $0.path == id.path }
    }

    /// A row that went away, because it was staged, committed or reverted, would otherwise still
    /// be the selection when it comes back, and its first click would then select nothing new.
    func dropSelectionIfUnlisted() {
        if let remaining = selection.remaining(where: { change(for: $0) != nil }) { selection = remaining }
    }

    func url(for change: GitFileChange) -> URL {
        root.appending(path: change.path)
    }

    /// `notice` is shown once the action has worked, for what it left out on purpose. Without one,
    /// success clears the message of the action before it and nothing else, see `changeMessage`.
    private func perform(notice: String? = nil, _ action: @escaping @Sendable (GitClient, URL) async throws -> Void) {
#if DEBUG
        if isPreviewSample { return }
#endif
        let git = git
        let root = root
        let previous = pendingChange
        changesInFlight += 1
        updateRetention()
        pendingChange = Task {
            await previous?.value
            do {
                try await action(git, root)
                if let notice {
                    actionError = notice
                } else if let changeMessage, actionError == changeMessage {
                    actionError = nil
                }
                changeMessage = notice
            } catch {
                actionError = error.localizedDescription
                changeMessage = actionError
            }
            await refresh()
            changesInFlight -= 1
            updateRetention()
        }
    }
}

/// The models that still have something to show for a worktree the inspector has left: a commit,
/// push or pull in progress, or an error it ended with. The inspector builds its models anew for
/// every worktree it turns to, and a fresh one would show idle buttons while git still runs, let
/// the same commit be started twice, and never report a rejected push.
@MainActor
final class ChangesModelStore {
    static let shared = ChangesModelStore()

    private var kept: [String: ChangesModel] = [:]

    func model(for state: GitWorktreeState) -> ChangesModel {
        let root = state.root
        if let model = kept[root.pathKey] {
            // The path alone does not make it the same worktree: one that was removed, whether
            // or not anyone said so, can have a successor in the same place. One on another machine
            // can't be looked at from here, but it gets a new state with the new worktree.
            if root.isRemote, model.state === state { return model }
            if model.state === state, let folder = FolderIdentity(of: root), folder == model.folder { return model }
            forget(root)
        }
        return ChangesModel(state: state)
    }

    /// For a worktree that was removed. Its path can be given to a new worktree, which would
    /// otherwise open on the old one's error and list.
    func forget(_ root: URL) {
        kept.removeValue(forKey: root.pathKey)?.isRetired = true
    }

    func forget(except roots: Set<String>) {
        for (key, model) in kept where !roots.contains(key) {
            kept[key] = nil
            model.isRetired = true
        }
    }

    var isEmpty: Bool { kept.isEmpty }

    fileprivate func keep(_ model: ChangesModel) {
        kept[model.root.pathKey] = model
    }

    fileprivate func release(_ model: ChangesModel) {
        let key = model.root.pathKey
        if kept[key] === model { kept[key] = nil }
    }
}

/// Which folder a path leads to right now. Removing a worktree and creating another at its path
/// leaves the path as it was and changes this.
struct FolderIdentity: Equatable {
    private var volume: Int
    private var file: Int

    /// Nil when there is nothing at `url`.
    init?(of url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let volume = (attributes[.systemNumber] as? NSNumber)?.intValue,
              let file = (attributes[.systemFileNumber] as? NSNumber)?.intValue else { return nil }
        self.volume = volume
        self.file = file
    }
}

/// Unsent commit messages by worktree, for as long as the app runs. The inspector rebuilds its
/// models whenever the selected worktree changes, so the model alone would lose a draft on every switch.
@MainActor @Observable
final class CommitMessageDrafts {
    static let shared = CommitMessageDrafts()

    private var drafts: [String: String] = [:]
    /// The prepared messages that were put into the field, by worktree.
    @ObservationIgnored private var offers: [String: String] = [:]
    /// What undo steps are registered on, one per worktree so that each can be cleared alone. Never
    /// dropped, since an undo manager doesn't retain its targets.
    @ObservationIgnored private var undoTargets: [String: UndoTarget] = [:]

    private final class UndoTarget {}

    func draft(for root: URL) -> String {
        drafts[root.pathKey] ?? ""
    }

    func set(_ message: String, for root: URL) {
        let message = message.isEmpty ? nil : message
        // Called on every keystroke, and an equal write would still redraw the field.
        if drafts[root.pathKey] != message { drafts[root.pathKey] = message }
    }

    /// The undo does nothing when the field holds something else by then, such as a message typed
    /// since.
    func registerUndo(to old: String, from new: String, for root: URL, with undoManager: UndoManager) {
        let target = undoTargets[root.pathKey] ?? UndoTarget()
        undoTargets[root.pathKey] = target
        undoManager.registerUndo(withTarget: target) { [weak self, weak undoManager] _ in
            MainActor.assumeIsolated {
                guard let self, self.draft(for: root) == new else { return }
                self.set(old, for: root)
                if let undoManager { self.registerUndo(to: new, from: old, for: root, with: undoManager) }
            }
        }
    }

    func removeUndo(for root: URL, from undoManager: UndoManager?) {
        guard let target = undoTargets[root.pathKey] else { return }
        undoManager?.removeAllActions(withTarget: target)
    }

    /// Fills an empty field with a message git prepared, once, so that clearing the field sticks.
    /// Nil when there is none any more: a message nobody edited then goes too.
    func offer(_ message: String?, for root: URL) {
        let previous = offers[root.pathKey]
        guard message != previous else { return }
        offers[root.pathKey] = message
        if draft(for: root) == previous ?? "" { set(message ?? "", for: root) }
    }

    /// A message half written for a removed worktree is not a draft for the next one at its path.
    func forget(except roots: Set<String>) {
        // Only written when something goes: this is observed by the message field.
        if !drafts.keys.allSatisfy(roots.contains) { drafts = drafts.filter { roots.contains($0.key) } }
        offers = offers.filter { roots.contains($0.key) }
    }

    var isEmpty: Bool { drafts.isEmpty }
}

extension GitFileChange {
    /// Conflicts need resolving, and discarding one would silently pick a side. A folder is a
    /// nested repository or a linked worktree, which can have agents working in it: it is not one
    /// change, it does not count towards Discard All, and removing it is up to the user. The same
    /// goes for what changed in a submodule.
    var isDiscardable: Bool { kind != .conflicted && !isDirectory && !isModifiedSubmodule }

    /// False where `git add` takes nothing.
    var isStageable: Bool { submodule != .content }

    /// Whether Stage All and Commit All take it, see `ChangesModel.pathsToStageAll`.
    var isStagedWithAll: Bool { !isDirectory && isStageable }

    /// Every path a discard writes to.
    fileprivate var discardedPaths: [String] { [path] + [originalPath].compactMap(\.self) }
}

/// Enough of a file's state on disk to notice that it was written to. A missing file has neither.
struct FileStamp: Equatable {
    var modified: Date?
    var size: Int?

    /// Of a file on another machine, in its own terms.
    private var remote: RemoteFiles.Stamp?

    init(_ remote: RemoteFiles.Stamp) {
        self.remote = remote
    }

    init(of url: URL) {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        modified = values?.contentModificationDate
        size = values?.fileSize
    }
}

/// What the confirmation dialog is asking about. Lives on the model so rows, menus and the
/// section header can all raise the one dialog.
enum DiscardRequest: Equatable {
    /// `isFolder` for an entry that stands for a nested repository, see `ChangesModel.isFolder`.
    case file(GitFileChange, staged: Bool, isFolder: Bool = false)
    /// The discardable unstaged entries as they were when the dialog was raised.
    case allUnstaged([GitFileChange])
    /// The discardable ones among the selected rows, all from one section.
    case several([GitFileChange], staged: Bool)

    var changes: [GitFileChange] {
        switch self {
        case .file(let change, _, _): [change]
        case .allUnstaged(let changes), .several(let changes, _): changes
        }
    }

    var title: String {
        switch self {
        case .file(let change, _, _): Self.title(for: change)
        case .several(let changes, _) where changes.count == 1: Self.title(for: changes[0])
        case .allUnstaged(let changes): String(localized: "Discard all \(changes.count) unstaged changes?")
        case .several(let changes, _): String(localized: "Discard changes to \(changes.count) files?")
        }
    }

    private static func title(for change: GitFileChange) -> String {
        String(localized: "Discard changes to “\((change.path as NSString).lastPathComponent)”?")
    }

    var message: String {
        switch self {
        case .file(let change, let staged, let isFolder):
            if change.kind == .untracked { return String(localized: "This file isn't tracked by Git. It will be moved to the Trash.") }
            if staged {
                // Files no commit holds go to the Trash, see `GitClient.discardStaged`.
                switch change.kind {
                case .added, .copied:
                    // But never a folder: that is a repository of its own, which only loses its entry.
                    if isFolder { return String(localized: "This folder is a Git repository of its own. Its entry will be removed from the index. The folder and everything in it stay where they are.") }
                    return String(localized: "This file has never been committed. It will be removed from the index and moved to the Trash.")
                case .renamed:
                    let original = change.originalPath.map { ($0 as NSString).lastPathComponent } ?? String(localized: "The old name")
                    return String(localized: "\(original) comes back as it was last committed. This file, with any changes made since the rename, will be moved to the Trash.")
                default:
                    return String(localized: "Staged and unstaged changes to this file will be lost. This can't be undone.")
                }
            }
            // Unstaged and added means `git add -N`: git holds no content for it, so it is trashed like an untracked file.
            if change.kind == .added { return String(localized: "Git has no copy of this file yet. It will be moved to the Trash.") }
            return String(localized: "This can't be undone.")
        case .allUnstaged:
            return String(localized: "Untracked files will be moved to the Trash. Changes to tracked files can't be recovered. Staged changes are kept.")
        case .several(_, staged: false):
            return String(localized: "Untracked files will be moved to the Trash. Changes to tracked files can't be recovered.")
        case .several(_, staged: true):
            return String(localized: "Files that were never committed will be moved to the Trash. Staged and unstaged changes to the others will be lost. This can't be undone.")
        }
    }
}

extension GitUnfinishedOperation {
    var title: LocalizedStringKey {
        switch self {
        case .rebase: "Rebase in Progress"
        case .merge: "Merge in Progress"
        case .cherryPick: "Cherry-Pick in Progress"
        case .revert: "Revert in Progress"
        }
    }

    var symbol: String {
        switch self {
        case .merge: "arrow.triangle.merge"
        case .rebase: "arrow.triangle.swap"
        case .cherryPick: "arrow.triangle.pull"
        case .revert: "arrow.uturn.backward"
        }
    }

    var help: LocalizedStringKey {
        switch self {
        case .rebase: "Continue or abort the rebase in a terminal."
        case .merge: "Commit to conclude the merge, or abort it in a terminal."
        case .cherryPick: "Continue or abort the cherry-pick in a terminal."
        case .revert: "Continue or abort the revert in a terminal."
        }
    }

    /// Instead of saying that the working tree is clean, which sounds as if nothing were left to do.
    var cleanTreeNote: LocalizedStringKey {
        self == .merge ? "The merge changes no files. Commit to conclude it." : help
    }
}

/// Under the branch, while git waits for something to be finished.
private struct UnfinishedOperationLine: View {
    let operation: GitUnfinishedOperation

    var body: some View {
        Label(operation.title, systemImage: operation.symbol)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
            .help(operation.help)
            .accessibilityIdentifier("changes.unfinishedOperation")
    }
}

struct ChangesTab: View {
    @Bindable var model: ChangesModel
    let actions: InspectorActions
    @Binding var focusCommitMessage: Bool
    @State private var showsStaged = true
    @State private var showsUnstaged = true
    @State private var discardRequest: DiscardRequest?
    /// The files of `discardRequest` as they were when the question was asked.
    @State private var discardStamps: [String: FileStamp] = [:]
    /// Instead of `discardStamps` for a worktree on another machine.
    @State private var remoteDiscardStamps: Task<[String: FileStamp], any Error>?
    @State private var shownListing = ShownListing()
    @State private var rowButtons = RowControls()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            InspectorHeader(refresh: refresh) {
                branchTitle
            } accessory: {
                actions.changesAccessory
                if model.phase == .ready { SyncMenu(model: model, publishBranch: actions.publishBranch) }
            }
            if model.phase == .ready, let operation = model.status.unfinishedOperation {
                UnfinishedOperationLine(operation: operation)
                    .motionTransition(.disclosure, reduced: .fadeIn)
            }
            if let message = bannerMessage {
                ErrorBanner(message: message, dismiss: model.actionError == nil ? nil : { model.actionError = nil })
                    .motionTransition(.disclosure, reduced: .fadeIn)
            }
            content
                .frame(maxHeight: .infinity)
            if model.phase == .ready {
                CommitArea(
                    model: model, focusRequest: $focusCommitMessage, publishBranch: actions.publishBranch,
                    suggestMessage: actions.suggestCommitMessage,
                    showPullRequest: actions.showPullRequest, openURL: actions.openURL
                )
            }
        }
        // The banner pushes the list down, so with Reduce Motion the list jumps and only the banner fades.
        .animation(reduceMotion ? nil : Motion.disclosure, value: bannerMessage != nil)
        .animation(reduceMotion ? nil : Motion.disclosure, value: model.status.unfinishedOperation)
        // Lines of the commit area, animated here so that the list above it moves along.
        .motion(Motion.disclosure, value: model.state.missingPullRequestProblem != nil)
        .motion(Motion.disclosure, value: CommitArea.transferLine(of: model) != nil)
        // No `inBackground` here: the app's own poll keeps running then and reads the same state.
        .refreshing(every: .seconds(3)) { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: RemoteFiles.didChange)) { change in
            if RemoteFiles.isAbout(change, model.root) { refresh() }
        }
        .task { await model.refreshRemoteInfo() }
        .onChange(of: model.status.branch) { refreshRemoteInfo() }
        .onChange(of: model.status.upstream) { refreshRemoteInfo() }
        .onChange(of: model.status) { model.dropSelectionIfUnlisted() }
        // With the root, since two worktrees can be merging the same branch.
        .onChange(of: [model.root.pathKey, model.status.mergeMessage], initial: true) { model.offerMergeMessage() }
        .onAppActivation(perform: refreshRemoteInfo)
        .confirmationDialog(
            discardRequest?.title ?? "",
            isPresented: Binding(get: { discardRequest != nil }, set: { if !$0 { discardRequest = nil } }),
            presenting: discardRequest
        ) { request in
            Button("Discard", role: .destructive) {
                if model.root.isRemote {
                    Task { [remoteDiscardStamps] in await model.discardRemotely(request, seen: remoteDiscardStamps) }
                    return
                }
                switch request {
                case .file(let change, let staged, _): model.discard(change, staged: staged, seen: discardStamps)
                case .several(let changes, let staged): model.discardAll(changes, staged: staged, seen: discardStamps)
                case .allUnstaged(let changes): model.discardAll(changes, seen: discardStamps)
                }
            }
        } message: { request in
            Text(request.message)
        }
        .onChange(of: discardRequest) { _, request in
            guard let request else { return }
            if model.root.isRemote {
                remoteDiscardStamps = Task { try await model.remoteStamps(of: request.changes) }
            } else {
                discardStamps = model.stamps(of: request.changes)
            }
        }
    }

    private func askToDiscard(_ change: GitFileChange, staged: Bool) {
        guard model.root.isRemote else {
            discardRequest = .file(change, staged: staged, isFolder: model.isFolder(change))
            return
        }
        Task {
            do {
                discardRequest = try await model.remoteDiscardRequest(for: change, staged: staged)
            } catch {
                model.actionError = error.localizedDescription
            }
        }
    }

    private var bannerMessage: String? {
        model.actionError ?? model.refreshError
    }

    @ViewBuilder
    private var branchTitle: some View {
        if model.phase == .ready, let switchBranch = actions.switchBranch {
            // Plain button with a chevron, like Xcode's branch picker. A bordered one is too heavy
            // for this header.
            Button(action: switchBranch) {
                HStack(spacing: 3) {
                    branchLabel
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Switch Branch…")
        } else {
            branchLabel
        }
    }

    @ViewBuilder
    private var branchLabel: some View {
        if let branch = model.status.branch {
            Label(branch, systemImage: "arrow.triangle.branch")
        } else if model.phase == .ready {
            Label("Detached HEAD", systemImage: "arrow.triangle.branch")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading where model.refreshError != nil:
            // The banner above has git's message. A spinner under it would turn forever.
            ContentUnavailableView(
                "Can't Load Changes",
                systemImage: "exclamationmark.triangle",
                description: Text("Archipel tries again every few seconds while this tab is open.")
            )
        case .loading:
            LateOrbitIndicator()
        case .notRepository where model.state.isBare:
            ContentUnavailableView(
                "No Files Checked Out",
                systemImage: "arrow.triangle.branch",
                description: Text("This folder holds a bare Git repository. Select one of its worktrees to see changes.")
            )
        case .notRepository:
            ContentUnavailableView {
                Label("Not a Git Repository", systemImage: "arrow.triangle.branch")
            } description: {
                Text("This folder isn't tracked by Git.")
            } actions: {
                if let createRepository = actions.createRepository {
                    Button("Create Git Repository", action: createRepository)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .accessibilityIdentifier("changes.createRepository")
                }
            }
        case .ready:
            // The stack arrives with the first status, so that one shows at once. Only a list that
            // empties or fills while it is on screen fades.
            ZStack { changes }
        }
    }

    @ViewBuilder
    private var changes: some View {
        if model.status.staged.isEmpty && model.status.unstaged.isEmpty {
            ContentUnavailableView(
                "No Changes",
                systemImage: "checkmark.circle",
                description: Text(model.status.unfinishedOperation?.cleanTreeNote ?? "The working tree is clean.")
            )
            .transition(.crossfade)
        } else {
            let listing = ChangeListMotion.listing(of: model.status)
            List(selection: $model.selection) {
                if !model.status.staged.isEmpty {
                    section("Staged Changes", changes: model.status.staged, staged: true, isExpanded: $showsStaged)
                }
                if !model.status.unstaged.isEmpty {
                    section("Changes", changes: model.status.unstaged, staged: false, isExpanded: $showsUnstaged)
                }
            }
            .listStyle(.sidebar)
            .compactRows()
            .scrollEdgeFade()
            // Each keyed on one value, so a section folds whether or not the header button's
            // withAnimation took (a mouse click can skip it), and nothing else in the list animates.
            .animation(reduceMotion ? nil : Motion.disclosure, value: showsStaged)
            .animation(reduceMotion ? nil : Motion.disclosure, value: showsUnstaged)
            // Status arrives from the poll or right after a stage, outside any animation. The
            // previous rows are still in `shownListing` while this body runs.
            .animation(
                !reduceMotion && ChangeListMotion.animates(from: shownListing.ids, to: listing) ? Motion.disclosure : nil,
                value: listing
            )
            .onChange(of: listing, initial: true) { _, listing in shownListing.ids = listing }
            .contextMenu(forSelectionType: ChangeID.self) { ids in
                if ids.count > 1 {
                    SelectionContextMenu(selected: SelectedChanges(ids, in: model.status), model: model) { discardRequest = $0 }
                } else if let id = ids.first, let change = model.change(for: id) {
                    ChangeContextMenu(change: change, staged: id.staged, model: model, actions: actions) {
                        askToDiscard(change, staged: id.staged)
                    }
                }
            } primaryAction: { ids in
                for id in ids { actions.openDiff(id.path, id.staged, false) }
            }
            .onChange(of: model.selection) { preview() }
            // The diff's tab may have been closed or covered by another since.
            .onSelectedRowClick(ignoring: rowButtons) { preview() }
            .transition(.crossfade)
        }
    }

    /// Clicking or arrowing onto a row previews its diff.
    private func preview() {
        guard model.selection.count == 1, let only = model.selection.first else { return }
        actions.openDiff(only.path, only.staged, true)
    }

    private func section(_ title: LocalizedStringKey, changes: [GitFileChange], staged: Bool, isExpanded: Binding<Bool>) -> some View {
        // Section(isExpanded:) gets a hover-only chevron on the trailing edge in sidebar lists,
        // which pushes the header buttons left right when you try to click them.
        Section {
            if isExpanded.wrappedValue {
                // Identified by path and side: a partially staged file is listed in both
                // sections of the same List, and identical ids would make SwiftUI drop a row.
                ForEach(changes.map { ListedChange(change: $0, staged: staged) }) { row in
                    // Keep the HStack. With ChangeRow directly in the ForEach, a few thousand changes froze
                    // the app for 40 seconds after a branch switch, and Xcode Previews crashed on a SwiftUI
                    // assertion. List templates its row ids from the ForEach content's structure, and a
                    // custom view whose body ends in a conditional could be any number of rows, so List has to
                    // build every ChangeRow to count them. An HStack is always exactly one row.
                    //
                    // The drag modifier has to stay outside the HStack. Inside, List doesn't see it, and dragging
                    // several selected files only takes one of them.
                    HStack {
                        ChangeRow(change: row.change, staged: staged, model: model, buttons: rowButtons) {
                            askToDiscard(row.change, staged: staged)
                        }
                    }
                    .modifier(FileDragModifier(url: row.change.kind == .deleted ? nil : model.url(for: row.change)))
                    .tag(row.id)
                }
            }
        } header: {
            HStack {
                Button {
                    withAnimation(reduceMotion ? nil : Motion.disclosure) { isExpanded.wrappedValue.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                            // A mouse click can skip the button's withAnimation, as in the
                            // inspector's tab switcher; the chevron would then snap round.
                            .animation(reduceMotion ? nil : Motion.disclosure, value: isExpanded.wrappedValue)
                            .accessibilityHidden(true)
                        Text(title)
                        Text(changes.count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText(value: Double(changes.count)))
                            .animation(reduceMotion ? nil : Motion.disclosure, value: changes.count)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
                .accessibilityHint(isExpanded.wrappedValue ? "Collapses the section" : "Expands the section")
                Spacer()
                if !staged {
                    let discardable = changes.filter(\.isDiscardable)
                    if !discardable.isEmpty {
                        Button("Discard All Changes", systemImage: "arrow.uturn.backward") {
                            discardRequest = .allUnstaged(discardable)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Discard All Changes")
                    }
                }
                Button(staged ? "Unstage All" : "Stage All", systemImage: staged ? "minus" : "plus") {
                    staged ? model.unstageAll() : model.stageAll()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(staged ? "Unstage All Changes" : "Stage All Changes")
            }
            .padding(.trailing, ScrollerGutter.header)
        }
    }

    private func refresh() {
        Task { await model.refresh() }
    }

    private func refreshRemoteInfo() {
        Task { await model.refreshRemoteInfo() }
    }
}

/// Room kept free at the trailing edge of the list. An overlay scroller draws over the content
/// there and takes the clicks while it shows, 17pt wide once the pointer is on it, so anything
/// clickable has to end before it. Padding inside the rows rather than a content margin on the
/// list, which would pull the selection in on one side only.
private enum ScrollerGutter {
    static let row: CGFloat = 4
    /// A sidebar list insets its section headers 11pt less than its rows. Making that up, plus
    /// 3pt for the room around the status letter, centers the last header button over the letters.
    static let header: CGFloat = row + 14
}

private struct ChangeRow: View {
    let change: GitFileChange
    let staged: Bool
    let model: ChangesModel
    /// Keeps track of whether the pointer is on this row's buttons.
    let buttons: RowControls
    let requestDiscard: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let name = (change.path as NSString).lastPathComponent
        let directory = (change.path as NSString).deletingLastPathComponent

        HStack(spacing: 6) {
            Image(systemName: change.isDirectory || change.submodule != nil ? FileIcon.folder : FileIcon.symbol(for: name))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(name)
                .strikethrough(change.kind == .deleted)
                .lineLimit(1)
                .layoutPriority(1)
            Text(directory)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 0)
            // Always in the tree and faded by opacity, so the directory does not re-truncate
            // under the pointer when the buttons appear.
            HStack(spacing: 6) {
                if change.isDiscardable {
                    Button("Discard Changes", systemImage: "arrow.uturn.backward", action: requestDiscard)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Discard Changes")
                }
                if change.isStageable {
                    Button(staged ? "Unstage Changes" : "Stage Changes", systemImage: staged ? "minus" : "plus", action: toggleStage)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help(staged ? "Unstage Changes" : "Stage Changes")
                }
            }
            .foregroundStyle(.secondary)
            .onHover { buttons.hover($0, in: ChangeID(path: change.path, staged: staged)) }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(!isHovered)
            Text(change.kind.letter)
                .font(.callout.monospaced().weight(.semibold))
                .foregroundStyle(change.kind.color)
                .frame(minWidth: 14)
                .accessibilityLabel(change.kind.description)
        }
        .padding(.trailing, ScrollerGutter.row)
        .onHover { isHovered = $0 }
        .onDisappear { buttons.leave(ChangeID(path: change.path, staged: staged)) }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(staged ? "changes.staged" : "changes.unstaged")
        .accessibilityActions {
            if change.isStageable {
                Button(staged ? "Unstage" : "Stage", action: toggleStage)
            }
            if change.isDiscardable {
                Button("Discard", action: requestDiscard)
            }
        }
    }

    private var help: String {
        if change.isDirectory {
            // Says why this row has no Discard button, which every other untracked row has.
            return "\(change.path) is a Git repository or worktree of its own. Discard leaves it alone; remove the folder yourself if it should go."
        }
        if change.submodule == .content {
            return "\(change.path) is a submodule with changes of its own. Commit or discard them in its own folder."
        }
        if change.isModifiedSubmodule {
            return "\(change.path) is a submodule with another commit checked out. Discard leaves it alone; check out the old commit in its own folder to go back."
        }
        return change.originalPath.map { "\(change.path), renamed from \($0)" } ?? change.path
    }

    private func toggleStage() {
        staged ? model.unstage([change]) : model.stage([change])
    }
}

/// A deleted file has nothing on disk to hand over. One on another machine is handed over as its path
/// there, as text: another app would take the URL for a file it can open.
struct FileDragModifier: ViewModifier {
    let url: URL?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let url, url.isRemote {
            content.draggable(url.shownPath)
        } else if let url {
            content.draggable(url)
        } else {
            content
        }
    }
}

/// What can be done with several selected rows, in the order the list has them.
struct SelectedChanges: Equatable {
    var stageable: [GitFileChange]
    var staged: [GitFileChange]
    /// Nil with rows from both sections: discarding a staged change takes the unstaged ones to the same
    /// file along, so one question could not say what is lost.
    var discard: DiscardRequest?
    var paths: [String]

    init(_ ids: Set<ChangeID>, in status: GitStatus) {
        staged = status.staged.filter { ids.contains(ChangeID(path: $0.path, staged: true)) }
        let unstaged = status.unstaged.filter { ids.contains(ChangeID(path: $0.path, staged: false)) }
        // Like Stage All: a conflict or a nested repository is only staged from its own row.
        stageable = unstaged.filter { $0.kind != .conflicted && $0.isStagedWithAll }
        let discardable = (staged + unstaged).filter(\.isDiscardable)
        discard = !discardable.isEmpty && (staged.isEmpty || unstaged.isEmpty) ? .several(discardable, staged: unstaged.isEmpty) : nil
        var seen = Set<String>()
        paths = (staged + unstaged).map(\.path).filter { seen.insert($0).inserted }
    }
}

private struct SelectionContextMenu: View {
    let selected: SelectedChanges
    let model: ChangesModel
    let requestDiscard: (DiscardRequest) -> Void

    var body: some View {
        if !selected.stageable.isEmpty {
            Button(selected.stageable.count == 1 ? "Stage 1 File" : "Stage \(selected.stageable.count) Files", systemImage: "plus") { model.stage(selected.stageable) }
        }
        if !selected.staged.isEmpty {
            Button(selected.staged.count == 1 ? "Unstage 1 File" : "Unstage \(selected.staged.count) Files", systemImage: "minus") { model.unstage(selected.staged) }
        }
        if let discard = selected.discard {
            Button("Discard Changes…", systemImage: "arrow.uturn.backward", role: .destructive) { requestDiscard(discard) }
        }
        Divider()
        Button("Copy Relative Paths", systemImage: "document.on.document") { FileActions.copy(selected.paths) }
    }
}

private struct ChangeContextMenu: View {
    let change: GitFileChange
    let staged: Bool
    let model: ChangesModel
    let actions: InspectorActions
    let requestDiscard: () -> Void

    var body: some View {
        Button(staged ? "Unstage Changes" : "Stage Changes", systemImage: staged ? "minus" : "plus") {
            staged ? model.unstage([change]) : model.stage([change])
        }
        .disabled(!change.isStageable)
        if change.isDiscardable {
            Button("Discard Changes…", systemImage: "arrow.uturn.backward", role: .destructive, action: requestDiscard)
        }
        Divider()
        Button("Open File", systemImage: "doc") { actions.openFile(model.url(for: change), false) }
            .disabled(change.kind == .deleted)
        if !model.root.isRemote {
            Button("Open in Default App", systemImage: "arrow.up.forward.app") { FileActions.open([model.url(for: change)]) }
                .disabled(change.kind == .deleted)
            Button("Show in Finder", systemImage: "folder") { FileActions.reveal([model.url(for: change)]) }
                .disabled(change.kind == .deleted)
        }
        Button("Copy Relative Path", systemImage: "document.on.document") { FileActions.copy([change.path]) }
    }
}

private struct ErrorBanner: View {
    let message: String
    let dismiss: (() -> Void)?
    @State private var showsDetails = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .lineLimit(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            // Always offered: a failing hook or rejected push prints far more than four lines, and
            // whether the text above is cut off depends on the inspector's width.
            Button("Show Details", systemImage: "text.page") { showsDetails = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Show Details")
                .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                    ErrorDetails(message: message)
                }
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
            }
        }
        .padding(8)
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: CornerRadius.control))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

/// The whole output of a failed git command, which is mostly what a hook or the remote printed.
private struct ErrorDetails: View {
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                Text(verbatim: message)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Spacer()
                Button("Copy", systemImage: "document.on.document") { FileActions.copy([message]) }
                    .controlSize(.small)
                    .buttonBorderShape(.capsule)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: 440)
    }
}

extension GitChangeKind {
    var letter: String {
        switch self {
        case .modified, .typeChanged: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .untracked: "U"
        case .conflicted: "!"
        }
    }

    var color: Color {
        switch self {
        case .modified, .typeChanged: .orange
        case .added, .untracked: .green
        case .deleted, .conflicted: .red
        case .renamed, .copied: .blue
        }
    }

    var description: LocalizedStringKey {
        switch self {
        case .modified: "Modified"
        case .typeChanged: "Type Changed"
        case .added: "Added"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .untracked: "Untracked"
        case .conflicted: "Conflicted"
        }
    }
}

#if DEBUG
extension ChangesModel {
    /// A model frozen in the given state. It never runs git, so buttons that would do so do nothing.
    static func previewSample(
        _ status: GitStatus = PreviewSamples.mixed,
        phase: Phase = .ready,
        root: URL = PreviewSamples.root,
        message: String = "",
        activity: Activity? = nil,
        progress: GitRelayProgress? = nil,
        hasRemote: Bool = true,
        pullRequest: GitPullRequest? = nil,
        lookup: PullRequestLookup? = nil,
        refreshError: String? = nil,
        actionError: String? = nil
    ) -> ChangesModel {
        let state = GitWorktreeState.preview(
            root: root,
            status: phase == .ready ? status : nil,
            isRepository: phase == .notRepository ? false : phase == .ready ? true : nil,
            refreshError: refreshError,
            remotes: hasRemote ? ["origin"] : [],
            remoteURL: "git@github.com:octocat/archipel.git",
            pullRequest: lookup ?? pullRequest.flatMap { pullRequest in
                status.branch.map { PullRequestLookup(branch: $0, pullRequest: pullRequest, checkedAt: .now) }
            },
            operation: activity,
            transfer: progress.flatMap { progress in activity.map { GitTransfer($0, progress: progress) } }
        )
        let model = ChangesModel(state: state)
        model.isPreviewSample = true
        model.message = message
        model.actionError = actionError
        return model
    }
}

extension ChangesModel {
    /// A sample whose suggestion never answers.
    static func previewSuggesting(_ status: GitStatus) -> ChangesModel {
        let model = previewSample(status)
        model.suggestMessage { _, _ in
            try? await Task.sleep(for: .seconds(3600))
            return nil
        }
        return model
    }
}

@MainActor
private func previewChanges(_ model: ChangesModel, actions: InspectorActions = PreviewSamples.actions) -> some View {
    ChangesTab(model: model, actions: actions, focusCommitMessage: .constant(false))
        .frame(width: 300, height: 560)
        .background(Color.inspectorBackground)
}

#Preview("Staged, Unstaged, Untracked and Conflicted") {
    previewChanges(.previewSample(message: "Add previews to the inspector"))
}

#Preview("Staged, Unstaged, Untracked and Conflicted, Dark") {
    previewChanges(.previewSample(message: "Add previews to the inspector"))
        .preferredColorScheme(.dark)
}

#Preview("No Changes") {
    previewChanges(.previewSample(PreviewSamples.clean))
}

#Preview("Action Failed") {
    previewChanges(.previewSample(
        PreviewSamples.stagedOnly,
        message: "Fix the session switcher",
        actionError: "All changes were staged, but the commit failed. They remain staged.\nhusky - pre-commit hook exited with code 1"
    ))
}

#Preview("Refresh Failed, Detached HEAD") {
    previewChanges(.previewSample(
        GitStatus(branch: nil, staged: [], unstaged: PreviewSamples.unstagedOnly.unstaged),
        refreshError: "fatal: Unable to create '.git/index.lock': File exists."
    ))
}

#Preview("Not a Repository") {
    previewChanges(.previewSample(.empty, phase: .notRepository))
}

#Preview("Not a Repository, Can Be Created") {
    var actions = PreviewSamples.actions
    actions.createRepository = {}
    return previewChanges(.previewSample(.empty, phase: .notRepository), actions: actions)
}

#Preview("Loading") {
    previewChanges(.previewSample(.empty, phase: .loading))
}

#Preview("Loading Failed") {
    previewChanges(.previewSample(
        .empty,
        phase: .loading,
        refreshError: "fatal: Unable to create '.git/index.lock': File exists."
    ))
}

#Preview("Nested Repository") {
    previewChanges(.previewSample(GitStatus(
        branch: "main",
        staged: [],
        unstaged: [
            GitFileChange(path: "Sources/App/AppModel.swift", kind: .modified),
            GitFileChange(path: ".claude/worktrees/fix-login/", kind: .untracked),
        ],
        upstream: "origin/main"
    )))
}

#Preview("Submodules") {
    previewChanges(.previewSample(GitStatus(
        branch: "main",
        staged: [],
        unstaged: [
            GitFileChange(path: "Vendor/ghostty", kind: .modified, submodule: .content),
            GitFileChange(path: "Vendor/sparkle", kind: .modified, submodule: .commit),
        ],
        upstream: "origin/main"
    )))
}

#Preview("Merging") {
    previewChanges(.previewSample(
        GitStatus(
            branch: "feat/inspector-previews",
            staged: [GitFileChange(path: "Sources/App/AppModel.swift", kind: .modified)],
            unstaged: [GitFileChange(path: "Package.resolved", kind: .conflicted)],
            upstream: "origin/feat/inspector-previews",
            unfinishedOperation: .merge
        ),
        message: "Merge branch 'main' into feat/inspector-previews"
    ))
}

#Preview("Merging, No Changes") {
    previewChanges(.previewSample(
        GitStatus(branch: "feat/inspector-previews", staged: [], unstaged: [], upstream: "origin/feat/inspector-previews", unfinishedOperation: .merge),
        message: "Merge branch 'main' into feat/inspector-previews"
    ))
}

#Preview("Rebasing, Detached HEAD") {
    previewChanges(.previewSample(GitStatus(branch: nil, staged: [], unstaged: [], unfinishedOperation: .rebase)))
}
#endif
