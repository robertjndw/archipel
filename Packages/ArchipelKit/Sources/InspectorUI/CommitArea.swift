import AppKit
import GitKit
import SwiftUI
import UISupport

/// What the primary button says and whether it can be pressed.
struct CommitControl: Equatable {
    enum Mode: Equatable { case commit, commitAll }

    var mode: Mode
    var hasChanges: Bool
    /// git refuses to commit with unmerged paths, and "Commit All" would get around that by staging
    /// the files with their conflict markers still in them.
    var hasConflicts: Bool
    /// Whether the commit concludes a merge. It can do that without any change, when the merge was
    /// resolved to what the branch already had.
    var concludesMerge: Bool
    var isEnabled: Bool

    init(status: GitStatus, message: String, isBusy: Bool) {
        // With only entries listed that Commit All leaves alone there is nothing to commit.
        hasChanges = !status.staged.isEmpty || status.unstaged.contains(where: \.isStagedWithAll)
        concludesMerge = status.unfinishedOperation == .merge
        hasConflicts = status.unstaged.contains { $0.kind == .conflicted } || status.staged.contains { $0.kind == .conflicted }
        // With nothing staged, "Commit All" is the only thing a commit can mean.
        mode = status.staged.isEmpty && hasChanges ? .commitAll : .commit
        let hasMessage = !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        isEnabled = (hasChanges || concludesMerge) && hasMessage && !isBusy && !hasConflicts
    }

    var title: LocalizedStringKey {
        switch mode {
        case .commit: concludesMerge ? "Commit Merge" : "Commit"
        case .commitAll: "Commit All"
        }
    }
}

/// The Changes tab's view of the one sync rule, see `GitSyncState`.
typealias SyncState = GitSyncState

extension GitSyncState {
    var canPush: Bool { canPush(from: .changesTab) }

    var pushTitle: String { pushTitle(from: .changesTab) }

    /// Whether Publish goes to the host's name sheet instead of pushing. The host offers that only
    /// while the branch has a name it made up, and a branch with an upstream is past naming.
    func asksForBranchName(offered: Bool) -> Bool { offered && !isPublished }

    /// With an ellipsis while Publish opens the name sheet first.
    func pushTitle(asksForBranchName: Bool) -> String {
        asksForBranchName ? String(localized: "Publish Branch…") : pushTitle
    }

    var help: LocalizedStringKey {
        if isDetached { return "HEAD is detached. Check out a branch to push." }
        if !isPublished {
            guard let publishRemote else {
                return hasRemote
                    ? "None of this repository's remotes is named origin. Push from a terminal to choose one."
                    : "This repository has no remote."
            }
            if let goneUpstream { return "\(goneUpstream) no longer exists. Publish this branch to \(publishRemote) again." }
            return "Publish this branch to \(publishRemote)."
        }
        if behind > 0 {
            return "The branch is \(behind) behind \(upstream ?? "its upstream"). Pull first, otherwise git rejects the push."
        }
        let target = upstream ?? String(localized: "the upstream")
        switch ahead {
        case 0: return "Nothing to push."
        case 1: return "Push 1 commit to \(target)."
        default: return "Push \(ahead) commits to \(target)."
        }
    }

    /// A String, not a key, because it's also the menu trigger's AppKit tooltip.
    var summary: String {
        if isDetached { return String(localized: "Detached HEAD") }
        guard let upstream else {
            if let goneUpstream { return String(localized: "\(goneUpstream) no longer exists") }
            return hasRemote ? String(localized: "Not published") : String(localized: "No remote")
        }
        if upstreamIsBase { return String(localized: "Not published, \(ahead) ahead and \(behind) behind \(upstream)") }
        if ahead == 0 && behind == 0 { return String(localized: "Up to date with \(upstream)") }
        return String(localized: "\(ahead) ahead, \(behind) behind \(upstream)")
    }
}

/// The main button under the message. Like in VS Code it commits while there are changes and
/// otherwise offers pull, push or publish. Pull and push are always in the header's sync menu too.
enum PrimaryAction: Equatable {
    case commit(CommitControl)
    /// `ahead` is only nonzero for a diverged branch, usually after someone force-pushed.
    case pull(commits: Int, ahead: Int, isEnabled: Bool)
    case push(commits: Int, isEnabled: Bool)
    case publish(isEnabled: Bool)

    init(commit: CommitControl, sync: SyncState) {
        if commit.hasChanges || commit.concludesMerge {
            self = .commit(commit)
        } else if sync.needsPull {
            // Pull before push: git rejects a push to an upstream that has moved on.
            self = .pull(commits: sync.behind, ahead: sync.ahead, isEnabled: sync.canPull)
        } else if sync.promotesPush {
            self = sync.isPublished
                ? .push(commits: sync.ahead, isEnabled: sync.canPush)
                : .publish(isEnabled: sync.canPush)
        } else {
            // Nothing to do, or nothing to do by default. A disabled Commit looks less alarming
            // than a disabled Push.
            self = .commit(commit)
        }
    }

    var isEnabled: Bool {
        switch self {
        case .commit(let control): control.isEnabled
        case .pull(_, _, let isEnabled), .push(_, let isEnabled), .publish(let isEnabled): isEnabled
        }
    }

    /// While the button says Committed, a click is probably a late second click on Commit and must not push
    /// or pull. Another commit is fine, because the user has to type a new message for it first.
    var runsUnderCommittedMark: Bool { activity == .commit }

    /// Nothing to commit, pull or push.
    var isIdle: Bool {
        if case .commit(let control) = self { !control.hasChanges && !control.concludesMerge } else { false }
    }

    var activity: ChangesModel.Activity {
        switch self {
        case .commit: .commit
        case .pull: .pull
        case .push, .publish: .push
        }
    }

    // Spelled out instead of ^[…](inflect: true): the grammar engine takes "Commit" for a verb and
    // conjugates it, which gives "1 Commits" and "2 Commit", even when told it's a noun.
    var title: LocalizedStringKey {
        switch self {
        case .commit(let control): control.title
        case .pull(let commits, _, _): commits == 1 ? "Pull 1 Commit" : "Pull \(commits) Commits"
        case .push(let commits, _): commits == 1 ? "Push 1 Commit" : "Push \(commits) Commits"
        case .publish: "Publish Branch"
        }
    }

    /// Up for push, down for pull.
    var direction: SyncDirection {
        switch self {
        case .pull: .down
        case .commit, .push, .publish: .up
        }
    }

    var symbol: String? {
        switch self {
        case .commit: nil
        // A diverged branch shows just the two counts, VS Code style.
        case .pull(_, let ahead, _): ahead > 0 ? nil : "arrow.down"
        case .push: "arrow.up"
        case .publish: "icloud.and.arrow.up"
        }
    }
}

extension GitPullRequest {
    var symbol: String { state == .merged ? "arrow.triangle.merge" : "arrow.triangle.pull" }
}

/// Glass only while the button is enabled. A disabled glass button still draws a full-width
/// outline right under the message field, so while disabled it is only its dimmed title, at the
/// same height so nothing moves when it becomes enabled.
private struct PrimaryActionStyle: ViewModifier {
    let isEnabled: Bool

    /// The height of a large prominent glass button, so nothing below moves when it switches.
    private static let height: CGFloat = 29

    func body(content: Content) -> some View {
        if isEnabled {
            content.buttonStyle(.glassProminent)
        } else {
            content
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .frame(height: Self.height)
        }
    }
}

/// How far a suggested message has come into focus in the field.
private struct SuggestionReveal {
    var blur: CGFloat
    var opacity: Double

    static let settled = SuggestionReveal(blur: 0, opacity: 1)
}

private struct SuggestionArrival: Equatable {
    var model: ObjectIdentifier
    var count: Int
}

/// Clips the message field at the bottom of the glass, which is `inset` below the field. Nowhere
/// else, so the suggestion's blur still spreads past the field's other edges.
private struct BottomEdge: Shape {
    var inset: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX - 50, y: rect.minY - 50, width: rect.width + 100, height: rect.height + 50 + inset))
    }
}

/// Pinned under the file list: message, the primary action and the pull request control.
struct CommitArea: View {
    @Bindable var model: ChangesModel
    /// Set by the host (the Commit… command) to put the cursor in the message field.
    @Binding var focusRequest: Bool
    /// Called instead of publishing when the host wants the branch named first.
    var publishBranch: (() -> Void)? = nil
    /// Nil leaves the message field without its suggest button.
    var suggestMessage: ((_ root: URL, _ staged: Bool) async -> String?)? = nil
    var showPullRequest: () -> Void = {}
    /// Nil opens web pages in the default browser.
    var openURL: ((URL) -> Void)? = nil
    @FocusState private var messageFocused: Bool
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Push and pull get their flying arrow; a commit gets a brief checkmark in place of the spinner.
    @State private var showsCommitDone = false
    @State private var suggestionReveals = 0
    /// The message field's own height, see the frame around it. Nil until it is first measured.
    @State private var fieldHeight: CGFloat?

    /// What the line above the buttons is about, nil while there is none. The Changes tab animates
    /// it coming and going: an animation in here would leave the list above to jump.
    static func transferLine(of model: ChangesModel) -> GitTransfer? {
        guard let transfer = model.state.transfer, transfer.operation == .commit || transfer.output != nil else { return nil }
        return transfer
    }

    var body: some View {
        let action = model.primaryAction

        VStack(alignment: .leading, spacing: 8) {
            if let problem = model.state.missingPullRequestProblem {
                Text(verbatim: problem.localizedDescription)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("changes.pullRequestProblem")
                    .motionTransition(.risingDisclosure, reduced: .fadeIn)
            }
            HStack(alignment: .top, spacing: 6) {
                TextField("Commit message", text: $model.message, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    // Its own height whatever the frame below offers, so the text is laid out
                    // once at the new size and never squeezed while that frame animates.
                    .fixedSize(horizontal: false, vertical: true)
                    .focused($messageFocused)
                    .accessibilityIdentifier("changes.commitMessage")
                    // Only visual modifiers inside, so the field keeps its identity, focus and caret.
                    .keyframeAnimator(initialValue: SuggestionReveal.settled, trigger: suggestionReveals) { field, reveal in
                        field
                            .blur(radius: reveal.blur)
                            .opacity(reveal.opacity)
                    } keyframes: { _ in
                        KeyframeTrack(\.blur) {
                            LinearKeyframe(reduceMotion ? 0 : 3.5, duration: 0.01)
                            CubicKeyframe(0, duration: 0.35)
                        }
                        KeyframeTrack(\.opacity) {
                            LinearKeyframe(0.3, duration: 0.01)
                            CubicKeyframe(1, duration: reduceMotion ? 0.2 : 0.35)
                        }
                    }
                    // The field takes a new line at once and the room for it follows, clipped below.
                    // In a transaction after the keystroke's, so the text itself never animates.
                    // Not an `.animation` here: that would leave the list above to jump.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        let animation: Animation? = fieldHeight == nil || reduceMotion ? nil : Motion.disclosure
                        withAnimation(animation) { fieldHeight = height }
                    }
                    .frame(height: fieldHeight, alignment: .top)
                    .clipShape(BottomEdge(inset: 7))
                if let suggestMessage, model.commitControl.hasChanges {
                    suggestButton(suggestMessage)
                        // Its own animation, as `hasChanges` flips with the poll. The field's width
                        // jumps rather than following: a narrowing field rewraps its text every frame.
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.6)).animation(Motion.hover))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            // Half the one-line height (a 16pt line plus 7pt above and below), so a single
            // line is a capsule. Fixed rather than .capsule, which would keep rounding the
            // whole side as a longer message grows the field.
            .glassEffect(.regular, in: .rect(cornerRadius: 15))
            .disabled(model.activity == .commit)
            // `initial` too: the request usually arrives while the Changes tab is still being built.
            .onChange(of: focusRequest, initial: true) {
                guard focusRequest else { return }
                messageFocused = true
                focusRequest = false
            }
            // Typing is the answer to the question the suggestion was asked for.
            .onChange(of: model.message) {
                if model.isSuggestingMessage { model.cancelSuggestion() }
            }
            // The view outlives its model: switching worktrees hands it a new one whose count starts
            // over, which would set off the reveal on a restored draft if the count were the trigger.
            .onChange(of: SuggestionArrival(model: ObjectIdentifier(model), count: model.suggestionArrivals)) { old, new in
                guard old.model == new.model, new.count > old.count else { return }
                suggestionReveals += 1
                model.registerSuggestionUndo(with: undoManager)
            }

            if let transfer = Self.transferLine(of: model) {
                TransferLine(transfer: transfer, stop: model.state.stopTransfer)
                    .motionTransition(.risingDisclosure, reduced: .fadeIn)
            }

            // Same row and control size, otherwise the PR button ends up with a smaller radius.
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    primaryButton(action)
                    pullRequestButton(action)
                }
                .controlSize(.large)
                .animation(reduceMotion ? nil : Motion.change, value: model.pullRequest)
                .animation(reduceMotion ? nil : Motion.change, value: model.state.newPullRequestURL)
            }
        }
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func suggestButton(_ suggest: @escaping (_ root: URL, _ staged: Bool) async -> String?) -> some View {
        Button {
            model.suggestMessage(using: suggest)
        } label: {
            ZStack {
                // Under Reduce Motion the sparkles would only sit there, which reads as idle; the
                // indicator's moons still brighten in turn, which reads as work.
                if model.isSuggestingMessage && reduceMotion {
                    OrbitIndicator().controlSize(.small)
                } else {
                    Image(systemName: "sparkles")
                        .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: model.isSuggestingMessage)
                        .symbolEffect(.wiggle, value: reduceMotion ? 0 : model.suggestionMisses)
                }
            }
            // The size of the line beside it, so the spinner does not make the field taller.
            .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(model.isSuggestingMessage ? "Cancel the suggestion" : "Suggest a commit message")
        .accessibilityLabel("Suggest a commit message")
        .accessibilityIdentifier("changes.suggestMessage")
    }

    private func primaryButton(_ action: PrimaryAction) -> some View {
        let asksForName = model.syncState.asksForBranchName(offered: publishBranch != nil)
        return Button {
            guard !showsCommitDone || action.runsUnderCommittedMark else { return }
            if case .publish = action, asksForName, let publishBranch {
                publishBranch()
            } else {
                model.performPrimaryAction()
            }
        } label: {
            HStack(spacing: 6) {
                if showsCommitDone {
                    Image(systemName: "checkmark")
                        .transition(.symbolEffect)
                } else if let symbol = action.symbol {
                    SyncArrow(
                        systemName: symbol,
                        direction: action.direction,
                        isBusy: model.activity == action.activity,
                        completion: model.syncCompletion
                    )
                    .contentTransition(.symbolEffect(.replace))
                } else if model.activity == action.activity {
                    OrbitIndicator().controlSize(.small)
                }
                if showsCommitDone {
                    // The button already describes the next step by now ("Push 1 Commit"), and a
                    // checkmark beside that would read as the push having happened.
                    Text("Committed")
                } else if case .pull(let behind, let ahead, _) = action, ahead > 0 {
                    DivergedCounts(behind: behind, ahead: ahead)
                } else if let transfer = model.state.transfer, transfer.operation == action.activity {
                    Text(verbatim: transfer.title).monospacedDigit()
                } else if case .publish = action, asksForName {
                    Text(verbatim: model.syncState.pushTitle(asksForBranchName: true))
                } else {
                    Text(action.title)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .modifier(PrimaryActionStyle(isEnabled: action.isEnabled))
        .disabled(!action.isEnabled)
        .accessibilityIdentifier("changes.primaryAction")
        // Only while the field is focused and the button commits, so Cmd-Return never pushes.
        .keyboardShortcut(messageFocused && action.activity == .commit ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .help(help(for: action))
        // The digits roll when a count changes ("Push 3 Commits"). With Reduce Motion the words
        // change at once: fading them would also slide them to where the new ones are centered.
        .contentTransition(reduceMotion ? .interpolate : .numericText())
        .animation(reduceMotion ? nil : Motion.change, value: action)
        .animation(reduceMotion ? nil : Motion.change, value: model.state.transfer)
        .onChange(of: model.commitCompletions) {
            // The draft belonged to what is committed now, so Undo should reach past it. The count also
            // changes with the worktree, whose draft is then still there.
            if model.message.isEmpty { CommitMessageDrafts.shared.removeUndo(for: model.root, from: undoManager) }
            withAnimation(reduceMotion ? nil : Motion.change) { showsCommitDone = true }
        }
        // Keyed on the count, so a second commit while the mark is up restarts the wait.
        .task(id: model.commitCompletions) {
            guard showsCommitDone else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : Motion.change) { showsCommitDone = false }
        }
    }

    private func help(for action: PrimaryAction) -> LocalizedStringKey {
        switch action {
        case .commit(let control) where control.hasConflicts: "Resolve the merge conflicts and stage the files before committing."
        case .commit(let control) where control.concludesMerge:
            control.mode == .commitAll ? "Stages all changes, then concludes the merge with them." : "Concludes the merge."
        case .commit(let control): control.mode == .commitAll ? "Stages all changes, then commits them." : "Commits the staged changes."
        case .pull(let behind, let ahead, _) where ahead > 0:
            "The branch has diverged from \(model.syncState.upstream ?? "its upstream") (\(behind) behind, \(ahead) ahead) and can't be fast-forwarded. Rebase or merge in a terminal."
        case .pull: "Fast-forwards to \(model.syncState.upstream ?? "the upstream"). Never merges or rebases."
        case .push, .publish: model.syncState.help
        }
    }

    @ViewBuilder
    private func pullRequestButton(_ action: PrimaryAction) -> some View {
        if let pullRequest = model.pullRequest {
            Button(action: showPullRequest) {
                HStack(spacing: 4) {
                    // Not colored by state. Glass recolors tinted content for contrast, so the
                    // icon ended up a different color than the number.
                    Image(systemName: pullRequest.symbol)
                    Text(verbatim: pullRequest.displayNumber).monospacedDigit()
                }
            }
            .buttonStyle(.glass)
            .fixedSize()
            .help(pullRequest.title)
            .accessibilityLabel("Pull Request \(pullRequest.displayNumber)")
            .accessibilityIdentifier("changes.pullRequest")
            .transition(reduceMotion ? .fadeIn : .opacity.combined(with: .scale(scale: 0.8, anchor: .trailing)))
        } else if let page = model.state.newPullRequestURL {
            Button {
                if let openURL { openURL(page) } else { NSWorkspace.shared.open(page) }
            } label: {
                // The words only while there is nothing else to press: they don't fit beside a
                // commit or a push.
                if action.isIdle {
                    Label("Create Pull Request", systemImage: "arrow.triangle.pull")
                } else {
                    Image(systemName: "arrow.triangle.pull")
                }
            }
            .buttonStyle(.glass)
            .fixedSize()
            .help("Create a pull request for this branch in the browser")
            .accessibilityLabel("Create Pull Request")
            .accessibilityIdentifier("changes.createPullRequest")
            .transition(reduceMotion ? .fadeIn : .opacity.combined(with: .scale(scale: 0.8, anchor: .trailing)))
        }
    }
}

/// What a hook has printed last, and a way out for a commit. Pushes, pulls and fetches have theirs in the
/// header, next to their other controls.
private struct TransferLine: View {
    let transfer: GitTransfer
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: transfer.output ?? transfer.title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(transfer.output ?? transfer.title)
                .frame(maxWidth: .infinity, alignment: .leading)
            if transfer.operation == .commit {
                Button(transfer.stopTitle, systemImage: "xmark.circle.fill", action: stop)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(transfer.stopTitle)
                    .accessibilityIdentifier("changes.stopCommit")
            }
        }
        .padding(.horizontal, 10)
    }
}

/// Pull, push and fetch in the header next to Refresh, similar to Xcode's Integrate menu.
/// The label shows the ahead/behind counts.
///
/// Not a SwiftUI `Menu`: AppKit draws a menu's label as a static image, so symbol effects don't play,
/// and it only keeps the first label, which drops a count when the branch has diverged. A borderless
/// button looks like Refresh next to it and opens an NSMenu instead.
struct SyncMenu: View {
    let model: ChangesModel
    /// Called instead of publishing when the host wants the branch named first.
    var publishBranch: (() -> Void)? = nil
    @State private var anchor = MenuAnchor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sync = model.syncState
        let isEnabled = !(sync.isDetached && !sync.canFetch)

        HStack(spacing: 2) {
            if let transfer = model.state.transfer, transfer.operation != .commit {
                Button(transfer.stopTitle, systemImage: "xmark.circle.fill", action: model.state.stopTransfer)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(transfer.stopTitle)
                    .accessibilityIdentifier("changes.stopSync")
                    .motionTransition(.opacity, reduced: .fadeIn)
            }
            menuButton(sync, isEnabled: isEnabled)
        }
        .animation(reduceMotion ? nil : Motion.change, value: model.state.transfer.map { $0.operation != .commit })
    }

    private func menuButton(_ sync: SyncState, isEnabled: Bool) -> some View {
        let summary = model.state.transfer?.title ?? sync.summary
        return Button { showMenu(sync) } label: {
            label(sync)
                // Font and inset of a native menu button. The header itself uses callout.
                .font(.body)
                .padding(.horizontal, 3)
                .animation(reduceMotion ? nil : Motion.change, value: remoteActivity)
        }
        .buttonStyle(.borderless)
        // Monochrome like Refresh beside it.
        .foregroundStyle(.secondary)
        // Opens on mouse down like a native menu. The button underneath handles keyboard and VoiceOver.
        .overlay { MenuTrigger(anchor: anchor, tooltip: summary, isEnabled: isEnabled) { showMenu(sync) } }
        .fixedSize()
        .disabled(!isEnabled)
        .accessibilityLabel("Sync")
        .accessibilityValue(Text(summary))
    }

    private func showMenu(_ sync: SyncState) {
        guard let view = anchor.view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionMenuItem(String(localized: "Pull"), symbol: "arrow.down", isEnabled: sync.canPull, action: model.pull))
        let asksForName = sync.asksForBranchName(offered: publishBranch != nil)
        let push = asksForName ? publishBranch ?? model.push : model.push
        menu.addItem(ActionMenuItem(sync.pushTitle(asksForBranchName: asksForName), symbol: sync.isPublished ? "arrow.up" : "icloud.and.arrow.up", isEnabled: sync.canPush, action: push))
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(String(localized: "Fetch"), symbol: "arrow.triangle.2.circlepath", isEnabled: sync.canFetch, action: model.fetch))
        // 9 pt below the button is where a native pull-down puts its menu.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 9 : -9), in: view)
    }

    /// Commit progress already shows on the bottom button.
    private var remoteActivity: ChangesModel.Activity? {
        model.activity == .commit ? nil : model.activity
    }

    @ViewBuilder
    private func label(_ sync: SyncState) -> some View {
        ZStack {
            if let activity = remoteActivity {
                HStack(spacing: 4) {
                    ActivitySymbol(activity: activity, completion: model.syncCompletion)
                    if let percentage = model.state.transfer?.percentage {
                        Text(verbatim: percentage)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .motion(Motion.change, value: percentage)
                    }
                }
                    // Fades out rather than vanishing. A sent-off arrow is already invisible, but the
                    // fetch symbol and the arrow of a push or pull that failed are not, and would
                    // leave the label empty until the delayed idle label comes in.
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            } else {
                idleLabel(sync)
                    // Around both of its branches, so the first commit ahead (or the last one
                    // pushed) crossfades between the counts and the plain icon instead of swapping
                    // them in one frame.
                    .animation(reduceMotion ? nil : Motion.change, value: sync)
                    // Delayed so it doesn't overlap the arrow flying off.
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.8)).animation(.smooth(duration: 0.3).delay(0.15)),
                        removal: .identity
                    ))
            }
        }
    }

    @ViewBuilder
    private func idleLabel(_ sync: SyncState) -> some View {
        if sync.ahead > 0 || sync.behind > 0 {
            HStack(spacing: 6) {
                if sync.behind > 0 { Label(String(sync.behind), systemImage: "arrow.down") }
                if sync.ahead > 0 { Label(String(sync.ahead), systemImage: "arrow.up") }
            }
            .labelStyle(SyncCountLabelStyle())
            .contentTransition(.numericText())
        } else {
            Image(systemName: "arrow.up.arrow.down")
        }
    }
}

/// Lets the button reach the AppKit view it should open its menu from.
@MainActor
final class MenuAnchor {
    weak var view: NSView?
}

/// Sits on top of a button and opens its menu on mouse down, like a native pull-down.
struct MenuTrigger: NSViewRepresentable {
    let anchor: MenuAnchor
    let tooltip: String
    /// SwiftUI's `disabled` doesn't reach AppKit views, so the trigger checks this itself.
    let isEnabled: Bool
    let open: () -> Void

    final class TriggerView: NSView {
        var open: () -> Void = {}
        var isEnabled = true
        override func mouseDown(with event: NSEvent) {
            if isEnabled { open() }
        }
        // Not focusable or visible to VoiceOver: the SwiftUI button underneath covers both.
        override func isAccessibilityElement() -> Bool { false }
    }

    func makeNSView(context: Context) -> TriggerView { TriggerView() }

    func updateNSView(_ view: TriggerView, context: Context) {
        view.open = open
        view.isEnabled = isEnabled
        view.toolTip = tooltip
        anchor.view = view
    }
}

final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String, isEnabled: Bool, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(runHandler), keyEquivalent: "")
        target = self
        // Agent logos come from the app's asset catalog, not SF Symbols.
        image = NSImage(symbolName: symbol, bundle: .main, variableValue: 0)
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        self.isEnabled = isEnabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func runHandler() { handler() }
}

/// Shown instead of a spinner while a remote action runs.
private struct ActivitySymbol: View {
    let activity: ChangesModel.Activity
    let completion: SyncCompletion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch activity {
        case .fetch:
            Image(systemName: "arrow.triangle.2.circlepath")
                .symbolEffect(.rotate.clockwise.wholeSymbol, options: .repeat(.continuous), isActive: !reduceMotion)
        case .pull:
            SyncArrow(systemName: "arrow.down", direction: .down, isBusy: true, completion: completion)
        case .push, .commit:
            SyncArrow(systemName: "arrow.up", direction: .up, isBusy: true, completion: completion)
        }
    }
}

enum SyncDirection: Equatable { case up, down }

/// A push or pull that just landed.
struct SyncCompletion: Equatable {
    var count: Int
    var direction: SyncDirection
}

/// Wiggles while its action runs and flies off in its direction when the action succeeds. By the time
/// the model is idle the label has usually dropped the arrow; if it hasn't, the arrow comes back.
struct SyncArrow: View {
    let systemName: String
    let direction: SyncDirection
    let isBusy: Bool
    let completion: SyncCompletion

    /// Crouch plus flight. The model waits this long before refreshing so the arrow can leave.
    static let sendOffDuration = Duration.milliseconds(450)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = Phase.resting

    private enum Phase { case resting, crouched, sent }

    var body: some View {
        Image(systemName: systemName)
            .symbolEffect(direction == .up ? .wiggle.up : .wiggle.down, options: .repeat(.continuous), isActive: isBusy && phase == .resting && !reduceMotion)
            .offset(y: direction == .up ? offset : -offset)
            .scaleEffect(phase == .sent ? 0.7 : 1, anchor: direction == .up ? .bottom : .top)
            .blur(radius: phase == .sent ? 1 : 0)
            .opacity(phase == .sent ? 0 : 1)
            // The primary button swaps between the pull and push arrow, so only fly off when the
            // finished action went this arrow's way.
            .onChange(of: completion) {
                guard completion.direction == direction else { return }
                sendOff()
            }
            .onChange(of: isBusy) {
                guard !isBusy, phase != .resting else { return }
                withAnimation(reduceMotion ? .easeOut(duration: 0.25) : .smooth(duration: 0.3)) { phase = .resting }
            }
    }

    private var offset: CGFloat {
        switch phase {
        case .resting: 0
        case .crouched: 1.5
        case .sent: reduceMotion ? 0 : -14
        }
    }

    private func sendOff() {
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.25)) { phase = .sent }
            return
        }
        withAnimation(.easeOut(duration: 0.12)) {
            phase = .crouched
        } completion: {
            // Ease in, so it speeds up as it leaves.
            withAnimation(.timingCurve(0.5, 0, 0.75, 0.4, duration: 0.32)) { phase = .sent }
        }
    }
}

/// Same look as the sync menu's label.
private struct DivergedCounts: View {
    let behind: Int
    let ahead: Int

    var body: some View {
        // Full-size arrows, so the button doesn't look smaller than its Push and Pull variants.
        HStack(spacing: 6) {
            Label(String(behind), systemImage: "arrow.down")
            Label(String(ahead), systemImage: "arrow.up")
        }
        .labelStyle(SyncCountLabelStyle())
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(behind) to pull, \(ahead) to push")
    }
}

/// Full-size arrow, spaced like the image and title of a native button.
private struct SyncCountLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}

#if DEBUG
@MainActor
private func previewCommitArea(_ title: String, _ model: ChangesModel) -> some View {
    PreviewVariant(title) {
        CommitArea(model: model, focusRequest: .constant(false))
    }
}

#Preview("Commit") {
    ScrollView {
        VStack(alignment: .leading, spacing: 8) {
            previewCommitArea("Staged changes, no message", .previewSample(PreviewSamples.stagedOnly))
            previewCommitArea("Staged changes, message", .previewSample(PreviewSamples.stagedOnly, message: "Fix the session switcher"))
            previewCommitArea("Nothing staged: commits everything", .previewSample(PreviewSamples.unstagedOnly, message: "Fix the session switcher"))
            previewCommitArea("Long message", .previewSample(
                PreviewSamples.stagedOnly,
                message: "Fix the session switcher\n\nThe list kept sessions that had already closed, so picking one opened an empty pane. Forget a session as soon as its process exits."
            ))
            PreviewVariant("Suggest button") {
                CommitArea(model: .previewSample(PreviewSamples.stagedOnly), focusRequest: .constant(false), suggestMessage: { _, _ in nil })
            }
            PreviewVariant("Suggesting") {
                CommitArea(model: .previewSuggesting(PreviewSamples.stagedOnly), focusRequest: .constant(false), suggestMessage: { _, _ in nil })
            }
            previewCommitArea("Committing", .previewSample(PreviewSamples.stagedOnly, message: "Fix the session switcher", activity: .commit))
        }
        .padding(.vertical)
    }
    .frame(width: 300, height: 640)
    .background(Color.inspectorBackground)
}

#Preview("Sync and Pull Request") {
    ScrollView {
        VStack(alignment: .leading, spacing: 8) {
            previewCommitArea("Clean, up to date", .previewSample(PreviewSamples.synced()))
            previewCommitArea("Behind", .previewSample(PreviewSamples.synced(behind: 3)))
            previewCommitArea("Diverged", .previewSample(PreviewSamples.synced(ahead: 2, behind: 3)))
            previewCommitArea("Ahead, open pull request", .previewSample(PreviewSamples.synced(ahead: 1), pullRequest: PreviewSamples.pullRequest(.open)))
            previewCommitArea("Pushing, draft pull request", .previewSample(
                PreviewSamples.synced(ahead: 2), activity: .push, pullRequest: PreviewSamples.pullRequest(.open, isDraft: true)
            ))
            previewCommitArea("Pushing for a while", .previewSample(PreviewSamples.synced(ahead: 2), activity: .push, progress: .fromServer(0.4)))
            previewCommitArea("Tracks its base", .previewSample(
                GitStatus(branch: "feat/login", staged: [], unstaged: [], upstream: "origin/main", ahead: 1, behind: 2, upstreamIsBase: true)
            ))
            previewCommitArea("Not published", .previewSample(PreviewSamples.synced(upstream: nil)))
            previewCommitArea("Upstream deleted", .previewSample(
                GitStatus(branch: "fix/login", staged: [], unstaged: [], goneUpstream: "origin/fix/login")
            ))
            previewCommitArea("Merged pull request", .previewSample(PreviewSamples.synced(), pullRequest: PreviewSamples.pullRequest(.merged)))
        }
        .padding(.vertical)
    }
    .frame(width: 300, height: 760)
    .background(Color.inspectorBackground)
}

#Preview("Slow Hooks") {
    VStack(alignment: .leading, spacing: 8) {
        previewCommitArea("Committing for a while", .previewSample(
            PreviewSamples.stagedOnly, message: "Fix the session switcher", activity: .commit, progress: .output("Running tests in ArchipelKit (214 of 1,380)")
        ))
        previewCommitArea("Pushing, slow hook", .previewSample(PreviewSamples.synced(ahead: 2), activity: .push, progress: .output("husky - running pre-push hook")))
    }
    .padding(.vertical)
    .frame(width: 300)
    .background(Color.inspectorBackground)
}

#Preview("No Pull Request Yet") {
    VStack(alignment: .leading, spacing: 8) {
        previewCommitArea("Published, no pull request", .previewSample(
            PreviewSamples.synced(upstream: "origin/feat/login", branch: "feat/login"), lookup: PreviewSamples.noPullRequest
        ))
        previewCommitArea("Ahead, no pull request", .previewSample(
            PreviewSamples.synced(ahead: 1, upstream: "origin/feat/login", branch: "feat/login"), lookup: PreviewSamples.noPullRequest
        ))
        previewCommitArea("Signed out of GitHub", .previewSample(
            PreviewSamples.synced(upstream: "origin/feat/login", branch: "feat/login"), lookup: PreviewSamples.signedOut
        ))
    }
    .padding(.vertical)
    .frame(width: 300)
    .background(Color.inspectorBackground)
}

#Preview("Sync and Pull Request, Dark") {
    VStack(alignment: .leading, spacing: 8) {
        previewCommitArea("Ahead, open pull request", .previewSample(PreviewSamples.synced(ahead: 1), pullRequest: PreviewSamples.pullRequest(.open)))
        previewCommitArea("Staged changes, message", .previewSample(PreviewSamples.stagedOnly, message: "Fix the session switcher"))
    }
    .padding(.vertical)
    .frame(width: 300)
    .background(Color.inspectorBackground)
    .preferredColorScheme(.dark)
}

// Runs on a loop since the canvas doesn't take clicks for this preview.
#Preview("Push Send-Off") {
    @Previewable @State var pushes = SyncCompletion(count: 0, direction: .up)
    @Previewable @State var isBusy = false

    Button {} label: {
        HStack(spacing: 6) {
            SyncArrow(systemName: "arrow.up", direction: .up, isBusy: isBusy, completion: pushes)
            Text("Push 2 Commits")
        }
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(.glassProminent)
    .controlSize(.large)
    .padding()
    .frame(width: 300)
    .task {
        while !Task.isCancelled {
            isBusy = true
            try? await Task.sleep(for: .seconds(1.5))
            pushes.count += 1
            try? await Task.sleep(for: .seconds(1))
            isBusy = false
            try? await Task.sleep(for: .seconds(1.5))
        }
    }
}

#Preview("Sync Menu") {
    VStack(alignment: .leading, spacing: 12) {
        PreviewVariant("Up to date") { SyncMenu(model: .previewSample(PreviewSamples.synced())) }
        PreviewVariant("2 ahead, 3 behind") { SyncMenu(model: .previewSample(PreviewSamples.synced(ahead: 2, behind: 3))) }
        PreviewVariant("Fetching") { SyncMenu(model: .previewSample(PreviewSamples.synced(), activity: .fetch)) }
        PreviewVariant("Pulling") { SyncMenu(model: .previewSample(PreviewSamples.synced(behind: 3), activity: .pull)) }
        PreviewVariant("Fetching for a while") { SyncMenu(model: .previewSample(PreviewSamples.synced(), activity: .fetch, progress: .fromServer(0.4))) }
        PreviewVariant("Pushing for a while") { SyncMenu(model: .previewSample(PreviewSamples.synced(ahead: 1), activity: .push, progress: .fromMachine(bytes: 12_000_000))) }
        PreviewVariant("Detached, no remote") { SyncMenu(model: .previewSample(PreviewSamples.synced(upstream: nil, branch: nil), hasRemote: false)) }
    }
    .padding()
}
#endif
