import ArchipelCore
import EditorUI
import GitKit
import SwiftUI
import UISupport

/// Takes a worktree out of the sidebar, optionally deleting its folder and branch. A sheet rather than
/// a confirmation dialog because the choices are checkboxes.
struct RemoveWorktreeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(\.dismiss) private var dismiss
    let worktree: Worktree

    /// Nil until the user ticks or unticks the box themselves. Up to then the sheet follows
    /// `defaults`, which can still change while it is open: the pull request is looked up again
    /// when it opens, and the answer may be that it was merged a moment ago.
    @State private var folderChoice: Bool?
    @State private var branchChoice: Bool?
    /// Stands in for the count the store has, in previews of folders that do not exist.
    @State private var previewChangeCount: Int?
    /// Nil until git has answered.
    @State private var survey: GitRemovalSurvey?
    /// Taken when the sheet opens. Finding a command in a shell reads the process table, which
    /// SwiftUI can't observe: one that exits must not tick the boxes unseen.
    @State private var work: OngoingWork?
    /// What the sheet said when the removal began. The worktree has left the sidebar while git
    /// deletes the folder, and the lines about it would go one by one.
    @State private var confirmed: (warnings: [String], changeCount: Int?)?
    @State private var isWorking = false
    @State private var failure: String?
    @State private var outcome: AppModel.BranchRemoval?

    init(worktree: Worktree) {
        self.worktree = worktree
    }

    private var defaults: WorktreeRemovalDefaults { model.removalDefaults(for: worktree, isBusy: work?.isEmpty != true) }
    private var deleteFolder: Bool { folderChoice ?? defaults.deleteFolder }
    private var deleteBranch: Bool { branchChoice ?? defaults.deleteBranch }
    private var mergedPullRequest: PullRequestBadge? {
        model.pullRequestBadge(for: worktree.id).flatMap { $0.state == .merged ? $0 : nil }
    }

    private var isMissing: Bool { model.missingWorktrees.contains(worktree.id) }
    /// A missing folder that may only be out of reach, on a volume that is not mounted. Looked up
    /// once in `loadStatus()`, because telling the two apart touches the disk.
    @State private var isUnavailable = false
    private var deletesFromDisk: Bool { deleteFolder && !isMissing }
    private var lostChanges: Int { deletesFromDisk ? changeCount ?? 0 : 0 }
    /// The count the sidebar row shows, from the same state; `loadStatus()` brings it up to date.
    private var changeCount: Int? {
        if let previewChangeCount { return previewChangeCount }
        if let confirmed { return confirmed.changeCount }
        guard !isMissing else { return nil }
        return model.gitState(for: worktree.id)?.summary?.changedFiles
    }

    private var isLocked: Bool { deletesFromDisk && survey?.isLocked == true }
    private var losesSubmodules: Bool { deletesFromDisk && survey?.hasSubmodules == true }
    private var ignoredFiles: String? {
        guard deletesFromDisk, let survey else { return nil }
        return AppModel.describe([worktree.id: survey.ignoredFiles], of: [worktree])
    }

    /// Removing closes the worktree's sessions and tabs whether or not the folder is deleted.
    private var warnings: [String] {
        var warnings: [String] = []
        let work = work ?? OngoingWork()
        if let stops = work.stopWarning { warnings.append(stops) }
        let idle = worktree.sessions.count - work.sessions.count
        if idle > 0 {
            // "Other" only reads right after the line about the busy ones.
            let closed = switch (idle, work.sessions.isEmpty) {
            case (1, true): String(localized: "Its session is closed too.")
            case (1, false): String(localized: "Its other session is closed too.")
            case (_, true): String(localized: "Its \(idle) sessions are closed too.")
            case (_, false): String(localized: "Its \(idle) other sessions are closed too.")
            }
            warnings.append(closed)
        }
        if deletesFromDisk, worktree.branch == nil {
            warnings.append(String(localized: "This worktree is on a detached HEAD. Commits made here aren't on any branch, and are only reachable through the reflog once the folder is deleted."))
        }
        let unsaved = model.unsavedDocuments(under: worktree.path).count
        if unsaved > 0 {
            // What `AppModel.removeWorktree` does with them: edits to files that are deleted or
            // already gone are dropped, edits to files that stay are kept for Save All and the
            // prompt at quit.
            let count = unsaved == 1 ? String(localized: "1 file has unsaved changes in the editor.") : String(localized: "\(unsaved) files have unsaved changes in the editor.")
            let fate = if deletesFromDisk {
                String(localized: "Deleting the folder discards them.")
            } else if isMissing, !isUnavailable {
                String(localized: "The folder is gone, so removing the worktree discards them.")
            } else {
                String(localized: "Their tabs close, but the changes are kept until you save them with Save All or quit.")
            }
            warnings.append("\(count) \(fate)")
        }
        return warnings
    }

    private var shownWarnings: [String] { confirmed?.warnings ?? warnings }

    /// Which lines the form has. They unfold when the box is ticked or git's answer arrives.
    private struct Lines: Equatable {
        var deletesFolder: Bool
        var losesChanges: Bool
        var losesIgnoredFiles: Bool
        var losesSubmodules: Bool
        var isLocked: Bool
        var warnings: [String]
        var hasFailure: Bool
        var note: String?
    }

    private var lines: Lines {
        Lines(
            deletesFolder: deleteFolder, losesChanges: lostChanges > 0, losesIgnoredFiles: ignoredFiles != nil,
            losesSubmodules: losesSubmodules, isLocked: isLocked, warnings: shownWarnings, hasFailure: failure != nil, note: note
        )
    }

    var body: some View {
        Form {
            if let note {
                Label(note, systemImage: "info.circle")
            } else {
                options
                if !shownWarnings.isEmpty {
                    Section {
                        ForEach(shownWarnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        // What is at work is looked up as the sheet opens, which is no change to show.
        .transaction(value: work == nil) { $0.animation = nil }
        .motion(Motion.disclosure, value: lines)
        .formStyle(.grouped)
        .sheetTitle(note == nil ? "Remove the worktree “\(worktree.displayName)”?" : "Removed “\(worktree.displayName)”")
        .frame(width: SheetLayout.width)
        .toolbar {
            if note != nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                // Done is the only button and takes Return. Escape needs one of its own, which
                // does not have to be seen to work.
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .untinted()
                        .disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) { confirmButton }
                if isWorking {
                    ToolbarItem(placement: .status) { OrbitIndicator().controlSize(.small) }
                }
            }
        }
        .sheetButtons()
        // Closing mid-removal would lose the outcome, such as a branch that was kept.
        .interactiveDismissDisabled(isWorking)
        .onChange(of: model.idsAtWork(in: [worktree]), initial: true) { work = model.ongoingWork(in: worktree) }
        .task { await loadStatus() }
    }

    @ViewBuilder
    private var options: some View {
        if isMissing {
            Section {
                Label(
                    isUnavailable
                        ? "The folder can't be reached right now. It may be on a volume that isn't connected."
                        : "The folder is already gone, so there is nothing to delete from disk.",
                    systemImage: "questionmark.folder"
                )
                .foregroundStyle(.secondary)
            } footer: {
                if let failure {
                    SheetFailureLabel(failure)
                } else {
                    Text(isUnavailable
                        ? "Removing it closes its sessions and takes it out of the sidebar. The worktree itself is left as it is, and you can add it back from Add Worktree once the folder is reachable."
                        : "Removing it closes its sessions and takes it out of the sidebar.")
                }
            }
        } else {
            Section {
                Toggle(isOn: Binding(get: { deleteFolder }, set: { folderChoice = $0 })) {
                    Text("Also delete the folder from disk")
                    Text(worktree.path.abbreviatedPath)
                }
                if let branch = worktree.branch {
                    Toggle("Also delete the branch \(branch)", isOn: Binding(get: { deleteBranch }, set: { branchChoice = $0 }))
                        .padding(.leading, 20)
                        .disabled(!deleteFolder)
                }
                if lostChanges > 0 {
                    Label(
                        lostChanges == 1 ? "1 uncommitted change will be lost" : "\(lostChanges) uncommitted changes will be lost",
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.red)
                }
                if let ignoredFiles {
                    Label("Ignored files will be lost: \(ignoredFiles)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if losesSubmodules {
                    Label("Submodules are deleted too, with any commits in them that aren't pushed", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if isLocked { lockRow }
            } footer: {
                if let failure {
                    SheetFailureLabel(failure)
                } else if !deleteFolder {
                    Text("The folder and branch stay on disk. You can add the worktree back from Add Worktree.")
                } else if worktree.branch != nil {
                    if let mergedPullRequest {
                        Text("Pull request \(mergedPullRequest.title) is merged. The branch is still kept if it has commits from after the merge.")
                    } else {
                        Text("The branch is kept unless git finds it fully merged, which includes being pushed to its upstream.")
                    }
                }
            }
        }
    }

    private var lockRow: some View {
        LabeledContent {
            Button("Unlock") { Task { await unlock() } }
                .disabled(isWorking)
                .accessibilityIdentifier("removeWorktree.unlock")
        } label: {
            Label {
                Text("This worktree is locked, so it can't be deleted")
                if let reason = survey?.lockReason { Text(verbatim: reason) }
            } icon: {
                Image(systemName: "lock")
            }
        }
    }

    // Return only ever takes the safe path. SwiftUI gives it to whatever button confirms, a
    // destructive one included, unless told otherwise.
    @ViewBuilder
    private var confirmButton: some View {
        // Read here, so that the button does what the boxes showed when it was drawn.
        let (deleteFolder, deleteBranch) = (deleteFolder, deleteBranch)
        if deletesFromDisk {
            Button("Delete", role: .destructive) { Task { await remove(deletingFolder: deleteFolder, deletingBranch: deleteBranch) } }
                .keyboardShortcut(nil)
                .disabled(isWorking || isLocked)
        } else {
            Button("Remove") { Task { await remove(deletingFolder: deleteFolder, deletingBranch: deleteBranch) } }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking)
        }
    }

    /// Shown instead of the options once the worktree is gone but something is left to report.
    private var note: String? {
        switch outcome {
        case .keptUnmerged(let branch):
            String(localized: "The worktree was removed. The branch \(branch) was kept because it has commits that aren't merged or pushed.")
        case .failed(let branch, let message):
            String(localized: "The worktree was removed, but the branch \(branch) couldn't be deleted: \(message)")
        default:
            nil
        }
    }

    private func loadStatus() async {
        isUnavailable = isMissing && !AppModel.isDeletedWorktree(worktree.path)
        // Without git there is nothing to count, and asking would bring up the system's offer to install it.
        guard !isMissing, model.isGitAvailable else { return }
        if previewChangeCount == nil { survey = await model.removalSurvey(of: worktree) }
        // The sidebar's answer can be minutes old, and a pull request merged since then changes
        // the defaults.
        await model.gitState(for: worktree.id)?.refresh(GitRefreshRequest(pullRequestAge: Self.pullRequestAge))
    }

    static let pullRequestAge = Duration.seconds(10)

    private func remove(deletingFolder: Bool, deletingBranch: Bool) async {
        // Pinned: the defaults are read from state that the removal itself takes away.
        folderChoice = deletingFolder
        branchChoice = deletingBranch
        confirmed = (warnings, changeCount)
        isWorking = true
        failure = nil
        defer { isWorking = false }
        // Delete was pressed before git answered. Only what the user has read may be lost.
        if deletesFromDisk, survey == nil, let found = await model.removalSurvey(of: worktree) {
            survey = found
            guard found == GitRemovalSurvey() else {
                confirmed = nil
                return
            }
        }
        do {
            let result = try await model.removeWorktree(
                worktree.id,
                in: window?.id,
                deleteFolder: deletesFromDisk,
                deleteBranch: deletesFromDisk && deleteBranch ? worktree.branch : nil,
                force: lostChanges > 0,
                includingSubmodules: survey?.hasSubmodules == true
            )
            switch result {
            case .keptUnmerged, .failed: outcome = result
            default: dismiss()
            }
        } catch {
            failure = error.localizedDescription
            confirmed = nil
            work = model.ongoingWork(in: worktree)
            // What stood in the way may be something the sheet did not know of yet.
            await loadStatus()
        }
    }

    private func unlock() async {
        failure = nil
        do {
            try await model.unlock(worktree)
        } catch {
            failure = error.localizedDescription
        }
        survey = await model.removalSurvey(of: worktree)
    }
}

#if DEBUG
extension RemoveWorktreeSheet {
    /// The fixture folders do not exist, so `loadStatus()` finds nothing and the count has to be given.
    fileprivate init(
        previewing worktree: Worktree,
        deleteFolder: Bool = false,
        deleteBranch: Bool = false,
        changeCount: Int? = nil,
        survey: GitRemovalSurvey? = nil,
        outcome: AppModel.BranchRemoval? = nil
    ) {
        self.worktree = worktree
        _folderChoice = State(initialValue: deleteFolder)
        _branchChoice = State(initialValue: deleteBranch)
        _previewChangeCount = State(initialValue: changeCount)
        _survey = State(initialValue: survey)
        _outcome = State(initialValue: outcome)
    }
}

#Preview("Keep folder") {
    RemoveWorktreeSheet(worktree: PreviewFixtures.featureWorktree)
        .environment(AppModel.preview())
}

#Preview("Delete folder and branch, clean") {
    RemoveWorktreeSheet(previewing: PreviewFixtures.featureWorktree, deleteFolder: true, deleteBranch: true, changeCount: 0)
        .environment(AppModel.preview())
}

#Preview("Delete folder, uncommitted changes") {
    RemoveWorktreeSheet(previewing: PreviewFixtures.featureWorktree, deleteFolder: true, changeCount: 7)
        .environment(AppModel.preview())
}

#Preview("Delete folder, ignored files and submodules") {
    RemoveWorktreeSheet(
        previewing: PreviewFixtures.featureWorktree, deleteFolder: true, changeCount: 0,
        survey: GitRemovalSurvey(hasSubmodules: true, ignoredFiles: [".env.local", "data/dev.sqlite"])
    )
    .environment(AppModel.preview())
}

#Preview("Delete folder, locked") {
    RemoveWorktreeSheet(
        previewing: PreviewFixtures.featureWorktree, deleteFolder: true, changeCount: 0,
        survey: GitRemovalSurvey(isLocked: true, lockReason: "Benchmark is running until Friday")
    )
    .environment(AppModel.preview())
}

#Preview("Folder already gone") {
    let model = AppModel.preview()
    model.missingWorktrees = [PreviewFixtures.fixWorktreeID]
    return RemoveWorktreeSheet(worktree: PreviewFixtures.fixWorktree)
        .environment(model)
}

#Preview("Branch kept, not merged") {
    RemoveWorktreeSheet(previewing: PreviewFixtures.featureWorktree, outcome: .keptUnmerged("feat/offline-mode"))
        .environment(AppModel.preview())
}
#endif
