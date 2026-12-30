import ACPKit
import AppKit
import SwiftUI
import UISupport

/// What the card, the composer's keys and the dock do with an open question. One place, so a
/// click on a row and a number key in the composer end the same way.
@MainActor
struct QuestionController {
    let session: ChatSession
    let elicitation: ChatElicitation
    let actions: ChatViewActions

    var store: QuestionDrafts { session.viewState.questions }
    var draft: QuestionDraft { store.draft(for: elicitation) }

    @discardableResult
    func update<Result>(_ body: (inout QuestionDraft) -> Result) -> Result {
        store.update(elicitation, body)
    }

    /// A key from the composer, or from the card itself while the chat is starting. False when
    /// the question has no use for it.
    func handle(_ key: QuestionKey) -> Bool {
        guard let effect = update({ $0.handle(key) }) else { return false }
        perform(effect)
        return true
    }

    func activate(row: Int) {
        perform(update { $0.activate(row: row) })
    }

    func perform(_ effect: QuestionEffect?) {
        let draft = draft
        switch effect {
        case .moved:
            if let text = Self.rowAnnouncement(in: draft) { ChatAnnouncement.post(text) }
        case .paged:
            if let text = QuestionWording.pageAnnouncement(in: draft) { ChatAnnouncement.post(text) }
        case .chose:
            if let page = draft.currentPage, page.options.indices.contains(draft.highlight) {
                let option = page.options[draft.highlight]
                ChatAnnouncement.post("\(option.title), \(draft.isChosen(option, on: draft.page) ? String(localized: "chosen") : String(localized: "not chosen"))")
            }
        case .focusOther:
            if let name = draft.currentPage?.custom?.name { store.requestFocus(name) }
        case .focusForm:
            if let field = draft.fieldNeedingAttention { store.requestFocus(field.name) }
        case .submit:
            submit()
        case .open:
            open()
        case .unchanged, nil:
            break
        }
    }

    /// "On submit, Only check when the user taps Sign In, 2 of 3", as VoiceOver hears a move:
    /// the cursor stays in the composer, so nothing else would say where the selection went.
    static func rowAnnouncement(in draft: QuestionDraft) -> String? {
        guard let page = draft.currentPage else { return nil }
        let place = String(localized: "\(draft.highlight + 1) of \(page.rowCount)")
        if draft.highlight == page.otherRow { return String(localized: "Something else, text field, \(place)") }
        guard page.options.indices.contains(draft.highlight) else { return nil }
        let option = page.options[draft.highlight]
        let chosen = draft.isChosen(option, on: draft.page) ? String(localized: ", chosen") : ""
        return [option.title, option.description].compactMap(\.self).joined(separator: ", ") + chosen + ", " + place
    }

    func submit() {
        let draft = draft
        let problems = draft.allProblems
        guard problems.isEmpty else {
            reveal(problems)
            return
        }
        actions.userInteracted()
        let values = draft.submission
        Task {
            let problems = await session.submit(elicitation, values: values)
            if problems.isEmpty {
                session.requestComposerFocus()
            } else {
                reveal(problems)
            }
        }
    }

    /// Shows every problem, puts the cursor on the first and reads it out, since a button that
    /// did nothing would otherwise say nothing.
    private func reveal(_ problems: [String: ElicitationProblem]) {
        guard let field = update({ $0.revealProblems(problems) }), let problem = problems[field.name] else { return }
        store.requestFocus(field.name)
        ChatAnnouncement.post("\(field.label): \(QuestionWording.text(for: problem, in: field))")
    }

    /// Skip: the agent hears that the user said no.
    func decline() {
        actions.userInteracted()
        session.requestComposerFocus()
        Task { await session.decline(elicitation) }
    }

    /// Put away without an answer; for a page being worked on, stop waiting for it.
    func dismiss() {
        actions.userInteracted()
        session.requestComposerFocus()
        Task { await session.dismiss(elicitation) }
    }

    /// What Esc does: a page to open is cancelled, anything else skipped.
    func escape() {
        if case .url = elicitation.content { dismiss() } else { decline() }
    }

    func open() {
        actions.userInteracted()
        Task {
            if let url = await session.acceptURL(of: elicitation) { actions.openLink(url) }
        }
    }

    func openAgain() {
        guard case let .url(url, _) = elicitation.content, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        actions.openLink(url)
    }

    func returnFocusToComposer() {
        session.requestComposerFocus()
    }
}

/// A question from the agent, docked above the composer in the permission card's place and
/// shape. The keyboard stays in the composer, which hands its keys to the card while the draft is
/// empty, so the answer is a number or an arrow and Return away.
struct QuestionCard: View {
    let controller: QuestionController
    let agentName: String
    /// How many requests are waiting, permissions included, this one too.
    let queued: Int
    /// The agent said the page is done: a moment of "Done" before the card leaves.
    var isDone = false
    /// The card answers keys itself. Only while the chat is starting, when there is no composer.
    var takesKeys = false
    /// The subagent that asks, when it is not the chat's own agent.
    var subagentTitle: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.contentZoom) private var zoom
    @FocusState private var focus: String?
    @FocusState private var isCardFocused: Bool
    @State private var pointer = PointerLocation()
    /// The row the pointer selected last, which is under it and needs no scrolling to.
    @State private var hoveredRow: Int?
    @Namespace private var highlightSpace

    private var elicitation: ChatElicitation { controller.elicitation }
    private var draft: QuestionDraft { controller.draft }

    private var message: String { elicitation.shownMessage(agentName: agentName) }

    var body: some View {
        let draft = draft
        VStack(alignment: .leading, spacing: 10) {
            header(draft)
            scroller(draft)
            buttons(draft)
        }
        .padding(14)
        .dockGlass(.ask, in: .rect(cornerRadius: ChatMetrics.surfaceRadius))
        // On the card and not only its pages: a page of another height resizes the glass and
        // moves the header, which would jump while the pages trade places.
        .animation(reduceMotion ? nil : Motion.selection, value: draft.page)
        // On the card as well, for the same reason: a caption coming or going moves the header.
        // Outside the page animation, which wins when a failed submit also turns the page.
        .animation(reduceMotion ? nil : Motion.disclosure, value: draft.fieldsShowingProblems)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(agentName) asks: \(message)")
        .accessibilityIdentifier("chat.question")
        .onAppear { applyFocusRequest() }
        .onChange(of: controller.store.focusRequest) { applyFocusRequest() }
        .onChange(of: focus) { old, new in
            // Leaving a field is what makes its problems show while typing.
            if let old, old != new { controller.update { $0.leave(old) } }
            // The cursor going into "Something else", by click or Tab, takes the selection along.
            if let new, let page = controller.draft.currentPage, page.custom?.name == new, let row = page.otherRow {
                controller.update { $0.setHighlight(row) }
            }
        }
        .modifier(StartingKeys(isOn: takesKeys, isFocused: $isCardFocused, isFieldFocused: focus != nil, controller: controller))
    }

    private func applyFocusRequest() {
        guard let request = controller.store.focusRequest else { return }
        // Only fields of this card; a request left over from an earlier one names none of these.
        // One the cursor cannot go into is only scrolled to.
        guard let field = draft.schema?.field(named: request.field), field.isTypedInto else { return }
        focus = request.field
    }

    /// Esc in one of the card's fields: back to where keys are answered.
    private func leaveField() {
        focus = nil
        if takesKeys { isCardFocused = true } else { controller.returnFocusToComposer() }
    }

    // MARK: Header

    /// Skip sits in the header only on a card without buttons, where choosing is answering.
    private func showsHeaderSkip(_ draft: QuestionDraft) -> Bool {
        if case .choices = draft.layout { return draft.answersOnChoice }
        return false
    }

    private func header(_ draft: QuestionDraft) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            headline(draft)
            if let subagentTitle {
                SubagentAttribution(title: subagentTitle)
                    .chatDetailIndent()
            }
            if draft.hasReview {
                QuestionStepStrip(steps: draft.steps, current: draft.page) { page in
                    controller.update { $0.show(page: page) }
                    controller.perform(.paged)
                }
                .chatDetailIndent()
                // The fills reach past the text, which stays on the card's column.
                .padding(.horizontal, -QuestionRowMetrics.inset)
                .zoomedPadding(.top, 4)
            }
        }
    }

    private func headline(_ draft: QuestionDraft) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ChatMetrics.symbolSpacing) {
            Image(systemName: "questionmark.bubble")
                .foregroundStyle(.secondary)
                .zoomedFrame(width: ChatMetrics.symbolColumn)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .zoomedFont(.headline)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .help(message)
            Spacer(minLength: 8)
            if queued > 1 {
                Text("1 of \(queued)")
                    .zoomedFont(.callout, monospacedDigit: true)
                    .foregroundStyle(.secondary)
                    .help("\(queued - 1) more waiting")
            }
            if showsHeaderSkip(draft) {
                Button("Skip", action: controller.decline)
                    .buttonStyle(.plain)
                    .zoomedFont(.callout)
                    .foregroundStyle(.secondary)
                    .help("Skip This Question")
                    .accessibilityIdentifier("chat.question.decline")
            }
        }
    }

    // MARK: Content

    /// How far the scroller reaches past the content, to the card's edges: the rows' fills and a
    /// page sliding in would be cut off at the content's own.
    private static let scrollerInset: CGFloat = 14

    /// The content between the header and the buttons, which scrolls when there is more of it
    /// than the pane has room for.
    private func scroller(_ draft: QuestionDraft) -> some View {
        CappedHeight(maximum: 360 * zoom, yields: true) {
            ScrollViewReader { proxy in
                ScrollView {
                    content(draft)
                        .padding(.horizontal, Self.scrollerInset)
                        .id(QuestionScrollID.top)
                }
                .scrollBounceBehavior(.basedOnSize)
                // The keyboard stays in the composer, so nothing else brings its row into sight.
                .onChange(of: draft.highlight) { _, row in
                    defer { hoveredRow = nil }
                    if row != hoveredRow { reveal(row: row, on: draft.page, with: proxy) }
                }
                .onChange(of: draft.page) { _, page in
                    proxy.scrollTo(QuestionScrollID.top, anchor: .top)
                    if draft.highlight > 0 { reveal(row: draft.highlight, on: page, with: proxy) }
                }
                .onChange(of: focus) { _, field in
                    if let field { reveal(.field(field), with: proxy) }
                }
                .onChange(of: controller.store.focusRequest) { _, request in
                    if let request { reveal(.field(request.field), with: proxy) }
                }
            }
        }
        .padding(.horizontal, -Self.scrollerInset)
    }

    private func reveal(row: Int, on page: Int, with proxy: ScrollViewProxy) {
        // With the first row comes what stands over it, which is the question.
        reveal(row == 0 ? .top : .row(row, page: page), with: proxy)
    }

    private func reveal(_ id: QuestionScrollID, with proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : Motion.selection) { proxy.scrollTo(id, anchor: id == .top ? .top : nil) }
    }

    @ViewBuilder private func content(_ draft: QuestionDraft) -> some View {
        switch draft.layout {
        case .choices:
            ZStack(alignment: .topLeading) {
                Group {
                    if let current = draft.currentPage {
                        page(current, draft: draft)
                    } else {
                        QuestionReview(rows: draft.reviewRows) { page in
                            controller.update { $0.show(page: page) }
                            controller.perform(.paged)
                        }
                    }
                }
                .id(draft.page)
                .transition(pageTransition(direction: draft.direction))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case let .form(fields, hidden):
            QuestionForm(fields: fields, hidden: hidden, draft: draft, controller: controller, focus: $focus, leaveField: leaveField)
        case let .link(url):
            linkDetails(url)
        case .unanswerable:
            Text("\(agentName) asks for something that can't be shown here. Skip it, or dismiss it to let \(agentName) decide.")
                .zoomedFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .chatDetailIndent()
        }
    }

    /// The next page comes in from the side it lies on; the last one only fades, since the
    /// direction it was shown with may not be the one it leaves by.
    private func pageTransition(direction: Int) -> AnyTransition {
        guard !reduceMotion else { return .fadeIn }
        return .asymmetric(insertion: .opacity.combined(with: .offset(x: 16 * CGFloat(direction))), removal: .opacity)
    }

    private func page(_ page: QuestionPage, draft: QuestionDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let prompt = page.prompt {
                Text(verbatim: prompt)
                    .zoomedFont(.body, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
                    .chatDetailIndent()
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(page.options.enumerated()), id: \.element.id) { index, option in
                    optionRow(option, at: index, of: page, draft: draft)
                        .id(QuestionScrollID.row(index, page: draft.page))
                }
                if let custom = page.custom {
                    otherRow(custom, of: page, draft: draft)
                        .id(QuestionScrollID.row(page.options.count, page: draft.page))
                }
            }
            // The fills reach past the text, which stays on the card's column.
            .padding(.horizontal, -QuestionRowMetrics.inset)
            .animation(reduceMotion ? nil : Motion.selection, value: draft.highlight)
            if let (field, problem) = problem(on: page, draft: draft) {
                ProblemCaption(text: problem)
                    .chatDetailIndent()
                    // Under the last row, so out of sight on a long page when Submit finds it.
                    .id(QuestionScrollID.field(field.name))
            }
        }
    }

    private func problem(on page: QuestionPage, draft: QuestionDraft) -> (field: ElicitationField, text: String)? {
        for field in [page.field, page.custom].compactMap(\.self) {
            if let problem = draft.shownProblem(for: field) { return (field, QuestionWording.text(for: problem, in: field)) }
        }
        return nil
    }

    private func optionRow(_ option: ElicitationOption, at index: Int, of page: QuestionPage, draft: QuestionDraft) -> some View {
        let isHighlighted = draft.highlight == index
        let isChosen = draft.isChosen(option, on: draft.page)
        return Button {
            controller.activate(row: index)
        } label: {
            QuestionOptionRow(
                number: index + 1, title: option.title, detail: option.description,
                marker: page.allowsSeveral ? .check(isChosen) : .chosen(isChosen),
                isHighlighted: isHighlighted, highlightSpace: highlightSpace
            )
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in hover(phase, row: index) }
        .help([option.title, option.description].compactMap(\.self).joined(separator: "\n"))
        .accessibilityLabel([option.title, option.description].compactMap(\.self).joined(separator: ", "))
        .accessibilityValue("\(isChosen ? String(localized: "Chosen, ") : "")\(index + 1) of \(page.rowCount)")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("chat.question.option.\(index + 1)")
    }

    private func otherRow(_ custom: ElicitationField, of page: QuestionPage, draft: QuestionDraft) -> some View {
        let row = page.options.count
        let isHighlighted = draft.highlight == row
        let isChosen = draft.isOtherChosen(on: draft.page)
        let text = Binding(
            get: { controller.draft.text(of: custom) },
            set: { value in controller.update { $0.setText(value, for: custom) } }
        )
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            QuestionRowNumber(number: row + 1)
            if page.allowsSeveral { QuestionCheck(isOn: isChosen) }
            TextField("Something else", text: text, prompt: Text("Something else"))
                .textFieldStyle(.plain)
                .zoomedFont(.body)
                .focused($focus, equals: custom.name)
                .onSubmit {
                    let effect = controller.update { $0.confirmOther() }
                    controller.perform(effect)
                    if effect != .submit { leaveField() }
                }
                // The arrows take the selection back to the rows, and the keys back to where the
                // rows are answered from.
                .onKeyPress(.upArrow) {
                    controller.update { $0.setHighlight(max(row - 1, 0)) }
                    leaveField()
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    controller.update { $0.setHighlight(0) }
                    leaveField()
                    return .handled
                }
                .onExitCommand(perform: leaveField)
                .accessibilityLabel("Something else")
                .accessibilityValue("\(row + 1) of \(page.rowCount)")
                .accessibilityIdentifier("chat.question.other")
            if !page.allowsSeveral, isChosen {
                QuestionChosenMark()
            }
        }
        .modifier(QuestionRowChrome(isHighlighted: isHighlighted, highlightSpace: highlightSpace))
        .contentShape(.rect)
        .onTapGesture {
            controller.update { $0.setHighlight(row) }
            focus = custom.name
        }
        .onContinuousHover { phase in hover(phase, row: row) }
    }

    private func hover(_ phase: HoverPhase, row: Int) {
        // Only a pointer that moved takes the selection: rows sliding under a still pointer, as
        // a page changes, must not take it from the keyboard.
        guard case .active = phase, pointer.moved(to: NSEvent.mouseLocation) else { return }
        guard controller.draft.highlight != row else { return }
        hoveredRow = row
        controller.update { $0.setHighlight(row) }
    }

    private func linkDetails(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: url.host(percentEncoded: false) ?? url.absoluteString)
                .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                .foregroundStyle(.secondary)
            Text(verbatim: url.absoluteString)
                .zoomedFont(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(url.absoluteString)
        }
        .chatDetailIndent()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Opens \(url.host(percentEncoded: false) ?? url.absoluteString)")
    }

    // MARK: Buttons

    @ViewBuilder private func buttons(_ draft: QuestionDraft) -> some View {
        switch draft.layout {
        case .choices:
            if !draft.answersOnChoice {
                // One place to send from: the review, or the only question when there is one.
                let next = draft.nextPage
                buttonRow {
                    skipButton
                    if let next {
                        Button("Next") {
                            controller.update { $0.show(page: next) }
                            controller.perform(.paged)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .fixedSize()
                        .accessibilityIdentifier("chat.question.next")
                        .help(next == draft.reviewPage ? "Review Answers" : "Next Question")
                    } else {
                        Button("Submit", action: controller.submit)
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .fixedSize()
                            .accessibilityIdentifier("chat.question.submit")
                    }
                }
            }
        case .form:
            buttonRow {
                skipButton
                Button("Submit", action: controller.submit)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .accessibilityIdentifier("chat.question.submit")
            }
        case .link:
            linkButtons
        case .unanswerable:
            buttonRow {
                skipButton
                Button("Dismiss", action: controller.dismiss)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .accessibilityIdentifier("chat.question.dismiss")
            }
        }
    }

    private var skipButton: some View {
        Button("Skip", action: controller.decline)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .fixedSize()
            .help("Skip This Question")
            .accessibilityIdentifier("chat.question.decline")
    }

    private func buttonRow(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            content()
        }
        .controlSize(.large)
    }

    private enum LinkState: Equatable {
        case idle
        case waiting
        case done
    }

    private var linkState: LinkState {
        if isDone { return .done }
        return elicitation.isAwaitingCompletion ? .waiting : .idle
    }

    private var linkButtons: some View {
        let state = linkState
        return HStack(spacing: 8) {
            switch state {
            case .idle:
                Spacer(minLength: 0)
            case .waiting:
                Text("Waiting for you to finish in the browser")
                    .zoomedFont(.callout)
                    .lineLimit(1)
                    .shimmer()
                    .transition(.opacity)
                Button("Open Again", action: controller.openAgain)
                    .buttonStyle(.link)
                    .zoomedFont(.callout)
                    .fixedSize()
                    .accessibilityIdentifier("chat.question.openAgain")
                Spacer(minLength: 0)
            case .done:
                Label("Done", systemImage: "checkmark.circle.fill")
                    .zoomedFont(.callout, weight: .medium)
                    .foregroundStyle(.tint)
                    .transition(reduceMotion ? .fadeIn : .opacity.combined(with: .scale(scale: 0.8)))
                Spacer(minLength: 0)
            }
            // Kept in place while the page is worked on, as the way to stop waiting, and kept
            // laid out once done so the card does not change height on its way out.
            Button("Cancel", action: controller.dismiss)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .opacity(state == .done ? 0 : 1)
                .allowsHitTesting(state != .done)
                .accessibilityHidden(state == .done)
                .help(state == .waiting ? "Stop Waiting" : "")
                .accessibilityIdentifier("chat.question.dismiss")
            if state == .idle {
                Button("Open in Browser", action: controller.open)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .help(elicitation.urlText)
                    .accessibilityIdentifier("chat.question.open")
                    .transition(.opacity)
            }
        }
        .controlSize(.large)
        .animation(reduceMotion ? nil : Motion.selection, value: state)
        .onChange(of: state) { _, state in
            if state == .done { ChatAnnouncement.post(String(localized: "Done")) }
        }
    }
}

/// What the card's content scrolls to.
enum QuestionScrollID: Hashable {
    case top
    case row(Int, page: Int)
    case field(String)
}

extension ChatElicitation {
    func shownMessage(agentName: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? String(localized: "\(agentName) has a question") : text
    }

    /// What VoiceOver hears as the card opens. With several questions the message is only an
    /// introduction, so the one on the page showing is read as well.
    func announcement(agentName: String, subagentTitle: String?, draft: QuestionDraft) -> String {
        let subagent = subagentTitle.map { String(localized: "From subagent \($0)") }
        let page = draft.hasReview ? QuestionWording.pageAnnouncement(in: draft) : nil
        return [String(localized: "\(agentName) asks: \(shownMessage(agentName: agentName))"), subagent, page]
            .compactMap(\.self).joined(separator: ", ")
    }
}

private extension ChatElicitation {
    var urlText: String {
        if case let .url(url, _) = content { url.absoluteString } else { "" }
    }
}

// MARK: - Rows

enum QuestionRowMetrics {
    /// How far a row's fill reaches past the card's text on each side.
    static let inset: CGFloat = 8
    static let minimumHeight: CGFloat = 30
    /// The fill's radius: concentric with the card, whose edge is the card's padding less the
    /// inset away.
    static let radius = CornerRadius.concentric(ChatMetrics.surfaceRadius, inset: 14 - inset)
}

/// One answer of a choice question: its number, its title and what it means, styled like a row
/// of the completion list. The number sits in the card's symbol column.
struct QuestionOptionRow: View {
    enum Marker: Equatable {
        /// A single choice: a checkmark at the end once chosen.
        case chosen(Bool)
        /// A multiple choice: a box at the start, ticked or not.
        case check(Bool)
        /// A single choice in a form, without numbers: a radio dot at the start.
        case radio(Bool)
    }

    /// Nil in a form, where number keys do not reach.
    let number: Int?
    let title: String
    let detail: String?
    let marker: Marker
    let isHighlighted: Bool
    var highlightSpace: Namespace.ID?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if let number { QuestionRowNumber(number: number) }
            switch marker {
            case let .check(isOn): QuestionCheck(isOn: isOn)
            case let .radio(isOn): QuestionRadio(isOn: isOn)
            case .chosen: EmptyView()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .zoomedFont(.body, weight: .medium)
                    .lineLimit(2)
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .zoomedFont(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if case .chosen(true) = marker {
                QuestionChosenMark()
            }
        }
        .modifier(QuestionRowChrome(isHighlighted: isHighlighted, highlightSpace: highlightSpace))
        .contentShape(.rect)
    }
}

/// The row's padding and, on the highlighted one, its fill.
struct QuestionRowChrome: ViewModifier {
    let isHighlighted: Bool
    let highlightSpace: Namespace.ID?

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, QuestionRowMetrics.inset)
            .padding(.vertical, 5)
            .frame(minHeight: QuestionRowMetrics.minimumHeight)
            // A minimum alone lets a stack short of room press the row down to it, text and all.
            .fixedSize(horizontal: false, vertical: true)
            .background {
                if isHighlighted {
                    let fill = RoundedRectangle(cornerRadius: QuestionRowMetrics.radius, style: .continuous).fill(.quaternary)
                    // One fill that slides from row to row, rather than one fading out as the
                    // next fades in.
                    if let highlightSpace {
                        fill.matchedGeometryEffect(id: "highlight", in: highlightSpace)
                    } else {
                        fill
                    }
                }
            }
    }
}

struct QuestionRowNumber: View {
    let number: Int

    var body: some View {
        Text(verbatim: "\(number)")
            .zoomedFont(.callout, design: .monospaced)
            .foregroundStyle(.tertiary)
            .zoomedFrame(width: ChatMetrics.symbolColumn)
            .padding(.trailing, ChatMetrics.symbolSpacing)
            .accessibilityHidden(true)
    }
}

struct QuestionCheck: View {
    let isOn: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .zoomedFont(.body)
            .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
            // Its own, since the list around it only animates as the highlight moves, which it does
            // not when the highlighted answer is the one turned on or off.
            .animation(reduceMotion ? Motion.crossfade : Motion.status, value: isOn)
            .padding(.trailing, 8)
            .accessibilityHidden(true)
    }
}

struct QuestionRadio: View {
    let isOn: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: isOn ? "circle.inset.filled" : "circle")
            .zoomedFont(.body)
            .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
            // Its own, since the list around it only animates as the highlight moves, which it does
            // not when the highlighted answer is the one turned on or off.
            .animation(reduceMotion ? Motion.crossfade : Motion.status, value: isOn)
            .padding(.trailing, 8)
            .accessibilityHidden(true)
    }
}

/// The checkmark after the answer already chosen, seen when paging back to it.
struct QuestionChosenMark: View {
    var body: some View {
        Image(systemName: "checkmark")
            .zoomedFont(.callout, weight: .semibold)
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }
}

/// What is wrong with an answer, under it.
struct ProblemCaption: View {
    let text: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(verbatim: text)
            .zoomedFont(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            // The cards are docked at their bottom: what is above a caption rises to make room.
            .transition(reduceMotion ? .fadeIn : .risingDisclosure)
    }
}

/// Keys for a card with no composer under it, while the chat is starting.
private struct StartingKeys: ViewModifier {
    let isOn: Bool
    let isFocused: FocusState<Bool>.Binding
    let isFieldFocused: Bool
    let controller: QuestionController

    func body(content: Content) -> some View {
        if isOn {
            content
                .focusable()
                .focusEffectDisabled()
                .focused(isFocused)
                .onAppear { isFocused.wrappedValue = true }
                .onKeyPress { press in handle(press) }
        } else {
            content
        }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        // A field of the card has the cursor, and the key is its own.
        guard !isFieldFocused, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
        // Held down, an answer would go on to answer the next card. The arrows may repeat.
        let isArrow = [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(press.key)
        guard isArrow || press.phase != .repeat else { return .handled }
        if press.key == .escape {
            controller.escape()
            return .handled
        }
        let key: QuestionKey? = switch press.key {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        case .return: press.modifiers.contains(.shift) ? nil : .confirm
        case .space: .space
        default: press.characters.count == 1 ? ComposerNSTextView.typedCommand(for: press.characters).flatMap { command in
            if case let .digit(number) = command { QuestionKey.digit(number) } else { nil }
        } : nil
        }
        guard let key, controller.handle(key) else { return .ignored }
        return .handled
    }
}

// MARK: - Previews

#if DEBUG
@MainActor
private func questionCardPreview(
    _ elicitation: ChatElicitation, queued: Int = 1, isDone: Bool = false, width: CGFloat = 560, gutter: CGFloat = 24,
    subagentTitle: String? = nil, prepare: (QuestionController) -> Void = { _ in }
) -> some View {
    let session = ChatSession(previewAgentName: "Claude Code", phase: .ready, elicitations: [elicitation])
    let controller = QuestionController(session: session, elicitation: elicitation, actions: ChatViewActions())
    prepare(controller)
    return QuestionCard(controller: controller, agentName: "Claude Code", queued: queued, isDone: isDone, subagentTitle: subagentTitle)
        .zoomedFont(.body)
        // The card gives way to a small window, which on its own a preview's would be.
        .fixedSize(horizontal: false, vertical: true)
        .padding(gutter)
        .frame(width: width)
        .background(Color(nsColor: .textBackgroundColor))
}

private var awaitingLink: ChatElicitation {
    var question = ChatPreviewSamples.linkQuestion
    question.isAwaitingCompletion = true
    return question
}

@MainActor
private func choiceWithOtherTyped(_ controller: QuestionController) {
    guard case let .choices(pages) = controller.draft.layout, let custom = pages[0].custom else { return }
    controller.update { draft in
        draft.setHighlight(pages[0].options.count)
        draft.setText("Only after the first failed sign-in", for: custom)
    }
    controller.store.requestFocus(custom.name)
}

@MainActor
private func secondPage(_ controller: QuestionController) {
    controller.update { draft in
        _ = draft.activate(row: 0)
        _ = draft.activate(row: 0)
        _ = draft.handle(.down)
    }
}

@MainActor
private func invalidTitle(_ controller: QuestionController) {
    guard let schema = controller.draft.schema, let title = schema.field(named: "title"), let email = schema.field(named: "email") else { return }
    controller.update { draft in
        draft.setText("Ok", for: title)
        draft.touch(title.name)
        draft.setText("release@acme.dev", for: email)
    }
}

#Preview("Question, Single Choice") {
    questionCardPreview(ChatPreviewSamples.choiceQuestion)
}

#Preview("Question, From a Subagent") {
    questionCardPreview(ChatPreviewSamples.choiceQuestion, subagentTitle: "Investigate the flaky login test")
}

#Preview("Question, From a Subagent, Dark") {
    questionCardPreview(ChatPreviewSamples.choiceQuestion, subagentTitle: "Investigate the flaky login test")
        .preferredColorScheme(.dark)
}

#Preview("Question, Single Choice, Dark") {
    questionCardPreview(ChatPreviewSamples.choiceQuestion, queued: 2)
        .preferredColorScheme(.dark)
}

#Preview("Question, Something Else") {
    questionCardPreview(ChatPreviewSamples.choiceQuestion, prepare: choiceWithOtherTyped)
}

#Preview("Question, Something Else, Dark") {
    questionCardPreview(ChatPreviewSamples.choiceQuestion, prepare: choiceWithOtherTyped)
        .preferredColorScheme(.dark)
}

#Preview("Question, Multiple Choice") {
    questionCardPreview(ChatPreviewSamples.multipleChoiceQuestion) { controller in
        controller.update { _ = $0.activate(row: 1) }
    }
}

#Preview("Question, Multiple Choice, Dark") {
    questionCardPreview(ChatPreviewSamples.multipleChoiceQuestion) { controller in
        controller.update { _ = $0.activate(row: 1) }
    }
    .preferredColorScheme(.dark)
}

#Preview("Questions, Page 2") {
    questionCardPreview(ChatPreviewSamples.severalQuestions, prepare: secondPage)
}

#Preview("Questions, Page 2, Dark") {
    questionCardPreview(ChatPreviewSamples.severalQuestions, prepare: secondPage)
        .preferredColorScheme(.dark)
}

/// Database answered, on Migrations.
@MainActor
private func secondOfFour(_ controller: QuestionController) {
    controller.update { _ = $0.activate(row: 1) }
}

/// Everything answered but the tests, one answer typed, then on to the review.
@MainActor
private func reviewWithOneUnanswered(_ controller: QuestionController) {
    let pages = controller.draft.pages
    controller.update { draft in
        _ = draft.activate(row: 0)
        _ = draft.activate(row: 0)
        _ = draft.activate(row: 2)
        if let custom = pages[1].custom { draft.setText("Keep the old SQLite file for one release", for: custom) }
        _ = draft.handle(.confirm)
        _ = draft.handle(.right)
        _ = draft.activate(row: 1)
    }
}

/// Two answered, on the third: the strip has scrolled to keep it in sight.
@MainActor
private func thirdOfLongHeaders(_ controller: QuestionController) {
    controller.update { draft in
        _ = draft.activate(row: 0)
        _ = draft.activate(row: 1)
    }
}

#Preview("Questions, First") {
    questionCardPreview(ChatPreviewSamples.fourQuestions)
}

#Preview("Questions, First, Dark") {
    questionCardPreview(ChatPreviewSamples.fourQuestions)
        .preferredColorScheme(.dark)
}

#Preview("Questions, Second of Four") {
    questionCardPreview(ChatPreviewSamples.fourQuestions, prepare: secondOfFour)
}

#Preview("Questions, Second of Four, Dark") {
    questionCardPreview(ChatPreviewSamples.fourQuestions, prepare: secondOfFour)
        .preferredColorScheme(.dark)
}

#Preview("Questions, Review") {
    questionCardPreview(ChatPreviewSamples.fourQuestions, prepare: reviewWithOneUnanswered)
}

#Preview("Questions, Review, Dark") {
    questionCardPreview(ChatPreviewSamples.fourQuestions, prepare: reviewWithOneUnanswered)
        .preferredColorScheme(.dark)
}

// A 420pt pane, whose gutter is 14pt.
#Preview("Questions, Long Headers, Narrow") {
    questionCardPreview(ChatPreviewSamples.longHeaderQuestions, width: 420, gutter: 14)
}

#Preview("Questions, Long Headers, Narrow, Dark") {
    questionCardPreview(ChatPreviewSamples.longHeaderQuestions, width: 420, gutter: 14)
        .preferredColorScheme(.dark)
}

#Preview("Questions, Long Headers, Narrow, Third") {
    questionCardPreview(ChatPreviewSamples.longHeaderQuestions, width: 420, gutter: 14, prepare: thirdOfLongHeaders)
}

#Preview("Question, Form, Invalid") {
    questionCardPreview(ChatPreviewSamples.formQuestion, prepare: invalidTitle)
}

#Preview("Question, Form, Invalid, Dark") {
    questionCardPreview(ChatPreviewSamples.formQuestion, prepare: invalidTitle)
        .preferredColorScheme(.dark)
}

#Preview("Question, Link") {
    questionCardPreview(ChatPreviewSamples.linkQuestion)
}

#Preview("Question, Link, Dark") {
    questionCardPreview(ChatPreviewSamples.linkQuestion)
        .preferredColorScheme(.dark)
}

#Preview("Question, Link, Waiting") {
    questionCardPreview(awaitingLink)
}

#Preview("Question, Link, Waiting, Dark") {
    questionCardPreview(awaitingLink)
        .preferredColorScheme(.dark)
}

#Preview("Question, Link, Done") {
    questionCardPreview(awaitingLink, isDone: true)
}

#Preview("Question, Not Answerable") {
    questionCardPreview(ChatPreviewSamples.unanswerableQuestion)
}

#Preview("Question, Not Answerable, Dark") {
    questionCardPreview(ChatPreviewSamples.unanswerableQuestion)
        .preferredColorScheme(.dark)
}

#Preview("Question, Long, Narrow") {
    questionCardPreview(ChatPreviewSamples.longQuestion, width: 380)
}
#endif
