import ArchipelCore
import GitKit
import SwiftUI
import UISupport

/// Adds a worktree to a project from one search field: it finds existing branches, local and
/// remote, and worktrees as you type, and offers to create a new branch from whatever was typed.
struct WorktreeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let project: Project

    @State private var query = ""
    @State private var filter = Filter.all
    /// See `initialSelection(query:filter:)`.
    @State private var selection = WorktreeSheet.initialSelection(query: "", filter: .all)
    @State private var createNameInvalid = false
    @FocusState private var queryFocused: Bool
    @State private var branches: [String] = []
    @State private var allBranches: Set<String> = []
    /// Remote branches without a local branch of their name, as `origin/name`. Adding one creates
    /// that local branch, tracking it.
    @State private var remoteBranches: [String] = []
    /// What the local branches of `remoteBranches` would be called. Set wherever that is.
    @State private var remoteOnlyNames: Set<String> = []
    @State private var worktrees: [GitWorktreeEntry] = []
    @State private var isLoaded = false
    @State private var isRepository = true
    @State private var isWorking = false
    /// What the spinner is for, so a slow create does not look like a hang.
    @State private var workingLabel = String(localized: "Creating Worktree…")
    /// Held so Cancel and closing the sheet stop a create that is still running.
    @State private var addTask: Task<Void, Never>?
    /// Where a new branch starts when the project names no base branch. Nil means HEAD.
    @State private var remoteDefaultBranch: String?
    @State private var failure: String?
    /// Why the branch list could not be read. Kept apart from `failure`, which the next keystroke
    /// clears, because the list stays wrong until a reload works.
    @State private var loadFailure: String?
    /// Set when the chosen branch is held by a worktree whose folder is missing, which the user
    /// has to confirm was deleted before its registration is dropped. Keeps the row that was
    /// chosen, since the list can re-rank while the question is up.
    @State private var leftover: (error: AppModel.LeftoverWorktreeError, suggestion: Suggestion)?
    /// Something to tell the user about a worktree that was created all the same. Shown instead of
    /// the search, with Done as the only way on.
    @State private var note: String?
    /// Off only for previews, which fill the sheet themselves and have no repository to ask.
    private var asksGit = true

    var body: some View {
        // Ranked once per evaluation; the rows, the selection and the toolbar all read the same list.
        let rows = suggestions
        let selected = rows.indices.contains(selection) ? rows[selection] : nil
        return Form {
            if let note {
                Label(note, systemImage: "info.circle")
                    .textSelection(.enabled)
            } else if isRepository {
                Section {
                    searchField(rows: rows)
                    results(rows: rows)
                } footer: {
                    // Replaces the hint instead of adding a row, so the sheet height stays about the same.
                    if let failure = failure ?? loadFailure {
                        SheetFailureLabel(failure)
                    } else if showsPlaceholder {
                        Text("Press Return to start without a branch, or type to find a branch or name a new one.")
                    } else {
                        Text("Find a branch or worktree, or type a name to create a new branch. Use ↑ and ↓ to choose.")
                    }
                }
            } else {
                Label("\(project.name) isn't a git repository, so it can't have worktrees.", systemImage: "exclamationmark.triangle")
            }
        }
        .formStyle(.grouped)
        .frame(width: SheetLayout.wideWidth)
        .navigationTitle("Add Worktree")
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
                    Button("Cancel") {
                        addTask?.cancel()
                        dismiss()
                    }
                    .untinted()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle(for: selected)) { startAdd() }
                        .disabled(!canAdd(selected) || isWorking)
                }
            }
        }
        .sheetButtons()
        .task { if asksGit { await load() } }
        .onDisappear { addTask?.cancel() }
        .confirmationDialog(
            "Release \(leftover?.error.branch ?? "the branch")?",
            isPresented: Binding { leftover != nil } set: { if !$0 { leftover = nil } },
            presenting: leftover
        ) { leftover in
            Button("Release Branch", role: .destructive) {
                guard !isWorking else { return }
                isWorking = true
                addTask = Task { await add(leftover.suggestion, releasingLeftover: true) }
            }
        } message: { leftover in
            Text(leftover.error.question)
        }
    }

    // MARK: Search field

    private func searchField(rows: [Suggestion]) -> some View {
        SheetSearchField(
            title: String(localized: "Branch"), prompt: filter.prompt, text: $query, isFocused: $queryFocused,
            onMove: { moveSelection($0, count: rows.count) }
        ) {
            if isWorking {
                Text(workingLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                OrbitIndicator().controlSize(.small)
            }
            filterMenu
        }
        .onChange(of: query) {
            selection = Self.initialSelection(query: query, filter: filter)
            failure = nil
        }
        .task(id: createName) { if asksGit { await checkCreateName() } }
    }

    /// Narrows the list to one kind of result. Most of the time you just type, so it stays out of the way.
    private var filterMenu: some View {
        Menu {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { filter in
                    Label(filter.title, systemImage: filter.symbol).tag(filter)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                if filter != .all {
                    Text(filter.title)
                }
                Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
            .foregroundStyle(filter == .all ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Show only some kinds of results")
        .accessibilityLabel("Filter: \(filter.title)")
        .onChange(of: filter) {
            selection = Self.initialSelection(query: query, filter: filter)
            queryFocused = true
        }
    }

    // MARK: Results

    private func results(rows: [Suggestion]) -> some View {
        SheetSearchList(
            items: rows,
            selectedID: rows.indices.contains(selection) ? rows[selection].id : nil,
            onSelect: { row in selection = rows.firstIndex { $0.id == row.id } ?? selection },
            onConfirm: { row in
                selection = rows.firstIndex { $0.id == row.id } ?? selection
                startAdd()
            }
        ) { row, isSelected in
            SuggestionRow(
                suggestion: row,
                isSelected: isSelected,
                isInvalid: row.kind == .create && createNameInvalid
            )
            .accessibilityIdentifier(row.kind == .placeholder ? "addWorktree.startWithoutBranch" : "")
            .help(row.help ?? "")
        } empty: {
            emptyState
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !isLoaded {
            OrbitIndicator().controlSize(.small)
        } else {
            Text(query.isEmpty ? filter.emptyMessage : String(localized: "No \(filter.noun) match “\(query)”."))
        }
    }

    // MARK: State

    private var baseBranch: String {
        (model.workspace.project(id: project.id) ?? project).baseBranch ?? remoteDefaultBranch ?? String(localized: "the current HEAD")
    }

    private var selectedSuggestion: Suggestion? {
        let rows = suggestions
        return rows.indices.contains(selection) ? rows[selection] : nil
    }

    /// Where the selection starts for the query. While the field is empty that is the Start Without
    /// a Branch row when the filter shows it, and otherwise nothing, so a stray Return on an
    /// untouched sheet adds nothing. A typed query selects its best match.
    private static func initialSelection(query: String, filter: Filter) -> Int {
        guard query.isEmpty else { return 0 }
        return filter.includes(.create) ? 0 : -1
    }

    private var showsPlaceholder: Bool {
        isRepository && query.isEmpty && filter.includes(.create)
    }

    private func actionTitle(for selected: Suggestion?) -> String {
        switch selected?.kind {
        case .create, .placeholder: String(localized: "Create")
        case .open: String(localized: "Open")
        case .archived: String(localized: "Restore")
        default: String(localized: "Add")
        }
    }

    private func canAdd(_ selected: Suggestion?) -> Bool {
        switch selected?.kind {
        case nil: false
        case .create: !createNameInvalid && loadFailure == nil
        case .placeholder: isRepository && loadFailure == nil
        // Undo or the archive list may be bringing it back already.
        case .archived(let id): !model.restoringWorktrees.contains(id)
        default: true
        }
    }

    private func moveSelection(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        selection = min(max(selection + delta, 0), count - 1)
    }

    /// What typing would create, or nil when that branch already exists. A remote branch counts as
    /// existing, with or without the configured prefix: someone who types its name means that
    /// branch, not a new and unrelated one off the base. So does the branch of an archived
    /// worktree, even one deleted since: restoring recreates it, and a new branch of that name
    /// would stand in the way.
    private var createName: String? {
        // Until the branches are known, a name that exists would be offered as a new branch.
        guard isLoaded, let name = model.newBranchName(fromTyped: query), !allBranches.contains(name) else { return nil }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let taken = remoteOnlyNames.union(archivedWorktrees.compactMap(\.worktree.branch))
        return taken.contains(name) || taken.contains(typed) ? nil : name
    }

    /// The project's archived worktrees that can come back. One still on its way in has a folder
    /// to delete first.
    private var archivedWorktrees: [ArchivedWorktree] {
        let current = model.workspace.project(id: project.id) ?? project
        return current.archivedWorktrees.filter { !model.archivingWorktrees.contains($0.id) }
    }

    /// `origin/feature` is offered as the local branch `feature`.
    private static func localName(ofRemoteBranch branch: String) -> String? {
        branch.firstIndex(of: "/").map { String(branch[branch.index(after: $0)...]) }
    }

    private var suggestions: [Suggestion] {
        let current = model.workspace.project(id: project.id) ?? project
        // What can be added comes before what is already in the sidebar, which is only listed so
        // typing its name jumps there instead of offering to create a duplicate.
        var candidates: [Suggestion] = []
        if filter.includes(.worktree) {
            candidates += worktrees.map { entry in
                Suggestion(
                    kind: .worktree(entry.path),
                    title: entry.branch ?? entry.path.lastPathComponent,
                    detail: String(localized: "Worktree on disk"),
                    help: entry.path.abbreviatedPath
                )
            }
        }
        if filter.includes(.branch) {
            // In place of its branch, which adding afresh would give a worktree without the
            // archived one's sessions and saved changes. Listed whether or not the branch still
            // exists: restoring recreates it.
            let archived = archivedWorktrees
            let archivedBranches = Set(archived.compactMap(\.worktree.branch))
            candidates += archived.map { entry in
                Suggestion(
                    kind: .archived(entry.id),
                    title: entry.worktree.displayName,
                    detail: String(localized: "Archived"),
                    help: String(localized: "Restores the worktree at \(entry.worktree.path.abbreviatedPath) with its sessions")
                )
            }
            candidates += branches.filter { !archivedBranches.contains($0) }.map { Suggestion(kind: .branch, title: $0, detail: String(localized: "Branch")) }
            candidates += remoteBranches.map { branch in
                let name = Self.localName(ofRemoteBranch: branch) ?? branch
                return Suggestion(
                    kind: .remoteBranch,
                    title: branch,
                    detail: String(localized: "Remote"),
                    help: String(localized: "Creates \(name) tracking \(branch)")
                )
            }
        }
        if filter.includes(.open) {
            candidates += current.worktrees.map {
                Suggestion(kind: .open($0.id), title: $0.displayName, detail: String(localized: "In the sidebar"), help: $0.path.abbreviatedPath)
            }
        }

        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = FuzzyMatcher.rank(candidates, query: typed, limit: 50) { $0.title }.map { ranked in
            var row = ranked.item
            row.matches = ranked.match.positions
            return row
        }
        // Needs nothing from the branch list, so it is there before the list has loaded and Return
        // works the moment the sheet is up.
        if showsPlaceholder {
            rows.insert(Suggestion(
                kind: .placeholder,
                title: String(localized: "Start Without a Branch"),
                detail: String(localized: "from \(baseBranch)"),
                help: String(localized: "Creates a branch with a generated name from \(baseBranch). You choose the real name when you publish it.")
            ), at: 0)
        }
        guard filter.includes(.create), let name = createName else { return rows }

        let create = Suggestion(
            kind: .create,
            title: name,
            detail: String(localized: "from \(baseBranch)"),
            help: String(localized: "Creates \(name) from \(baseBranch) in \(model.worktreePath(for: current, branch: name).abbreviatedPath)")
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
        // Every call below would bring up the system's install dialog.
        guard model.isGitAvailable else {
            loadFailure = AppModel.gitMissingMessage
            return
        }
        isRepository = await model.git.isRepository(project.folderURL)
        guard isRepository else { return }
        remoteDefaultBranch = await model.git.remoteDefaultBranch(in: project.folderURL)
        do {
            try await loadBranches()
            worktrees = try await model.availableWorktrees(for: project)
            loadFailure = nil
        } catch {
            loadFailure = error.localizedDescription
        }
    }

    private func loadBranches() async throws {
        let checkedOut = try await model.checkedOutBranches(of: project)
        let local = try await model.git.localBranches(in: project.folderURL)
        let localNames = Set(local)
        let remote = try await model.git.remoteBranches(in: project.folderURL).filter { branch in
            Self.localName(ofRemoteBranch: branch).map { !localNames.contains($0) } ?? false
        }
        // The list re-ranks with the branches, so the row is followed by identity, not by index.
        let kept = selectedSuggestion?.id
        allBranches = localNames
        branches = local.filter { !checkedOut.contains($0) }
        remoteBranches = remote
        remoteOnlyNames = Set(remote.compactMap(Self.localName(ofRemoteBranch:)))
        if let kept, let index = suggestions.firstIndex(where: { $0.id == kept }) { selection = index }
    }

    /// Checked while typing, so a bad name shows up in the list instead of as a git error after Return.
    private func checkCreateName() async {
        guard let name = createName else {
            createNameInvalid = false
            return
        }
        // Debounced: one round of git calls per pause in typing, not per keystroke.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        // Picks up branches made in a terminal while the sheet is open, which turns the create row into a match.
        do {
            try await loadBranches()
            loadFailure = nil
        } catch {
            loadFailure = error.localizedDescription
        }
        let isValid = await model.git.isValidBranchName(name, in: project.folderURL)
        guard !Task.isCancelled else { return }
        createNameInvalid = !isValid
    }

    private func startAdd() {
        guard !isWorking, let suggestion = selectedSuggestion, canAdd(suggestion) else { return }
        // Set here, not in the task: a second Return in the same turn would otherwise start a
        // second task and replace `addTask`, and Cancel would then cancel the wrong one.
        isWorking = true
        addTask = Task { await add(suggestion) }
    }

    private func add(_ suggestion: Suggestion, releasingLeftover: Bool = false) async {
        if case .archived(let id) = suggestion.kind { return await restore(id, name: suggestion.title) }
        workingLabel = switch suggestion.kind {
        case .create, .placeholder, .branch, .remoteBranch: String(localized: "Creating Worktree…")
        case .worktree, .open: String(localized: "Adding Worktree…")
        case .archived: String(localized: "Restoring Worktree…")
        }
        defer { isWorking = false }
        do {
            var creation: AppModel.WorktreeCreation?
            switch suggestion.kind {
            case .create:
                creation = try await model.createWorktree(in: project, branch: suggestion.title, createBranch: true)
            case .placeholder:
                // No deadline, unlike New Worktree: the sheet has a spinner and Cancel, and tells
                // the user when the base could not be fetched.
                creation = try await model.createPlaceholderWorktree(in: project)
            case .branch:
                creation = try await model.createWorktree(in: project, branch: suggestion.title, createBranch: false, releasingLeftover: releasingLeftover)
            case .remoteBranch:
                creation = try await model.createWorktree(in: project, tracking: suggestion.title)
            case .worktree(let path):
                guard let entry = worktrees.first(where: { $0.path == path }) else { return }
                model.addExistingWorktrees([entry], to: project.id)
            case .open(let id):
                model.select(worktree: id)
            case .archived:
                // Restored by `restore(_:name:)`, which Cancel does not stop.
                return
            }
            if let fetchFailure = creation?.baseFetchFailure {
                // The worktree exists and is selected behind the sheet; this only says what it is based on.
                note = String(localized: "The worktree was created, but its starting point couldn't be fetched first, so it starts from what the last fetch brought.\n\n\(fetchFailure)")
            } else {
                dismiss()
            }
        } catch let error as AppModel.LeftoverWorktreeError {
            leftover = (error, suggestion)
        } catch is CancellationError {
            // Cancel was pressed, or the project went away meanwhile. Nothing to report either way.
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Unlike creating a worktree, Cancel does not stop this, so a worktree is never left half
    /// restored. If the sheet is gone by the time it finishes, the result is shown as an alert.
    private func restore(_ id: Worktree.ID, name: String) async {
        workingLabel = String(localized: "Restoring Worktree…")
        defer { isWorking = false }
        let model = model
        // A task of its own, so cancelling `addTask` does not reach it.
        let outcome = await Task { try await model.restoreArchivedWorktree(id) }.result
        // Cancel and the sheet going away both cancel `addTask`.
        let isClosed = Task.isCancelled
        switch outcome {
        case .success(let kept):
            if isClosed {
                if let kept { model.problem = kept }
            } else if let kept {
                // The worktree is back and selected behind the sheet; this says where its
                // changes are.
                note = kept
            } else {
                dismiss()
            }
        case .failure(is CancellationError):
            // The project went away meanwhile. Nothing to report.
            break
        case .failure(let error):
            if isClosed {
                model.problem = String(localized: "The worktree \(name) couldn't be restored. \(error.localizedDescription)")
            } else {
                failure = error.localizedDescription
            }
        }
    }
}

// MARK: - Model

extension WorktreeSheet {
    enum Filter: String, CaseIterable, Identifiable {
        case all, branches, worktrees, sidebar

        var id: Self { self }

        var title: String {
            switch self {
            case .all: String(localized: "Everything")
            case .branches: String(localized: "Branches")
            case .worktrees: String(localized: "Worktrees on Disk")
            case .sidebar: String(localized: "In the Sidebar")
            }
        }

        var noun: String {
            switch self {
            case .all: String(localized: "results")
            case .branches: String(localized: "branches")
            case .worktrees: String(localized: "worktrees")
            case .sidebar: String(localized: "sidebar items")
            }
        }

        var symbol: String {
            switch self {
            case .all: "square.grid.2x2"
            case .branches: "arrow.triangle.branch"
            case .worktrees: "folder"
            case .sidebar: "sidebar.left"
            }
        }

        var prompt: String {
            switch self {
            case .all: String(localized: "Search branches or name a new one")
            case .branches: String(localized: "Search branches or name a new one")
            case .worktrees: String(localized: "Search worktrees on disk")
            case .sidebar: String(localized: "Search the sidebar")
            }
        }

        var emptyMessage: String {
            switch self {
            case .all, .branches: String(localized: "Type a name to create a new branch.")
            case .worktrees: String(localized: "This repository has no other worktrees.")
            case .sidebar: String(localized: "Nothing from this project is in the sidebar.")
            }
        }

        /// Creating is offered wherever branches are, since that is what it makes.
        func includes(_ kind: Suggestion.Category) -> Bool {
            switch (self, kind) {
            case (.all, _): true
            case (.branches, .branch), (.branches, .create): true
            case (.worktrees, .worktree): true
            case (.sidebar, .open): true
            default: false
            }
        }
    }

    struct Suggestion: Identifiable, Equatable {
        enum Kind: Equatable {
            case create
            /// A branch with a generated name, to be named for real when it is published.
            case placeholder
            case branch
            /// Only on a remote so far; the title is `origin/name`.
            case remoteBranch
            case worktree(URL)
            case open(Worktree.ID)
            /// An archived worktree of this project, which comes back with its sessions.
            case archived(Worktree.ID)
        }

        enum Category { case create, branch, worktree, open }

        var kind: Kind
        var title: String
        var detail: String
        /// Shown on hover; usually the full path, which is too long for the row.
        var help: String? = nil
        var matches: [Int] = []

        var id: String {
            switch kind {
            case .create: "create"
            case .placeholder: "placeholder"
            case .branch: "branch:\(title)"
            case .remoteBranch: "remote:\(title)"
            case .worktree(let path): "worktree:\(path.path)"
            case .open(let id): "open:\(id)"
            case .archived(let id): "archived:\(id)"
            }
        }

        var symbol: String {
            switch kind {
            case .create: "plus.circle"
            case .placeholder: "plus.square.dashed"
            case .branch: "arrow.triangle.branch"
            case .remoteBranch: "cloud"
            case .worktree: "folder"
            case .open: "arrow.forward.circle"
            case .archived: "archivebox"
            }
        }
    }
}

// MARK: - Rows

private struct SuggestionRow: View {
    let suggestion: WorktreeSheet.Suggestion
    let isSelected: Bool
    let isInvalid: Bool

    var body: some View {
        SearchResultRow(
            symbol: suggestion.symbol,
            title: title,
            detail: isInvalid ? String(localized: "Not a valid branch name") : suggestion.detail,
            detailIsWarning: isInvalid,
            isSelected: isSelected
        )
    }

    private var title: Text {
        if suggestion.kind == .create {
            return Text("Create Branch “\(suggestion.title)”")
        }
        if suggestion.kind == .placeholder {
            return Text(suggestion.title)
        }
        return .highlighting(suggestion.title, matches: suggestion.matches)
    }
}

#if DEBUG
extension WorktreeSheet {
    fileprivate init(
        previewing project: Project,
        query: String = "",
        filter: Filter = .all,
        createNameInvalid: Bool = false,
        branches: [String] = [],
        remoteBranches: [String] = [],
        worktrees: [GitWorktreeEntry] = [],
        isLoaded: Bool = true,
        isRepository: Bool = true,
        failure: String? = nil,
        note: String? = nil
    ) {
        self.project = project
        asksGit = false
        _query = State(initialValue: query)
        _filter = State(initialValue: filter)
        _selection = State(initialValue: Self.initialSelection(query: query, filter: filter))
        _createNameInvalid = State(initialValue: createNameInvalid)
        _branches = State(initialValue: branches)
        _allBranches = State(initialValue: Set(branches))
        _remoteBranches = State(initialValue: remoteBranches)
        _remoteOnlyNames = State(initialValue: Set(remoteBranches.compactMap(Self.localName(ofRemoteBranch:))))
        _worktrees = State(initialValue: worktrees)
        _isLoaded = State(initialValue: isLoaded)
        _isRepository = State(initialValue: isRepository)
        _failure = State(initialValue: failure)
        _note = State(initialValue: note)
    }
}

private let previewBranches = ["develop", "release/2.0", "spike/metal-renderer"]
private let previewWorktrees = [
    GitWorktreeEntry(path: PreviewFixtures.root.appending(path: "orbit-hotfix"), branch: "hotfix/2.0.1", isMain: false),
]

#Preview("Empty") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, branches: previewBranches, worktrees: previewWorktrees)
        .environment(AppModel.preview())
}

#Preview("Typing") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "rel", branches: previewBranches, worktrees: previewWorktrees)
        .environment(AppModel.preview())
}

#Preview("Archived branch") {
    var workspace = PreviewFixtures.workspace
    workspace.archiveWorktree(id: PreviewFixtures.fixWorktreeID)
    return WorktreeSheet(previewing: PreviewFixtures.appProject, query: "fix", branches: previewBranches + [PreviewFixtures.fixWorktree.branch ?? ""])
        .environment(AppModel(preview: workspace, activities: PreviewFixtures.activities))
}

#Preview("Remote branch") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        query: "sync",
        branches: previewBranches,
        remoteBranches: ["origin/feat/sync-status", "origin/sync"]
    )
    .environment(AppModel.preview())
}

#Preview("Created without fetching") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        note: "The worktree was created, but its starting point couldn't be fetched first, so it starts from what the last fetch brought.\n\nCould not resolve host: github.com"
    )
    .environment(AppModel.preview())
}

#Preview("Filtered to branches") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, filter: .branches, branches: previewBranches, worktrees: previewWorktrees)
        .environment(AppModel.preview())
}

#Preview("Invalid name") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "my~branch", createNameInvalid: true, branches: previewBranches)
        .environment(AppModel.preview())
}

#Preview("No matches in filter") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "zzz", filter: .worktrees)
        .environment(AppModel.preview())
}

#Preview("Git failed") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        query: "feat/sync-status",
        branches: previewBranches,
        failure: "fatal: '/tmp/archipel-preview/orbit-worktrees/feat-sync-status' already exists"
    )
    .environment(AppModel.preview())
}

#Preview("Loading") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, isLoaded: false)
        .environment(AppModel.preview())
}

#Preview("Not a repository") {
    WorktreeSheet(previewing: PreviewFixtures.blogProject, isRepository: false)
        .environment(AppModel.preview())
}
#endif
