import ArchipelCore
import GitKit
import SwiftUI
import UISupport

/// Checks out another branch in a worktree's own folder. Works like the Add Worktree sheet: type to
/// find a local or remote branch, or name a new one.
struct SwitchBranchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let worktree: Worktree

    @State private var query = ""
    /// -1 while the field is empty, so a stray Return on an untouched sheet switches nothing.
    @State private var selection = -1
    @State private var createNameInvalid = false
    @FocusState private var queryFocused: Bool
    @State private var current: String?
    @State private var local: [String] = []
    /// `local` as a set, for the name checks that run on every keystroke. Set wherever `local` is.
    @State private var localNames: Set<String> = []
    @State private var remote: [String] = []
    /// Branches checked out in other worktrees of the repository, with that worktree's folder. git
    /// refuses to check a branch out twice, so these are offered as a jump to that worktree instead.
    @State private var elsewhere: [String: URL] = [:]
    @State private var isLoaded = false
    @State private var isRepository = true
    @State private var isWorking = false
    @State private var failure: String?
    /// Why the branch list could not be read. Kept apart from `failure`, which the next keystroke
    /// clears, because the list stays wrong until a reload works.
    @State private var loadFailure: String?
    /// Set when the chosen branch is held by a worktree whose folder is missing, which the user
    /// has to confirm was deleted before its registration is dropped. Keeps the row that was
    /// chosen, since the list can re-rank while the question is up.
    @State private var leftover: (error: AppModel.LeftoverWorktreeError, suggestion: Suggestion)?
    /// Off only for previews, which fill the sheet themselves and have no repository to ask.
    private var asksGit = true

    var body: some View {
        // Ranked once per evaluation; the rows, the selection and the toolbar all read the same list.
        let rows = suggestions
        let selected = rows.indices.contains(selection) ? rows[selection] : nil
        return Form {
            if isRepository {
                Section {
                    searchField(rows: rows)
                    results(rows: rows)
                } footer: {
                    if let failure = failure ?? loadFailure {
                        SheetFailureLabel(failure)
                    } else if isLoaded, current == nil {
                        // On a detached HEAD the list has no current row, so the hint says it.
                        Text("No branch is checked out. Find one, or type a name to create one. Use ↑ and ↓ to choose.")
                    } else {
                        Text("Find a branch, or type a name to create one. Use ↑ and ↓ to choose.")
                    }
                }
                if !warnings.isEmpty {
                    Section {
                        ForEach(warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Label("\(worktree.path.lastPathComponent) isn't a git repository, so it has no branches.", systemImage: "exclamationmark.triangle")
            }
        }
        .formStyle(.grouped)
        .frame(width: SheetLayout.wideWidth)
        .navigationTitle("Switch Branch")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .untinted()
                    .disabled(isWorking)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(actionTitle(for: selected)) { startPerform() }
                    .disabled(!canPerform(selected) || isWorking)
            }
        }
        .sheetButtons()
        // A checkout cannot be interrupted halfway, so the sheet stays until it finished or failed.
        .interactiveDismissDisabled(isWorking)
        .task { if asksGit { await load() } }
        .confirmationDialog(
            "Release \(leftover?.error.branch ?? "the branch")?",
            isPresented: Binding { leftover != nil } set: { if !$0 { leftover = nil } },
            presenting: leftover
        ) { leftover in
            Button("Release Branch", role: .destructive) { startPerform(leftover.suggestion, releasingLeftover: true) }
        } message: { leftover in
            Text(leftover.error.question)
        }
    }

    /// Shown up front so a running agent or uncommitted work doesn't come as a surprise.
    private var warnings: [String] {
        var warnings: [String] = []
        let busy = model.busySessionCount(in: worktree.id)
        if busy > 0 {
            warnings.append(busy == 1
                ? String(localized: "An agent is working in this worktree. Its files change under it when you switch.")
                : String(localized: "\(busy) agents are working in this worktree. Their files change under them when you switch."))
        }
        let changed = model.gitState(for: worktree.id)?.summary?.changedFiles ?? 0
        if changed > 0 {
            warnings.append(changed == 1
                ? String(localized: "The uncommitted change comes along to the new branch. Git refuses the switch if it would be overwritten.")
                : String(localized: "The \(changed) uncommitted changes come along to the new branch. Git refuses the switch if any would be overwritten."))
        }
        return warnings
    }

    // MARK: Search field

    private func searchField(rows: [Suggestion]) -> some View {
        SheetSearchField(
            title: String(localized: "Branch"), prompt: String(localized: "Search branches or name a new one"), text: $query, isFocused: $queryFocused,
            onMove: { moveSelection($0, count: rows.count) }
        ) {
            if isWorking {
                OrbitIndicator().controlSize(.small)
            }
        }
        .onChange(of: query) {
            selection = query.isEmpty ? -1 : 0
            failure = nil
        }
        .task(id: createName) { if asksGit { await checkCreateName() } }
    }

    // MARK: Results

    private func results(rows: [Suggestion]) -> some View {
        SheetSearchList(
            items: rows,
            selectedID: rows.indices.contains(selection) ? rows[selection].id : nil,
            onSelect: { row in selection = rows.firstIndex { $0.id == row.id } ?? selection },
            onConfirm: { row in
                selection = rows.firstIndex { $0.id == row.id } ?? selection
                startPerform()
            }
        ) { row, isSelected in
            SearchResultRow(
                symbol: row.symbol,
                title: title(of: row),
                detail: row.kind == .create && createNameInvalid ? String(localized: "Not a valid branch name") : row.detail,
                detailIsWarning: row.kind == .create && createNameInvalid,
                isSelected: isSelected
            )
            .opacity(row.isActionable ? 1 : 0.5)
            .help(row.help ?? "")
        } empty: {
            emptyState
        }
    }

    private func title(of row: Suggestion) -> Text {
        if row.kind == .create {
            return Text("Create Branch “\(row.title)”")
        }
        return .highlighting(row.title, matches: row.matches)
    }

    @ViewBuilder
    private var emptyState: some View {
        if !isLoaded {
            OrbitIndicator().controlSize(.small)
        } else {
            Text(query.isEmpty ? "This repository has no other branches." : "No branches match “\(query)”.")
        }
    }

    // MARK: State

    private var baseBranch: String {
        model.project(ofWorktree: worktree.id)?.baseBranch ?? current ?? "HEAD"
    }

    private var selectedSuggestion: Suggestion? {
        let rows = suggestions
        return rows.indices.contains(selection) ? rows[selection] : nil
    }

    private func actionTitle(for selected: Suggestion?) -> String {
        switch selected?.kind {
        case .create: String(localized: "Create and Switch")
        case .elsewhere: String(localized: "Go to Worktree")
        default: String(localized: "Switch")
        }
    }

    private func canPerform(_ selected: Suggestion?) -> Bool {
        guard let row = selected, row.isActionable else { return false }
        return row.kind != .create || !createNameInvalid
    }

    private func moveSelection(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        selection = min(max(selection + delta, 0), count - 1)
    }

    /// What typing would create, or nil when that branch already exists. A remote-only branch counts
    /// as existing, with or without the configured prefix: someone who types its name means that
    /// branch, not a new and unrelated one off the base.
    private var createName: String? {
        guard isLoaded, let name = model.newBranchName(fromTyped: query), !localNames.contains(name) else { return nil }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteOnly = Set(remote.compactMap { branch in
            branch.firstIndex(of: "/").map { String(branch[branch.index(after: $0)...]) }
        }).subtracting(localNames)
        return remoteOnly.contains(name) || remoteOnly.contains(typed) ? nil : name
    }

    /// The worktree in the sidebar that has `path` as its folder, if any.
    private func sidebarWorktree(at path: URL) -> Worktree? {
        model.project(ofWorktree: worktree.id)?.worktrees.first {
            $0.path.standardizedFileURL.path == path.standardizedFileURL.path
        }
    }

    private var suggestions: [Suggestion] {
        // Local branches first, then ones checked out in another worktree, then remote-only ones.
        var candidates: [Suggestion] = []
        for branch in local where branch != current {
            if let path = elsewhere[branch] {
                let target = sidebarWorktree(at: path)
                candidates.append(Suggestion(
                    kind: .elsewhere(target?.id),
                    title: branch,
                    detail: String(localized: "In \(path.lastPathComponent)"),
                    help: target == nil
                        ? String(localized: "Checked out in \(path.abbreviatedPath), which isn't in the sidebar. A branch can only be checked out in one worktree.")
                        : String(localized: "Checked out in \(path.abbreviatedPath). A branch can only be checked out in one worktree, so this goes there instead.")
                ))
            } else {
                candidates.append(Suggestion(kind: .local, title: branch, detail: String(localized: "Branch")))
            }
        }
        for branch in remote {
            // origin/feature is offered as feature, unless a local feature already exists.
            guard let slash = branch.firstIndex(of: "/") else { continue }
            let name = String(branch[branch.index(after: slash)...])
            guard !localNames.contains(name) else { continue }
            candidates.append(Suggestion(kind: .remote, title: branch, detail: String(localized: "Remote"), help: String(localized: "Creates \(name) tracking \(branch)")))
        }
        candidates.sort { $0.order < $1.order }
        if let current {
            candidates.insert(Suggestion(kind: .current, title: current, detail: String(localized: "Current")), at: 0)
        }

        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = FuzzyMatcher.rank(candidates, query: typed, limit: 50) { $0.title }.map { ranked in
            var row = ranked.item
            row.matches = ranked.match.positions
            return row
        }
        guard let name = createName else { return rows }

        let create = Suggestion(
            kind: .create,
            title: name,
            detail: String(localized: "from \(baseBranch)"),
            help: String(localized: "Creates \(name) from \(baseBranch) and switches to it")
        )
        // An exact hit beats creating; otherwise Return should do what was typed.
        if let first = rows.first, first.title.caseInsensitiveCompare(typed) == .orderedSame {
            rows.insert(create, at: 1)
        } else {
            rows.insert(create, at: 0)
        }
        return rows
    }

    // MARK: Git

    private func load() async {
        defer { isLoaded = true }
        guard let project = model.project(ofWorktree: worktree.id) else { return }
        // Every call below would bring up the system's install dialog.
        guard model.isGitAvailable else {
            loadFailure = AppModel.gitMissingMessage
            return
        }
        isRepository = await model.git.isRepository(worktree.path)
        guard isRepository else { return }
        do {
            try await loadBranches(in: project)
        } catch {
            loadFailure = error.localizedDescription
        }
    }

    private func loadBranches(in project: Project) async throws {
        current = await model.git.currentBranch(in: worktree.path)
        let own = worktree.path.standardizedFileURL.path
        var taken: [String: URL] = [:]
        for entry in try await model.git.worktrees(of: project.folderURL) {
            // The rule of `AppModel.checkedOutBranches(of:)`, applied here because the folders are
            // needed too: switching to the branch of a worktree whose folder was deleted drops what
            // is left of it, while one that is only out of reach still holds its branch.
            guard let branch = entry.branch, !AppModel.isLeftover(entry), entry.path.standardizedFileURL.path != own else { continue }
            taken[branch] = entry.path
        }
        elsewhere = taken
        local = try await model.git.localBranches(in: project.folderURL)
        localNames = Set(local)
        remote = try await model.git.remoteBranches(in: project.folderURL)
    }

    private func checkCreateName() async {
        guard let name = createName, let project = model.project(ofWorktree: worktree.id) else {
            createNameInvalid = false
            return
        }
        // Debounced: one round of git calls per pause in typing, not per keystroke.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        try? await loadBranches(in: project)
        let isValid = await model.git.isValidBranchName(name, in: project.folderURL)
        guard !Task.isCancelled else { return }
        createNameInvalid = !isValid
    }

    /// Sets `isWorking` before the task starts, so a second Return in between cannot start a second switch.
    private func startPerform(_ chosen: Suggestion? = nil, releasingLeftover: Bool = false) {
        guard let suggestion = chosen ?? selectedSuggestion, canPerform(suggestion), !isWorking else { return }
        isWorking = true
        Task { await perform(suggestion, releasingLeftover: releasingLeftover) }
    }

    private func perform(_ suggestion: Suggestion, releasingLeftover: Bool) async {
        defer { isWorking = false }
        do {
            switch suggestion.kind {
            case .local:
                try await model.switchBranch(of: worktree.id, to: .local(suggestion.title), releasingLeftover: releasingLeftover)
            case .remote:
                try await model.switchBranch(of: worktree.id, to: .remote(suggestion.title))
            case .create:
                let base = model.project(ofWorktree: worktree.id)?.baseBranch
                try await model.switchBranch(of: worktree.id, to: .new(suggestion.title, base: base))
            case .elsewhere(let id):
                guard let id else { return }
                model.select(worktree: id)
            case .current:
                return
            }
            dismiss()
        } catch let error as AppModel.LeftoverWorktreeError {
            leftover = (error, suggestion)
        } catch {
            failure = error.localizedDescription
        }
    }
}

// MARK: - Model

extension SwitchBranchSheet {
    struct Suggestion: Identifiable, Equatable {
        enum Kind: Equatable {
            case current
            case local
            /// Checked out in another worktree; the ID is that worktree's when it is in the sidebar.
            case elsewhere(Worktree.ID?)
            case remote
            case create
        }

        var kind: Kind
        var title: String
        var detail: String
        var help: String? = nil
        var matches: [Int] = []

        var id: String {
            switch kind {
            case .current: "current"
            case .local: "local:\(title)"
            case .elsewhere: "elsewhere:\(title)"
            case .remote: "remote:\(title)"
            case .create: "create"
            }
        }

        var symbol: String {
            switch kind {
            case .current: "checkmark"
            case .local: "arrow.triangle.branch"
            case .elsewhere: "arrow.forward.circle"
            case .remote: "cloud"
            case .create: "plus.circle"
            }
        }

        var isActionable: Bool {
            switch kind {
            case .current, .elsewhere(nil): false
            default: true
            }
        }

        /// Sort order of the groups before ranking. Ranking is stable, so ties keep this order.
        var order: Int {
            switch kind {
            case .current: 0
            case .local: 1
            case .elsewhere: 2
            case .remote: 3
            case .create: 4
            }
        }
    }
}

#if DEBUG
extension SwitchBranchSheet {
    fileprivate init(
        previewing worktree: Worktree,
        query: String = "",
        current: String? = nil,
        local: [String] = [],
        remote: [String] = [],
        elsewhere: [String: URL] = [:],
        isRepository: Bool = true,
        failure: String? = nil
    ) {
        self.worktree = worktree
        asksGit = false
        _query = State(initialValue: query)
        _selection = State(initialValue: query.isEmpty ? -1 : 0)
        _current = State(initialValue: current ?? worktree.branch)
        _local = State(initialValue: local)
        _localNames = State(initialValue: Set(local))
        _remote = State(initialValue: remote)
        _elsewhere = State(initialValue: elsewhere)
        _isLoaded = State(initialValue: true)
        _isRepository = State(initialValue: isRepository)
        _failure = State(initialValue: failure)
    }
}

private let previewLocal = ["main", "feat/offline-mode", "fix/login-crash", "release/2.0"]
private let previewRemote = ["origin/main", "origin/feat/sync-status", "origin/release/2.0"]
private let previewElsewhere = ["fix/login-crash": PreviewFixtures.fixWorktree.path]

#Preview("Empty") {
    SwitchBranchSheet(
        previewing: PreviewFixtures.featureWorktree,
        local: previewLocal, remote: previewRemote, elsewhere: previewElsewhere
    )
    .environment(AppModel.preview())
}

#Preview("Typing") {
    SwitchBranchSheet(
        previewing: PreviewFixtures.featureWorktree, query: "sync",
        local: previewLocal, remote: previewRemote, elsewhere: previewElsewhere
    )
    .environment(AppModel.preview())
}

#Preview("Refused") {
    SwitchBranchSheet(
        previewing: PreviewFixtures.featureWorktree, query: "main",
        local: previewLocal, remote: previewRemote,
        failure: "Your local changes to the following files would be overwritten by checkout:\n\tSources/App/Sync.swift\nPlease commit your changes or stash them before you switch branches."
    )
    .environment(AppModel.preview())
}

#Preview("Not a repository") {
    SwitchBranchSheet(previewing: PreviewFixtures.featureWorktree, isRepository: false)
        .environment(AppModel.preview())
}
#endif
