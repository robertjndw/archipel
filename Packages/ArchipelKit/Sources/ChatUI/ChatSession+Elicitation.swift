import ACPKit
import ArchipelCore
import Foundation

/// A question the agent asks the user: a form to fill in, or a page to open in the browser.
/// Answer with `ChatSession.submit(_:values:)`, `acceptURL(of:)`, `decline(_:)` or `dismiss(_:)`.
public struct ChatElicitation: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        /// The fields to ask, in the agent's order.
        case form(ElicitationSchema)
        /// A page for the user to open. Show the whole URL, and its host plainly, before asking
        /// to open it. Any scheme can arrive here; `acceptURL(of:)` only opens web pages.
        case url(URL, elicitationId: String)
    }

    /// The JSON-RPC id of the agent's request.
    public let id: JSONRPCID
    /// What the agent asks and why, in its words.
    public var message: String
    public var content: Content
    /// The session it belongs to; nil when it belongs to one of the chat's own requests, such as
    /// opening the session, and can come while the chat is still starting.
    public var sessionId: String?
    /// The tool call that asks, when the agent said.
    public var toolCallId: String?
    /// The subagent that asks, by its session id; nil for the chat's own agent. Its tool call
    /// and its record are in that subagent's transcript.
    public var subagentID: String?
    /// False when a required field cannot be shown: declining or dismissing is all that is left.
    public var isAnswerable: Bool
    /// Set once the user agreed to open the page of a URL question, until the agent says the
    /// work there is done, the turn ends or the user dismisses the wait.
    public var isAwaitingCompletion = false

    /// When it came, counted with permission requests.
    var arrival = 0
    /// Its record in the transcript.
    var recordID: String?

    public init(
        id: JSONRPCID,
        message: String,
        content: Content,
        sessionId: String? = nil,
        toolCallId: String? = nil,
        subagentID: String? = nil,
        isAwaitingCompletion: Bool = false
    ) {
        self.id = id
        self.message = message
        self.content = content
        self.sessionId = sessionId
        self.toolCallId = toolCallId
        self.subagentID = subagentID
        self.isAwaitingCompletion = isAwaitingCompletion
        isAnswerable = if case let .form(schema) = content { schema.isAnswerable } else { true }
    }

    /// The field a plain reply fills in: the text of a form that asks for nothing else, or the
    /// "Something else" of a single choice. Nil for forms a reply would leave partly unanswered.
    public var replyField: ElicitationField? {
        guard case let .form(schema) = content else { return nil }
        if schema.fields.count == 1, case .text = schema.fields[0].kind { return schema.fields[0] }
        guard let pages = QuestionLayout.pages(in: schema, message: message), pages.count == 1, !pages[0].field.isRequired else { return nil }
        return pages[0].custom
    }

    /// `text` as the answer, or nil when the question takes no reply or not this one.
    public func values(forReply text: String) -> [String: ElicitationValue]? {
        guard case let .form(schema) = content, let field = replyField else { return nil }
        let values = [field.name: ElicitationValue.string(text)]
        return schema.problems(in: values).isEmpty ? values : nil
    }
}

/// Whatever the agent waits on the user for: a permission request or a question.
public enum ChatPendingRequest: Sendable, Equatable, Identifiable {
    case permission(ChatPermissionRequest)
    case elicitation(ChatElicitation)

    public var id: JSONRPCID {
        switch self {
        case let .permission(request): request.id
        case let .elicitation(elicitation): elicitation.id
        }
    }

    var arrival: Int {
        switch self {
        case let .permission(request): request.arrival
        case let .elicitation(elicitation): elicitation.arrival
        }
    }

    /// The id as the owner is told it. An agent can use 1 and "1" for two different requests.
    static func key(of id: JSONRPCID) -> String {
        switch id {
        case let .int(number): String(number)
        case let .string(text): "\"\(text)\""
        }
    }
}

extension ChatSession {
    // MARK: Waiting on the user

    /// The oldest open request of either kind: the one to show.
    public var pendingRequest: ChatPendingRequest? {
        Self.oldest(permissionRequests.first, elicitations.first)
    }

    /// How many requests of both kinds are open, for "1 of N".
    public var pendingRequestCount: Int {
        permissionRequests.count + elicitations.count
    }

    /// Whether the agent waits on the user: a permission request or a question is open, a page
    /// being worked on in the browser included.
    public var isAwaitingUser: Bool {
        !permissionRequests.isEmpty || !elicitations.isEmpty
    }

    /// The request to tell the owner about next. A page the user already opened needs no more.
    var nextRequestToAnnounce: ChatPendingRequest? {
        Self.oldest(permissionRequests.first, elicitations.first { !$0.isAwaitingCompletion })
    }

    private static func oldest(_ permission: ChatPermissionRequest?, _ elicitation: ChatElicitation?) -> ChatPendingRequest? {
        switch (permission, elicitation) {
        case let (permission?, elicitation?):
            permission.arrival <= elicitation.arrival ? .permission(permission) : .elicitation(elicitation)
        case let (permission?, nil): .permission(permission)
        case let (nil, elicitation?): .elicitation(elicitation)
        case (nil, nil): nil
        }
    }

    func nextArrival() -> Int {
        requestArrivals += 1
        return requestArrivals
    }

    /// After an answer: the owner hears of the next request as it heard of the first, since the
    /// chat still waits. With none left, the turn is back to work.
    func announceNextRequest() {
        if let next = nextAnnouncement { emit(next) }
    }

    /// Nil while the chat is starting, since the end of that is reported anyway.
    var nextAnnouncement: Event? {
        if let request = nextRequestToAnnounce { return Self.attentionEvent(for: request) }
        if isTurnRunning || followUpTask != nil || catchUp?.followUp.goesOn == true { return .agent(.activity) }
        return phase.isReady ? .agent(.attentionSettled) : nil
    }

    /// The open request the owner was told of as `key`.
    public func openRequest(_ key: String?) -> ChatPendingRequest? {
        if let request = permissionRequests.first(where: { ChatPendingRequest.key(of: $0.id) == key }) { return .permission(request) }
        return elicitations.first { ChatPendingRequest.key(of: $0.id) == key }.map(ChatPendingRequest.elicitation)
    }

    static func attentionEvent(for elicitation: ChatElicitation) -> Event {
        let message = elicitation.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return .agent(.attentionRequested(.question, message: message.isEmpty ? nil : message, request: ChatPendingRequest.key(of: elicitation.id)))
    }

    // MARK: Answering

    /// Sends the form's answers, keyed by field name. Returns what is wrong with them, and sends
    /// nothing, when they do not fit the form; empty once they went out, or when the question is
    /// no longer open. An empty string or list counts as no answer.
    @discardableResult
    public func submit(_ elicitation: ChatElicitation, values: [String: ElicitationValue]) async -> [String: ElicitationProblem] {
        guard let open = openElicitation(elicitation.id), !open.isAwaitingCompletion, case let .form(schema) = open.content else { return [:] }
        let problems = schema.problems(in: values)
        guard problems.isEmpty else { return problems }
        let content = schema.content(for: values)
        await finish(open, outcome: .answered(Self.answers(content, in: schema)), response: .accept(content: content))
        return [:]
    }

    /// Agrees to open the page of a URL question and returns it for the caller to open. The
    /// question stays, `isAwaitingCompletion` set, until the agent says the work there is done.
    /// Only web pages are opened: anything else is declined on the spot, and so is a question
    /// that is no longer open, and nil comes back.
    public func acceptURL(of elicitation: ChatElicitation) async -> URL? {
        guard let open = openElicitation(elicitation.id), !open.isAwaitingCompletion, case let .url(url, _) = open.content else { return nil }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host() != nil else {
            await decline(open)
            return nil
        }
        // Before the answer goes out, so a second click finds it taken.
        setElicitation(open.id) { $0.isAwaitingCompletion = true }
        if let recordID = open.recordID { transcript.setQuestionOutcome(.openedLink, id: recordID) }
        announceNextRequest()
        guard await client?.respond(toElicitation: open.id, with: .accept(content: nil)) == true else {
            // Withdrawn while the answer was on its way: the agent no longer wants the page opened.
            removeElicitation(open.id)
            if let recordID = open.recordID { transcript.setQuestionOutcome(.cancelled, id: recordID) }
            return nil
        }
        return url
    }

    /// Says no to the question.
    public func decline(_ elicitation: ChatElicitation) async {
        guard let open = openElicitation(elicitation.id), !open.isAwaitingCompletion else { return }
        await finish(open, outcome: .declined, response: .decline)
    }

    /// Puts the question away without an answer, which the agent hears as `cancel`. For a page
    /// the user already agreed to open, it only stops waiting: the agent has its answer.
    public func dismiss(_ elicitation: ChatElicitation) async {
        guard let open = openElicitation(elicitation.id) else { return }
        if open.isAwaitingCompletion {
            removeElicitation(open.id)
            announceNextRequest()
            return
        }
        await finish(open, outcome: .cancelled, response: .cancel)
    }

    private func finish(_ elicitation: ChatElicitation, outcome: ChatQuestionRecord.Outcome, response: ElicitationResponse) async {
        removeElicitation(elicitation.id)
        if let recordID = elicitation.recordID { transcript.setQuestionOutcome(outcome, id: recordID) }
        announceNextRequest()
        if await client?.respond(toElicitation: elicitation.id, with: response) != true, let recordID = elicitation.recordID {
            // Withdrawn while the answer was on its way, so it never counted.
            transcript.setQuestionOutcome(.cancelled, id: recordID)
        }
    }

    func openElicitation(_ id: JSONRPCID) -> ChatElicitation? {
        elicitations.first { $0.id == id }
    }

    func setElicitation(_ id: JSONRPCID, _ body: (inout ChatElicitation) -> Void) {
        guard let index = elicitations.firstIndex(where: { $0.id == id }) else { return }
        body(&elicitations[index])
    }

    func removeElicitation(_ id: JSONRPCID) {
        elicitations.removeAll { $0.id == id }
    }

    /// The answer as the transcript shows it: each answered field by its title, choices by theirs.
    static func answers(_ content: [String: ElicitationValue], in schema: ElicitationSchema) -> [ChatQuestionAnswer] {
        schema.fields.compactMap { field in
            content[field.name].map { ChatQuestionAnswer(label: field.label, value: displayValue($0, of: field)) }
        }
    }

    static func displayValue(_ value: ElicitationValue, of field: ElicitationField) -> String {
        func title(_ value: String, in options: [ElicitationOption]) -> String {
            options.first { $0.value == value }?.title ?? value
        }
        switch (value, field.kind) {
        case let (.string(text), .singleChoice(choice)): return title(text, in: choice.options)
        case let (.strings(list), .multipleChoice(choice)): return list.map { title($0, in: choice.options) }.joined(separator: ", ")
        case let (.string(text), _): return text
        case let (.strings(list), _): return list.joined(separator: ", ")
        case let (.integer(number), _): return String(number)
        case let (.number(number), _): return number.formatted()
        case let (.bool(flag), _): return flag ? String(localized: "Yes") : String(localized: "No")
        }
    }

    // MARK: Events

    func receiveElicitation(id: JSONRPCID, _ request: CreateElicitationRequest, transcript: inout ChatTranscript, effects: inout [Event]) {
        var subagentID: String?
        if let sessionId = request.scope.sessionId {
            switch transcript.target(of: sessionId) {
            case .main where isCancelling:
                // Asked before the agent noticed the stop, which is the answer.
                if let client { Task { await client.answerAsCancelled(id) } }
                return
            case .main:
                break
            case let .subagent(child):
                subagentID = child
            case .dropped:
                // Nobody here can answer it, and an agent waits for an answer for good.
                if let client { Task { await client.answerAsCancelled(id) } }
                return
            }
        }
        let content: ChatElicitation.Content
        switch request.mode {
        case let .form(schema):
            content = .form(schema)
        case let .url(elicitationId, address):
            guard let url = URL(string: address), url.scheme != nil else {
                // A page nobody could open; showing a broken address would only puzzle.
                let recordID = transcript.appendQuestion(message: request.message, toolCallId: request.scope.toolCallId, in: subagentID)
                transcript.setQuestionOutcome(.declined, id: recordID)
                if let client { Task { await client.respond(toElicitation: id, with: .decline) } }
                return
            }
            content = .url(url, elicitationId: elicitationId)
        case .unknown:
            // The connection refuses these; one that got here anyway cannot be shown.
            if let client { Task { await client.answerAsCancelled(id) } }
            return
        }
        var elicitation = ChatElicitation(
            id: id, message: request.message, content: content,
            sessionId: request.scope.sessionId, toolCallId: request.scope.toolCallId, subagentID: subagentID
        )
        elicitation.arrival = nextArrival()
        elicitation.recordID = transcript.appendQuestion(message: request.message, toolCallId: request.scope.toolCallId, in: subagentID)
        elicitations.append(elicitation)
        // Unlike a permission request, also during a replay: questions are never replayed, so one
        // that comes then is live, and a run's chat must hear of it to dismiss it.
        announceArrival(effects: &effects)
    }

    func elicitationWithdrawn(_ id: JSONRPCID, transcript: inout ChatTranscript) {
        guard let elicitation = openElicitation(id) else { return }
        removeElicitation(id)
        if !elicitation.isAwaitingCompletion, let recordID = elicitation.recordID {
            transcript.setQuestionOutcome(.cancelled, id: recordID)
        }
    }

    /// Ids the chat does not know, or no longer waits on, are ignored, as the protocol asks.
    func elicitationCompleted(_ elicitationId: String, transcript: inout ChatTranscript) {
        guard let elicitation = elicitations.first(where: { item in
            if case let .url(_, id) = item.content { id == elicitationId } else { false }
        }) else { return }
        removeElicitation(elicitation.id)
        if elicitation.isAwaitingCompletion {
            if let recordID = elicitation.recordID { transcript.setQuestionOutcome(.openedLink, id: recordID) }
            // Only this path is the agent saying the page is done; a dismissed wait or a turn
            // that ended takes the card away without it.
            viewState.questions.completed(elicitation)
        } else {
            // Done without the user, who never agreed to open the page: still open at the
            // connection, and answered the way nobody chose.
            if let recordID = elicitation.recordID { transcript.setQuestionOutcome(.cancelled, id: recordID) }
            if let client { Task { await client.answerAsCancelled(elicitation.id) } }
        }
    }

    /// Takes away the questions `shouldDrop` picks, recording them as cancelled. Returns the ids
    /// still open at the connection, for the caller to answer or to leave to the connection.
    @discardableResult
    func dropElicitations(where shouldDrop: (ChatElicitation) -> Bool, transcript: inout ChatTranscript) -> [JSONRPCID] {
        var unanswered: [JSONRPCID] = []
        for elicitation in elicitations where shouldDrop(elicitation) {
            // A page the user opened was answered already; its record says so and stays.
            guard !elicitation.isAwaitingCompletion else { continue }
            unanswered.append(elicitation.id)
            if let recordID = elicitation.recordID { transcript.setQuestionOutcome(.cancelled, id: recordID) }
        }
        elicitations.removeAll(where: shouldDrop)
        return unanswered
    }

    // MARK: Holding the start

    /// Returns once no question is open, or when the calling task is cancelled. The start's
    /// deadlines wait on this: an agent that asks the user while opening the session is not
    /// slow, it is waiting on someone who may take their time.
    func waitUntilNoElicitations() async {
        guard !elicitations.isEmpty else { return }
        nextElicitationWaiter += 1
        let id = nextElicitationWaiter
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || elicitations.isEmpty {
                    continuation.resume()
                } else {
                    elicitationWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.resumeElicitationWaiter(id) }
        }
    }

    private func resumeElicitationWaiter(_ id: Int) {
        elicitationWaiters.removeValue(forKey: id)?.resume()
    }

    func elicitationsChanged() {
        guard elicitations.isEmpty, !elicitationWaiters.isEmpty else { return }
        let waiters = elicitationWaiters
        elicitationWaiters = [:]
        waiters.values.forEach { $0.resume() }
    }
}
