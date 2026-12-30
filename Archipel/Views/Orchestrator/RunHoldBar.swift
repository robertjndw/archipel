import AppKit
import ArchipelCore
import SwiftUI
import UISupport

/// The bars under the detail: why the run is not moving and what can be done about it, rows
/// waiting for a permission, a draft plan that has news, and a save that failed. Each is a
/// `BottomActionBar`, the line the app puts under a session that ended.
struct RunBars: View, Equatable {
    let engine: RunEngine
    let hold: RunHold?
    let phase: RunPhase
    /// Paused by the user, with a turn still finishing.
    let isPausing: Bool
    let recordsCommits: Bool
    let canFixCheckpoint: Bool
    let canRevisePlan: Bool
    /// Why Start Run was refused, when nothing else on screen says it.
    let planProblems: [String]
    let draftEdited: Bool
    let newerProposalAvailable: Bool
    let persistenceError: String?
    /// Whether a planner session is open for the user to answer the planner in.
    let plannerIsOpen: Bool
    /// The titles the messages name, looked up once so the bar does not hold the whole run.
    let names: [String: String]
    /// Rows asking for a permission that no other bar names, the first one's title with them.
    let waitingForPermission: [RunItemID]
    let firstWaitingTitle: String?
    let selection: RunItemID
    /// The row whose conversation is on screen, if any.
    let shownTranscript: RunItemID?
    let select: (RunItemID) -> Void
    /// Opens the sheet that asks what the planner should change.
    let requestChanges: () -> Void
    let switchBack: (String) -> Void
    let showTranscript: (RunItemID) -> Void
    /// Selects a row and follows the work again from there.
    let follow: (RunItemID) -> Void

    nonisolated static func == (lhs: RunBars, rhs: RunBars) -> Bool {
        lhs.engine === rhs.engine && lhs.hold == rhs.hold && lhs.phase == rhs.phase && lhs.draftEdited == rhs.draftEdited
            && lhs.newerProposalAvailable == rhs.newerProposalAvailable && lhs.persistenceError == rhs.persistenceError
            && lhs.plannerIsOpen == rhs.plannerIsOpen && lhs.names == rhs.names && lhs.waitingForPermission == rhs.waitingForPermission
            && lhs.firstWaitingTitle == rhs.firstWaitingTitle && lhs.selection == rhs.selection
            && lhs.shownTranscript == rhs.shownTranscript && lhs.isPausing == rhs.isPausing && lhs.recordsCommits == rhs.recordsCommits
            && lhs.canFixCheckpoint == rhs.canFixCheckpoint && lhs.canRevisePlan == rhs.canRevisePlan && lhs.planProblems == rhs.planProblems
    }

    /// Optional, so the previews can go without one.
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The height the bars take below the detail, which trails their own height while it animates.
    @State private var shownHeight: CGFloat = 0
    /// Nil until the bars are first measured, so bars already there when the detail appears do not
    /// slide in.
    @State private var measuredWidth: CGFloat?

    var body: some View {
        bars
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                // A new width is the pane being resized, which can rewrap a message: the bars
                // follow that at once rather than trail behind the window's edge.
                let isResize = measuredWidth.map { abs($0 - size.width) >= 0.5 } ?? true
                if measuredWidth != size.width { measuredWidth = size.width }
                withAnimation(reduceMotion || isResize ? nil : Motion.disclosure) { shownHeight = size.height }
            }
            .modifier(BarsReveal(height: shownHeight, isMeasured: measuredWidth != nil))
    }

    private var bars: some View {
        VStack(spacing: 0) {
            if let persistenceError {
                RunActionBar(
                    message: String(localized: "This run couldn't be saved, so it has stopped. \(persistenceError)"),
                    systemImage: "exclamationmark.triangle",
                    actions: [RunBarAction(String(localized: "Try Again"), id: "orchestrator.action.saveAgain", isProminent: true) { engine.retryPersistence() }]
                )
                .transition(reduceMotion ? .fadeIn : .opacity)
            }
            if phase == .awaitingPlanApproval {
                if let problem = planProblems.first {
                    RunActionBar(message: startRefusal(problem), systemImage: "exclamationmark.triangle", actions: [])
                        .transition(reduceMotion ? .fadeIn : .opacity)
                }
                if newerProposalAvailable {
                    RunActionBar(
                        message: String(localized: "The planner proposed a newer plan after you made changes."),
                        systemImage: "arrow.triangle.2.circlepath",
                        actions: [
                            RunBarAction(String(localized: "Keep My Edits"), id: "orchestrator.action.keepEdits") { engine.keepDraftEdits() },
                            RunBarAction(String(localized: "Use the New Plan"), id: "orchestrator.action.useNewPlan", isProminent: true) { engine.revertDraft() },
                        ]
                    )
                    .transition(reduceMotion ? .fadeIn : .opacity)
                } else if draftEdited {
                    RunActionBar(
                        message: String(localized: "You changed the planner's plan."),
                        systemImage: "pencil",
                        actions: [RunBarAction(String(localized: "Revert to Proposed Plan"), id: "orchestrator.action.revert") { engine.revertDraft() }]
                    )
                    .transition(reduceMotion ? .fadeIn : .opacity)
                }
            }
            if let first = waitingForPermission.first {
                let follow = follow
                RunActionBar(
                    message: waitingForPermission.count == 1
                        ? String(localized: "\(firstWaitingTitle ?? String(localized: "An item")) is waiting for your permission.")
                        : String(localized: "\(waitingForPermission.count) items are waiting for your permission."),
                    systemImage: "hand.raised",
                    actions: [RunBarAction(String(localized: "Show"), id: "orchestrator.action.showPermission", isProminent: true) { follow(first) }]
                )
                .transition(reduceMotion ? .fadeIn : .opacity)
            }
            if let hold {
                RunActionBar(message: message(for: hold), systemImage: symbol(for: hold), actions: actions(for: hold))
                    .id(HoldKind(hold))
                    .transition(reduceMotion ? .fadeIn : .opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: persistenceError != nil)
        .animation(reduceMotion ? nil : Motion.disclosure, value: hold.map(HoldKind.init))
        .animation(reduceMotion ? nil : Motion.disclosure, value: newerProposalAvailable)
        .animation(reduceMotion ? nil : Motion.disclosure, value: draftEdited)
        .animation(reduceMotion ? nil : Motion.disclosure, value: isPausing)
        .animation(reduceMotion ? nil : Motion.disclosure, value: planProblems)
        .animation(reduceMotion ? nil : Motion.disclosure, value: waitingForPermission.isEmpty)
    }

    private func startRefusal(_ problem: String) -> String {
        switch planProblems.count {
        case 1: String(localized: "The run can't start yet. \(problem)")
        case 2: String(localized: "The run can't start yet. \(problem) There is 1 more problem.")
        default: String(localized: "The run can't start yet. \(problem) There are \(planProblems.count - 1) more problems.")
        }
    }

    // MARK: Holds

    private func task(_ id: String) -> String { names["task:" + id] ?? id }
    private func milestone(_ id: String) -> String { names["milestone:" + id] ?? id }

    private func message(for hold: RunHold) -> String {
        // Inside the run's tab the question itself is one click away in the task's chat, so the
        // bar points there instead of quoting it the way announcements outside the tab do.
        if case .blocker(let id, _) = hold {
            return String(localized: "\(task(id)) has a question for you. Answer it in the task's chat.")
        }
        if hold == .userPaused, isPausing { return String(localized: "The run pauses once the work under way is done.") }
        return hold.message(taskTitle: task, milestoneTitle: milestone)
    }

    private func symbol(for hold: RunHold) -> String {
        switch hold {
        case .userPaused, .interrupted: "pause.circle"
        case .blocker, .plannerNeedsUser: "questionmark.bubble"
        case .signOff: "checkmark.seal"
        case .stalled: "hourglass"
        case .limit: "gauge.with.needle"
        case .reviewCapReached: "exclamationmark.bubble"
        case .checkFailed: "xmark.circle"
        case .checkpointFailed, .agentUnavailable: "exclamationmark.triangle"
        case .branchChanged: "arrow.triangle.branch"
        }
    }

    private func actions(for hold: RunHold) -> [RunBarAction] {
        let engine = engine
        let resume = { (title: String) in
            RunBarAction(title, id: "orchestrator.action.resume", isProminent: true) { engine.resume() }
        }
        let retry = { (id: String, prominent: Bool) in
            RunBarAction(String(localized: "Retry Task"), id: "orchestrator.action.retry", isProminent: prominent) { engine.retry(taskID: id) }
        }
        let requestChanges = requestChanges
        let revise = RunBarAction(String(localized: "Ask Planner to Revise…"), id: "orchestrator.action.revise") { requestChanges() }
        switch hold {
        case .limit(.sessions), .limit(.replans):
            // Resume raises these limits for the run, so the button says what it does.
            return [resume(String(localized: "Allow More"))]
        case .userPaused where isPausing:
            return [
                RunBarAction(String(localized: "Pause Now"), id: "orchestrator.action.pauseNow") { engine.pause(now: true) },
                resume(String(localized: "Resume")),
            ]
        case .agentUnavailable(role: .worker, _) where canRevisePlan:
            return [revise, resume(String(localized: "Resume"))]
        case .userPaused, .interrupted, .limit, .agentUnavailable:
            return [resume(String(localized: "Resume"))]
        case .blocker(let id, _):
            var actions = [revise, retry(id, false)]
            // Last, so it is the one that stays beside the menu when the bar is narrow.
            if shownTranscript != .task(id) {
                let showTranscript = showTranscript
                actions.append(RunBarAction(String(localized: "Answer"), id: "orchestrator.action.answer", isProminent: true) { showTranscript(.task(id)) })
            }
            return actions
        case .signOff:
            return [
                RunBarAction(String(localized: "Show Changes"), id: "orchestrator.action.changes") { RunWorkspaceActions.showChanges(in: window) },
                RunBarAction(String(localized: "Request Changes…"), id: "orchestrator.action.requestChanges") { requestChanges() },
                RunBarAction(String(localized: "Continue"), id: "orchestrator.action.continue", isProminent: true) { engine.signOff() },
            ]
        case .stalled(let id):
            let again = id.isEmpty
                ? RunBarAction(String(localized: "Start Over"), id: "orchestrator.action.startOver") { engine.startOver() }
                : retry(id, false)
            return [again, resume(String(localized: "Keep Waiting"))]
        case .reviewCapReached:
            return [
                RunBarAction(String(localized: "Show Changes"), id: "orchestrator.action.changes") { RunWorkspaceActions.showChanges(in: window) },
                RunBarAction(String(localized: "Continue Anyway"), id: "orchestrator.action.continue") { engine.resume() },
                RunBarAction(String(localized: "Fix and Review Again"), id: "orchestrator.action.fixFindings", isProminent: true) { engine.fixFindings() },
            ]
        case .checkFailed(let id):
            return [
                revise,
                RunBarAction(String(localized: "Accept Anyway"), id: "orchestrator.action.accept") { engine.accept(taskID: id) },
                RunBarAction(String(localized: "Add Fix Task"), id: "orchestrator.action.fix") { engine.addFixTask(for: id) },
                retry(id, true),
            ]
        case .checkpointFailed:
            var actions: [RunBarAction] = []
            if recordsCommits {
                actions.append(RunBarAction(String(localized: "Use Snapshots Instead"), id: "orchestrator.action.useSnapshots") { engine.useSnapshots() })
            }
            if canFixCheckpoint {
                actions.append(RunBarAction(String(localized: "Let an Agent Fix It"), id: "orchestrator.action.fixCheckpoint") { engine.fixCheckpoint() })
            }
            return actions + [resume(String(localized: "Try Again"))]
        case .branchChanged(let expected, _):
            let switchBack = switchBack
            return [
                RunBarAction(String(localized: "Continue Here"), id: "orchestrator.action.continueOnBranch") { engine.continueOnBranch() },
                RunBarAction(String(localized: "Switch Back"), id: "orchestrator.action.switchBack", isProminent: true) { switchBack(expected) },
            ]
        case .plannerNeedsUser:
            // With the planner's chat gone (after a relaunch that could not reopen it, say) there
            // is nowhere to answer; Resume reopens it or starts a fresh planner.
            guard plannerIsOpen else { return [resume(String(localized: "Resume"))] }
            guard selection != .planner else { return [] }
            let select = select
            return [RunBarAction(String(localized: "Show Planner"), id: "orchestrator.action.show", isProminent: true) { select(.planner) }]
        }
    }

    /// Which hold it is, without what it carries, so a new question for the same hold does not
    /// fade the bar out and in.
    private enum HoldKind: Hashable {
        case userPaused, interrupted, blocker, signOff, stalled, limit, reviewCapReached, checkFailed
        case checkpointFailed, agentUnavailable, plannerNeedsUser, branchChanged

        init(_ hold: RunHold) {
            self = switch hold {
            case .userPaused: .userPaused
            case .interrupted: .interrupted
            case .blocker: .blocker
            case .signOff: .signOff
            case .stalled: .stalled
            case .limit: .limit
            case .reviewCapReached: .reviewCapReached
            case .checkFailed: .checkFailed
            case .checkpointFailed: .checkpointFailed
            case .agentUnavailable: .agentUnavailable
            case .plannerNeedsUser: .plannerNeedsUser
            case .branchChanged: .branchChanged
            }
        }
    }

    /// The names the bars may mention, for `names`.
    static func names(in run: OrchestratorRun) -> [String: String] {
        var names: [String: String] = [:]
        switch run.hold {
        case .blocker(let id, _), .stalled(let id), .checkFailed(let id), .checkpointFailed(let id, _):
            names["task:" + id] = run.taskTitle(id)
        case .signOff(let id):
            names["milestone:" + id] = run.milestoneTitle(id)
        case .reviewCapReached(let id?):
            names["milestone:" + id] = run.milestoneTitle(id)
        default:
            break
        }
        return names
    }
}

/// Animates the height the bars take below the detail, with the bars hanging from the top of it
/// and cut off at the bottom: a bar coming in slides up from the bottom edge and pushes the detail
/// up with it.
///
/// The bars sit in a safe area inset, and the content above takes the inset's size at once. So
/// animating only the bars makes that content jump by a bar's height. The cost of this way is
/// that the detail, a chat included, lays out on every frame, as it does in a window resize.
private struct BarsReveal: ViewModifier, Animatable {
    var height: CGFloat
    let isMeasured: Bool

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func body(content: Content) -> some View {
        content
            .frame(height: isMeasured ? max(0, height) : nil, alignment: .top)
            .clipShape(BottomEdgeClip())
    }
}

/// Cuts off only below the bottom edge, so a glass button's shadow still reaches past the others.
private nonisolated struct BottomEdgeClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX - 100, y: rect.minY - 100, width: rect.width + 200, height: rect.height + 100))
    }
}

struct RunBarAction: Identifiable {
    let title: String
    /// The accessibility identifier, which is also what tells the actions apart.
    let id: String
    var isProminent = false
    let perform: () -> Void

    init(_ title: String, id: String, isProminent: Bool = false, perform: @escaping () -> Void) {
        self.title = title
        self.id = id
        self.isProminent = isProminent
        self.perform = perform
    }
}

/// A bottom bar with buttons for its actions. When the bar is too narrow for all of them next to
/// its message, the quieter ones go into a menu beside the main one.
///
/// Measured rather than guessed: the buttons' own width, and the message's, which may take two
/// lines. Everything shows as long as the message still fits in those two lines beside them.
struct RunActionBar: View {
    let message: String
    let systemImage: String
    let actions: [RunBarAction]

    @State private var barWidth: CGFloat = .infinity
    @State private var buttonsWidth: CGFloat = 0
    @State private var messageWidth: CGFloat = 0
    @State private var anchor = MenuAnchor()

    /// The bar's padding, the spacing around the message and the message's symbol.
    private static let chrome: CGFloat = 12 * 2 + 12 * 2 + 24

    var body: some View {
        let folds = actions.count > 1 && !fitsAll
        let shown = folds ? Array(actions.suffix(1)) : actions
        let folded = folds ? Array(actions.dropLast()) : []
        BottomActionBar(message, systemImage: systemImage) {
            if !folded.isEmpty {
                Button { showMenu(folded) } label: {
                    ZStack {
                        // The dots alone make a button half as tall as the ones with a title.
                        Text(verbatim: " ").hidden()
                        Image(systemName: "ellipsis")
                    }
                }
                .accessibilityLabel("More Actions")
                .buttonStyle(.glass)
                // The island's tint would fill a glass button; only the primary action is colored.
                .untinted()
                .background(MenuAnchorView(anchor: anchor))
                .help("More Actions")
                .accessibilityIdentifier("orchestrator.action.more")
            }
            buttons(shown)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .background {
            // What all the buttons and the message would take, measured off screen.
            VStack {
                HStack(spacing: 12) { buttons(actions) }
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { buttonsWidth = $0 }
                Text(message)
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { messageWidth = $0 }
            }
            .hidden()
            .accessibilityHidden(true)
        }
    }

    private var fitsAll: Bool {
        // Two lines take a little over half the width of one.
        let messageRoom = min(messageWidth, max(messageWidth / 2 + 24, 120))
        return barWidth - Self.chrome - buttonsWidth >= messageRoom
    }

    @ViewBuilder
    private func buttons(_ actions: [RunBarAction]) -> some View {
        ForEach(actions) { action in
            if action.isProminent {
                Button(action.title, action: action.perform)
                    .buttonStyle(.glassProminent)
                    .fixedSize()
                    .accessibilityIdentifier(action.id)
            } else {
                Button(action.title, action: action.perform)
                    .buttonStyle(.glass)
                    .untinted()
                    .fixedSize()
                    .accessibilityIdentifier(action.id)
            }
        }
    }

    private func showMenu(_ actions: [RunBarAction]) {
        let handler = MenuActions()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            let item = handler.item(action.title, action: action.perform)
            item.identifier = NSUserInterfaceItemIdentifier(action.id)
            menu.addItem(item)
        }
        // popUp blocks until the menu closes, so `handler` lives long enough.
        anchor.popUp(menu)
    }
}

#if DEBUG
private struct RunBarsGallery: View {
    var width: CGFloat = 720
    let engine = OrchestratorStore.Entry.preview(.preview(.running)).engine
    private static let holds: [RunHold] = [
        .userPaused, .interrupted, .blocker(taskID: "T2", question: "Keep the old column?"), .signOff(milestoneID: "M1"),
        .stalled(taskID: "T2"), .limit(.sessions), .reviewCapReached(milestoneID: "M1"), .checkFailed(taskID: "T2"),
        .checkpointFailed(taskID: "T2", message: "The index is locked."),
        .agentUnavailable(role: .worker, message: "Claude Code isn't installed."), .plannerNeedsUser(question: "Which database do you use in tests?"),
        .stalled(taskID: ""), .branchChanged(expected: "offline-mode", current: "main"),
    ]

    private func bars(
        _ hold: RunHold?, phase: RunPhase = .executing, isPausing: Bool = false, planProblems: [String] = [], isEdited: Bool = false,
        persistenceError: String? = nil, waiting: [RunItemID] = []
    ) -> some View {
        RunBars(
            engine: engine, hold: hold, phase: phase, isPausing: isPausing, recordsCommits: true, canFixCheckpoint: true, canRevisePlan: true,
            planProblems: planProblems, draftEdited: isEdited, newerProposalAvailable: isEdited, persistenceError: persistenceError,
            plannerIsOpen: true, names: ["task:T2": "Queue writes made offline", "milestone:M1": "Local queue"],
            waitingForPermission: waiting, firstWaitingTitle: waiting.isEmpty ? nil : "Replay the queue on reconnect",
            selection: .planner, shownTranscript: nil, select: { _ in }, requestChanges: {}, switchBack: { _ in },
            showTranscript: { _ in }, follow: { _ in }
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                ForEach(Array(Self.holds.enumerated()), id: \.offset) { _, hold in
                    bars(hold)
                }
                bars(.userPaused, isPausing: true)
                bars(nil, phase: .awaitingPlanApproval, planProblems: ["Keep the newest edit on conflict has no acceptance checks.", "Another."])
                bars(nil, phase: .awaitingPlanApproval, isEdited: true, persistenceError: "The disk is full.", waiting: [.task("T4"), .planner])
            }
        }
        .frame(width: width, height: 1000)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

#Preview("Bars") { RunBarsGallery() }
#Preview("Bars, Dark") { RunBarsGallery().preferredColorScheme(.dark) }
#Preview("Bars, Narrow") { RunBarsGallery(width: 420) }
#endif
