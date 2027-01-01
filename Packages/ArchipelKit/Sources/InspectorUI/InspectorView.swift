import GitKit
import RemoteFolderKit
import SwiftUI
import UISupport

public struct InspectorView: View {
    private let git: GitWorktreeState?
    private let actions: InspectorActions
    private let pullRequestActions: PullRequestActions?
    @Binding private var focusCommitMessage: Bool
    @Binding private var tab: Tab

    /// `git` is the selected worktree's state, the same object the host's sidebar and menus read,
    /// and its root is the folder shown; nil shows an empty state. The view fully resets when it
    /// changes. A single click or arrow key opens a preview (`preview` true); a double click or
    /// Return opens for keeps.
    /// `tab` is the host's, for it to switch tabs from its own commands (Show Files, Commit…) and to
    /// keep one per window.
    /// Setting `focusCommitMessage` puts the cursor in the commit message field once the Changes tab
    /// shows it; the inspector sets it back to false.
    /// With `onSwitchBranch`, the branch name in the Changes tab becomes a button that calls it.
    /// With `onPublishBranch`, publishing a branch that has no upstream calls it instead of pushing,
    /// for the host to ask for a name first and push itself.
    /// With `onCreateRepository`, the Changes tab of a folder without a repository offers to create one.
    /// With `onSuggestCommitMessage`, the commit message field gets a button that fills it in.
    /// `onTrashRemotely` moves files on another machine to the Trash there and returns those it left
    /// behind; `root` is the worktree they are in. Without it such files have no Move to Trash.
    /// `changesAccessory` sits in the Changes tab's header, for what the host keeps about the changes.
    /// The Pull Request tab shows while the worktree has one; `pullRequestActions` lets it send
    /// feedback to agents and open links and lines through the host, and without it the tab is read-only.
    public init(
        git: GitWorktreeState?,
        tab: Binding<Tab>,
        focusCommitMessage: Binding<Bool> = .constant(false),
        onOpenFile: @escaping (_ url: URL, _ preview: Bool) -> Void,
        onOpenDiff: @escaping (_ path: String, _ staged: Bool, _ preview: Bool) -> Void,
        onSwitchBranch: (() -> Void)? = nil,
        onPublishBranch: (() -> Void)? = nil,
        onCreateRepository: (() -> Void)? = nil,
        onSuggestCommitMessage: ((_ root: URL, _ staged: Bool) async -> String?)? = nil,
        onTrash: @escaping (_ urls: [URL]) -> Void = { _ in },
        onTrashRemotely: ((_ items: [URL], _ root: URL) async throws -> [RemoteTrash.Leftover])? = nil,
        onProblem: @escaping (_ message: String) -> Void = { _ in },
        changesAccessory: AnyView? = nil,
        pullRequestActions: PullRequestActions? = nil
    ) {
        self.git = git
        self.pullRequestActions = pullRequestActions
        _tab = tab
        _focusCommitMessage = focusCommitMessage
        actions = InspectorActions(
            openFile: onOpenFile, openDiff: onOpenDiff, switchBranch: onSwitchBranch, publishBranch: onPublishBranch,
            createRepository: onCreateRepository, suggestCommitMessage: onSuggestCommitMessage, openURL: pullRequestActions?.openURL,
            didTrash: onTrash, trashRemotely: onTrashRemotely, reportProblem: onProblem,
            changesAccessory: changesAccessory
        )
    }

    /// The tabs' own actions, with the one only this view can do: going to another of its tabs.
    private var tabActions: InspectorActions {
        var actions = actions
        actions.showPullRequest = { [$tab] in $tab.wrappedValue = .pullRequest }
        return actions
    }

    private struct SwitcherIdentity: Hashable {
        let git: ObjectIdentifier?
        let tabs: [Tab]
    }

    private var tabs: InspectorTabs {
        InspectorTabs(stored: tab, hasPullRequest: git?.pullRequest != nil)
    }

    public var body: some View {
        let tabs = tabs
        // A plain stack instead of safeAreaBar or safeAreaInset. With a bar the system draws a
        // hairline on hover, and with an inset the rows show through the header.
        VStack(spacing: 0) {
            InspectorTabSwitcher(tabs: tabs.available, shown: tabs.shown, selection: $tab)
                // Rebuilt when the worktree or the set of tabs changes (a checkout can remove the
                // Pull Request tab). Otherwise SwiftUI can leave the label in the previous island's
                // color, or the highlight stuck between two segments.
                .id(SwitcherIdentity(git: git.map(ObjectIdentifier.init), tabs: tabs.available))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                // Lines the switcher up with the app's pane tab row, 36pt tall.
                .frame(height: 36)
            content(showing: tabs.shown)
                // The switcher changes the tab inside the spring that slides its selection. The
                // lists should swap at once: animated with it, they cross-fade for the whole
                // spring.
                .transaction(value: tabs.shown) { $0.animation = nil }
        }
        .background(Color.inspectorBackground)
    }

    @ViewBuilder
    private func content(showing tab: Tab) -> some View {
        Group {
            if let git {
                // A new identity per worktree throws away the old models and tasks. Except a Changes
                // model with git still running and a file tree with open folders: see
                // `ChangesModelStore` and `FileTreeModelStore`.
                InspectorContent(
                    git: git,
                    tab: tab,
                    actions: tabActions,
                    pullRequestActions: pullRequestActions,
                    focusCommitMessage: $focusCommitMessage
                )
                    .id(ObjectIdentifier(git))
            } else {
                ContentUnavailableView(
                    "No Worktree Selected",
                    systemImage: "sidebar.right",
                    description: Text("Select a worktree to browse its files and changes.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Drops what the inspector keeps for worktrees beyond their time on screen (a Changes model
    /// with an error still to show, an unsent commit message, open folders) for all but `roots`. A removed
    /// worktree's path can be reused, and the new worktree must not start with the old one's state.
    ///
    /// Cheap enough to call on a timer: it does nothing while nothing is kept.
    @MainActor
    public static func forgetWorktrees(except roots: some Sequence<URL>) {
        guard !ChangesModelStore.shared.isEmpty || !CommitMessageDrafts.shared.isEmpty || !FileTreeModelStore.shared.isEmpty else { return }
        let keys = Set(roots.map(\.pathKey))
        ChangesModelStore.shared.forget(except: keys)
        CommitMessageDrafts.shared.forget(except: keys)
        FileTreeModelStore.shared.forget(except: keys)
    }

    public enum Tab: String, CaseIterable, Identifiable {
        case files, changes, pullRequest
        public var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .files: "Files"
            case .changes: "Changes"
            case .pullRequest: "Pull Request"
            }
        }

        var symbol: String {
            switch self {
            case .files: "folder"
            case .changes: "plus.forwardslash.minus"
            case .pullRequest: "arrow.triangle.pull"
            }
        }
    }
}

/// Which tabs the switcher offers and which one is on screen. The Pull Request tab only exists
/// while the worktree has a pull request. Without one, a stored choice of it shows Changes, the
/// closest thing, but stays stored, so the tab comes back by itself once a pull request appears
/// (after a push, or on switching back to a worktree that has one).
struct InspectorTabs: Equatable {
    let available: [InspectorView.Tab]
    let shown: InspectorView.Tab

    init(stored: InspectorView.Tab, hasPullRequest: Bool) {
        available = hasPullRequest ? InspectorView.Tab.allCases : InspectorView.Tab.allCases.filter { $0 != .pullRequest }
        shown = available.contains(stored) ? stored : .changes
    }
}

/// Files / Changes as one glass capsule with a selection that slides between the two, the same
/// shape the island switcher has at the other end of the window. A segmented picker stays flat here.
private struct InspectorTabSwitcher: View {
    let tabs: [InspectorView.Tab]
    /// The highlighted tab, which differs from `selection` while the stored tab isn't available.
    let shown: InspectorView.Tab
    @Binding var selection: InspectorView.Tab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Both segments switch together so the capsule never shows one label and one icon. The text
        // variant is fixed to its ideal width, so it reports "does not fit" instead of wrapping.
        ViewThatFits(in: .horizontal) {
            segments(showsTitle: true)
            segments(showsTitle: false)
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
        // Wider with a third segment, which would otherwise never have room for its title.
        .frame(maxWidth: tabs.count > 2 ? 340 : 240)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("View")
    }

    private func segments(showsTitle: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let isSelected = tab == shown
                Button {
                    withAnimation(reduceMotion ? nil : Motion.selection) { selection = tab }
                } label: {
                    Group {
                        if showsTitle {
                            Label(tab.title, systemImage: tab.symbol)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        } else {
                            Image(systemName: tab.symbol)
                        }
                    }
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 22)
                    .anchorPreference(key: SelectedTabBounds.self, value: .bounds) { isSelected ? $0 : nil }
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .help(tab.title)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        // One highlight behind the row, placed on the selected segment's frame, as in the island
        // switcher. A matchedGeometryEffect would be declared in both ViewThatFits variants, and the
        // two sources fight over the frame mid-animation.
        .backgroundPreferenceValue(SelectedTabBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let rect = proxy[anchor]
                    // A fill, not a second layer of glass on the capsule's glass.
                    Capsule()
                        .fill(.tint.opacity(0.18))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        // Needed on top of the button's withAnimation, which a mouse click skips:
                        // the fill then jumps to the other segment instead of sliding there.
                        .animation(reduceMotion ? nil : Motion.selection, value: shown)
                }
            }
        }
    }
}

private struct SelectedTabBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Owns both models so switching tabs keeps the file tree's expansion and the last known status.
private struct InspectorContent: View {
    let git: GitWorktreeState
    let tab: InspectorView.Tab
    let actions: InspectorActions
    let pullRequestActions: PullRequestActions?
    @Binding var focusCommitMessage: Bool
    /// Made on appear rather than in init: the parent rebuilds this struct on every update, and a
    /// model made in init would be allocated, along with its GitClient, each time and thrown away.
    @State private var models: Models?

    private struct Models {
        let files: FileTreeModel
        let changes: ChangesModel
        let threads: ReviewThreadSource
        let conflicts: ConflictSource
    }

    init(
        git: GitWorktreeState,
        tab: InspectorView.Tab,
        actions: InspectorActions,
        pullRequestActions: PullRequestActions?,
        focusCommitMessage: Binding<Bool>
    ) {
        self.git = git
        self.tab = tab
        self.actions = actions
        self.pullRequestActions = pullRequestActions
        _focusCommitMessage = focusCommitMessage
    }

    var body: some View {
        Group {
            if let models {
                switch tab {
                case .files: FilesTab(model: models.files, actions: actions)
                case .changes:
                    ChangesTab(model: models.changes, actions: actions, focusCommitMessage: $focusCommitMessage)
                case .pullRequest:
                    // `InspectorTabs` only picks this tab with a pull request; `git` is read again here
                    // in case it went away in between.
                    if let pullRequest = git.pullRequest {
                        PullRequestTab(
                            pullRequest: pullRequest, root: git.root, source: models.threads, conflicts: models.conflicts,
                            actions: actions, pullRequestActions: pullRequestActions, problem: git.pullRequestProblem,
                            refreshPullRequest: { await git.refresh(GitRefreshRequest(pullRequestAge: $0)) }
                        )
                    }
                }
            } else {
                Color.clear
            }
        }
        .onAppear {
            guard models == nil else { return }
            // The Changes model of an earlier visit, if it still has a commit, push or pull running
            // or an error from one to show, and the file tree if folders are open in it.
            models = Models(
                files: FileTreeModelStore.shared.model(for: git.root), changes: ChangesModelStore.shared.model(for: git),
                threads: .live(git), conflicts: .live(git)
            )
        }
    }
}

/// Where the sidebar sends the user: files and diffs open in the app's own tabs.
struct InspectorActions {
    var openFile: (_ url: URL, _ preview: Bool) -> Void
    var openDiff: (_ path: String, _ staged: Bool, _ preview: Bool) -> Void
    var switchBranch: (() -> Void)? = nil
    var publishBranch: (() -> Void)? = nil
    var createRepository: (() -> Void)? = nil
    /// Writes a commit message for the worktree at `root`; `staged` is true when the commit would take
    /// only the index. Nil hides the suggest button, so the host decides whether there is one.
    var suggestCommitMessage: ((_ root: URL, _ staged: Bool) async -> String?)? = nil
    /// Opens a web page the way the host does it. Nil opens it in the default browser.
    var openURL: ((URL) -> Void)? = nil
    var showPullRequest: () -> Void = {}
    /// Lets the app close tabs for whatever was just trashed.
    var didTrash: (_ urls: [URL]) -> Void = { _ in }
    var trashRemotely: ((_ items: [URL], _ root: URL) async throws -> [RemoteTrash.Leftover])? = nil
    var reportProblem: (_ message: String) -> Void = { _ in }
    var changesAccessory: AnyView? = nil
}

/// The strip under the picker: what is being shown on the left, a refresh control on the right.
/// `accessory` sits just before Refresh, for tab-specific controls like the sync menu.
struct InspectorHeader<Title: View, Accessory: View>: View {
    let refresh: () -> Void
    let title: Title
    let accessory: Accessory
    /// Bumped on every click to spin the icon once. A refresh is usually too quick to show progress.
    /// Not under Reduce Motion, or turning that off could spin the icon for earlier clicks.
    @State private var spins = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(refresh: @escaping () -> Void, @ViewBuilder title: () -> Title, @ViewBuilder accessory: () -> Accessory) {
        self.refresh = refresh
        self.title = title()
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 6) {
            title
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            accessory
            Button("Refresh", systemImage: "arrow.clockwise") {
                if !reduceMotion { spins += 1 }
                refresh()
            }
                .labelStyle(.iconOnly)
                .symbolEffect(.rotate.clockwise.wholeSymbol, value: spins)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Refresh")
        }
        .font(.callout)
        .padding(.leading, 14)
        .padding(.trailing, 10)
        // Extra space on top so the title doesn't stick to the picker.
        .padding(.top, 10)
        .padding(.bottom, 4)
    }
}

extension InspectorHeader where Accessory == EmptyView {
    init(refresh: @escaping () -> Void, @ViewBuilder title: () -> Title) {
        self.init(refresh: refresh, title: title, accessory: { EmptyView() })
    }
}

#if DEBUG
#Preview("No Worktree") {
    InspectorView(git: nil, tab: .constant(.files), onOpenFile: { _, _ in }, onOpenDiff: { _, _, _ in })
        .frame(width: 300, height: 560)
}

// InspectorView builds its models from a real worktree, so this assembles the same stack from
// sample models instead.
#Preview("Worktree") {
    @Previewable @State var tab = InspectorView.Tab.changes
    @Previewable @State var files = PreviewSamples.fileTree(expanding: ["Sources", "Sources/App"])
    @Previewable @State var changes = ChangesModel.previewSample(message: "Add previews to the inspector")
    let tabs = InspectorTabs(stored: tab, hasPullRequest: true)
    VStack(spacing: 0) {
        InspectorTabSwitcher(tabs: tabs.available, shown: tabs.shown, selection: $tab)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
            .frame(height: 36)
        switch tab {
        case .files: FilesTab(model: files, actions: PreviewSamples.actions)
        case .changes: ChangesTab(model: changes, actions: PreviewSamples.actions, focusCommitMessage: .constant(false))
        case .pullRequest:
            PullRequestTab(
                pullRequest: PreviewSamples.pullRequest(.open, checks: PreviewSamples.failingChecks), root: PreviewSamples.root,
                source: PreviewSamples.threadSource(PreviewSamples.threads), conflicts: PreviewSamples.conflictSource([]),
                actions: PreviewSamples.actions, pullRequestActions: PreviewSamples.pullRequestActions(targets: 2)
            )
        }
    }
    .frame(width: 300, height: 600)
    .background(Color.inspectorBackground)
}

// The switcher alone at inspector widths, to check where the titles give way to icons.
#Preview("Tab Switcher Widths") {
    @Previewable @State var tab = InspectorView.Tab.pullRequest
    VStack(spacing: 12) {
        ForEach([220.0, 280, 340, 420], id: \.self) { width in
            ForEach([true, false], id: \.self) { hasPullRequest in
                let tabs = InspectorTabs(stored: tab, hasPullRequest: hasPullRequest)
                InspectorTabSwitcher(tabs: tabs.available, shown: tabs.shown, selection: $tab)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .frame(width: width, height: 36)
            }
        }
    }
    .padding(.vertical)
    .background(Color.inspectorBackground)
}

#Preview("No Worktree, Dark") {
    InspectorView(git: nil, tab: .constant(.files), onOpenFile: { _, _ in }, onOpenDiff: { _, _, _ in })
        .frame(width: 300, height: 560)
        .preferredColorScheme(.dark)
}
#endif
