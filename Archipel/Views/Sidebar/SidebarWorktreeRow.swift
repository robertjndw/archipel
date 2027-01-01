import AgentKit
import ArchipelCore
import GitKit
import RemoteFolderKit
import SwiftUI
import UISupport

/// One worktree in the sidebar. Everything it shows comes from `WorktreeRowContent`; this only lays it
/// out and swaps the trailing state for a few actions while the pointer is over the row.
struct SidebarWorktreeRow: View {
    @Environment(AppModel.self) private var model
    /// Optional: Settings shows rows as a picture of the sidebar, outside any window.
    @Environment(WindowModel.self) private var window: WindowModel?
    let worktree: Worktree
    let content: WorktreeRowContent
    /// The worktree's sessions when it has several. They are part of this row, so the selection
    /// highlight holds a worktree together with what runs in it.
    let sessions: [SessionRowContent]
    let isSelected: Bool
    let tint: Color
    @Binding var removing: Worktree?
    @Binding var renaming: RenameTarget?
    /// Whether the worktree is open in another window. Passed in like the rest: a row that reads the
    /// workspace or takes a closure is redrawn on every change anywhere in the workspace.
    var isOpenElsewhere = false
    /// Whether the pull request badge can be clicked. Off in previews and the settings sample.
    var opensPullRequests = false
    @Environment(\.sidebarDensity) private var density
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.projectReorder) private var reorder
    @Environment(\.openSettings) private var openSettings
    @State private var isHovered = false
    /// The "More" menu is open. Moving onto the menu can end the row's hover, and the button the
    /// menu hangs from has to stay until it closes.
    @State private var isMenuOpen = false
    @State private var moreAnchor = MenuAnchor()

    /// Icon column plus its gap, which is where the title and everything under it starts.
    private static let textInset: CGFloat = 28
    static let iconColumnWidth: CGFloat = textInset - 8
    /// Room for the two hover actions, which are wider than any status glyph.
    private static let trailingWidth: CGFloat = 26
    /// A merged worktree gets Archive as a third action. Reserved even without hover, or the
    /// title would truncate differently each time the pointer passes over.
    private static let trailingWidthWithArchive: CGFloat = 42
    /// How much further left the list places a section header's content than a row's.
    static let headerAlignmentInset: CGFloat = 3
    /// The width of a row's status glyph, and how far a header's has to move in to line up with it.
    static let statusWidth: CGFloat = 18
    static let headerStatusInset: CGFloat = 14
    /// Worktrees step in from their project, the way Mail nests mailboxes under an account. Only the
    /// content moves; the selection highlight keeps the full width, as it does in Mail. At this step a
    /// worktree's icon starts where its project's tile ends.
    static let indent: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: density.lineSpacing + 1) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                icon
                    .frame(width: Self.iconColumnWidth, alignment: .center)
                    .padding(.trailing, 8)
                VStack(alignment: .leading, spacing: density.lineSpacing) {
                    Text(content.title)
                        .contentTransition(reduceMotion ? .identity : .interpolate)
                        .animation(reduceMotion ? nil : Motion.hover, value: content.title)
                        .fontWeight(content.isUnread ? .semibold : .regular)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .accessibilityIdentifier("sidebar.worktree")
                    if density.showsSecondLine, isMissing || content.detail != nil {
                        ZStack(alignment: .leadingFirstTextBaseline) { detail }
                            .motionTransition(.disclosure, reduced: .fadeIn)
                    }
                }
                // In a compact row the title shares its line with the metadata and wins.
                .layoutPriority(1)
                Spacer(minLength: 6)
                if !density.showsSecondLine, !isMissing {
                    inlineMetadata
                }
                // Next to the slot when it has something in it, inside the slot otherwise (see `trailing`).
                if isOpenElsewhere, showsActions || content.trailing != .none {
                    openElsewhereGlyph
                }
                // Zero height because the spinner is taller than the title's line. It would stretch
                // the row, and the rows below would jump when the hover actions replace it.
                Color.clear
                    .frame(width: offersArchive ? Self.trailingWidthWithArchive : Self.trailingWidth, height: 0)
                    .overlay(alignment: Alignment(horizontal: .trailing, vertical: .firstTextBaseline)) {
                        trailing
                            .animation(reduceMotion ? nil : Motion.hover, value: showsActions)
                            // Out here and not on the glyph: the glyph often only appears with the
                            // change that starts the glow, and a view that new would miss it.
                            .statusGlowLanding(model.statusPulses[worktree.id], pops: !showsSpinner)
                    }
            }
            if !sessions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(sessions) { session in
                        SidebarSessionRow(content: session, isInSelectedWorktree: isSelected, renaming: $renaming)
                            .motionTransition(.disclosure, reduced: .fadeIn)
                    }
                }
                .padding(.leading, Self.textInset)
                .motionTransition(.disclosure, reduced: .fadeIn)
            }
        }
        // The same animation as the row's height, or the lines and the room for them would get out of
        // step. The status can't drive it: a condensed message can be ready seconds after it changed.
        .motion(Motion.disclosure, value: Lines(hasSecond: isMissing || content.detail != nil, message: shownMessage, sessions: sessions.map(\.id)))
        .padding(.leading, Self.indent)
        .padding(.vertical, density.rowPadding)
        .modifier(FollowedHeight())
        .help(hiddenMessage ?? "")
        .opacity(isMissing || isArchiving || isOutOfReach ? 0.6 : 1)
        .animation(reduceMotion ? nil : Motion.crossfade, value: isOutOfReach)
        .animation(reduceMotion ? nil : Motion.hover, value: isArchiving)
        // As for the project headers: a project drag passing over must not leave the row hovered.
        .onHover { isHovered = $0 && reorder?.lifted == nil }
        .onChange(of: reorder?.lifted) { isHovered = false }
        .animation(reduceMotion ? nil : Motion.status, value: content.trailing)
        .statusGlow(model.statusPulses[worktree.id])
    }

    private var isMissing: Bool { model.missingWorktrees.contains(worktree.id) }

    /// Its machine isn't connected.
    private var isOutOfReach: Bool { window?.machinePresence.isAway(worktree.path.machineID) == true }

    /// On its way out: nothing can be started in it any more.
    private var isArchiving: Bool { model.archivingWorktrees.contains(worktree.id) }

    private var showsActions: Bool { (isHovered || isMenuOpen) && !isArchiving }

    private var offersArchive: Bool { model.suggestsArchiving(worktree) }

    private var showsSpinner: Bool {
        guard case .status(let activity) = content.trailing else { return false }
        return StatusGlyph.showsSpinner(activity)
    }

    /// The agent's logo when one session runs here, otherwise what the worktree is: a branch or a
    /// plain folder. Logos keep their own color; the glyphs take the project's.
    private var icon: some View {
        Group {
            if let agent = content.agent {
                Image(symbol: agent.adapter.symbolName)
                    .accessibilityLabel(agent.adapter.displayName)
            } else {
                Image(systemName: worktree.branch == nil ? "folder" : "arrow.triangle.branch")
                    .accessibilityHidden(true)
            }
        }
        .font(.body.weight(.medium))
        .foregroundStyle(tint)
    }

    /// What decides how tall the row is.
    private struct Lines: Equatable {
        let hasSecond: Bool
        let message: String?
        let sessions: [UUID]
    }

    private var shownMessage: String? {
        guard density.showsSecondLine, case .message(let message, _) = content.detail else { return nil }
        return message
    }

    /// A compact row has no line for the agent's message, so the pointer brings it up instead.
    private var hiddenMessage: String? {
        guard !density.showsSecondLine, case .message(let message, _) = content.detail else { return nil }
        return message
    }

    /// The compact row's metadata, after the title. Without room for even the sparsest variant it
    /// steps aside rather than squeezing the branch name.
    @ViewBuilder
    private var inlineMetadata: some View {
        let variants = content.metadataVariants
        if !variants.isEmpty {
            ViewThatFits(in: .horizontal) {
                // By position on purpose: the variants are a fixed fullest-to-sparsest ladder, and
                // a rung is the same rung whatever it currently holds.
                ForEach(variants.indices, id: \.self) { index in
                    SidebarMetadataLine(items: variants[index], showPullRequest: showPullRequest)
                }
                Color.clear.frame(width: 0, height: 0)
            }
            .padding(.trailing, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(content.metadataAccessibilityLabel)
            .modifier(ShowPullRequestAction(variants: variants, action: showPullRequest))
        }
    }

    @ViewBuilder
    private var detail: some View {
        if isMissing {
            Text("Folder missing")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            contentDetail
        }
    }

    @ViewBuilder
    private var contentDetail: some View {
        switch content.detail {
        case .message(let message, let needsUser):
            Text(message)
                .font(.subheadline)
                .lineLimit(density.messageLineLimit)
                .foregroundStyle(needsUser ? AnyShapeStyle(.primary.opacity(0.75)) : AnyShapeStyle(.secondary))
                .help(message)
        case .metadata(let variants):
            // The first variant that fits wins, so the least important items disappear one by one as
            // the sidebar narrows instead of everything truncating at once.
            ViewThatFits(in: .horizontal) {
                ForEach(variants.indices, id: \.self) { index in
                    SidebarMetadataLine(items: variants[index], showPullRequest: showPullRequest)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(content.metadataAccessibilityLabel)
            .modifier(ShowPullRequestAction(variants: variants, action: showPullRequest))
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if showsActions {
            HStack(spacing: 2) {
                Button("New \(model.defaultAgent.displayName) Session", systemImage: "plus") {
                    model.newSession(in: worktree.id, agent: model.defaultAgent)
                }
                .help("New \(model.defaultAgent.displayName) Session")
                .disabled(isMissing)
                if offersArchive {
                    Button("Archive Worktree", systemImage: "archivebox") { model.requestArchive(of: [worktree], in: window) }
                        .help("The pull request was merged. Archive the worktree")
                        .accessibilityIdentifier("sidebar.worktree.archive")
                }
                Button("More", systemImage: "ellipsis", action: showMoreMenu)
                    .background(MenuAnchorView(anchor: moreAnchor))
                    .help("More")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .imageScale(.small)
            .fixedSize()
            .transition(.opacity)
        } else if case .status(let activity) = content.trailing {
            StatusGlyph(activity: activity, of: content.subject)
        } else if isOpenElsewhere {
            openElsewhereGlyph
        }
    }

    /// Opens the pull request when its badge is clicked.
    private var showPullRequest: (() -> Void)? {
        guard opensPullRequests, let window else { return nil }
        return { [model] in model.showPullRequest(of: worktree.id, in: window) }
    }

    private var openElsewhereGlyph: some View {
        Image(systemName: "macwindow")
            .imageScale(.small)
            .foregroundStyle(.tertiary)
            .help("Open in another window. Select to move it here.")
            .accessibilityLabel("Open in another window")
            .transition(.opacity)
    }

    /// An AppKit menu, not a SwiftUI `Menu`: the row renders again with every tick of its agents'
    /// activity, and an open `Menu` would be rebuilt each time and close its presets submenu.
    private func showMoreMenu() {
        guard let window else { return }
        let actions = MenuActions()
        let menu = SidebarWorktreeMenu.entries(window: window, worktree: worktree, openSettings: openSettings, removing: $removing)
            .menu(actions: actions)
        isMenuOpen = true
        // popUp blocks until the menu closes, so `actions` lives long enough.
        moreAnchor.popUp(menu)
        isMenuOpen = false
    }
}

/// Animates the row's height together with the lines that open or close inside it.
///
/// The list applies a new row height in one step, and an animation on the row or the list only moves
/// what is drawn (macOS 27.3), so the rows below would jump. When the height itself animates, the list
/// follows it on every frame, along with the selection and the rows below.
private struct FollowedHeight: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Nil until the row was first laid out.
    @State private var height: CGFloat?

    func body(content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { new in
                withAnimation(height == nil || reduceMotion ? nil : Motion.disclosure) { height = new }
            }
            .modifier(MovingHeight(height: height ?? 0, isMeasured: height != nil))
    }
}

/// Like `frame(height:)`, but reports every height along an animation. The real one reports the final
/// height at once and only animates the drawing.
private struct MovingHeight: ViewModifier, Animatable {
    var height: CGFloat
    /// Until then the content's own height is used.
    let isMeasured: Bool

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func body(content: Content) -> some View {
        MovingHeightLayout(height: isMeasured ? height : nil) { content }
    }
}

private struct MovingHeightLayout: Layout {
    let height: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) else { return .zero }
        return CGSize(width: size.width, height: height ?? size.height)
    }

    /// From the top, so that the title stays where it is.
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// VoiceOver reads the metadata line as one element and can't reach the badge's button, so the
/// line gets an action for it.
private struct ShowPullRequestAction: ViewModifier {
    let variants: [[WorktreeRowContent.MetadataItem]]
    let action: (() -> Void)?

    func body(content: Content) -> some View {
        let showsBadge = variants.contains { items in
            items.contains { if case .pullRequest = $0 { true } else { false } }
        }
        content.accessibilityActions {
            if let action, showsBadge {
                Button("Show Pull Request", action: action)
            }
        }
    }
}

/// The compact second line: pull request, line counts, files, ahead and behind, agents.
struct SidebarMetadataLine: View {
    let items: [WorktreeRowContent.MetadataItem]
    /// Makes the pull request badge a button. Nil leaves it a plain label.
    var showPullRequest: (() -> Void)?
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Baseline, not center: symbols are taller than the digits and hang below them, so a
        // centered item with an icon sits lower than a text-only one like the line counts.
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            ForEach(items) { item in
                view(for: item)
                    .help(help(for: item))
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    /// On a selected row the background is the accent color, where green and red text would clash.
    private var isProminent: Bool { prominence == .increased }

    @ViewBuilder
    private func view(for item: WorktreeRowContent.MetadataItem) -> some View {
        switch item {
        case .pullRequest(let badge):
            Group {
                if let showPullRequest {
                    Button(action: showPullRequest) {
                        PullRequestBadgeLabel(badge: badge, isProminent: isProminent)
                    }
                    .buttonStyle(PullRequestBadgeButtonStyle(color: badge.color, isProminent: isProminent))
                } else {
                    PullRequestBadgeLabel(badge: badge, isProminent: isProminent)
                        .background(badge.color.opacity(PullRequestBadgeLabel.fill(isProminent: isProminent)), in: .capsule)
                }
            }
            .animation(reduceMotion ? nil : Motion.hover, value: badge)
            .fixedSize()
        case .diff(let insertions, let deletions):
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                if insertions > 0 {
                    Text(verbatim: "+\(insertions)")
                        .foregroundStyle(isProminent ? AnyShapeStyle(.secondary) : AnyShapeStyle(.green))
                        .countTransition(insertions, reduceMotion: reduceMotion)
                }
                if deletions > 0 {
                    Text(verbatim: "-\(deletions)")
                        .foregroundStyle(isProminent ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                        .countTransition(deletions, reduceMotion: reduceMotion)
                }
            }
            .fixedSize()
        case .changedFiles(let count):
            symbolAndCount("doc", count)
        case .aheadBehind(let ahead, let behind):
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                if ahead > 0 { symbolAndCount("arrow.up", ahead) }
                if behind > 0 { symbolAndCount("arrow.down", behind) }
            }
        case .folder(let name):
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Image(systemName: "folder")
                    .imageScale(.small)
                    .foregroundStyle(.tertiary)
                Text(name)
                    .truncationMode(.middle)
            }
        }
    }

    /// The numbers alone are cryptic, so each item explains itself on hover.
    private func help(for item: WorktreeRowContent.MetadataItem) -> String {
        switch item {
        case .pullRequest(let badge):
            badge.statusHelp.map { "\(badge.title) - \($0)" } ?? badge.title
        case .diff(let insertions, let deletions):
            insertions == 1
                ? String(localized: "1 line added, \(deletions) removed, not committed yet")
                : String(localized: "\(insertions) lines added, \(deletions) removed, not committed yet")
        case .changedFiles(let count):
            count == 1 ? String(localized: "1 file with uncommitted changes") : String(localized: "\(count) files with uncommitted changes")
        case .aheadBehind(let ahead, let behind):
            [
                ahead == 0 ? nil : ahead == 1 ? String(localized: "1 commit to push") : String(localized: "\(ahead) commits to push"),
                behind == 0 ? nil : behind == 1 ? String(localized: "1 commit to pull") : String(localized: "\(behind) commits to pull"),
            ].compactMap { $0 }.joined(separator: ", ")
        case .folder(let name):
            String(localized: "Folder \(name)")
        }
    }

    private func symbolAndCount(_ symbol: String, _ value: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Image(systemName: symbol)
                .imageScale(.small)
                .foregroundStyle(.tertiary)
            Text(value, format: .number)
                .countTransition(value, reduceMotion: reduceMotion)
        }
        .fixedSize()
    }
}

/// The badge without its capsule, which the button style draws darker on hover.
private struct PullRequestBadgeLabel: View {
    let badge: PullRequestBadge
    let isProminent: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Stronger on a selected row, where the capsule sits on the accent color.
    static func fill(isProminent: Bool) -> Double { isProminent ? 0.3 : 0.15 }

    var body: some View {
        HStack(spacing: 2) {
            if let symbol = badge.symbol {
                Image(systemName: symbol)
                    .imageScale(.small)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            Text(badge.title)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(isProminent ? AnyShapeStyle(.primary) : AnyShapeStyle(badge.color))
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
    }
}

/// Only the fill changes on hover and press. A change in size would move the rest of the line.
private struct PullRequestBadgeButtonStyle: ButtonStyle {
    let color: Color
    let isProminent: Bool

    func makeBody(configuration: Configuration) -> some View {
        Badge(configuration: configuration, color: color, isProminent: isProminent)
    }

    private struct Badge: View {
        let configuration: Configuration
        let color: Color
        let isProminent: Bool
        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var fill: Double {
            let base = PullRequestBadgeLabel.fill(isProminent: isProminent)
            if configuration.isPressed { return base + 0.18 }
            return isHovered ? base + 0.1 : base
        }

        var body: some View {
            configuration.label
                .background(color.opacity(fill), in: .capsule)
                .contentShape(.capsule)
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
                .animation(reduceMotion ? nil : Motion.hover, value: configuration.isPressed)
        }
    }
}

private extension View {
    /// Rolls the digits when a counter changes. The animation is keyed on the number and sits on
    /// the text alone, so a new count does not also animate the rest of the row.
    func countTransition(_ value: Int, reduceMotion: Bool) -> some View {
        contentTransition(.numericText(value: Double(value)))
            .animation(reduceMotion ? nil : Motion.change, value: value)
    }
}

/// A session or a run inside its worktree's row, shown when the worktree has more than one. A click picks the
/// session; the list itself only ever selects worktrees.
struct SidebarSessionRow: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(SidebarPeekModel.self) private var peek: SidebarPeekModel?
    let content: SessionRowContent
    let isInSelectedWorktree: Bool
    @Binding var renaming: RenameTarget?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sidebarDensity) private var density

    var body: some View {
        Button {
            window.select(session: content.id)
        } label: {
            HStack(spacing: 7) {
                Image(symbol: content.agent?.adapter.symbolName ?? OrchestratorTab.symbolName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(content.title)
                    .contentTransition(reduceMotion ? .identity : .interpolate)
                    .animation(reduceMotion ? nil : Motion.hover, value: content.title)
                    .font(.callout)
                    .fontWeight(isCurrent ? .medium : .regular)
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                // A session that was never started has nothing to report; a glyph on every such
                // line would only be noise.
                BackgroundTaskBadge(count: content.activity.backgroundTasks)
                SubagentBadge(count: content.activity.subagents.count)
                if content.activity.status != .notStarted {
                    StatusGlyph(activity: content.activity, isBesideBadges: true)
                        .controlSize(.mini)
                        .scaleEffect(0.85)
                }
            }
            .frame(height: density.sessionRowHeight)
            // Its own, as the row around it only animates for the session it is itself about. All of
            // it, since a machine out of reach changes the glyph and leaves the status as it was.
            .animation(reduceMotion ? nil : Motion.status, value: content.activity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // A run has nothing to peek at, so the row's own peek stays in charge over its line.
        .onHover { if content.agent != nil { peek?.hover(session: content.id, $0) } }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("sidebar.session")
        .contextMenu { SidebarSessionMenu(id: content.id, isRun: content.agent == nil, renaming: $renaming) }
    }

    private var isCurrent: Bool { isInSelectedWorktree && content.isFocused }
}

/// A session line's context menu. A separate view, so the line isn't redrawn for things only the menu
/// reads and the menu isn't rebuilt whenever the line is.
private struct SidebarSessionMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let id: UUID
    let isRun: Bool
    @Binding var renaming: RenameTarget?

    var body: some View {
        Button(isRun ? "Show Run" : "Show Session", systemImage: isRun ? OrchestratorTab.symbolName : "terminal") { window.select(session: id) }
        if let session = model.workspace.session(id: id) {
            Divider()
            SidebarMenuContent(entries: SessionMenuEntries.entries(window: window, session: session, renaming: $renaming) {
                window.select(session: id)
            })
        }
        if let tab = model.workspace.tab(showing: id) ?? model.workspace.tab(showingRun: id) {
            Divider()
            Button("Close Tab", systemImage: "xmark") { window.close(tab: tab.id) }
        }
    }
}

/// The row's context menu. Its hover "More" button shows the same entries as an AppKit menu.
struct SidebarWorktreeMenu: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.openSettings) private var openSettings
    let worktree: Worktree
    @Binding var removing: Worktree?

    var body: some View {
        SidebarMenuContent(entries: Self.entries(window: window, worktree: worktree, openSettings: openSettings, removing: $removing))
    }

    static func entries(
        window: WindowModel, worktree: Worktree, openSettings: OpenSettingsAction, removing: Binding<Worktree?>
    ) -> [SidebarMenuEntry] {
        let model = window.app
        var entries: [SidebarMenuEntry] = []
        // Sessions, scripts and the folder actions all need the folder to be there.
        let isMissing = model.missingWorktrees.contains(worktree.id)
        // The panel it opens shows the folders of this Mac.
        if isMissing, !worktree.path.isRemote {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Locate Folder…"), symbol: "questionmark.folder") {
                model.locateFolder(of: worktree.id)
            }))
            entries.append(.divider)
        }
        entries += NewSessionButtons.entries(model: model, worktree: worktree.id, openSettings: openSettings).disabled(isMissing)
        entries.append(.divider)
        if window.isOpenElsewhere(worktree.id) {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Go to Window"), symbol: "macwindow.on.rectangle") {
                window.goToWindow(showing: worktree.id)
            }))
        } else {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Open in New Window"), symbol: "macwindow.badge.plus") {
                model.openNewWindow(worktree: worktree.id)
            }))
        }
        entries.append(.divider)
        let project = model.project(ofWorktree: worktree.id)
        entries.append(.button(SidebarMenuButton(title: String(localized: "Run"), symbol: "play", isEnabled: !isMissing) {
            model.runProject(in: worktree.id)
        }))
        if project?.scripts.setupCommand != nil {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Run Setup Script"), symbol: "wrench.and.screwdriver", isEnabled: !isMissing) {
                model.runSetupScript(in: worktree.id)
            }))
        }
        entries.append(.divider)
        // The last status read outlives the folder.
        if !isMissing { entries += syncEntries(window: window, worktree: worktree.id) }
        entries += FolderActions.entries(model: model, folder: worktree.path, isMissing: isMissing)
        if worktree.branch != nil || model.gitState(for: worktree.id)?.status != nil {
            entries.append(.button(SidebarMenuButton(
                title: String(localized: "Switch Branch…"), symbol: "arrow.triangle.swap", isEnabled: model.isGitAvailable && !isMissing
            ) {
                window.showBranches(of: worktree.id)
            }))
            // Never possible in the primary checkout, so it is left out there rather than shown dimmed for good.
            if !worktree.isMain {
                entries.append(.button(SidebarMenuButton(title: String(localized: "Rename Branch…"), symbol: "pencil", isEnabled: model.canRenameBranch(worktree.id)) {
                    window.requestBranchName(for: worktree.id, purpose: .rename)
                }))
            }
        }
        if let branch = worktree.branch {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Copy Branch Name"), symbol: "arrow.triangle.branch") {
                model.copyToPasteboard(branch)
            }))
        }
        // Same source as the row's badge, so the item shows exactly when the badge does.
        if let pullRequest = model.gitState(for: worktree.id)?.pullRequest {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Show Pull Request #\(pullRequest.number)"), symbol: "arrow.triangle.pull") {
                model.showPullRequest(of: worktree.id, in: window)
            }))
            entries.append(.button(SidebarMenuButton(title: String(localized: "Open on \(pullRequest.host.displayName)"), symbol: "safari") {
                model.openWebLink(pullRequest.url, in: worktree.id)
            }))
            entries += fixFailingChecksEntries(model: model, worktree: worktree, pullRequest: pullRequest, isMissing: isMissing)
            entries += resolveConflictsEntries(model: model, worktree: worktree, pullRequest: pullRequest, isMissing: isMissing)
        }
        if model.hasUnread(in: worktree) {
            entries.append(.divider)
            entries.append(.button(SidebarMenuButton(title: String(localized: "Mark as Read"), symbol: "envelope.open") {
                model.markRead(worktree: worktree.id)
            }))
        }
        entries.append(.divider)
        if worktree.isMain {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Primary Checkout Can't Be Removed"), symbol: "lock", isEnabled: false) {}))
        } else {
            if worktree.path.isRemote {
                entries.append(.button(SidebarMenuButton(title: AppModel.noArchiveOnOtherMachines, symbol: "archivebox", isEnabled: false) {}))
            } else {
                entries.append(.button(SidebarMenuButton(title: String(localized: "Archive Worktree"), symbol: "archivebox", isEnabled: model.canArchive(worktree)) {
                    model.requestArchive(of: [worktree], in: window)
                }))
            }
            entries.append(.button(SidebarMenuButton(title: String(localized: "Remove Worktree…"), symbol: "trash", isDestructive: true) {
                removing.wrappedValue = worktree
            }))
        }
        return entries
    }

    /// Left out rather than disabled, as in the menu of several worktrees.
    private static func syncEntries(window: WindowModel, worktree id: Worktree.ID) -> [SidebarMenuEntry] {
        let model = window.app
        var entries: [SidebarMenuEntry] = []
        if model.canSync(.pull, id) {
            entries.append(.button(SidebarMenuButton(title: String(localized: "Pull"), symbol: "arrow.down") {
                model.sync(.pull, worktree: id, askingIn: window)
            }))
        }
        if model.canSync(.push, id) {
            entries.append(.button(SidebarMenuButton(title: model.pushTitle(id), symbol: model.pushPublishes(id) ? "icloud.and.arrow.up" : "arrow.up") {
                model.sync(.push, worktree: id, askingIn: window)
            }))
        }
        return entries.isEmpty ? [] : entries + [.divider]
    }

    /// Offered only while the feature is on and a check is failing, since that is what the agent is
    /// asked to fix.
    private static func fixFailingChecksEntries(
        model: AppModel, worktree: Worktree, pullRequest: GitPullRequest, isMissing: Bool
    ) -> [SidebarMenuEntry] {
        guard model.settings.pullRequestFixesEnabled, pullRequest.state == .open, case .failing = pullRequest.checkSummary else { return [] }
        return agentEntries(
            model: model, worktree: worktree, isMissing: isMissing, title: String(localized: "Fix Failing Checks"),
            newSessionTitle: { String(localized: "Fix Failing Checks in New \($0) Session") }, symbol: "wrench.adjustable"
        ) { model.fixFailingChecks(in: worktree.id, to: $0) }
    }

    /// Offered only while the feature is on and the host reports conflicts.
    private static func resolveConflictsEntries(
        model: AppModel, worktree: Worktree, pullRequest: GitPullRequest, isMissing: Bool
    ) -> [SidebarMenuEntry] {
        guard model.settings.pullRequestFixesEnabled, pullRequest.hasConflicts else { return [] }
        return agentEntries(
            model: model, worktree: worktree, isMissing: isMissing, title: String(localized: "Resolve Conflicts"),
            newSessionTitle: { String(localized: "Resolve Conflicts in New \($0) Session") }, symbol: "arrow.triangle.merge"
        ) { model.resolveConflicts(in: worktree.id, to: $0) }
    }

    /// An action that hands something to an agent. With one agent session the item goes straight to
    /// it; with several the user picks one, and with none it starts `promptAgent` and says so in
    /// the title. `newSessionTitle` gets the agent's name, whole, so each title stays one sentence.
    private static func agentEntries(
        model: AppModel, worktree: Worktree, isMissing: Bool, title: String, newSessionTitle: (String) -> String,
        symbol: String, send: @escaping (AgentSendTarget) -> Void
    ) -> [SidebarMenuEntry] {
        // Disabled until the last send has arrived, so a second click can't send the same text twice.
        let isEnabled = !isMissing && !model.isSendingPullRequestFeedback(in: worktree.id)
        let targets = model.reviewTargets(in: worktree)
        let agent = model.promptAgent(on: worktree.path.machineID)

        if targets.count == 1, let target = targets.first {
            return [.button(SidebarMenuButton(title: title, symbol: symbol, isEnabled: isEnabled) {
                send(.session(target.id))
            })]
        }
        if targets.isEmpty {
            guard let agent else { return [] }
            return [.button(SidebarMenuButton(title: newSessionTitle(agent.displayName), symbol: symbol, isEnabled: isEnabled) {
                send(.newSession)
            })]
        }
        var choices: [SidebarMenuEntry] = targets.map { target in
            .button(SidebarMenuButton(title: target.title, symbol: target.symbolName) { send(.session(target.id)) })
        }
        if let agent {
            choices.append(.divider)
            choices.append(.button(SidebarMenuButton(title: String(localized: "New \(agent.displayName) Session"), symbol: agent.symbolName) {
                send(.newSession)
            }))
        }
        return [.submenu(title: title, symbol: symbol, isEnabled: isEnabled, entries: choices)]
    }
}

/// The context menu of a row that is part of a multi-selection. No New Session here: each new
/// session would switch the window to it.
struct SidebarBatchMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let worktrees: [Worktree]

    var body: some View {
        let ids = worktrees.map(\.id)
        let pullable = ids.count { model.canSyncInBatch(.pull, $0) }
        let pushable = ids.count { model.canSyncInBatch(.push, $0) }
        // Left out rather than disabled when they would act on nothing, so no count reads "0".
        if pullable > 0 {
            Button(pullable == 1 ? "Pull 1 Worktree" : "Pull \(pullable) Worktrees", systemImage: "arrow.down") {
                model.sync(.pull, worktrees: ids)
            }
        }
        if pushable > 0 {
            Button(pushable == 1 ? "Push 1 Worktree" : "Push \(pushable) Worktrees", systemImage: "arrow.up") {
                model.sync(.push, worktrees: ids)
            }
        }
        if pullable > 0 || pushable > 0 { Divider() }
        if !worktrees.contains(where: \.path.isRemote) {
            Button("Show in Finder", systemImage: "folder") { model.revealInFinder(worktrees.map(\.path)) }
        }
        Button("Copy Paths", systemImage: "document.on.document") {
            model.copyToPasteboard(worktrees.map(\.path.pathOnItsMachine).joined(separator: "\n"))
        }
        let branches = worktrees.compactMap(\.branch)
        if !branches.isEmpty {
            Button(branches.count == 1 ? "Copy Branch Name" : "Copy Branch Names", systemImage: "arrow.triangle.branch") {
                model.copyToPasteboard(branches.joined(separator: "\n"))
            }
        }
        if worktrees.contains(where: model.hasUnread(in:)) {
            Divider()
            Button("Mark All as Read", systemImage: "envelope.open") {
                for id in ids { model.markRead(worktree: id) }
            }
        }
        let removable = worktrees.filter { !$0.isMain }
        if !removable.isEmpty {
            Divider()
            let archivable = removable.filter(model.canArchive)
            if !archivable.isEmpty {
                Button(archivable.count == 1 ? "Archive 1 Worktree" : "Archive \(archivable.count) Worktrees", systemImage: "archivebox") {
                    model.requestArchive(of: archivable, in: window)
                }
            }
            if removable.contains(where: \.path.isRemote) {
                Button(AppModel.noArchiveOnOtherMachines, systemImage: "archivebox") {}
                    .disabled(true)
            }
            Button(removable.count == 1 ? "Remove Worktree…" : "Remove \(removable.count) Worktrees…", systemImage: "trash", role: .destructive) {
                window.requestRemoval(of: removable)
            }
        }
    }
}

extension PullRequestBadge.Checks {
    var symbol: String {
        switch self {
        case .passing: "checkmark"
        case .running: "circle.dotted"
        case .failing: "xmark"
        }
    }
}

extension PullRequestBadge {
    /// One color for the whole badge, since a red cross on the green capsule clashed. A conflict
    /// outranks failing checks, as it is the headline of the Pull Request tab.
    var color: Color {
        if hasConflicts { return .orange }
        if case .failing = checks { return .red }
        return state.color
    }

    /// The one glyph before the number. A conflict replaces the checks glyph rather than joining it.
    var symbol: String? {
        hasConflicts ? "exclamationmark.triangle.fill" : checks?.symbol
    }
}

extension PullRequestBadge.State {
    var color: Color {
        switch self {
        case .open: .green
        case .draft: .secondary
        case .merged: .purple
        case .closed: .red
        }
    }
}

#if DEBUG
private enum WorktreeRowSamples {
    static let root = PreviewFixtures.root

    static let questionSession = Session(title: "Claude Code", agentTitle: "Rewrite onboarding copy", agent: .claude)
    static let doneSession = Session(title: "Codex", agentTitle: "Bump dependencies", agent: .codex)

    static let question = Worktree(
        path: root.appending(path: "orbit-worktrees/onboarding", directoryHint: .isDirectory),
        branch: "feat/onboarding-copy",
        sessions: [questionSession]
    )
    static let done = Worktree(
        path: root.appending(path: "orbit-worktrees/bump-deps", directoryHint: .isDirectory),
        branch: "chore/bump-deps",
        sessions: [doneSession]
    )
    static let plainFolder = Worktree(path: root.appending(path: "scratch", directoryHint: .isDirectory))
    static let missing = Worktree(
        path: root.appending(path: "orbit-worktrees/old-experiment", directoryHint: .isDirectory),
        branch: "feat/old-experiment"
    )

    static let worktrees = [
        PreviewFixtures.mainWorktree, PreviewFixtures.featureWorktree, PreviewFixtures.fixWorktree,
        question, done, plainFolder, missing,
    ]

    static func model() -> AppModel {
        let project = Project(name: "Orbit", folderURL: PreviewFixtures.mainWorktree.path, worktrees: worktrees)
        var activities = PreviewFixtures.activities
        activities[questionSession.id] = SessionActivity(
            status: .needsAttention(.question), unread: true, lastMessage: "Should the welcome screen mention pricing?"
        )
        activities[doneSession.id] = SessionActivity(status: .finished, lastMessage: "Updated 12 packages, tests pass", completedTurn: true)
        let model = AppModel(preview: Workspace(islands: [Island(name: "Work", projects: [project])]), activities: activities)
        model.showGitForPreview(PreviewFixtures.gitSummaries, pullRequests: PreviewFixtures.pullRequests)
        model.showGitForPreview(
            done.id,
            root: done.path,
            summary: GitSummary(branch: "chore/bump-deps", upstream: "origin/chore/bump-deps", ahead: 0, behind: 0, changedFiles: 0),
            pullRequest: PullRequestLookup(
                branch: "chore/bump-deps",
                pullRequest: GitPullRequest(
                    number: 117, url: URL(string: "https://github.com/example/orbit/pull/117")!,
                    title: String(localized: "Bump dependencies"), state: .merged, isDraft: false
                ),
                checkedAt: .now
            )
        )
        model.missingWorktrees = [missing.id]
        return model
    }
}

private struct WorktreeRowsPreview: View {
    @State private var model = WorktreeRowSamples.model()
    @State private var selection: Worktree.ID? = PreviewFixtures.mainWorktreeID

    var body: some View {
        List(selection: $selection) {
            ForEach(WorktreeRowSamples.worktrees) { worktree in
                // The stack looks redundant and is not. A row that is a custom view straight out of
                // a ForEach makes the canvas crash inside SwiftUI's outline list (macOS 27.2). A
                // container the list can count without running the row's body avoids that.
                HStack(spacing: 0) {
                    SidebarWorktreeRow(
                        worktree: worktree,
                        content: model.rowContent(for: worktree),
                        sessions: model.sessionRows(for: worktree),
                        isSelected: worktree.id == selection,
                        tint: .blue,
                        removing: .constant(nil),
                        renaming: .constant(nil)
                    )
                }
                .tag(worktree.id)
            }
        }
        .listStyle(.sidebar)
        .previewEnvironment(model)
    }
}

#Preview("Comfortable") {
    WorktreeRowsPreview()
        .frame(width: 260, height: 560)
}

#Preview("Compact") {
    WorktreeRowsPreview()
        .environment(\.sidebarDensity, .compact)
        .frame(width: 260, height: 460)
}

#Preview("Spacious") {
    WorktreeRowsPreview()
        .environment(\.sidebarDensity, .spacious)
        .frame(width: 260, height: 640)
}

#Preview("Narrow") {
    WorktreeRowsPreview()
        .frame(width: 190, height: 560)
}

#Preview("Dark") {
    WorktreeRowsPreview()
        .frame(width: 260, height: 560)
        .preferredColorScheme(.dark)
}

/// Single sessions whose result was read, and a run beside a session, which gets a line like one.
private struct ReadResultsPreview: View {
    @State private var model = Self.model()

    private static func worktree(_ branch: String) -> Worktree {
        Worktree(
            path: URL(filePath: "/Users/sam/Developer/orbit"), branch: branch, isMain: true,
            sessions: [Session(title: "Claude Code", agent: .claude)]
        )
    }

    private static func model() -> AppModel {
        let finished = worktree("feat/finished"), failed = worktree("fix/rate-limit"), crashed = worktree("fix/crashed")
        let idle = worktree("chore/never-ran"), mixed = worktree("feat/run-and-session")
        var failure = SessionActivity(status: .working)
        failure.apply(.turnFailed(message: "API Error: Rate limit reached"), isBeingViewed: true)
        failure.markViewed()
        let run = OrchestratorPreviews.runID
        let project = Project(name: "Orbit", folderURL: finished.path, worktrees: [finished, failed, crashed, idle, mixed])
        var workspace = Workspace(islands: [Island(name: "Work", projects: [project])])
        workspace.openTab(.orchestrator(runID: run), in: mixed.id, preview: false)
        let model = AppModel(preview: workspace, activities: [
            finished.sessions[0].id: SessionActivity(status: .finished, completedTurn: true),
            failed.sessions[0].id: failure,
            crashed.sessions[0].id: SessionActivity(status: .exited(code: 1)),
            mixed.sessions[0].id: SessionActivity(status: .finished, completedTurn: true),
            run: SessionActivity(status: .needsAttention(.question), unread: true, lastMessage: "Plan ready: 3 tasks"),
        ])
        model.orchestrator.add(.preview(.preview(.planProposed)), for: run)
        return model
    }

    var body: some View {
        List {
            ForEach(model.workspace.allWorktrees) { worktree in
                HStack(spacing: 0) {
                    SidebarWorktreeRow(
                        worktree: worktree, content: model.rowContent(for: worktree), sessions: model.sessionRows(for: worktree),
                        isSelected: false, tint: .blue, removing: .constant(nil), renaming: .constant(nil)
                    )
                }
            }
        }
        .listStyle(.sidebar)
        .previewEnvironment(model)
    }
}

#Preview("Read Results and a Run") {
    ReadResultsPreview()
        .frame(width: 260, height: 330)
}

// Outside a List, so the baselines of the line counts, icons and numbers can be checked on their own,
// zoomed in.
#Preview("Metadata Line") {
    SidebarMetadataLine(items: [
        .diff(insertions: 40, deletions: 9),
        .changedFiles(1),
        .aheadBehind(ahead: 2, behind: 1),
    ])
    .scaleEffect(3, anchor: .leading)
    .frame(width: 420, height: 80, alignment: .leading)
    .padding()
}
#endif
