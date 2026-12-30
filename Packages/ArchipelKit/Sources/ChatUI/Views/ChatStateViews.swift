import ACPKit
import SwiftUI
import UISupport

// MARK: Starting

/// The chat getting ready. Quick steps are a spinner and a word; installing takes long enough to
/// say what is going on.
///
/// A start that takes a while offers Cancel. A sign-in offers it at once: it waits on the user,
/// who may have closed the browser it opened. So does an install, as a small button at the end of
/// its progress bar, the way a download in Finder or Safari is stopped.
struct ChatStartingView: View {
    let step: ChatSession.StartStep
    let cancel: @MainActor () -> Void

    /// Long enough that a normal start, even a slow restore, never shows it.
    static let cancelDelay: Duration = .seconds(8)

    @Environment(\.chatAgentSymbol) private var agentSymbol
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasTakenAWhile = false

    var body: some View {
        content
            .motion(Motion.crossfade, value: isInstalling)
            // Once for the whole start: the view stays while the steps change.
            .task {
                do {
                    try await Task.sleep(for: Self.cancelDelay)
                } catch {
                    return
                }
                withAnimation(reduceMotion ? nil : Motion.disclosure) { hasTakenAWhile = true }
            }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case let .installing(agentName, fraction):
            ContentUnavailableView {
                Label {
                    Text("Setting Up \(agentName)")
                } icon: {
                    agentSymbol
                }
            } description: {
                Text("Downloading what \(agentName) needs to run as a chat. This happens once.")
            } actions: {
                InstallProgress(fraction: fraction, cancel: cancel)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .motionTransition(.opacity, reduced: .crossfade)
        // One branch for all of them, so the words change in place and Cancel fades in.
        case .preparing, .connecting, .restoringHistory, .signingIn:
            progress
                .motionTransition(.opacity, reduced: .crossfade)
        }
    }

    private var isInstalling: Bool {
        if case .installing = step { true } else { false }
    }

    private var label: LocalizedStringKey {
        switch step {
        case .preparing, .connecting, .installing: "Starting…"
        case .restoringHistory: "Restoring conversation…"
        case .signingIn: "Signing in…"
        }
    }

    private var progress: some View {
        VStack(spacing: 16) {
            VStack(spacing: 10) {
                OrbitIndicator()
                    .controlSize(.small)
                Text(label)
                    .zoomedFont(.callout)
                    .foregroundStyle(.secondary)
                    .contentTransition(reduceMotion ? .identity : .interpolate)
            }
            .accessibilityElement(children: .combine)
            cancelButton
        }
        .motion(Motion.change, value: step)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Always laid out, so nothing moves when it fades in.
    private var cancelButton: some View {
        let isShown = hasTakenAWhile || step == .signingIn
        return Button("Cancel", action: cancel)
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
            .accessibilityIdentifier("chat.cancelStart")
    }
}

private struct InstallProgress: View {
    let fraction: Double?
    let cancel: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 6) {
            bar
                // Hangs off the bar's end rather than sitting in a row with it, so the bar and
                // the percentage stay centered under the title.
                .overlay(alignment: .trailing) {
                    Button("Cancel", systemImage: "xmark.circle.fill", action: cancel)
                        .labelStyle(.iconOnly)
                        // Plain, not borderless: the actions of a ContentUnavailableView tint
                        // their buttons with the accent color.
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Cancel")
                        .accessibilityIdentifier("chat.cancelStart")
                        .alignmentGuide(.trailing) { $0[.leading] - 8 }
                }
            if let fraction {
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .zoomedFont(.callout, monospacedDigit: true)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 220)
    }

    @ViewBuilder private var bar: some View {
        if let fraction {
            ProgressView(value: min(max(fraction, 0), 1))
                .motion(Motion.change, value: fraction)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }
}

// MARK: Failed

/// The chat cannot go on without the user: a sign-in, a missing Node.js, or a start that failed.
struct ChatFailureView: View {
    let failure: ChatFailure
    let session: ChatSession
    let actions: ChatViewActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDetails: Bool

    /// Previews pass `showsDetails` to start with the agent's error output open.
    init(failure: ChatFailure, session: ChatSession, actions: ChatViewActions, showsDetails: Bool = false) {
        self.failure = failure
        self.session = session
        self.actions = actions
        _showsDetails = State(initialValue: showsDetails)
    }

    var body: some View {
        ContentUnavailableView {
            Label(failure.title, systemImage: symbol)
        } description: {
            Text(verbatim: failure.message)
        } actions: {
            VStack(spacing: 16) {
                GlassEffectContainer {
                    // Side by side when they fit; a narrow pane stacks them rather than cut one off.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { buttons }
                        VStack(spacing: 8) { buttons }
                    }
                }
                .controlSize(.large)
                // The composer, where notices usually show, is not on screen here, and a sign-in
                // terminal that failed to open has to say so somewhere.
                if case .signInRequired = failure.reason, let notice = session.notice {
                    Text(verbatim: notice)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("chat.failureNotice")
                }
                if let details = failure.details, !details.isEmpty {
                    FailureDetails(details: details, isShown: $showsDetails)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // On the whole state, which is centered and so moves up as the details open: a real
        // mouse click can skip the toggle's `withAnimation`, and then everything would jump.
        .animation(reduceMotion ? nil : Motion.disclosure, value: showsDetails)
    }

    private var symbol: String {
        switch failure.reason {
        case .signInRequired: "person.crop.circle"
        case .nodeMissing: "shippingbox"
        case .installFailed, .couldNotStart, .canceled, .couldNotRestore, .unsupportedProtocolVersion: "exclamationmark.triangle"
        }
    }

    @ViewBuilder private var buttons: some View {
        switch failure.reason {
        case let .signInRequired(agentMethods, terminalMethods):
            let shownTerminalMethods = actions.signInInTerminal == nil ? [] : terminalMethods
            let methods = agentMethods + shownTerminalMethods
            // One button per method, each named as the agent names it: Claude, for one, offers a
            // subscription login and a console login, both run in a terminal.
            ForEach(Array(methods.enumerated()), id: \.element.id) { index, method in
                Button(method.name) { signIn(with: method) }
                    .prominence(index == 0)
                    .help(method.description ?? "")
                    .accessibilityIdentifier(index == 0 ? "chat.signIn" : "chat.signIn.\(method.id)")
            }
            if methods.isEmpty {
                // Nothing here can sign in, so at least let the user try again once they have
                // signed in some other way.
                tryAgain.prominence(true)
            }
        case .nodeMissing:
            tryAgain.prominence(true)
            Button("Get Node.js") {
                if let url = URL(string: "https://nodejs.org/") { actions.openLink(url) }
            }
            .prominence(false)
        case .couldNotRestore:
            tryAgain.prominence(true)
            if let startNewConversation = actions.startNewConversation {
                Button("Start New Conversation", action: startNewConversation)
                    .prominence(false)
                    .accessibilityIdentifier("chat.startNewConversation")
            }
        case .installFailed, .couldNotStart, .canceled, .unsupportedProtocolVersion:
            tryAgain.prominence(true)
            Button("Agent Settings…", action: actions.openAgentSettings)
                .prominence(false)
        }
    }

    private func signIn(with method: AuthMethod) {
        switch method.type {
        case .terminal: actions.signInInTerminal?(method)
        default: Task { await session.authenticate(methodId: method.id) }
        }
    }

    private var tryAgain: some View {
        Button("Try Again") {
            Task { await session.retry() }
        }
        .accessibilityIdentifier("chat.retry")
    }
}

private extension View {
    /// The one prominent button of a state, or a plain glass one next to it.
    @ViewBuilder func prominence(_ isProminent: Bool) -> some View {
        if isProminent {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.glass)
        }
    }
}

/// The agent's own error output, for whoever wants to know more than the message says.
private struct FailureDetails: View {
    let details: String
    @Binding var isShown: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            // Not a DisclosureGroup: its label hugs the leading edge, and everything else in
            // this state is centered.
            Button {
                withAnimation(reduceMotion ? nil : Motion.disclosure) { isShown.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Text("Details")
                    DisclosureChevron(isExpanded: isShown)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityValue(isShown ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("chat.failureDetails")

            if isShown {
                CappedHeight(maximum: 160) {
                    ScrollView {
                        Text(verbatim: details)
                            .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                }
                .background(.quinary, in: .rect(cornerRadius: ChatMetrics.blockRadius, style: .continuous))
                .frame(maxWidth: 440)
                .transition(reduceMotion ? .fadeIn : CenteredReveal.transition)
            }
        }
        .zoomedFont(.callout)
    }
}

/// The failure state is centered, so opening the details lifts everything above them by half
/// their height, and nothing is below them. Clipped from the middle out, the box's top edge rises
/// with the button above it instead of being drawn under it.
private struct CenteredReveal: ViewModifier {
    let share: CGFloat

    static var transition: AnyTransition {
        .modifier(active: CenteredReveal(share: 0), identity: CenteredReveal(share: 1))
    }

    func body(content: Content) -> some View {
        content
            .clipShape(MiddleSlice(share: share))
            .opacity(share)
    }
}

/// The middle `share` of a rectangle's height. A shape rather than a scaled `Rectangle`, which
/// runs a frame or two behind the layout it should follow; see `TopSlice` in UISupport.
private struct MiddleSlice: Shape {
    var share: CGFloat

    var animatableData: CGFloat {
        get { share }
        set { share = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let height = rect.height * max(0, share)
        return Path(CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
    }
}

// MARK: Ended

/// Takes the composer's place once the agent process is gone. The transcript above stays.
struct ChatEndedBar: View {
    let ending: ChatEnding
    let actions: ChatViewActions

    @State private var showsDetails = false

    var body: some View {
        HStack(spacing: 12) {
            Label(ending.message, systemImage: ending.isClean ? "stop.circle" : "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if let details = ending.details, !details.isEmpty {
                Button("Details", systemImage: "info.circle") { showsDetails = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Show Details")
                    .popover(isPresented: $showsDetails, arrowEdge: .top) {
                        CappedHeight(maximum: 240) {
                            ScrollView {
                                Text(verbatim: details)
                                    .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                            }
                        }
                        .frame(width: 460)
                    }
            }
            Spacer(minLength: 0)
            if let close = actions.close {
                Button("Close", systemImage: "xmark", action: close)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("chat.close")
            }
            if let restart = actions.restart {
                Button("Restart", systemImage: "arrow.clockwise", action: restart)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("chat.restart")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: Empty

/// Before anything was said: the agent's logo and its name above the composer.
struct ChatWelcome: View {
    let agentName: String

    @Environment(\.chatAgentSymbol) private var agentSymbol
    @Environment(\.chatPresentation) private var presentation

    private var title: String { presentation.welcomeTitle ?? String(localized: "Chat with \(agentName)") }

    var body: some View {
        VStack(spacing: 14) {
            agentSymbol
                .zoomedFont(size: 40, weight: .regular)
                .foregroundStyle(.secondary)
                .zoomedFrame(height: 48)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .zoomedFont(.title2, weight: .semibold)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }
}

/// For a conversation that went on without its messages: above the first new one, or under the
/// welcome while there is none.
struct EarlierMessagesNote: View {
    var body: some View {
        Text("Earlier messages aren't available")
            .zoomedFont(.callout)
            .foregroundStyle(.tertiary)
    }
}

// MARK: Notice

/// What the one notice slot above the composer shows: the chat's own passing problem, or what the
/// agent told the user.
///
/// The chat's own notice goes first. It answers something the user just did, such as a setting
/// the agent refused, and is short-lived; the agent's notices wait behind it. Among those the
/// newest is shown, and the older ones follow as each is dismissed or runs out.
struct DockNotice: Equatable, Identifiable {
    enum Source: Equatable {
        case chat
        case agent(ChatAgentNotice.ID)
    }

    /// Changes with every notice shown, which restarts its countdown.
    var id: String
    var source: Source
    var severity: NoticeSeverity
    var title: String
    var description: String?

    /// The notice to show and how many more wait behind it.
    static func current(chatNotice: String?, agentNotices: [ChatAgentNotice]) -> (shown: DockNotice?, waiting: Int) {
        if let chatNotice {
            // Shown in the quiet style it always had, whatever the agent's notices say.
            let shown = DockNotice(id: "chat:\(chatNotice)", source: .chat, severity: .info, title: chatNotice)
            return (shown, agentNotices.count)
        }
        guard let newest = agentNotices.last else { return (nil, 0) }
        let shown = DockNotice(
            id: "agent:\(newest.id)", source: .agent(newest.id), severity: newest.severity,
            title: newest.title, description: newest.description.flatMap { $0.isEmpty ? nil : $0 }
        )
        return (shown, agentNotices.count - 1)
    }

    /// How long the notice stays when left alone; nil until it is dismissed. An error is
    /// something to act on, and must not be gone before it was read.
    var lifetime: Duration? {
        switch severity {
        case .error: nil
        case .warning: .seconds(10)
        case .info, .unknown: .seconds(6)
        }
    }
}

/// A passing message near the composer, from the chat or from the agent. Goes away by itself
/// unless it is an error, or on a click. The countdown holds while the pointer is over it, so a
/// notice being read is not taken away mid-sentence.
///
/// Give each notice a view of its own (`.id(notice.id)`): the countdown is this view's state.
struct NoticeCapsule: View {
    let notice: DockNotice
    /// Notices waiting behind this one.
    var waiting = 0
    let dismiss: @MainActor () -> Void

    @State private var isHovered = false
    /// What is left of the notice's lifetime. Only shrinks while the pointer is elsewhere.
    @State private var remaining: Duration?

    init(notice: DockNotice, waiting: Int = 0, dismiss: @escaping @MainActor () -> Void) {
        self.notice = notice
        self.waiting = waiting
        self.dismiss = dismiss
        _remaining = State(initialValue: notice.lifetime)
    }

    var body: some View {
        Button(action: dismiss) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: notice.title)
                            .fontWeight(notice.source == .chat ? .regular : .medium)
                            .lineLimit(2)
                        if let description = notice.description {
                            Text(verbatim: description)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .multilineTextAlignment(.leading)
                } icon: {
                    symbol
                }
                if waiting > 0 {
                    Text(verbatim: "+\(waiting)")
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .accessibilityLabel(waiting == 1 ? "1 more notice" : "\(waiting) more notices")
                }
            }
            .zoomedFont(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .capsule)
        .help(help)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(waiting > 0 ? "\(waiting) more waiting" : "")
        .accessibilityHint("Dismisses the message")
        .accessibilityIdentifier("chat.notice")
        // Restarts whenever the pointer comes or goes. Leaving the task by cancellation is what
        // books the time that passed, so no timer outlives the view or the hover.
        .task(id: isHovered) {
            guard !isHovered, let left = remaining else { return }
            let clock = ContinuousClock()
            let start = clock.now
            do {
                try await Task.sleep(for: left)
            } catch {
                remaining = max(.zero, left - start.duration(to: clock.now))
                return
            }
            dismiss()
        }
    }

    @ViewBuilder private var symbol: some View {
        switch (notice.source, notice.severity) {
        case (.chat, _):
            Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
        case (_, .warning):
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        case (_, .error):
            Image(systemName: "exclamationmark.octagon").foregroundStyle(.red)
        case (_, .info), (_, .unknown):
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
    }

    /// The whole text, which two lines may have cut short.
    private var help: String {
        guard let description = notice.description else { return String(localized: "Dismiss") }
        return "\(notice.title)\n\(description)"
    }

    private var accessibilityLabel: String {
        let kind = switch notice.severity {
        case .warning: String(localized: "Warning: ")
        case .error: String(localized: "Error: ")
        case .info, .unknown: ""
        }
        return kind + [notice.title, notice.description].compactMap(\.self).joined(separator: ". ")
    }
}

#if DEBUG
@MainActor
private func noticePreviews() -> some View {
    func agent(_ severity: NoticeSeverity, _ title: String, _ description: String? = nil) -> DockNotice {
        DockNotice.current(chatNotice: nil, agentNotices: [ChatAgentNotice(severity: severity, title: title, description: description)]).shown!
    }
    return VStack(spacing: 12) {
        NoticeCapsule(notice: DockNotice.current(chatNotice: "Claude Code can't change effort from here.", agentNotices: []).shown!, dismiss: {})
        NoticeCapsule(notice: agent(.info, "Switched to Sonnet", "Opus is busy right now. Sonnet answers until it is back."), dismiss: {})
        NoticeCapsule(notice: agent(.warning, "Approaching your usage limit", "You have used 90% of this week's limit. It resets on Monday at 9:00."), waiting: 2, dismiss: {})
        NoticeCapsule(notice: agent(.error, "Couldn't reach the model provider"), dismiss: {})
        NoticeCapsule(
            notice: agent(
                .warning, "Approaching your usage limit",
                "You have used 90% of this week's limit, and long runs with many subagents may stop before they finish. It resets on Monday at 9:00, or you can switch to a smaller model."
            ),
            dismiss: {}
        )
    }
    .padding(24)
    .frame(width: 560)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Notices") {
    noticePreviews()
}

#Preview("Notices, Dark") {
    noticePreviews()
        .preferredColorScheme(.dark)
}
#endif
