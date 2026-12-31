import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// What the slot above the composer asks: the oldest open request, or for a moment after the
/// agent finished with a page the user opened, that question once more, as done.
@MainActor
private struct DockAsk {
    private let session: ChatSession
    var permission: ChatPermissionRequest?
    var question: ChatElicitation?
    var isDone = false

    init(session: ChatSession) {
        self.session = session
        switch session.pendingRequest {
        case let .permission(request)?:
            permission = request
        case let .elicitation(elicitation)?:
            question = elicitation
        case nil:
            if let finished = session.viewState.questions.finished {
                question = finished
                isDone = true
            }
        }
    }

    /// Changes when another request takes the slot, which is what animates.
    var id: AskSettling.Ask? {
        (permission?.id ?? question?.id).map { AskSettling.Ask(session: ObjectIdentifier(session), request: $0) }
    }

    /// The composer keeps VoiceOver's cursor, so a card that opens says so itself.
    func announce() {
        let subagent = session.transcript.attributionTitle(ofSubagent: permission?.subagentID ?? question?.subagentID)
        if let permission {
            ChatAnnouncement.post(permission.announcement(
                agentName: session.agentName, subagentTitle: subagent, workingDirectory: session.configuration?.workingDirectory
            ))
        } else if let question, !isDone {
            ChatAnnouncement.post(question.announcement(
                agentName: session.agentName, subagentTitle: subagent, draft: session.viewState.questions.draft(for: question)
            ))
        }
    }
}

/// Which of its three views the chat shows, which is what fades from one to the next.
private enum PhaseKind: Equatable {
    case starting, failed, conversation

    init(_ phase: ChatSession.Phase) {
        switch phase {
        case .starting: self = .starting
        case .failed: self = .failed
        case .ready, .ended: self = .conversation
        }
    }
}

private extension ChatSession.Phase {
    var ending: ChatEnding? {
        if case let .ended(ending) = self { ending } else { nil }
    }
}

extension Transaction {
    /// Set for the update that moves the chat from one `PhaseKind` to another.
    @Entry var isChatPhaseChange: Bool = false
}

/// Keeps the phase change's animation to the fade of the conversation as a whole. The transcript
/// is first laid out and scrolled to its end in that update, and inside an animated transaction
/// that first layout and scroll could animate: the conversation would come up moving.
private struct OutOfPhaseChange: ViewModifier {
    func body(content: Content) -> some View {
        content.transaction { transaction in
            if transaction.isChatPhaseChange { transaction.animation = nil }
        }
    }
}

/// One chat session: its transcript, whatever state it is in, and the composer.
public struct ChatView: View {
    private let session: ChatSession
    private let actions: ChatViewActions
    private let agentSymbol: Image
    private let zoom: CGFloat
    private let presentation: ChatPresentation
    private let focusOnMount: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The gutter and not the width it follows from: the width changes on every frame of a resize,
    /// and state that changed with it would evaluate the whole chat again each time.
    @State private var gutter = ChatMetrics.gutter(forPaneWidth: 900)

    /// `agentSymbol` is the agent's logo, shown before the first message and while the agent is
    /// being set up. The app owns the artwork, so it passes the image in. `zoom` is how large the
    /// chat is drawn, one of `ChatZoom`'s stops. `presentation` lets a host that uses the chat
    /// for something more specific than a conversation say so. A host showing several chats sets
    /// `focusOnMount` for one of them, whose composer then takes the cursor when it appears,
    /// unless something else in the window has it by then.
    public init(
        session: ChatSession, actions: ChatViewActions = ChatViewActions(), agentSymbol: Image = Image(systemName: "sparkles"),
        zoom: CGFloat = ChatZoom.actualSize, presentation: ChatPresentation = ChatPresentation(), focusOnMount: Bool = true
    ) {
        self.session = session
        self.actions = actions
        self.agentSymbol = agentSymbol
        self.zoom = ChatZoom.clamped(zoom)
        self.presentation = presentation
        self.focusOnMount = focusOnMount
    }

    public var body: some View {
        content
            // Keyed on which view the phase shows, not on the step or failure it carries: the
            // starting view moves through its steps on its own.
            .transaction(value: PhaseKind(session.phase)) { transaction in
                // Nothing but a fade, so Reduce Motion keeps it.
                transaction.animation = reduceMotion ? Motion.crossfade : Motion.disclosure
                transaction.isChatPhaseChange = true
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // What text without a font of its own is drawn in: the messages, most of all.
            .zoomedFont(.body)
            .onGeometryChange(for: CGFloat.self) { ChatMetrics.gutter(forPaneWidth: $0.size.width) } action: { gutter = $0 }
            .keepsHeldWidth(heldAlignment)
            .background(Color(nsColor: .textBackgroundColor))
            .environment(\.contentZoom, zoom)
            .environment(\.chatGutter, gutter)
            .environment(\.chatAgentSymbol, agentSymbol)
            .environment(\.chatWorkingDirectory, session.configuration?.workingDirectory)
            .environment(\.chatAgentName, session.agentName)
            .environment(\.chatIsBounded, session.isBounded)
            .environment(\.chatPresentation, presentation)
            .environment(\.chatFocusOnMount, focusOnMount)
            .environment(\.chatDiffCache, session.diffCache)
            .environment(\.chatImageCache, session.imageCache)
            .environment(\.markdownPathLinker, session.pathLinker)
            // Links in replies go where the app sends links, not straight to the browser.
            .environment(\.openURL, OpenURLAction { url in
                actions.openLink(url)
                return .handled
            })
            // From the first moment the chat is on screen, so the status line can say how long
            // a turn has been running even after its tab was switched away from and back.
            .task(id: ObjectIdentifier(session)) { session.viewState.follow(session) }
    }

    /// How the chat is placed while a column beside its pane slides. A conversation goes by its text
    /// column, so the text doesn't jump sideways when the slide ends.
    private var heldAlignment: HeldContentAlignment {
        guard PhaseKind(session.phase) == .conversation else { return .center }
        let column = session.transcript.items.isEmpty ? ChatMetrics.welcomeComposerWidth : ChatMetrics.columnWidth
        return .column(column * zoom + 2 * gutter)
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case let .starting(step):
            ChatStartingView(step: step, cancel: { session.cancelStart() })
                // The agent can ask while it signs in or opens the session, and the start waits
                // for the answer. No composer yet, so the card takes the keys itself.
                .overlay(alignment: .bottom) { StartingQuestion(session: session, actions: actions) }
                .transition(.opacity)
        case let .failed(failure):
            ChatFailureView(failure: failure, session: session, actions: actions)
                .transition(.opacity)
        // One branch for both, or the transcript would be built anew and scrolled back to its place
        // the moment the agent ends.
        case .ready, .ended:
            ChatConversation(session: session, actions: actions, ending: session.phase.ending)
                .modifier(OutOfPhaseChange())
                .transition(.opacity)
        }
    }
}

/// Reads whether the transcript is empty for the views below. If they read it themselves, all of them would
/// be rebuilt for every chunk of a reply.
private struct ChatConversation: View {
    let session: ChatSession
    let actions: ChatViewActions
    let ending: ChatEnding?

    var body: some View {
        ConversationStack(session: session, actions: actions, ending: ending, isEmpty: session.transcript.items.isEmpty && ending == nil)
    }
}

/// The transcript over the composer. With nothing said yet there is no transcript, and the
/// composer sits in the middle of the pane under a welcome. It is the same composer in the
/// same stack either way, so on the first send it travels down to its place, and keeps the
/// cursor while it does.
private struct ConversationStack: View {
    let session: ChatSession
    let actions: ChatViewActions
    let ending: ChatEnding?
    let isEmpty: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if isEmpty {
                Spacer(minLength: 0)
                VStack(spacing: 6) {
                    ChatWelcome(agentName: session.agentName)
                    // Otherwise a conversation the agent no longer has would look like a new chat.
                    if session.isHistoryUnavailable { EarlierMessagesNote() }
                }
                .padding(.bottom, 24)
                .transition(.opacity)
            } else {
                ChatTranscriptView(session: session, actions: actions)
                    .transition(.opacity)
            }
            if let ending {
                // The bar and the composer bring their own fade. An animation on the stack would
                // also resize the transcript frame by frame, and it follows its end on every one.
                ChatEndedBar(ending: ending, actions: actions)
                    .transition(.crossfade)
            } else {
                ChatDock(session: session, actions: actions, isDropTargeted: isDropTargeted)
                    .chatColumn(maxWidth: isEmpty ? ChatMetrics.welcomeComposerWidth : ChatMetrics.columnWidth)
                    .padding(.bottom, 12)
                    // Offered the whole pane rather than half of it: a card takes what it needs,
                    // and only gives way where the transcript has nothing left to give.
                    .layoutPriority(1)
                    .transition(.crossfade)
            }
            if isEmpty, let history = actions.history, history.model.isSupported, session.offersHistory {
                RecentConversations(history: history, current: session.agentSessionID, showAll: { session.showHistory() })
                    .chatColumn(maxWidth: ChatMetrics.welcomeComposerWidth)
                    .transition(.opacity)
            }
            if isEmpty {
                // A little more room below than above: the optical middle is above the real one.
                Spacer(minLength: 0)
                Spacer(minLength: 0)
                    .frame(maxHeight: 60)
            }
        }
        // Reduce Motion: no travel. The composer is at the bottom as soon as the first message is.
        .animation(reduceMotion ? nil : Motion.selection, value: isEmpty)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty, ending == nil else { return false }
            session.addAttachments(files)
            session.requestComposerFocus()
            actions.tookDrop()
            return true
        } isTargeted: { isTargeted in
            // The hover cannot see what is dragged, so only an ended chat is ruled out here.
            isDropTargeted = isTargeted && ending == nil
        }
    }
}

/// What the dock shows of the transcript. Read outside the dock, so the dock is only rebuilt when one of
/// these changes and not for every chunk of a reply.
struct DockFacts: Equatable {
    var isConversationEmpty: Bool
    var plans: [ChatPlan]
    var activePlanID: String?
    /// The subagent the request on screen comes from.
    var subagentTitle: String?
    var commands: [AvailableCommand]
    var controls: [ChatControl]
    var usage: UsageUpdate?
    var backgroundWork: [BackgroundWorkEntry]
    var suggestions: [ChatPromptSuggestion]

    @MainActor
    init(_ session: ChatSession) {
        let transcript = session.transcript
        let ask = DockAsk(session: session)
        isConversationEmpty = transcript.items.isEmpty
        plans = transcript.plans
        activePlanID = transcript.activePlanID
        subagentTitle = transcript.attributionTitle(ofSubagent: ask.permission?.subagentID ?? ask.question?.subagentID)
        commands = transcript.availableCommands
        controls = session.controls
        usage = transcript.usage
        backgroundWork = BackgroundWorkEntry.entries(in: transcript, awaiting: session.subagentsAwaitingUser)
        suggestions = session.promptSuggestions
    }
}

private struct ChatDock: View {
    let session: ChatSession
    let actions: ChatViewActions
    let isDropTargeted: Bool

    var body: some View {
        DockStack(session: session, actions: actions, isDropTargeted: isDropTargeted, facts: DockFacts(session))
    }
}

/// The composer and what is docked on top of it: a passing notice, then the agent's oldest
/// open request, a permission or a question, or, when nothing is being asked, the plan. One
/// thing at a time above the composer keeps the bottom of the pane calm.
private struct DockStack: View {
    let session: ChatSession
    let actions: ChatViewActions
    let isDropTargeted: Bool
    let facts: DockFacts

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatDockGlassMorph) private var morphsDockGlass
    @Namespace private var dockGlass
    @State private var turnover = AskTurnover()

    var body: some View {
        if morphsDockGlass {
            GlassEffectContainer(spacing: DockGlassMorph.containerSpacing) { stack }
                .environment(\.chatDockGlassNamespace, dockGlass)
        } else {
            stack
        }
    }

    private var stack: some View {
        let ask = DockAsk(session: session)
        let permission = ask.permission
        let choices = permission.map { PermissionChoices(options: $0.options) }
        let question = ask.question.map { QuestionController(session: session, elicitation: $0, actions: actions) }

        let (notice, waitingNotices) = DockNotice.current(chatNotice: session.notice, agentNotices: session.agentNotices)

        return VStack(spacing: 8) {
            if let notice {
                NoticeCapsule(notice: notice, waiting: waitingNotices) { dismiss(notice) }
                    // A view per notice, so each gets its own countdown, and the next one rises
                    // into the place of the last instead of only changing its words.
                    .id(notice.id)
                    .transition(reduceMotion ? .crossfade : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)).combined(with: .offset(y: 8)))
            }
            if let permission {
                PermissionCard(
                    request: permission, agentName: session.agentName, queued: session.pendingRequestCount,
                    subagentTitle: facts.subagentTitle,
                    respond: { choice in respond(to: permission, with: choice) }
                )
                // A new card for each request, so the next one in the queue does not inherit the
                // collapsed preview of the one before.
                .id(permission.id)
                .allowsHitTesting(turnover.fresh != ask.id)
                .transition(dockAskTransition)
            } else if let question {
                QuestionCard(
                    controller: question, agentName: session.agentName, queued: max(session.pendingRequestCount, 1), isDone: ask.isDone,
                    subagentTitle: facts.subagentTitle
                )
                    .id(question.elicitation.id)
                    .allowsHitTesting(turnover.fresh != ask.id)
                    .transition(dockAskTransition)
            } else if !facts.plans.isEmpty {
                PlanView(plans: facts.plans, activeID: facts.activePlanID, state: session.viewState.plan)
                    .transition(.opacity)
            }
            ChatComposer(
                session: session,
                actions: actions,
                facts: facts,
                allowPermission: answer(permission, with: choices?.primary),
                rejectPermission: answer(permission, with: choices?.reject),
                question: ask.isDone ? nil : question,
                ask: ask.id,
                isDropTargeted: isDropTargeted
            )
        }
        .animation(reduceMotion ? nil : Motion.selection, value: ask.id)
        .onChange(of: ask.id, initial: true) { ask.announce() }
        .tracksTurnover(of: ask.id, in: $turnover)
        .animation(reduceMotion ? nil : Motion.selection, value: notice?.id)
        .animation(reduceMotion ? nil : Motion.disclosure, value: facts.plans.isEmpty)
        // Plans that come after the last ones were cleared away start closed, as a new pill would.
        .onChange(of: facts.plans.isEmpty) { _, isEmpty in
            if isEmpty { session.viewState.plan.reset() }
        }
        .onChange(of: session.elicitations.map(\.id)) { _, ids in session.viewState.questions.keep(only: Set(ids)) }
    }

    /// With the glass morphing, the container moves and reshapes the glass, and only the card's
    /// content fades. A scale or offset of its own would pull it away from the glass under it.
    private var dockAskTransition: AnyTransition {
        morphsDockGlass ? .opacity : .ask(reduceMotion: reduceMotion)
    }

    private func dismiss(_ notice: DockNotice) {
        switch notice.source {
        case .chat: session.dismissNotice()
        case let .agent(id): session.dismissAgentNotice(id)
        }
    }

    private func answer(_ request: ChatPermissionRequest?, with choice: PermissionChoice?) -> (@MainActor () -> Void)? {
        guard let request, let choice else { return nil }
        return { respond(to: request, with: choice) }
    }

    private func respond(to request: ChatPermissionRequest, with choice: PermissionChoice) {
        actions.userInteracted()
        Task { await session.respond(to: request, optionId: choice.optionId) }
    }
}

private extension AnyTransition {
    /// A card coming up over the composer.
    static func ask(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .crossfade : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)).combined(with: .offset(y: 12))
    }
}

/// A question the agent asks while it is still starting, when there is no composer to dock it to.
private struct StartingQuestion: View {
    let session: ChatSession
    let actions: ChatViewActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turnover = AskTurnover()

    var body: some View {
        let ask = DockAsk(session: session)
        ZStack {
            if let elicitation = ask.question {
                QuestionCard(
                    controller: QuestionController(session: session, elicitation: elicitation, actions: actions),
                    agentName: session.agentName, queued: max(session.pendingRequestCount, 1), isDone: ask.isDone, takesKeys: !ask.isDone,
                    subagentTitle: session.transcript.attributionTitle(ofSubagent: elicitation.subagentID)
                )
                .id(elicitation.id)
                .allowsHitTesting(turnover.fresh != ask.id)
                .transition(.ask(reduceMotion: reduceMotion))
                .chatColumn(maxWidth: ChatMetrics.welcomeComposerWidth)
                .padding(.bottom, 12)
            }
        }
        .onChange(of: ask.id, initial: true) { ask.announce() }
        .tracksTurnover(of: ask.id, in: $turnover)
        .animation(reduceMotion ? nil : Motion.selection, value: ask.id)
    }
}
