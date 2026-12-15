import AppKit
import GitKit
import SwiftUI
import UISupport

/// The worktree's pull request as the host has it: its checks and the review comments still open,
/// with ways to hand either to an agent, resolve a comment or jump to the line it is about.
struct PullRequestTab: View {
    let pullRequest: GitPullRequest
    /// The worktree's folder, which review comment paths are relative to.
    let root: URL
    let actions: InspectorActions
    let pullRequestActions: PullRequestActions?
    @State private var threads: ReviewThreadsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        pullRequest: GitPullRequest, root: URL, source: ReviewThreadSource, actions: InspectorActions,
        pullRequestActions: PullRequestActions?
    ) {
        self.pullRequest = pullRequest
        self.root = root
        self.actions = actions
        self.pullRequestActions = pullRequestActions
        // Only the first value is kept by @State, so the tab doesn't refetch whenever its parent redraws.
        _threads = State(initialValue: ReviewThreadsModel(source: source))
    }

    private var sendMenu: PullRequestSendMenu? {
        PullRequestSendMenu(pullRequest: pullRequest, actions: pullRequestActions)
    }

    private var isSending: Bool { pullRequestActions?.isSendingFeedback ?? false }

    /// A new head commit means new checks and possibly outdated threads, so it refetches at once
    /// rather than at the next tick.
    private var refreshKey: String { "\(pullRequest.number) \(pullRequest.headCommit ?? "")" }

    var body: some View {
        VStack(spacing: 0) {
            PullRequestHeader(pullRequest: pullRequest, open: open)
            List {
                checksSection
                threadsSection
            }
            .listStyle(.sidebar)
            .compactRows()
            .scrollEdgeFade()
            .animation(reduceMotion ? nil : Motion.disclosure, value: threads.threads?.map(\.id))
        }
        .background {
            // Its own identity per key, so a new head commit restarts the polling with a fetch.
            Color.clear
                .refreshing(every: .seconds(60)) { await threads.load(pullRequest) }
                .id(refreshKey)
        }
    }

    // MARK: Checks

    @ViewBuilder
    private var checksSection: some View {
        let failed = PullRequestChecks.failed(pullRequest.checks)
        Section {
            if pullRequest.checks.isEmpty {
                QuietLine("No checks reported")
            } else {
                ForEach(PullRequestChecks.sorted(pullRequest.checks), id: \.rowID) { check in
                    HStack {
                        CheckRow(check: check) { if let url = check.detailsURL { open(url) } }
                            .contextMenu { checkMenu(check) }
                    }
                }
            }
        } header: {
            SectionHeader(title: "Checks", detail: PullRequestChecks.summary(pullRequest.checks)) {
                if let sendMenu, !failed.isEmpty {
                    SendControl(title: "Fix Failing Checks", symbol: "wrench.adjustable", menu: sendMenu, isSending: isSending) { target in
                        pullRequestActions?.send(failed, nil, target)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func checkMenu(_ check: CICheck) -> some View {
        if check.status == .failed, let sendMenu {
            SendMenuItems(menu: sendMenu, isSending: isSending) { target in
                pullRequestActions?.send([check], [], target)
            }
            Divider()
        }
        Button("Open in Browser", systemImage: "safari") { if let url = check.detailsURL { open(url) } }
            .disabled(check.detailsURL == nil)
    }

    // MARK: Review comments

    @ViewBuilder
    private var threadsSection: some View {
        let listed = threads.threads ?? []
        Section {
            if let shown = threads.threads {
                if shown.isEmpty, threads.loadError == nil {
                    QuietLine("No unresolved review comments")
                }
                ForEach(ListedThread.list(shown)) { row in
                    HStack {
                        ThreadRow(thread: row.thread) { jump(to: row.thread) }
                            .contextMenu { threadMenu(row.thread) }
                    }
                }
            } else if threads.loadError == nil {
                HStack(spacing: 6) {
                    OrbitIndicator().controlSize(.small)
                    Text("Loading review comments…")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            if let error = threads.loadError {
                LoadErrorLine(message: error) { Task { await threads.load(pullRequest) } }
            }
        } header: {
            SectionHeader(title: "Review Comments", detail: listed.isEmpty ? nil : listed.count.formatted()) {
                if let sendMenu, !listed.isEmpty {
                    SendControl(title: "Send All to Agent", symbol: "paperplane", menu: sendMenu, isSending: isSending) { target in
                        pullRequestActions?.send([], listed, target)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func threadMenu(_ thread: ReviewThread) -> some View {
        Button("Show in Editor", systemImage: "doc.text") { jump(to: thread) }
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

    // MARK: Actions

    private func open(_ url: URL) {
        if let openURL = pullRequestActions?.openURL {
            openURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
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
        Task {
            if let problem = await threads.resolve(thread, of: pullRequest) { actions.reportProblem(problem) }
        }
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

private extension CICheck {
    /// The rollup keeps one check per workflow and name, so the pair tells rows apart.
    var rowID: String { "\(workflow ?? "")\u{1F}\(name)" }

    var symbol: String {
        switch status {
        case .failed: "xmark"
        case .pending: "circle.dotted"
        case .passed: "checkmark"
        case .skipped: "minus"
        }
    }

    var color: Color {
        switch status {
        case .failed: .red
        case .pending: .orange
        case .passed: .green
        case .skipped: .secondary
        }
    }

    var statusDescription: LocalizedStringKey {
        switch status {
        case .failed: "Failed"
        case .pending: "Running"
        case .passed: "Passed"
        case .skipped: "Skipped"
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

private struct PullRequestHeader: View {
    let pullRequest: GitPullRequest
    let open: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pullRequest.title)
                .font(.headline)
                .lineLimit(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Label(pullRequest.stateTitle, systemImage: pullRequest.symbol)
                    .foregroundStyle(pullRequest.stateColor)
                    .fontWeight(.medium)
                Text(pullRequest.displayNumber)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if let branches {
                    Text(verbatim: branches)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(branches)
                }
            }
            .font(.callout)
            Button("Open on \(pullRequest.host.displayName)", systemImage: "arrow.up.forward.square") { open(pullRequest.url) }
                .buttonStyle(.borderless)
                .font(.callout)
        }
        // Lined up with the other tabs' header strip.
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var branches: String? {
        switch (pullRequest.headBranch, pullRequest.baseBranch) {
        case let (head?, base?): "\(head) → \(base)"
        case let (head?, nil): head
        default: nil
        }
    }
}

/// A sidebar list section header: the title, a quiet detail and the section's action at the end.
private struct SectionHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    let detail: String?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            if let detail {
                Text(verbatim: detail)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            accessory
        }
        // As in the Changes tab, so the header button ends where an overlay scroller can't cover it.
        .padding(.trailing, 18)
    }
}

/// One action in a section header. A single destination gets a button; several get a flat menu,
/// since a submenu would close each time the open menu redraws.
private struct SendControl: View {
    let title: LocalizedStringKey
    let symbol: String
    let menu: PullRequestSendMenu
    let isSending: Bool
    let send: (PullRequestSendTarget) -> Void

    var body: some View {
        Group {
            switch menu {
            case .direct(let target):
                Button(title, systemImage: symbol) { send(target) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            case .choose:
                Menu {
                    SendMenuItems(menu: menu, isSending: false, send: send)
                } label: {
                    Label(title, systemImage: symbol).labelStyle(.iconOnly)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .foregroundStyle(.secondary)
        .disabled(isSending)
        .help(title)
    }
}

/// The send choices laid out flat, for a context menu or a section header's menu.
private struct SendMenuItems: View {
    let menu: PullRequestSendMenu
    let isSending: Bool
    let send: (PullRequestSendTarget) -> Void

    var body: some View {
        switch menu {
        case .direct(let target):
            Button("Send to Agent", systemImage: "paperplane") { send(target) }
                .disabled(isSending)
        case .choose(let targets, let newSessionTitle):
            ForEach(targets) { target in
                Button("Send to \(target.title)", systemImage: target.symbolName) { send(.session(target.id)) }
                    .disabled(isSending)
            }
            if let newSessionTitle {
                Divider()
                Button("Send to \(newSessionTitle)", systemImage: "plus") { send(.newSession) }
                    .disabled(isSending)
            }
        }
    }
}

private struct CheckRow: View {
    let check: CICheck
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: check.symbol)
                    .fontWeight(.semibold)
                    .foregroundStyle(check.color)
                    .frame(width: 16)
                    .accessibilityLabel(check.statusDescription)
                Text(check.name)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let workflow = check.workflow {
                    Text(workflow)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(check.detailsURL == nil)
        .help(check.detailsURL == nil ? Text(check.name) : Text("Open \(check.name) in the browser"))
        .accessibilityElement(children: .combine)
    }
}

private struct ThreadRow: View {
    let thread: ReviewThread
    let jump: () -> Void

    var body: some View {
        let first = thread.comments.first
        Button(action: jump) {
            VStack(alignment: .leading, spacing: 2) {
                // The comment leads; where it is and who wrote it are the quieter lines around it.
                Text(verbatim: thread.location)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let first {
                    HStack(spacing: 4) {
                        Text(verbatim: first.author).fontWeight(.semibold)
                        if let date = first.createdAt {
                            Text(date, format: .relative(presentation: .named))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    .lineLimit(1)
                    Text(Self.body(of: first.body))
                        .font(.callout)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if thread.replyCount > 0 {
                    Text(thread.replyCount == 1 ? "+1 reply" : "+\(thread.replyCount) replies")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 3)
            .padding(.trailing, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text("Show \(thread.location) in the editor"))
        .accessibilityElement(children: .combine)
    }

    /// Comments are Markdown. Inline styles read fine in three lines; block syntax such as code
    /// fences would not, so it stays as typed.
    private static func body(of markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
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
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(message)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry", action: retry)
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
        actions: PreviewSamples.actions,
        pullRequestActions: PreviewSamples.pullRequestActions(targets: 1)
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}

#Preview("Merged, Read-Only, Load Error") {
    PullRequestTab(
        pullRequest: PreviewSamples.pullRequest(.merged, checks: PreviewSamples.passingChecks),
        root: PreviewSamples.root,
        source: PreviewSamples.failingThreadSource,
        actions: PreviewSamples.actions,
        pullRequestActions: nil
    )
    .frame(width: 300, height: 480)
    .background(Color.inspectorBackground)
}
#endif
