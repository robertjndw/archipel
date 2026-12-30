import AppKit
import GitKit
import SwiftUI
import UISupport

/// The worktree's pull request: its checks, its conflicts with the base, the unresolved review
/// comments and a button that sends them to an agent. Passed checks are hidden behind the status line.
struct PullRequestTab: View {
    let pullRequest: GitPullRequest
    /// The worktree's folder, which review comment paths are relative to.
    let root: URL
    let actions: InspectorActions
    let pullRequestActions: PullRequestActions?
    /// Why the pull request may no longer be as shown, see `GitWorktreeState.pullRequestProblem`.
    let problem: CodeHostProblem?
    /// Looks the pull request up again if the last answer is at least this old.
    let refreshPullRequest: (Duration) async -> Void
    @State private var threads: ReviewThreadsModel
    @State private var conflicts: ConflictsModel
    @State private var showsSettled = false
    /// Threads showing their checkmark before they are removed.
    @State private var resolving: Set<String> = []
    /// Threads showing their replies.
    @State private var expandedThreads: Set<String> = []
    @State private var shownRows = ShownRows()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        pullRequest: GitPullRequest, root: URL, source: ReviewThreadSource, conflicts: ConflictSource,
        actions: InspectorActions, pullRequestActions: PullRequestActions?, problem: CodeHostProblem? = nil,
        refreshPullRequest: @escaping (Duration) async -> Void = { _ in }
    ) {
        self.pullRequest = pullRequest
        self.root = root
        self.actions = actions
        self.pullRequestActions = pullRequestActions
        self.problem = problem
        self.refreshPullRequest = refreshPullRequest
        // Only the first value is kept by @State, so the tab doesn't refetch whenever its parent redraws.
        _threads = State(initialValue: ReviewThreadsModel(source: source, showing: pullRequest))
        _conflicts = State(initialValue: ConflictsModel(source: conflicts))
    }

    private var sendMenu: PullRequestSendMenu? {
        PullRequestSendMenu(pullRequest: pullRequest, actions: pullRequestActions)
    }

    private var isSending: Bool { pullRequestActions?.isSendingFeedback ?? false }

    /// Where a failing check can be sent. Nil while checks can't be sent, which leaves their send
    /// buttons out and lets the bottom button fall back to the review comments.
    private var checkSendMenu: PullRequestSendMenu? {
        pullRequestActions?.sendsChecks == false ? nil : sendMenu
    }

    private var bottomBarTransition: AnyTransition {
        reduceMotion ? .crossfade : .opacity.combined(with: .move(edge: .bottom))
    }

    /// A new head commit means new checks and possibly outdated threads, so it refetches at once
    /// rather than at the next tick.
    private var refreshKey: String { "\(pullRequest.number) \(pullRequest.headCommit ?? "")" }

    /// A push to the head or a new base can change which files conflict, so either lists them
    /// again at once.
    private var conflictKey: String { "\(refreshKey) \(pullRequest.baseBranch ?? "")" }

    /// False while the host's Resolve Conflicts feature is off, which leaves the bottom button to
    /// the checks and comments; the conflicts still show.
    private var resolvesConflicts: Bool {
        pullRequestActions?.resolveConflicts != nil && pullRequest.hasConflicts
    }

    var body: some View {
        let overview = PullRequestOverview(pullRequest)
        let listed = threads.threads ?? []
        let step = PullRequestNextStep(
            hasConflicts: resolvesConflicts, failedChecks: checkSendMenu == nil ? 0 : overview.failed, comments: listed.count
        )
        let bottomBar = PullRequestBottomBar(
            state: pullRequest.state, step: step, menu: sendMenu, canArchive: pullRequestActions?.archive != nil,
            canRemove: pullRequestActions?.remove != nil
        )
        let rowIDs = listedRows(overview)
        // The previous rows are still in `shownRows` while this body runs.
        let rowMotion = !reduceMotion && ChangeListMotion.animates(from: shownRows.ids, to: rowIDs, maxChanged: Self.maxAnimatedRows)
            ? Motion.disclosure : nil
        VStack(spacing: 0) {
            InspectorHeader(refresh: refresh) {
                PullRequestReference(pullRequest: pullRequest)
            } accessory: {
                Button("Open on \(pullRequest.host.displayName)", systemImage: "safari") { open(pullRequest.url) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Open on \(pullRequest.host.displayName)")
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(pullRequest.title)
                    .font(.headline)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                PullRequestStatusLine(overview: overview, showsSettled: $showsSettled)
                    // Switching to another pull request must not play the ring's animation.
                    .id(pullRequest.number)
                if let problem {
                    LoadErrorLine(message: String(localized: "This may be out of date. \(problem.localizedDescription)"), lineLimit: 4) {
                        Task { await refreshPullRequest(.zero) }
                    }
                    .accessibilityIdentifier("pullRequest.problem")
                    .motionTransition(.disclosure, reduced: .fadeIn)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 6)
            List {
                checksSection(overview)
                conflictsSection()
                threadsSection(overview: overview, step: step)
            }
            .listStyle(.sidebar)
            .compactRows()
            .scrollEdgeFade()
            .animation(rowMotion, value: threads.threads?.map(\.id))
            .animation(rowMotion, value: rows(overview).map(\.rowID))
            .animation(rowMotion, value: conflicts.files)
            .animation(rowMotion, value: pullRequest.hasConflicts)
            .animation(rowMotion, value: threads.outdatedCount)
            // On the list, not in the row: the rows below only follow when the list itself animates.
            // A mouse click can skip the button's withAnimation.
            .motion(Motion.disclosure, value: expandedThreads)
            .onChange(of: rowIDs, initial: true) { _, ids in shownRows.ids = ids }
            switch bottomBar {
            case .nextStep(let step, let sendMenu):
                PullRequestActionBar(
                    step: step, menu: sendMenu, isSending: isSending, deliveries: pullRequestActions?.deliveredFeedback ?? 0
                ) { target in
                    switch step {
                    case .resolveConflicts: pullRequestActions?.resolveConflicts?(target)
                    // Nil makes the host fetch the threads, so it gets comments newer than our last load.
                    case .fixChecks: pullRequestActions?.send(PullRequestChecks.failed(pullRequest.checks), nil, target)
                    case .addressComments: pullRequestActions?.send([], listed, target)
                    }
                }
                .transition(bottomBarTransition)
            case .archive:
                if let archive = pullRequestActions?.archive {
                    PullRequestArchiveBar(archive: archive)
                        .transition(bottomBarTransition)
                }
            case .remove:
                if let remove = pullRequestActions?.remove {
                    PullRequestRemoveBar(remove: remove)
                        .transition(bottomBarTransition)
                }
            case nil:
                EmptyView()
            }
        }
        .animation(reduceMotion ? nil : Motion.change, value: bottomBar?.kind)
        .animation(reduceMotion ? nil : Motion.disclosure, value: problem)
        .background {
            // Its own identity per key, so a new head commit restarts the polling with a fetch.
            Color.clear
                .refreshing(every: .seconds(60)) { await threads.load(pullRequest) }
                .id(refreshKey)
        }
        .background {
            // Every load fetches the base branch, so it only polls while the host reports a conflict.
            if pullRequest.hasConflicts {
                Color.clear
                    .refreshing(every: .seconds(60)) { await conflicts.load(pullRequest) }
                    .id(conflictKey)
            }
        }
        .onChange(of: pullRequest.hasConflicts) { _, hasConflicts in
            // Forgets the files, so a conflict that comes back doesn't show the old ones while it loads.
            if !hasConflicts { Task { await conflicts.load(pullRequest) } }
        }
        .background {
            // Twice as often as the sidebar polls, since the user is watching the run.
            if overview.phase == .running || overview.running > 0 {
                Color.clear.refreshing(every: .seconds(15)) { await refreshPullRequest(.seconds(14)) }
            }
        }
    }

    // MARK: Checks

    private func rows(_ overview: PullRequestOverview) -> [CICheck] {
        overview.needingAttention + (showsSettled ? overview.settled : [])
    }

    /// More than in the Changes tab, so that a usual set of finished checks still unfolds.
    private static let maxAnimatedRows = 30

    /// Every row whose number can grow large, for `ChangeListMotion`.
    private func listedRows(_ overview: PullRequestOverview) -> [RowID] {
        var ids = rows(overview).map { RowID.check($0.rowID) }
        if pullRequest.hasConflicts { ids += (conflicts.files ?? []).map(RowID.conflict) }
        ids += (threads.threads ?? []).map { RowID.thread($0.id) }
        return ids
    }

    @ViewBuilder
    private func checksSection(_ overview: PullRequestOverview) -> some View {
        // The status line above already acts as the header.
        ForEach(rows(overview), id: \.rowID) { check in
            HStack {
                CheckRow(
                    check: check, sendMenu: check.status == .failed ? checkSendMenu : nil, isSending: isSending,
                    open: { if let url = check.detailsURL { open(url) } },
                    send: { target in pullRequestActions?.send([check], [], target) }
                )
                .contextMenu { checkMenu(check) }
            }
        }
    }

    @ViewBuilder
    private func checkMenu(_ check: CICheck) -> some View {
        if check.status == .failed, let sendMenu = checkSendMenu {
            SendMenuItems(menu: sendMenu, isSending: isSending) { target in
                pullRequestActions?.send([check], [], target)
            }
            Divider()
        }
        Button("Open in Browser", systemImage: "safari") { if let url = check.detailsURL { open(url) } }
            .disabled(check.detailsURL == nil)
    }

    // MARK: Conflicts

    @ViewBuilder
    private func conflictsSection() -> some View {
        if pullRequest.hasConflicts {
            let files = conflicts.files ?? []
            let isFirstLoad = conflicts.files == nil
            Section {
                // Nothing during the first load but the orbit in the header: most loads end in a
                // list of files, which would replace a placeholder row right away.
                if conflicts.files?.isEmpty == true, conflicts.loadError == nil {
                    QuietLine("No conflicts in this checkout. Push or pull first, it may not match the pull request.")
                }
                ForEach(files, id: \.self) { path in
                    ConflictRow(path: path) { show(path) }
                        .contextMenu {
                            Button("Open File", systemImage: "doc.text") { show(path) }
                        }
                }
                if let error = conflicts.loadError {
                    LoadErrorLine(message: error) { Task { await conflicts.load(pullRequest) } }
                }
            } header: {
                HStack(spacing: 5) {
                    Text("Conflicts")
                    if !files.isEmpty {
                        Text(files.count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(files.count)))
                    }
                    Spacer(minLength: 4)
                    if isFirstLoad, conflicts.isLoading {
                        LateOrbitIndicator("Loading conflicts")
                            .controlSize(.mini)
                    }
                }
                // Lines up with the Review Comments header below.
                .padding(.trailing, 18)
            }
        }
    }

    // MARK: Review comments

    @ViewBuilder
    private func threadsSection(overview: PullRequestOverview, step: PullRequestNextStep?) -> some View {
        let listed = threads.threads ?? []
        let isFirstLoad = threads.threads == nil
        // "No open comments" is only useful while the pull request is open.
        let outdated = pullRequest.state == .open ? threads.outdatedCount : 0
        if !listed.isEmpty || threads.loadError != nil || pullRequest.state == .open {
            Section {
                if listed.isEmpty, outdated == 0, threads.loadError == nil {
                    // Invisible during the first load, so the row is already there and the text
                    // only fades in. A loading row was replaced by this line right away on most
                    // pull requests, which looked like a glitch.
                    QuietLine("No open comments")
                        .opacity(isFirstLoad ? 0 : 1)
                        .accessibilityHidden(isFirstLoad)
                }
                ForEach(ListedThread.list(listed)) { row in
                    HStack {
                        ThreadRow(
                            thread: row.thread, isResolving: resolving.contains(row.id), isExpanded: showsReplies(of: row.id),
                            sendMenu: sendMenu, isSending: isSending,
                            jump: { jump(to: row.thread) }, resolve: { resolve(row.thread) },
                            send: { target in pullRequestActions?.send([], [row.thread], target) }
                        )
                        .contextMenu { threadMenu(row.thread) }
                    }
                }
                if outdated > 0 {
                    QuietLine(outdated == 1 ? "1 outdated comment" : "\(outdated) outdated comments")
                        .help("Unresolved, on lines that have changed since. Agents don't get them. Read them on \(pullRequest.host.displayName).")
                }
                if let error = threads.loadError {
                    LoadErrorLine(message: error) { Task { await threads.load(pullRequest) } }
                }
            } header: {
                HStack(spacing: 5) {
                    Text("Review Comments")
                    if !listed.isEmpty {
                        Text(listed.count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(listed.count)))
                    }
                    Spacer(minLength: 4)
                    // Never next to the send button, which only shows once comments are listed.
                    if isFirstLoad, threads.isLoading {
                        LateOrbitIndicator("Loading comments")
                            .controlSize(.mini)
                    }
                    // Not when the button below already sends these.
                    if let step, !Self.sendsOnlyComments(step), let sendMenu, !listed.isEmpty {
                        SendGlyph(title: "Send All Comments to Agent", menu: sendMenu, isSending: isSending) { target in
                            pullRequestActions?.send([], listed, target)
                        }
                    }
                }
                // As in the Changes tab, so the header button ends where an overlay scroller can't cover it.
                .padding(.trailing, 18)
            }
        }
    }

    private func showsReplies(of id: String) -> Binding<Bool> {
        Binding { expandedThreads.contains(id) } set: { isExpanded in
            if isExpanded { expandedThreads.insert(id) } else { expandedThreads.remove(id) }
        }
    }

    @ViewBuilder
    private func threadMenu(_ thread: ReviewThread) -> some View {
        Button("Open File", systemImage: "doc.text") { jump(to: thread) }
        if let sendMenu {
            Divider()
            SendMenuItems(menu: sendMenu, isSending: isSending) { target in
                pullRequestActions?.send([], [thread], target)
            }
        }
        Divider()
        Button("Resolve", systemImage: "checkmark.circle") { resolve(thread) }
            .disabled(!thread.isResolvable)
        Button("Open in Browser", systemImage: "safari") {
            if let url = thread.comments.first?.url { open(url) }
        }
        .disabled(thread.comments.first?.url == nil)
    }

    /// Fixing checks pastes the comments along with the logs and resolving conflicts leaves them
    /// out, so either way they need a button of their own.
    private static func sendsOnlyComments(_ step: PullRequestNextStep) -> Bool {
        switch step {
        case .addressComments: true
        case .fixChecks, .resolveConflicts: false
        }
    }

    // MARK: Actions

    private func refresh() {
        Task { await refreshPullRequest(.zero) }
        Task { await threads.load(pullRequest) }
        if pullRequest.hasConflicts { Task { await conflicts.load(pullRequest) } }
    }

    private func open(_ url: URL) {
        if let openURL = pullRequestActions?.openURL {
            openURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func show(_ path: String) {
        actions.openFile(root.appending(path: path), false)
    }

    private func jump(to thread: ReviewThread) {
        let url = root.appending(path: thread.path)
        if let openFileAtLine = pullRequestActions?.openFileAtLine {
            openFileAtLine(url, thread.line)
        } else {
            actions.openFile(url, false)
        }
    }

    private func resolve(_ thread: ReviewThread) {
        guard resolving.insert(thread.id).inserted else { return }
        Task {
            // Leaves time to see the checkmark.
            try? await Task.sleep(for: .milliseconds(450))
            let problem = await threads.resolve(thread, of: pullRequest)
            resolving.remove(thread.id)
            if let problem { actions.reportProblem(problem) }
        }
    }
}

private enum RowID: Hashable {
    case check(String), conflict(String), thread(String)
}

/// The rows the list last showed; a reference for the same reason as in the Changes tab.
private final class ShownRows {
    var ids: [RowID]?
}

/// Same place and size as `PullRequestActionBar`, but not prominent, since archiving is optional.
private struct PullRequestArchiveBar: View {
    let archive: @MainActor () -> Void

    var body: some View {
        Button(action: archive) {
            Label("Archive Worktree", systemImage: "archivebox")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .help("Deletes the folder but keeps the branch, sessions and uncommitted changes. Ignored files are lost.")
        .accessibilityIdentifier("pullRequest.archive")
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }
}

/// In the archive button's place for a worktree on another machine.
private struct PullRequestRemoveBar: View {
    let remove: @MainActor () -> Void

    var body: some View {
        Button(action: remove) {
            Label("Remove Worktree…", systemImage: "trash")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .help("Worktrees on other machines can't be archived. Asks before it removes anything.")
        .accessibilityIdentifier("pullRequest.remove")
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }
}

/// Review threads by the host's id, or by position for the rare one without, which would
/// otherwise share the empty id with every other such thread.
private struct ListedThread: Identifiable {
    let id: String
    let thread: ReviewThread

    static func list(_ threads: [ReviewThread]) -> [ListedThread] {
        threads.enumerated().map { offset, thread in
            ListedThread(id: thread.id.isEmpty ? "#\(offset)" : thread.id, thread: thread)
        }
    }
}

extension GitPullRequest {
    /// The same names and colors as the badge in the sidebar row.
    var stateTitle: LocalizedStringKey {
        switch state {
        case .open: isDraft ? "Draft" : "Open"
        case .merged: "Merged"
        case .closed: "Closed"
        }
    }

    var stateColor: Color {
        switch state {
        case .open: isDraft ? .secondary : .green
        case .merged: .purple
        case .closed: .red
        }
    }
}

// MARK: - Pieces

/// State, number and base branch, in the header where the Changes tab has its branch.
private struct PullRequestReference: View {
    let pullRequest: GitPullRequest

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: pullRequest.symbol)
                .foregroundStyle(pullRequest.stateColor)
                .accessibilityHidden(true)
            Text(pullRequest.stateTitle)
            Text(verbatim: pullRequest.displayNumber)
                .monospacedDigit()
            if let base = pullRequest.baseBranch, pullRequest.state == .open {
                Text("into \(base)")
            }
        }
        .help(branches ?? "")
        .accessibilityElement(children: .combine)
    }

    private var branches: String? {
        switch (pullRequest.headBranch, pullRequest.baseBranch) {
        case let (head?, base?): "\(head) → \(base)"
        case let (head?, nil): head
        default: nil
        }
    }
}

private struct QuietLine: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

private struct LoadErrorLine: View {
    let message: String
    var lineLimit = 2
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .foregroundStyle(.secondary)
                .lineLimit(lineLimit)
                .help(message)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Try Again", action: retry)
                .buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(.trailing, 4)
    }
}

#if DEBUG
#Preview("Failing, With Comments") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.failingChecks),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource(PreviewSamples.threads),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 2)
    )
    .frame(width: 300, height: 640)
    .background(Color.inspectorBackground)
}

#Preview("Running, No Comments") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, isDraft: true, checks: PreviewSamples.runningChecks),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Changes Requested, Outdated Comments") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.passingChecks, reviewDecision: .changesRequested),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource(PreviewSamples.outdatedThreads),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Signed Out, Checks For Two Events") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.checksOfTwoEvents),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1),
        problem: .signedOut
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Open, Comments Still Loading") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.passingChecks),
        root: PreviewSamples.root,
        source: ReviewThreadSource(
            load: { _ in
                try await Task.sleep(for: .seconds(3))
                return []
            },
            resolve: { _, _ in }
        ),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Conflicts, Passing Checks") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.passingChecks, mergeability: .conflicting),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.conflictSource(PreviewSamples.conflictingFiles),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Conflicts And Failing Checks, With Comments") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.failingChecks, mergeability: .conflicting),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource(PreviewSamples.threads),
        conflicts: PreviewSamples.conflictSource(PreviewSamples.conflictingFiles),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 2)
    )
    .frame(width: 300, height: 720)
    .background(Color.inspectorBackground)
}

#Preview("Conflicts, Files Still Loading") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.passingChecks, mergeability: .conflicting),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: ConflictSource(load: { _ in
            try await Task.sleep(for: .seconds(3))
            return PreviewSamples.conflictingFiles
        }),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Conflicts, Feature Off") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.failingChecks, mergeability: .conflicting),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.conflictSource(PreviewSamples.conflictingFiles),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1, resolvesConflicts: false)
    )
    .frame(width: 300, height: 560)
    .background(Color.inspectorBackground)
}

#Preview("Conflicts, Load Error") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.passingChecks, mergeability: .conflicting),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.failingConflictSource,
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Merged, Offers Archive") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.merged, checks: PreviewSamples.passingChecks),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1, archive: {})
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Merged, Offers Removal") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.merged, checks: PreviewSamples.passingChecks),
        root: PreviewSamples.root,
        source: PreviewSamples.threadSource([]),
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1, remove: {})
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Merged, Read-Only, Load Error") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.merged, checks: PreviewSamples.passingChecks),
        root: PreviewSamples.root,
        source: PreviewSamples.failingThreadSource,
        conflicts: PreviewSamples.conflictSource([]),
        actions: PreviewSamples.actions,
        pullRequestActions: nil
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}
#endif
