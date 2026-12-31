import Foundation
import GitKit
import Observation
import Synchronization
import Testing
@testable import InspectorUI

struct CommitControlTests {
    private let modified = GitFileChange(path: "a.txt", kind: .modified)
    private let conflict = GitFileChange(path: "b.txt", kind: .conflicted)

    private func status(staged: [GitFileChange] = [], unstaged: [GitFileChange] = []) -> GitStatus {
        GitStatus(branch: "main", staged: staged, unstaged: unstaged)
    }

    /// While the button still says Committed, its action is already a push or a pull.
    @Test func underTheCommittedMarkOnlyAnotherCommitRuns() {
        let commit = PrimaryAction.commit(CommitControl(status: status(unstaged: [modified]), message: "m", isBusy: false))
        #expect(commit.runsUnderCommittedMark)
        for action in [PrimaryAction.push(commits: 1, isEnabled: true), .publish(isEnabled: true), .pull(commits: 1, ahead: 1, isEnabled: true)] {
            #expect(!action.runsUnderCommittedMark)
        }
    }

    @Test func modeFollowsWhetherAnythingIsStaged() {
        #expect(CommitControl(status: status(unstaged: [modified]), message: "m", isBusy: false).mode == .commitAll)
        #expect(CommitControl(status: status(staged: [modified]), message: "m", isBusy: false).mode == .commit)
        #expect(CommitControl(status: status(staged: [modified], unstaged: [modified]), message: "m", isBusy: false).mode == .commit)
    }

    @Test func needsChangesAMessageAndNoRunningAction() {
        #expect(CommitControl(status: status(unstaged: [modified]), message: "m", isBusy: false).isEnabled)
        #expect(!CommitControl(status: status(), message: "m", isBusy: false).isEnabled)
        #expect(!CommitControl(status: status(unstaged: [modified]), message: " \n\t ", isBusy: false).isEnabled)
        #expect(!CommitControl(status: status(unstaged: [modified]), message: "m", isBusy: true).isEnabled)
    }

    @Test func stageAllLeavesConflictsAndNestedRepositoriesOut() {
        let unstaged = [
            modified,
            conflict,
            GitFileChange(path: "vendor/lib/", kind: .untracked),
            GitFileChange(path: "new.txt", kind: .untracked),
            GitFileChange(path: "moved.txt", originalPath: "old.txt", kind: .renamed),
        ]
        #expect(ChangesModel.pathsToStageAll(unstaged) == ["a.txt", "new.txt", "moved.txt", "old.txt"])
        #expect(ChangesModel.pathsToStageAll([]).isEmpty)
    }

    @Test func aNestedRepositoryAloneIsNothingToCommit() {
        let nested = GitFileChange(path: ".claude/worktrees/x/", kind: .untracked)
        let alone = CommitControl(status: status(unstaged: [nested]), message: "m", isBusy: false)
        #expect(!alone.hasChanges)
        #expect(!alone.isEnabled)
        #expect(CommitControl(status: status(unstaged: [nested, modified]), message: "m", isBusy: false).isEnabled)
        // Staged, it no longer has the slash and is the user's deliberate choice.
        #expect(CommitControl(status: status(staged: [GitFileChange(path: ".claude/worktrees/x", kind: .added)], unstaged: [nested]), message: "m", isBusy: false).isEnabled)
    }

    @Test func aSubmoduleWithOnlyChangesInsideIsNothingToCommit() {
        let inside = GitFileChange(path: "vendor", kind: .modified, submodule: .content)
        let moved = GitFileChange(path: "vendor", kind: .modified, submodule: .commit)
        #expect(!CommitControl(status: status(unstaged: [inside]), message: "m", isBusy: false).isEnabled)
        #expect(CommitControl(status: status(unstaged: [moved]), message: "m", isBusy: false).isEnabled)
        #expect(ChangesModel.pathsToStageAll([inside, modified]) == ["a.txt"])
        #expect(ChangesModel.pathsToStageAll([moved]) == ["vendor"])
        // Neither is something `git restore` takes back. A deleted submodule is.
        #expect(!inside.isDiscardable && !moved.isDiscardable)
        #expect(GitFileChange(path: "vendor", kind: .deleted, submodule: .commit).isDiscardable)
    }

    @Test func aMergeCanBeConcludedWithoutAnyChange() {
        func merging(_ changes: [GitFileChange]) -> GitStatus {
            GitStatus(branch: "main", staged: [], unstaged: changes, upstream: "origin/main", ahead: 1, unfinishedOperation: .merge)
        }
        let control = CommitControl(status: merging([]), message: "m", isBusy: false)
        #expect(control.isEnabled && control.mode == .commit && !control.hasChanges)
        // Before pushing what is there already.
        #expect(PrimaryAction(commit: control, sync: SyncState(status: merging([]), remotes: ["origin"], isBusy: false)) == .commit(control))
        #expect(!CommitControl(status: merging([]), message: "", isBusy: false).isEnabled)
        #expect(!CommitControl(status: merging([conflict]), message: "m", isBusy: false).isEnabled)
        let rebasing = GitStatus(branch: nil, staged: [], unstaged: [], unfinishedOperation: .rebase)
        #expect(!CommitControl(status: rebasing, message: "m", isBusy: false).isEnabled)
    }

    @Test func anUnmergedPathDisablesCommitInEitherMode() {
        // With nothing staged, Commit All would stage the conflict markers and commit them.
        let all = CommitControl(status: status(unstaged: [modified, conflict]), message: "m", isBusy: false)
        #expect(all.hasConflicts)
        #expect(!all.isEnabled)
        let staged = CommitControl(status: status(staged: [modified], unstaged: [conflict]), message: "m", isBusy: false)
        #expect(staged.hasConflicts)
        #expect(!staged.isEnabled)
        #expect(!PrimaryAction(commit: staged, sync: SyncState(status: status(staged: [modified]), remotes: ["origin"], isBusy: false)).isEnabled)
    }
}

struct SyncStateTests {
    private let idle = CommitControl(status: GitStatus(branch: "main", staged: [], unstaged: []), message: "", isBusy: false)

    @Test func aBranchWhoseUpstreamWasDeletedCanBePublishedFromTheMenuButNotTheMainButton() {
        let status = GitStatus(branch: "feature", staged: [], unstaged: [], goneUpstream: "origin/feature")
        let sync = SyncState(status: status, remotes: ["origin"], isBusy: false)
        #expect(!sync.isPublished)
        #expect(sync.summary == "origin/feature no longer exists")
        #expect(!sync.canPull)
        // The sync menu still offers it, for a branch that is meant to go back up.
        #expect(sync.canPush)
        #expect(sync.pushTitle == "Publish Branch")
        // The main button does not: after a merged pull request one click would recreate the branch.
        #expect(PrimaryAction(commit: idle, sync: sync) == .commit(idle))
        #expect(!PrimaryAction(commit: idle, sync: sync).isEnabled)
    }

    @Test func aBranchThatWasNeverPublishedGetsPublishAsTheMainButton() {
        let unpublished = GitStatus(branch: "feature", staged: [], unstaged: [])
        #expect(PrimaryAction(commit: idle, sync: SyncState(status: unpublished, remotes: ["origin"], isBusy: false)) == .publish(isEnabled: true))

        // The clone of an empty repository: an upstream is configured but nothing was deleted.
        let pending = GitStatus(branch: "main", staged: [], unstaged: [], pendingUpstream: "upstream/main")
        let sync = SyncState(status: pending, remotes: ["origin", "upstream"], isBusy: false)
        #expect(sync.summary == "Not published")
        #expect(sync.publishRemote == "upstream")
        #expect(PrimaryAction(commit: idle, sync: sync) == .publish(isEnabled: true))
    }

    @Test func anExistingUpstreamWithNothingAheadIsUpToDate() {
        let status = GitStatus(branch: "main", staged: [], unstaged: [], upstream: "origin/main")
        let sync = SyncState(status: status, remotes: ["origin"], isBusy: false)
        #expect(sync.summary == "Up to date with origin/main")
        #expect(!sync.canPush)
        #expect(sync.canPull)
    }

    @Test func publishIsOnlyOfferedWhereThePushKnowsItsRemote() {
        let status = GitStatus(branch: "feature", staged: [], unstaged: [])
        #expect(SyncState(status: status, remotes: ["origin", "fork"], isBusy: false).canPush)
        #expect(SyncState(status: status, remotes: ["github"], isBusy: false).canPush)
        #expect(!SyncState(status: status, remotes: [], isBusy: false).canPush)

        let ambiguous = SyncState(status: status, remotes: ["github", "gitlab"], isBusy: false)
        #expect(!ambiguous.canPush)
        // Fetch needs no choice of remote, and the summary still says the branch is unpublished.
        #expect(ambiguous.canFetch)
        #expect(ambiguous.summary == "Not published")
        // With nothing to commit and nothing to publish, the button falls back to a disabled Commit.
        #expect(PrimaryAction(commit: idle, sync: ambiguous) == .commit(idle))
    }

    @Test func publishAsksTheHostForANameOnlyForAnUnpublishedBranch() {
        let unpublished = SyncState(status: GitStatus(branch: "quiet-harbor", staged: [], unstaged: []), remotes: ["origin"], isBusy: false)
        #expect(unpublished.asksForBranchName(offered: true))
        #expect(!unpublished.asksForBranchName(offered: false))
        #expect(unpublished.pushTitle(asksForBranchName: true) == "Publish Branch…")
        #expect(unpublished.pushTitle(asksForBranchName: false) == "Publish Branch")

        // A gone upstream is unpublished again, so a placeholder branch in that state is asked about too.
        let gone = SyncState(status: GitStatus(branch: "quiet-harbor", staged: [], unstaged: [], goneUpstream: "origin/quiet-harbor"), remotes: ["origin"], isBusy: false)
        #expect(gone.asksForBranchName(offered: true))

        // Pushed from a terminal under the generated name: the name stands and Push is a plain push.
        let published = SyncState(
            status: GitStatus(branch: "quiet-harbor", staged: [], unstaged: [], upstream: "origin/quiet-harbor", ahead: 1),
            remotes: ["origin"], isBusy: false
        )
        #expect(!published.asksForBranchName(offered: true))
        #expect(published.pushTitle(asksForBranchName: published.asksForBranchName(offered: true)) == "Push")
    }
}

@MainActor
struct CommitMessageDraftTests {
    private let drafts = CommitMessageDrafts()

    @Test func draftsAreKeptPerWorktree() {
        let first = URL(filePath: "/repo/one")
        let second = URL(filePath: "/repo/two")
        drafts.set("fix the thing", for: first)
        #expect(drafts.draft(for: first) == "fix the thing")
        #expect(drafts.draft(for: second).isEmpty)
    }

    @Test func theSameFolderSpelledDifferentlyIsOneDraft() {
        drafts.set("draft", for: URL(filePath: "/repo/one"))
        #expect(drafts.draft(for: URL(filePath: "/repo/one/")) == "draft")
        #expect(drafts.draft(for: URL(filePath: "/repo/x/../one/.")) == "draft")
    }

    @Test func draftsOfRemovedWorktreesAreForgotten() {
        let kept = URL(filePath: "/repo/one")
        let removed = URL(filePath: "/repo/two")
        drafts.set("stays", for: kept)
        drafts.set("typed for a worktree that is gone", for: removed)
        drafts.forget(except: ["/repo/one"])
        #expect(drafts.draft(for: kept) == "stays")
        // A new worktree at the same path starts with an empty field.
        #expect(drafts.draft(for: removed).isEmpty)
    }

    @Test func anEmptyMessageClearsTheDraft() {
        let root = URL(filePath: "/repo/one")
        drafts.set("draft", for: root)
        drafts.set("", for: root)
        #expect(drafts.draft(for: root).isEmpty)
    }

    @Test func anUnchangedDraftDoesNotNotifyObservers() {
        let root = URL(filePath: "/repo/one")
        drafts.set("same", for: root)
        let notified = Mutex(false)
        withObservationTracking {
            _ = drafts.draft(for: root)
        } onChange: {
            notified.withLock { $0 = true }
        }
        drafts.set("same", for: root)
        #expect(!notified.withLock { $0 })
        drafts.set("different", for: root)
        #expect(notified.withLock { $0 })
    }
}

struct DiscardRequestTests {
    @Test func bulkDiscardCountsWhatTheDialogListed() {
        let changes = [GitFileChange(path: "a", kind: .modified), GitFileChange(path: "b", kind: .untracked)]
        #expect(DiscardRequest.allUnstaged(changes).title == "Discard all 2 unstaged changes?")
    }

    @Test func eachKindOfSingleDiscardExplainsWhereTheFileGoes() {
        let untracked = DiscardRequest.file(GitFileChange(path: "dir/new.txt", kind: .untracked), staged: false)
        #expect(untracked.title == "Discard changes to “new.txt”?")
        #expect(untracked.message.contains("Trash"))
        // `git add -N`: unstaged and added, with no copy in git, so it goes to the Trash as well.
        let intentToAdd = DiscardRequest.file(GitFileChange(path: "new.txt", kind: .added), staged: false)
        #expect(intentToAdd.message.contains("Trash"))
        // Staged but never committed: git has no version to go back to, so the file is trashed too.
        let stagedNew = DiscardRequest.file(GitFileChange(path: "a.txt", kind: .added), staged: true)
        #expect(stagedNew.message.contains("Trash"))
        #expect(!stagedNew.message.contains("can't be undone"))
        let stagedRename = DiscardRequest.file(GitFileChange(path: "dir/new.txt", originalPath: "dir/old.txt", kind: .renamed), staged: true)
        #expect(stagedRename.message.contains("old.txt comes back"))
        #expect(stagedRename.message.contains("Trash"))
        // A staged edit of a committed file is restored from HEAD, and that is final.
        let stagedEdit = DiscardRequest.file(GitFileChange(path: "a.txt", kind: .modified), staged: true)
        #expect(!stagedEdit.message.contains("Trash"))
        #expect(stagedEdit.message.contains("can't be undone"))
        let modified = DiscardRequest.file(GitFileChange(path: "a.txt", kind: .modified), staged: false)
        #expect(modified.message == "This can't be undone.")
    }

    @Test func aStagedNestedRepositoryIsNotPromisedTheTrash() {
        // Staged as a gitlink it has no trailing slash, and discarding it only drops the entry.
        let nested = DiscardRequest.file(GitFileChange(path: "vendor/lib", kind: .added), staged: true, isFolder: true)
        #expect(!nested.message.contains("Trash"))
        #expect(nested.message.contains("removed from the index"))
        #expect(nested.message.contains("stay where they are"))
    }

    @Test func whatDiscardAllLeftOutIsDescribedAsWhatHappenedToIt() {
        #expect(ChangesModel.skippedNotice(changed: 0, gone: 0, discardedAny: true) == nil)
        #expect(ChangesModel.skippedNotice(changed: 1, gone: 0, discardedAny: true) == "1 file changed while the question was open and wasn't discarded.")
        #expect(ChangesModel.skippedNotice(changed: 2, gone: 0, discardedAny: false)
            == "Nothing was discarded: the files changed while the question was open. Look at them again before you discard them.")
        // Committed by the agent behind the dialog: gone from the list, with no change to go looking for.
        #expect(ChangesModel.skippedNotice(changed: 0, gone: 1, discardedAny: true) == "1 file has no unstaged changes any more and wasn't discarded.")
        #expect(ChangesModel.skippedNotice(changed: 0, gone: 3, discardedAny: false) == "Nothing was discarded: the files have no unstaged changes any more.")
        #expect(ChangesModel.skippedNotice(changed: 1, gone: 1, discardedAny: true)
            == "2 files changed or lost their unstaged changes while the question was open and weren't discarded.")
    }

    @Test func aNestedRepositoryIsNotAChangeToDiscard() {
        let folder = GitFileChange(path: ".claude/worktrees/task/", kind: .untracked)
        #expect(!folder.isDiscardable)
        #expect(GitFileChange(path: "notes.txt", kind: .untracked).isDiscardable)
        #expect(!GitFileChange(path: "a.txt", kind: .conflicted).isDiscardable)
    }
}
