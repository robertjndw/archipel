import ArchipelCore
import EditorUI
import GitKit
import SwiftUI
import UISupport

/// Removes several worktrees picked together in the sidebar, with the same choices as
/// `RemoveWorktreeSheet` applied to all of them. Mostly used to clean up after pull requests were
/// merged, so each row shows its pull request and can be unchecked.
struct RemoveWorktreesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(\.dismiss) private var dismiss
    /// Never the primary checkout: the callers leave it out.
    let worktrees: [Worktree]

    @State private var included: Set<Worktree.ID>
    /// Nil until the user ticks or unticks the box themselves, as in `RemoveWorktreeSheet`.
    @State private var foldersChoice: Bool?
    @State private var branchesChoice: Bool?
    /// What git said of each, for the ones it was asked about so far.
    @State private var surveys: [Worktree.ID: GitRemovalSurvey] = [:]
    /// As in the single sheet, what would be stopped, taken when the sheet opens.
    @State private var work: [Worktree.ID: OngoingWork] = [:]
    /// As in the single sheet, what it said when the removals began.
    @State private var confirmed: (warnings: [String], changeCounts: [Worktree.ID: Int])?
    @State private var progress: Int?
    /// What is left to tell once the removals ran: branches git kept, worktrees it refused to remove.
    @State private var notes: [String]?

    init(worktrees: [Worktree]) {
        self.worktrees = worktrees
        _included = State(initialValue: Set(worktrees.map(\.id)))
    }

    private var chosen: [Worktree] { worktrees.filter { included.contains($0.id) } }

    /// The boxes apply to every checked row, so they start ticked only when that is the default
    /// for each of them. Unchecking the one row that is not merged yet is enough to get there.
    private var defaults: WorktreeRemovalDefaults {
        let each = chosen.filter { !isMissing($0) }.map { model.removalDefaults(for: $0, isBusy: work[$0.id]?.isEmpty != true) }
        guard !each.isEmpty else { return .keepEverything }
        return WorktreeRemovalDefaults(
            deleteFolder: each.allSatisfy(\.deleteFolder),
            deleteBranch: each.allSatisfy(\.deleteBranch)
        )
    }
    private var deleteFolders: Bool { foldersChoice ?? defaults.deleteFolder }
    private var deleteBranches: Bool { branchesChoice ?? defaults.deleteBranch }

    private func isMissing(_ worktree: Worktree) -> Bool { model.missingWorktrees.contains(worktree.id) }
    private func deletesFromDisk(_ worktree: Worktree) -> Bool { deleteFolders && !isMissing(worktree) }
    private func lostChanges(in worktree: Worktree) -> Int {
        deletesFromDisk(worktree) ? changeCount(of: worktree) ?? 0 : 0
    }

    /// The count the sidebar row shows, from the same state; `loadStatus()` brings it up to date.
    private func changeCount(of worktree: Worktree) -> Int? {
        guard !isMissing(worktree) else { return nil }
        if let confirmed { return confirmed.changeCounts[worktree.id] }
        return model.gitState(for: worktree.id)?.summary?.changedFiles
    }

    private var withLostChanges: Int { chosen.count { lostChanges(in: $0) > 0 } }
    private var deletesAnything: Bool { chosen.contains(where: deletesFromDisk) }
    private var isWorking: Bool { progress != nil }
    /// Only worth a line per row when the worktrees come from more than one project.
    private var spansProjects: Bool {
        Set(worktrees.compactMap { model.project(ofWorktree: $0.id)?.id }).count > 1
    }

    private var title: String {
        switch chosen.count {
        case _ where notes != nil: String(localized: "Removed Worktrees")
        case 0: String(localized: "Remove Worktrees")
        case 1: String(localized: "Remove 1 worktree?")
        default: String(localized: "Remove \(chosen.count) worktrees?")
        }
    }

    private var warnings: [String] {
        var warnings: [String] = []
        let work = chosen.compactMap { work[$0.id] }.reduce(into: OngoingWork()) { $0.add($1) }
        if let stops = work.stopWarning { warnings.append(stops) }
        let idle = chosen.reduce(0) { $0 + $1.sessions.count } - work.sessions.count
        if idle > 0 {
            let closed = switch (idle, work.sessions.isEmpty) {
            case (1, true): String(localized: "One session is closed too.")
            case (1, false): String(localized: "One other session is closed too.")
            case (_, true): String(localized: "\(idle) sessions are closed too.")
            case (_, false): String(localized: "\(idle) other sessions are closed too.")
            }
            warnings.append(closed)
        }
        if chosen.contains(where: { deletesFromDisk($0) && surveys[$0.id]?.hasSubmodules == true }) {
            warnings.append(String(localized: "Submodules are deleted with their folders, along with any commits in them that aren't pushed."))
        }
        let detached = chosen.filter { $0.branch == nil && deletesFromDisk($0) }
        if !detached.isEmpty {
            let which = switch (detached.count, chosen.count) {
            case (1, 1): String(localized: "This worktree is on a detached HEAD.")
            case (1, _): String(localized: "One of these worktrees is on a detached HEAD.")
            case (let count, _) where count == chosen.count: String(localized: "These worktrees are on a detached HEAD.")
            case (let count, _): String(localized: "\(count) of these worktrees are on a detached HEAD.")
            }
            let loss = detached.count == 1
                ? String(localized: "Commits made there aren't on any branch, and are only reachable through the reflog once its folder is deleted.")
                : String(localized: "Commits made in them aren't on any branch, and are only reachable through the reflog once their folders are deleted.")
            warnings.append("\(which) \(loss)")
        }
        let unsaved = chosen.reduce(0) { $0 + model.unsavedDocuments(under: $1.path).count }
        if unsaved > 0 {
            let count = unsaved == 1 ? String(localized: "1 file has unsaved changes in the editor.") : String(localized: "\(unsaved) files have unsaved changes in the editor.")
            let fate = deleteFolders
                ? String(localized: "Edits to files in deleted folders are discarded.")
                : String(localized: "Their tabs close, but the changes are kept until you save them with Save All or quit.")
            warnings.append("\(count) \(fate)")
        }
        return warnings
    }

    private var shownWarnings: [String] { confirmed?.warnings ?? warnings }

    /// As in the single sheet, which lines the form has.
    private struct Lines: Equatable {
        var deletesFolders: Bool
        var losesChanges: Bool
        /// By worktree, whether its row has a second line.
        var detailed: [Bool]
        var hasUnfinished: Bool
        var warnings: [String]
        var notes: [String]?
    }

    private var lines: Lines {
        Lines(
            deletesFolders: deleteFolders, losesChanges: withLostChanges > 0, detailed: worktrees.map { !details(of: $0).isEmpty },
            hasUnfinished: unfinishedFooter != nil, warnings: shownWarnings, notes: notes
        )
    }

    var body: some View {
        Form {
            if let notes {
                Section {
                    ForEach(notes, id: \.self) { note in
                        Label(note, systemImage: "info.circle")
                    }
                }
            } else {
                list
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
        // As in the single sheet, looked up as it opens.
        .transaction(value: work.isEmpty) { $0.animation = nil }
        .motion(Motion.disclosure, value: lines)
        .formStyle(.grouped)
        .sheetTitle(Text(title))
        .frame(width: SheetLayout.width)
        .frame(maxHeight: 600)
        .toolbar {
            if notes != nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                // Same as the single sheet: Done takes Return, and Escape needs a button of its own.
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
                if let progress {
                    ToolbarItem(placement: .status) {
                        HStack(spacing: 6) {
                            OrbitIndicator().controlSize(.small)
                            Text("\(min(progress + 1, chosen.count)) of \(chosen.count)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .sheetButtons()
        .interactiveDismissDisabled(isWorking)
        .onChange(of: model.idsAtWork(in: worktrees), initial: true) {
            work = Dictionary(uniqueKeysWithValues: worktrees.map { ($0.id, model.ongoingWork(in: $0)) })
        }
        .task { await loadStatus() }
    }

    private var list: some View {
        Section {
            ForEach(worktrees) { worktree in
                Toggle(isOn: inclusion(of: worktree)) {
                    row(worktree)
                }
                .toggleStyle(.checkbox)
                .disabled(isWorking)
                .accessibilityIdentifier("removeWorktrees.worktree")
            }
        } footer: {
            if let unfinished = unfinishedFooter {
                Text(unfinished)
            }
        }
    }

    private func row(_ worktree: Worktree) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(worktree.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                let details = details(of: worktree)
                if !details.isEmpty {
                    Text(details.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(lostChanges(in: worktree) > 0 || lostIgnoredFiles(in: worktree) != nil ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let badge = model.pullRequestBadge(for: worktree.id) {
                PullRequestCapsule(badge: badge)
            }
        }
        // Dimmed rather than hidden, so a row unchecked by mistake is easy to find again.
        .opacity(included.contains(worktree.id) ? 1 : 0.5)
        .motion(Motion.hover, value: included.contains(worktree.id))
    }

    /// The project, when the worktrees come from several, and what removing the worktree would lose.
    private func details(of worktree: Worktree) -> [String] {
        var details: [String] = []
        if spansProjects, let project = model.project(ofWorktree: worktree.id) { details.append(project.name) }
        if isMissing(worktree) {
            details.append(String(localized: "Folder missing"))
        } else if let count = changeCount(of: worktree), count > 0 {
            let changes = count == 1 ? String(localized: "1 uncommitted change") : String(localized: "\(count) uncommitted changes")
            details.append(lostChanges(in: worktree) > 0 ? String(localized: "\(changes) will be lost") : changes)
        }
        if deletesFromDisk(worktree), surveys[worktree.id]?.isLocked == true { details.append(String(localized: "Locked, can't be deleted")) }
        if let ignored = lostIgnoredFiles(in: worktree) { details.append(String(localized: "\(ignored) will be lost")) }
        return details
    }

    private func lostIgnoredFiles(in worktree: Worktree) -> String? {
        guard deletesFromDisk(worktree), let survey = surveys[worktree.id] else { return nil }
        return AppModel.describe([worktree.id: survey.ignoredFiles], of: [worktree])
    }

    /// A batch is usually cleanup after merging, so an open pull request is likely picked by mistake.
    private var unfinishedFooter: String? {
        let open = chosen.count { worktree in
            switch model.pullRequestBadge(for: worktree.id)?.state {
            case .open?, .draft?: true
            default: false
            }
        }
        guard open > 0 else { return nil }
        return open == 1
            ? String(localized: "1 of these has a pull request that is still open.")
            : String(localized: "\(open) of these have pull requests that are still open.")
    }

    private func inclusion(of worktree: Worktree) -> Binding<Bool> {
        Binding(
            get: { included.contains(worktree.id) },
            set: { isOn in
                if isOn { included.insert(worktree.id) } else { included.remove(worktree.id) }
            }
        )
    }

    private var options: some View {
        Section {
            Toggle("Also delete the folders from disk", isOn: Binding(get: { deleteFolders }, set: { foldersChoice = $0 }))
            if worktrees.contains(where: { $0.branch != nil }) {
                Toggle("Also delete their branches", isOn: Binding(get: { deleteBranches }, set: { branchesChoice = $0 }))
                    .padding(.leading, 20)
                    .disabled(!deleteFolders)
            }
            if withLostChanges > 0 {
                Label(
                    withLostChanges == 1
                        ? "1 worktree has uncommitted changes that will be lost"
                        : "\(withLostChanges) worktrees have uncommitted changes that will be lost",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.red)
            }
        } footer: {
            if !deleteFolders {
                Text("The folders and branches stay on disk. You can add the worktrees back from Add Worktree.")
            } else {
                Text("A branch is kept unless git finds it fully merged, which includes being pushed to its upstream or being the branch of a merged pull request. Missing folders are only taken out of the sidebar.")
            }
        }
        .disabled(isWorking)
    }

    // As in the single sheet, Return only ever takes the safe path.
    @ViewBuilder
    private var confirmButton: some View {
        let (deleteFolders, deleteBranches) = (deleteFolders, deleteBranches)
        if deletesAnything {
            Button("Delete", role: .destructive) { Task { await remove(deletingFolders: deleteFolders, deletingBranches: deleteBranches) } }
                .keyboardShortcut(nil)
                .disabled(isWorking || chosen.isEmpty)
        } else {
            Button("Remove") { Task { await remove(deletingFolders: deleteFolders, deletingBranches: deleteBranches) } }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking || chosen.isEmpty)
        }
    }

    private func loadStatus() async {
        guard model.isGitAvailable else { return }
        for worktree in worktrees where !isMissing(worktree) && surveys[worktree.id] == nil {
            surveys[worktree.id] = await model.removalSurvey(of: worktree)
        }
        for worktree in worktrees where !isMissing(worktree) {
            await model.gitState(for: worktree.id)?.refresh(GitRefreshRequest(pullRequestAge: RemoveWorktreeSheet.pullRequestAge))
        }
    }

    /// One after the other: they usually share a repository, and git takes a lock on it for each
    /// removal. A worktree git refuses to remove does not stop the others.
    private func remove(deletingFolders: Bool, deletingBranches: Bool) async {
        let chosen = chosen
        // Pinned: the defaults are read from state that the removals take away one by one.
        foldersChoice = deletingFolders
        branchesChoice = deletingBranches
        confirmed = (warnings, chosen.reduce(into: [:]) { $0[$1.id] = changeCount(of: $1) })
        // Delete was pressed before git answered for all of them. Only what the user has read may be lost.
        progress = 0
        var isNews = false
        for worktree in chosen where deletesFromDisk(worktree) && surveys[worktree.id] == nil {
            guard let survey = await model.removalSurvey(of: worktree) else { continue }
            surveys[worktree.id] = survey
            if survey != GitRemovalSurvey() { isNews = true }
        }
        guard !isNews else {
            progress = nil
            confirmed = nil
            return
        }
        var notes: [String] = []
        for (index, worktree) in chosen.enumerated() {
            progress = index
            let fromDisk = deletesFromDisk(worktree)
            do {
                let result = try await model.removeWorktree(
                    worktree.id,
                    in: window?.id,
                    deleteFolder: fromDisk,
                    deleteBranch: fromDisk && deleteBranches ? worktree.branch : nil,
                    force: lostChanges(in: worktree) > 0,
                    includingSubmodules: surveys[worktree.id]?.hasSubmodules == true
                )
                switch result {
                case .keptUnmerged(let branch):
                    notes.append(String(localized: "The branch \(branch) was kept because it has commits that aren't merged or pushed."))
                case .failed(let branch, let message):
                    notes.append(String(localized: "The branch \(branch) couldn't be deleted: \(message)"))
                case .notRequested, .deleted:
                    break
                }
            } catch {
                notes.append(String(localized: "\(worktree.displayName) wasn't removed: \(error.localizedDescription)"))
            }
        }
        progress = nil
        if notes.isEmpty {
            dismiss()
        } else {
            self.notes = notes
        }
    }
}

/// A pull request's state and number, in the colors the sidebar uses for it.
private struct PullRequestCapsule: View {
    let badge: PullRequestBadge

    var body: some View {
        Text(verbatim: "\(badge.state.name) \(badge.title)")
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(badge.state.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(badge.state.color.opacity(0.15), in: .capsule)
            .fixedSize()
            .accessibilityLabel(badge.accessibilityLabel)
    }
}

extension PullRequestBadge.State {
    fileprivate var name: String {
        switch self {
        case .open: String(localized: "Open", comment: "Pull request state")
        case .draft: String(localized: "Draft", comment: "Pull request state")
        case .merged: String(localized: "Merged", comment: "Pull request state")
        case .closed: String(localized: "Closed", comment: "Pull request state")
        }
    }
}

#if DEBUG
extension RemoveWorktreesSheet {
    fileprivate init(previewing worktrees: [Worktree], surveys: [Worktree.ID: GitRemovalSurvey]) {
        self.init(worktrees: worktrees)
        _foldersChoice = State(initialValue: true)
        _surveys = State(initialValue: surveys)
    }
}

#Preview("Merged and open") {
    let (model, merged) = previewModelWithMergedWorktree()
    RemoveWorktreesSheet(worktrees: [merged, PreviewFixtures.featureWorktree, PreviewFixtures.fixWorktree])
        .environment(model)
}

#Preview("Delete folders, ignored files and a lock") {
    let (model, merged) = previewModelWithMergedWorktree()
    RemoveWorktreesSheet(previewing: [merged, PreviewFixtures.featureWorktree, PreviewFixtures.fixWorktree], surveys: [
        merged.id: GitRemovalSurvey(ignoredFiles: [".env.local"]),
        PreviewFixtures.featureWorktree.id: GitRemovalSurvey(isLocked: true),
        PreviewFixtures.fixWorktree.id: GitRemovalSurvey(),
    ])
    .environment(model)
}

@MainActor
private func previewModelWithMergedWorktree() -> (AppModel, Worktree) {
    let model = AppModel.preview()
    let merged = Worktree(
        path: PreviewFixtures.root.appending(path: "orbit-worktrees/bump-deps", directoryHint: .isDirectory),
        branch: "chore/bump-deps"
    )
    model.showGitForPreview(
        merged.id,
        root: merged.path,
        summary: GitSummary(branch: "chore/bump-deps", upstream: "origin/chore/bump-deps", ahead: 0, behind: 0, changedFiles: 0),
        pullRequest: PullRequestLookup(
            branch: "chore/bump-deps",
            pullRequest: GitPullRequest(
                number: 117, url: URL(string: "https://github.com/example/orbit/pull/117")!,
                title: "Bump dependencies", state: .merged, isDraft: false
            ),
            checkedAt: .now
        )
    )
    return (model, merged)
}
#endif
