import AppKit
import ArchipelCore
import GitKit
import SwiftUI
import UISupport

/// Adds a worktree to a project from one search field: it finds existing branches, local and
/// remote, worktrees and open issues as you type, and offers to create a new branch from whatever
/// was typed. Picking an issue creates a branch named after it and starts an agent on it.
struct WorktreeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let project: Project

    @State private var query = ""
    @State private var filter = Filter.all
    /// See `initialSelection(query:filter:)`.
    @State private var selection = WorktreeSheet.initialSelection(query: "", filter: .all)
    /// Set when a click or an arrow key chose the row, not just the best match for the query.
    @State private var selectionIsPicked = false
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
    /// Nil until the project's origin has been read. Until then a typed `#42` can't be told apart
    /// from a branch name, so creating a branch from the text waits for it.
    @State private var issueTracker: IssueTracker?
    @State private var issues: [Issue] = []
    @State private var issuesLoaded = false
    /// Why issues couldn't be read. Only the Issues filter says so; Everything stays quiet, since
    /// many repositories simply have no tracker the app can ask.
    @State private var issueFailure: (any Error)?
    /// Bumped to ask the tracker again, see `retryIssues()`.
    @State private var issueAttempt = 0
    /// The typed issue with its text, which the list leaves out. Also how an issue that isn't
    /// among the open ones listed is found, such as an older or closed one.
    @State private var lookedUpIssue: Issue?
    @State private var issueLookupFailure: (id: Issue.ID, error: any Error)?
    @State private var addressRequest: AddressRequest?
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
                    } else {
                        // Room for two lines even when one would do, or the buttons would move with
                        // the selection. `reservesSpace` still moved them by a point.
                        outcome(of: selected)
                            .lineLimit(2)
                            .frame(height: 32, alignment: .top)
                            .accessibilityIdentifier("addWorktree.outcome")
                    }
                }
            } else {
                Section {
                    Label("\(project.name) isn't a git repository, so it can't have worktrees yet.", systemImage: "arrow.triangle.branch")
                } footer: {
                    if let failure {
                        SheetFailureLabel(failure)
                    } else {
                        Text("Creating one leaves your files as they are. Commit them in Changes, and each worktree starts with a copy.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheetTitle("Add Worktree")
        .frame(width: SheetLayout.wideWidth)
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
                    if isRepository {
                        Button(actionTitle(for: selected)) { startAdd() }
                            .disabled(!canAdd(selected) || isWorking)
                    } else {
                        Button("Create Git Repository", action: createRepository)
                            .disabled(isWorking)
                            .accessibilityIdentifier("addWorktree.createRepository")
                    }
                }
            }
        }
        .sheetButtons()
        .sheet(item: $addressRequest) { RemoteAddressSheet(request: $0) }
        .task { if asksGit { await load() } }
        // Apart from `load`: issues come over the network and must never hold up the branches.
        .task(id: IssueRequest(id: nil, isReady: issueTracker != nil, attempt: issueAttempt)) { if asksGit { await loadIssues() } }
        .task(id: IssueRequest(id: pendingLookupID, isReady: issueTracker != nil, attempt: issueAttempt)) {
            if asksGit { await lookUpTypedIssue() }
        }
        // The user may have just signed in or installed gh in a terminal.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if issueFailure != nil || issueLookupFailure != nil { issueAttempt += 1 }
        }
        .onDisappear { addTask?.cancel() }
        .confirmationDialog(
            leftover.map { Text("Release “\($0.error.branch)”?") } ?? Text("Release the branch?"),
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
            recognizedSymbol: typedIssueID != nil && filter.includes(.issue) ? Suggestion.issueSymbol : nil,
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
            selectionIsPicked = false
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
        .accessibilityIdentifier("addWorktree.filter")
        .onChange(of: filter) {
            selection = Self.initialSelection(query: query, filter: filter)
            selectionIsPicked = false
            queryFocused = true
        }
    }

    // MARK: Results

    private func results(rows: [Suggestion]) -> some View {
        let card = typedIssueID.flatMap(knownIssue).map { Self.issueSuggestion($0).id }
        return SheetSearchList(
            items: rows,
            selectedID: rows.indices.contains(selection) ? rows[selection].id : nil,
            headings: isBrowsing ? Self.headings(of: rows) : [:],
            expandedID: card,
            onSelect: { row in
                selection = rows.firstIndex { $0.id == row.id } ?? selection
                selectionIsPicked = true
            },
            onConfirm: { row in
                selection = rows.firstIndex { $0.id == row.id } ?? selection
                selectionIsPicked = true
                startAdd()
            }
        ) { row, isSelected in
            resultRow(row, isSelected: isSelected, isCard: row.id == card)
                .accessibilityIdentifier(Self.accessibilityIdentifier(for: row))
                .help(row.help ?? "")
        } empty: {
            emptyState
        }
        // A click while the worktree is being created would select a different row.
        .allowsHitTesting(!isWorking)
        .motion(Motion.crossfade, value: card)
    }

    @ViewBuilder
    private func resultRow(_ row: Suggestion, isSelected: Bool, isCard: Bool) -> some View {
        if isCard, case .issue(let issue) = row.kind {
            IssueCard(issue: issue, isSelected: isSelected)
                .motionTransition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)), reduced: .fadeIn)
        } else {
            SuggestionRow(
                suggestion: row,
                detail: detail(of: row),
                isSelected: isSelected,
                isInvalid: row.kind == .create && createNameInvalid
            )
        }
    }

    /// Whether the list shows everything there is, grouped by kind, rather than ranked matches.
    private var isBrowsing: Bool {
        filter == .all && query.allSatisfy(\.isWhitespace)
    }

    private static func headings(of rows: [Suggestion]) -> [Suggestion.ID: String] {
        var headings: [Suggestion.ID: String] = [:]
        var last: String?
        for row in rows {
            if let heading = row.heading, heading != last { headings[row.id] = heading }
            last = row.heading
        }
        return headings
    }

    /// The kind of result, when the list mixes kinds. Under a heading or a filter that would only
    /// repeat it, so issues show their last update there instead.
    private func detail(of row: Suggestion) -> String {
        switch row.kind {
        case .create, .placeholder: row.detail
        case .issue(let issue) where isBrowsing || filter == .issues:
            issue.updatedAt?.formatted(.relative(presentation: .named)) ?? ""
        // The Branches filter mixes local and remote ones.
        default: isBrowsing || !(filter == .all || filter == .branches) ? "" : row.detail
        }
    }

    /// The footer: what Return does with the selected row.
    private func outcome(of selected: Suggestion?) -> Text {
        func name(_ text: String) -> Text { Text(text).foregroundStyle(.primary) }
        switch selected?.kind {
        // The list already shows a spinner or the error.
        case nil where typedIssueID != nil || filter == .issues && issueFailure != nil:
            return Text(verbatim: "")
        case nil where filter == .issues:
            return Text("Choose an issue to start an agent on it, or paste a link to one.")
        case nil:
            return Text("Find a branch, worktree or issue, or type a name for a new branch.")
        case .placeholder:
            return Text("Starts from \(baseBranch) right away. You name the branch when you publish it.")
        case .create where createNameInvalid:
            return Text("Git doesn't allow this branch name.")
        case .create:
            return Text("Creates \(name(selected?.title ?? "")) from \(baseBranch) in a new worktree.")
        case .branch:
            return Text("Checks out \(name(selected?.title ?? "")) in a new worktree.")
        case .remoteBranch:
            let remote = selected?.title ?? ""
            return Text("Creates \(name(Self.localName(ofRemoteBranch: remote) ?? remote)), tracking \(name(remote)), in a new worktree.")
        case .worktree(let path):
            return Text("Adds the worktree in \(name(path.abbreviatedPath)) to the sidebar.")
        case .open:
            return Text("Already in the sidebar. Press Return to go to it.")
        case .archived:
            return Text("Restores \(name(selected?.title ?? "")) from the archive with its sessions.")
        case .issue(let issue):
            let branch = name(issueBranch(issue, taken: takenIssueBranchNames))
            guard let agent = model.promptAgent(on: project.folderURL.machineID) else {
                return Text("Creates \(branch) from \(baseBranch) in a new worktree.")
            }
            return Text("Creates \(branch) from \(baseBranch) and starts \(name(agent.displayName)) on the issue.")
        }
    }

    private static func accessibilityIdentifier(for row: Suggestion) -> String {
        switch row.kind {
        case .placeholder: "addWorktree.startWithoutBranch"
        case .issue: "addWorktree.issue"
        default: ""
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if typedIssueID != nil, filter.includes(.issue) {
            // The list is empty only while the typed issue is being looked up, or when it can't be.
            if let failure = issueLookupFailure, failure.id == typedIssueID {
                lookupFailed(failure.error)
            } else {
                OrbitIndicator().controlSize(.small)
            }
        } else if filter == .issues {
            if let issueFailure {
                issuesUnavailable(issueFailure)
            } else if !issuesLoaded {
                OrbitIndicator().controlSize(.small)
            } else if query.isEmpty {
                Text(issueTracker.map { String(localized: "This repository has no open issues on \($0.source.platformName).") } ?? filter.emptyMessage)
            } else {
                Text("No issues match “\(query)”.")
            }
        } else if !isLoaded {
            OrbitIndicator().controlSize(.small)
        } else {
            Text(query.isEmpty ? filter.emptyMessage : String(localized: "No \(filter.noun) match “\(query)”."))
        }
    }

    @ViewBuilder
    private func lookupFailed(_ error: any Error) -> some View {
        // Mostly a number that doesn't exist. One sentence is enough for that.
        if model.readsIssues, case .failed(let message) = error as? IssueSourceError {
            Text(message)
        } else {
            issuesUnavailable(error)
        }
    }

    private func issuesUnavailable(_ error: any Error) -> SheetSearchUnavailable {
        let platform = issueTracker?.source.platformName ?? ""
        let message = error.localizedDescription
        let retry = (title: String(localized: "Try Again"), perform: retryIssues)
        guard model.readsIssues else {
            return SheetSearchUnavailable(
                title: String(localized: "Issues Are Turned Off"), symbol: Suggestion.issueSymbol, message: message,
                action: (String(localized: "Turn On"), {
                    model.settings.showsPullRequests = true
                    retryIssues()
                })
            )
        }
        return switch error as? IssueSourceError {
        case .signedOut:
            SheetSearchUnavailable(
                title: String(localized: "Not Signed In to \(platform)"), symbol: "person.crop.circle.badge.questionmark",
                message: message, action: retry
            )
        case .toolMissing:
            SheetSearchUnavailable(
                title: String(localized: "Command Line Tool Missing"), symbol: "terminal", message: message, action: retry
            )
        // Asking again would get the same answer.
        case .unsupportedRepository:
            SheetSearchUnavailable(title: String(localized: "No Issues Here"), symbol: Suggestion.issueSymbol, message: message)
        case .addressNotApproved(let approval):
            SheetSearchUnavailable(
                title: String(localized: "Address Not Approved Yet"), symbol: "arrow.up.arrow.down", message: message,
                action: (String(localized: "Review Address…"), { review(approval) })
            )
        case .failed, nil:
            SheetSearchUnavailable(
                title: String(localized: "Issues Couldn't Be Loaded"), symbol: "exclamationmark.triangle", message: message, action: retry
            )
        }
    }

    private func review(_ approval: GitRelayApproval) {
        Task {
            if await model.askAboutAddress(approval, show: { addressRequest = $0 }) { retryIssues() }
        }
    }

    private func retryIssues() {
        issueFailure = nil
        issueLookupFailure = nil
        issuesLoaded = false
        issueAttempt += 1
        queryFocused = true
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
        case .create, .placeholder, .issue: String(localized: "Create")
        case .open: String(localized: "Open")
        case .archived: String(localized: "Restore")
        case nil where filter == .issues || typedIssueID != nil: String(localized: "Create")
        default: String(localized: "Add")
        }
    }

    private func canAdd(_ selected: Suggestion?) -> Bool {
        switch selected?.kind {
        case nil: false
        case .create: !createNameInvalid && loadFailure == nil
        // Like the placeholder, an issue's branch name is worked out when it is created, so the
        // typed name's check has nothing to say about it, but a branch list that couldn't be read does.
        case .placeholder, .issue: isRepository && loadFailure == nil
        // Undo or the archive list may be bringing it back already.
        case .archived(let id): !model.restoringWorktrees.contains(id)
        default: true
        }
    }

    private func moveSelection(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        selection = min(max(selection + delta, 0), count - 1)
        selectionIsPicked = true
    }

    /// For changes that can insert rows above the selection, like the Create Branch row showing up
    /// once loading is done. A picked row stays selected. Otherwise the selection stays on the
    /// first row, so Return still takes the best match.
    private func keepingPickedRow(_ change: () -> Void) {
        let kept = selectionIsPicked ? selectedSuggestion?.id : nil
        change()
        if let kept, let index = suggestions.firstIndex(where: { $0.id == kept }) { selection = index }
    }

    /// What typing would create, or nil when that branch already exists. A remote branch counts as
    /// existing, with or without the configured prefix: someone who types its name means that
    /// branch, not a new and unrelated one off the base. So does the branch of an archived
    /// worktree, even one deleted since: restoring recreates it, and a new branch of that name
    /// would stand in the way.
    private var createName: String? {
        // Until the branches are known, a name that exists would be offered as a new branch. Until
        // the tracker is known, `#42` would be.
        guard isLoaded, issueTracker != nil, typedIssueID == nil,
              let name = model.newBranchName(fromTyped: query), !allBranches.contains(name)
        else { return nil }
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

    /// The issue the field names by `#42` or a link, whether or not it has been loaded yet.
    private var typedIssueID: Issue.ID? {
        issueTracker?.issueID(fromTyped: query, among: issues)
    }

    private func knownIssue(_ id: Issue.ID) -> Issue? {
        lookedUpIssue.flatMap { $0.id == id ? $0 : nil } ?? issues.first { $0.id == id }
    }

    /// The typed issue while it or its text still has to be looked up. Changes with every keystroke that
    /// names another issue, which restarts the debounced lookup.
    private var pendingLookupID: Issue.ID? {
        guard filter.includes(.issue), let id = typedIssueID, knownIssue(id)?.body == nil else { return nil }
        return id
    }

    /// How many issues show while the field is empty: enough to spot what was being talked about,
    /// few enough not to bury the branches below them.
    private static let recentIssueLimit = 5

    /// `origin/feature` is offered as the local branch `feature`.
    private static func localName(ofRemoteBranch branch: String) -> String? {
        branch.firstIndex(of: "/").map { String(branch[branch.index(after: $0)...]) }
    }

    private var suggestions: [Suggestion] {
        let current = model.workspace.project(id: project.id) ?? project
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedIssueID = self.typedIssueID
        // What can be added comes before what is already in the sidebar, which is only listed so
        // typing its name jumps there instead of offering to create a duplicate.
        var candidates: [Suggestion] = []
        // First while the field is empty, or a long list of branches would hide them. With a query
        // the order only breaks ties, and then the branch is more likely what was meant.
        if isBrowsing {
            candidates += issues.prefix(Self.recentIssueLimit).map(Self.issueSuggestion)
        }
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
        }
        // Between local and remote branches: the issues worth starting on usually aren't pushed yet.
        if filter.includes(.issue), typedIssueID == nil, !isBrowsing {
            candidates += issues.map(Self.issueSuggestion)
        }
        if filter.includes(.branch) {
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

        let ranked = FuzzyMatcher.rank(candidates, query: typed, limit: 50) { $0.title }
        // Built once, not per row.
        let hasIssueRow = typedIssueID != nil || ranked.contains { if case .issue = $0.item.kind { true } else { false } }
        let taken = hasIssueRow ? takenIssueBranchNames : []
        var rows = ranked.map { ranked in
            var row = ranked.item
            row.matches = ranked.match.positions
            // Only for the rows that made it, since each one has its branch name worked out.
            if case .issue(let issue) = row.kind { row.help = issueHelp(issue, taken: taken) }
            return row
        }
        if let typedIssueID {
            // `#42` or a link means that issue, so no branch is offered for the text itself. Until
            // the issue is known nothing else is either, so Return can't add something not meant.
            guard filter.includes(.issue), let issue = knownIssue(typedIssueID) else { return [] }
            var row = Self.issueSuggestion(issue)
            row.help = issueHelp(issue, taken: taken)
            return [row] + rows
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

    private static func issueSuggestion(_ issue: Issue) -> Suggestion {
        // One title for matching and showing, so `42` finds the issue and the highlight lines up.
        Suggestion(kind: .issue(issue), title: "\(issue.label) \(issue.title)", detail: String(localized: "Issue"))
    }

    /// Names an issue's branch can't have. Creating the worktree also checks folders on disk, so
    /// in rare cases the real branch gets a higher number than the footer shows.
    private var takenIssueBranchNames: Set<String> {
        allBranches.union(remoteOnlyNames).union(archivedWorktrees.compactMap(\.worktree.branch))
    }

    /// Numbered the way `AppModel.createWorktree(in:issue:...)` does it when the name is taken.
    private func issueBranch(_ issue: Issue, taken: Set<String>) -> String {
        let base = model.newBranchName(fromTyped: issue.branchName) ?? issue.branchName
        return GitClient.numberedBranchNames(base).first { !GitClient.branchNameConflicts($0, with: taken) } ?? base
    }

    private func issueHelp(_ issue: Issue, taken: Set<String>) -> String {
        let branch = issueBranch(issue, taken: taken)
        guard let agent = model.promptAgent(on: project.folderURL.machineID) else {
            return String(localized: "Creates \(branch) from \(baseBranch)")
        }
        return String(localized: "Creates \(branch) from \(baseBranch) and starts \(agent.displayName) on the issue")
    }

    // MARK: Git

    private func createRepository() {
        isWorking = true
        failure = nil
        Task {
            defer { isWorking = false }
            do {
                try await model.createRepository(in: project, window: window)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func load() async {
        defer { keepingPickedRow { isLoaded = true } }
        // Every call below would bring up the system's install dialog.
        guard model.isGitAvailable else {
            loadFailure = AppModel.gitMissingMessage
            issueFailure = IssueSourceError.failed(AppModel.gitMissingMessage)
            return
        }
        if model.readsIssues, let last = model.lastIssues[project.id] {
            issues = last
            issuesLoaded = true
        }
        // Without an answer, loading the branches below fails too and says why.
        isRepository = (try? await model.git.repositoryKind(of: project.folderURL)) != GitClient.RepositoryKind.none
        guard isRepository else { return }
        // Before the branches: with those listed but no row to create one yet, Return would take
        // the closest existing branch instead of the name that was typed.
        issueTracker = await model.issueTracker(for: project)
        remoteDefaultBranch = await model.git.remoteDefaultBranch(in: project.folderURL)
        do {
            try await loadBranches()
            let available = try await model.availableWorktrees(for: project)
            keepingPickedRow { worktrees = available }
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

    private func loadIssues() async {
        guard let tracker = issueTracker else { return }
        defer { issuesLoaded = true }
        do {
            let loaded = try await model.issues(for: project, from: tracker)
            // Followed by identity, like the branches. A typed query's best match stays selected
            // rather than giving way to an issue that now ranks above it, and a selection on an
            // empty list (index 0 of a query nothing matched yet) lands on the best match.
            let kept = selectedSuggestion?.id
            withAnimation(reduceMotion ? nil : Motion.disclosure) { issues = loaded }
            issueFailure = nil
            if let kept, let index = suggestions.firstIndex(where: { $0.id == kept }) { selection = index }
        } catch is CancellationError {
            // The sheet closed.
        } catch {
            issueFailure = error
        }
    }

    private func lookUpTypedIssue() async {
        guard let id = pendingLookupID, let tracker = issueTracker else { return }
        // A retry of the same issue shows progress again, not the last failure.
        issueLookupFailure = nil
        // Debounced: `#4` on the way to `#42` shouldn't ask the tracker. Turned off, the answer is
        // known at once and needs no wait.
        if model.readsIssues {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
        }
        do {
            let issue = try await model.issue(id, for: project, from: tracker)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : Motion.disclosure) { lookedUpIssue = issue }
        } catch is CancellationError {
            // Typing went on.
        } catch {
            guard !Task.isCancelled else { return }
            issueLookupFailure = (id, error)
        }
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
        case .issue: String(localized: "Reading Issue…")
        case .create, .placeholder, .branch, .remoteBranch: String(localized: "Creating Worktree…")
        case .worktree, .open: String(localized: "Adding Worktree…")
        case .archived: String(localized: "Restoring Worktree…")
        }
        defer { isWorking = false }
        do {
            var creation: AppModel.WorktreeCreation?
            var agentMissing = false
            switch suggestion.kind {
            case .create:
                creation = try await model.createWorktree(in: project, branch: suggestion.title, createBranch: true, window: window.id)
            case .placeholder:
                // No deadline, unlike New Worktree: the sheet has a spinner and Cancel, and tells
                // the user when the base could not be fetched.
                creation = try await model.createPlaceholderWorktree(in: project, window: window.id)
            case .branch:
                creation = try await model.createWorktree(in: project, branch: suggestion.title, createBranch: false, releasingLeftover: releasingLeftover, window: window.id)
            case .remoteBranch:
                creation = try await model.createWorktree(in: project, tracking: suggestion.title, window: window.id)
            case .worktree(let path):
                guard let entry = worktrees.first(where: { $0.path == path }) else { return }
                model.addExistingWorktrees([entry], to: project.id)
            case .open(let id):
                window.select(worktree: id)
            case .issue(let issue):
                guard let tracker = issueTracker else { return }
                let made = try await model.createWorktree(in: project, issue: issue, from: tracker, window: window.id) {
                    workingLabel = String(localized: "Creating Worktree…")
                }
                creation = made.creation
                agentMissing = made.agent == nil
            case .archived:
                // Restored by `restore(_:name:)`, which Cancel does not stop.
                return
            }
            // The worktree exists and is selected behind the sheet; these only say what it is based
            // on and what didn't start.
            var notes: [String] = []
            if let fetchFailure = creation?.baseFetchFailure {
                notes.append(String(localized: "The worktree was created, but its starting point couldn't be fetched first, so it starts from what the last fetch brought.\n\n\(fetchFailure)"))
            }
            if agentMissing {
                notes.append(String(localized: "No agent that can work on the issue is installed, so the worktree was created without one. Install one, then start it from the worktree."))
            }
            if notes.isEmpty {
                dismiss()
            } else {
                note = notes.joined(separator: "\n\n")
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
        let model = model, window = window.id
        // A task of its own, so cancelling `addTask` does not reach it.
        let outcome = await Task { try await model.restoreArchivedWorktree(id, in: window) }.result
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
    /// Task id for asking the tracker. Any change starts a new request.
    private struct IssueRequest: Equatable {
        /// Nil for the list of open issues.
        var id: Issue.ID?
        var isReady: Bool
        var attempt: Int
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all, branches, issues, worktrees, sidebar

        var id: Self { self }

        var title: String {
            switch self {
            case .all: String(localized: "Everything")
            case .branches: String(localized: "Branches")
            case .issues: String(localized: "Issues")
            case .worktrees: String(localized: "Worktrees on Disk")
            case .sidebar: String(localized: "In the Sidebar")
            }
        }

        var noun: String {
            switch self {
            case .all: String(localized: "results")
            case .branches: String(localized: "branches")
            case .issues: String(localized: "issues")
            case .worktrees: String(localized: "worktrees")
            case .sidebar: String(localized: "sidebar items")
            }
        }

        var symbol: String {
            switch self {
            case .all: "square.grid.2x2"
            case .branches: "arrow.triangle.branch"
            case .issues: Suggestion.issueSymbol
            case .worktrees: "folder"
            case .sidebar: "sidebar.left"
            }
        }

        var prompt: String {
            switch self {
            case .all: String(localized: "Search branches and issues, or name a new branch")
            case .branches: String(localized: "Search branches or name a new one")
            case .issues: String(localized: "Search issues by number or title")
            case .worktrees: String(localized: "Search worktrees on disk")
            case .sidebar: String(localized: "Search the sidebar")
            }
        }

        var emptyMessage: String {
            switch self {
            case .all, .branches: String(localized: "Type a name to create a new branch.")
            case .issues: String(localized: "This repository has no open issues.")
            case .worktrees: String(localized: "This repository has no other worktrees.")
            case .sidebar: String(localized: "Nothing from this project is in the sidebar.")
            }
        }

        /// Creating is offered wherever branches are, since that is what it makes.
        func includes(_ kind: Suggestion.Category) -> Bool {
            switch (self, kind) {
            case (.all, _): true
            case (.branches, .branch), (.branches, .create): true
            case (.issues, .issue): true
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
            /// Creates a branch named after the issue and starts an agent on it.
            case issue(Issue)
            /// An archived worktree of this project, which comes back with its sessions.
            case archived(Worktree.ID)
        }

        enum Category { case create, branch, issue, worktree, open }

        static let issueSymbol = "smallcircle.filled.circle"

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
            case .issue(let issue): "issue:\(issue.id)"
            case .archived(let id): "archived:\(id)"
            }
        }

        /// What the row is listed under while browsing; nil for the row that starts something new.
        var heading: String? {
            switch kind {
            case .create, .placeholder: nil
            case .issue: String(localized: "Recent Issues")
            case .worktree: String(localized: "Worktrees on Disk")
            case .archived: String(localized: "Archived")
            case .branch: String(localized: "Branches")
            case .remoteBranch: String(localized: "Remote Branches")
            case .open: String(localized: "In the Sidebar")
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
            case .issue: Self.issueSymbol
            case .archived: "archivebox"
            }
        }
    }
}

// MARK: - Rows

private struct SuggestionRow: View {
    let suggestion: WorktreeSheet.Suggestion
    let detail: String
    let isSelected: Bool
    let isInvalid: Bool

    var body: some View {
        SearchResultRow(
            symbol: suggestion.symbol,
            title: title,
            detail: isInvalid ? String(localized: "Not a valid branch name") : detail,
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
        if case .issue(let issue) = suggestion.kind {
            return .highlighting(suggestion.title, matches: suggestion.matches, isSelected: isSelected, dimmedPrefix: issue.label.count)
        }
        return .highlighting(suggestion.title, matches: suggestion.matches, isSelected: isSelected)
    }
}

/// The issue for a typed number or pasted link. Shows the start of its text, so you can check it's
/// the right one before an agent starts on it.
private struct IssueCard: View {
    let issue: Issue
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: WorktreeSheet.Suggestion.issueSymbol)
                .frame(width: 18)
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                subtitle
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if issue.body != nil {
                    excerpt
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                        .motionTransition(.opacity, reduced: .fadeIn)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
        .searchRowSelection(isSelected)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: Text {
        guard let updatedAt = issue.updatedAt else { return Text(issue.label) }
        return Text("\(issue.label) · Updated \(updatedAt, format: .relative(presentation: .named))")
    }

    @ViewBuilder
    private var excerpt: some View {
        if let text = issue.excerpt {
            Text(text).lineLimit(2)
        } else {
            Text("No description")
        }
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
        issues: [Issue] = [],
        issueFailure: IssueSourceError? = nil,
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
        // A real source, which runs nothing until asked, and previews never ask.
        let origin = "https://github.com/orbit-labs/orbit.git"
        _issueTracker = State(initialValue: IssueTracker(source: IssueSources.source(forOrigin: origin, searchPATH: { "" }), origin: origin))
        _issues = State(initialValue: issues)
        _issuesLoaded = State(initialValue: true)
        _issueFailure = State(initialValue: issueFailure)
        _failure = State(initialValue: failure)
        _note = State(initialValue: note)
    }
}

private let previewBranches = ["develop", "release/2.0", "spike/metal-renderer"]
private let previewWorktrees = [
    GitWorktreeEntry(path: PreviewFixtures.root.appending(path: "orbit-hotfix"), branch: "hotfix/2.0.1", isMain: false),
]
private let previewIssues = [
    (42, "Fix login crash on wake from sleep", 2, "## Steps\n\nClose the lid while signed in, wait a minute, then open it. Orbit crashes in `SessionStore.refresh()` before the window is back.\n\nOnly happens when the token expired while the Mac was **asleep**."),
    (57, "Sync status stays stale after a rebase", 26, nil),
    (61, "Metal renderer drops frames in split view", 75, nil),
    (38, "Release notes link opens the wrong page", 400, nil),
].map { (number: Int, title: String, hours: Double, body: String?) in
    Issue(
        id: String(number), label: "#\(number)", title: title,
        url: URL(string: "https://github.com/orbit-labs/orbit/issues/\(number)")!,
        updatedAt: Date(timeIntervalSinceNow: -hours * 3600), body: body
    )
}

#Preview("Issues") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        branches: previewBranches,
        remoteBranches: ["origin/feat/sync-status"],
        worktrees: previewWorktrees,
        issues: previewIssues
    )
    .previewEnvironment(AppModel.preview())
}

#Preview("Issues filter") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "crash", filter: .issues, branches: previewBranches, issues: previewIssues)
        .previewEnvironment(AppModel.preview())
}

#Preview("Issues filter, signed out") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        filter: .issues,
        branches: previewBranches,
        issueFailure: .signedOut(help: "Sign in to GitHub to see issues by running “gh auth login” in Terminal.")
    )
    .previewEnvironment(AppModel.preview())
}

#Preview("Issues filter, address not approved") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        filter: .issues,
        branches: previewBranches,
        issueFailure: .addressNotApproved(.preview("git@github.com:alex/orbit.git"))
    )
    .previewEnvironment(AppModel.preview())
}

#Preview("Issue typed") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "#42", branches: previewBranches, issues: previewIssues)
        .previewEnvironment(AppModel.preview())
}

#Preview("Empty") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, branches: previewBranches, worktrees: previewWorktrees)
        .previewEnvironment(AppModel.preview())
}

#Preview("Typing") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "rel", branches: previewBranches, worktrees: previewWorktrees)
        .previewEnvironment(AppModel.preview())
}

#Preview("Archived branch") {
    var workspace = PreviewFixtures.workspace
    workspace.archiveWorktree(id: PreviewFixtures.fixWorktreeID)
    return WorktreeSheet(previewing: PreviewFixtures.appProject, query: "fix", branches: previewBranches + [PreviewFixtures.fixWorktree.branch ?? ""])
        .previewEnvironment(AppModel(preview: workspace, activities: PreviewFixtures.activities))
}

#Preview("Remote branch") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        query: "sync",
        branches: previewBranches,
        remoteBranches: ["origin/feat/sync-status", "origin/sync"]
    )
    .previewEnvironment(AppModel.preview())
}

#Preview("Created without fetching") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        note: "The worktree was created, but its starting point couldn't be fetched first, so it starts from what the last fetch brought.\n\nCould not resolve host: github.com"
    )
    .previewEnvironment(AppModel.preview())
}

#Preview("Filtered to branches") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, filter: .branches, branches: previewBranches, worktrees: previewWorktrees)
        .previewEnvironment(AppModel.preview())
}

#Preview("Invalid name") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "my~branch", createNameInvalid: true, branches: previewBranches)
        .previewEnvironment(AppModel.preview())
}

#Preview("No matches in filter") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, query: "zzz", filter: .worktrees)
        .previewEnvironment(AppModel.preview())
}

#Preview("Git failed") {
    WorktreeSheet(
        previewing: PreviewFixtures.appProject,
        query: "feat/sync-status",
        branches: previewBranches,
        failure: "fatal: '/tmp/archipel-preview/orbit-worktrees/feat-sync-status' already exists"
    )
    .previewEnvironment(AppModel.preview())
}

#Preview("Loading") {
    WorktreeSheet(previewing: PreviewFixtures.appProject, isLoaded: false)
        .previewEnvironment(AppModel.preview())
}

#Preview("Not a repository") {
    WorktreeSheet(previewing: PreviewFixtures.blogProject, isRepository: false)
        .previewEnvironment(AppModel.preview())
}
#endif
