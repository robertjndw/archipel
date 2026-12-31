import ACPKit
import AgentKit
import AppKit
import ArchipelCore
import ChatUI
import TerminalKit

extension AppModel {
    /// Agents leave key handling of a paste to the next read; pressing Return in the same instant
    /// can land in the paste and become a newline instead of sending the message.
    static let replySubmitDelay = Duration.milliseconds(150)
    /// How often to check whether screen sharing ended while notifications are held.
    static let sharingPollInterval = Duration.seconds(3)

    // MARK: Posting

    func deliverNotification(subject: AttentionSubject, activity: SessionActivity, title: String, subtitle: String) {
        // With condensed lines off nothing ever waits, and this is a plain synchronous post.
        if deferBanner(subject: subject, activity: activity, title: title, subtitle: subtitle) { return }
        postBanner(subject: subject, activity: activity, title: title, subtitle: subtitle)
    }

    /// Also where a banner that waited for its line goes out, so one held back that long is still
    /// held while the screen is shared.
    func postBanner(subject: AttentionSubject, activity: SessionActivity, title: String, subtitle: String) {
        guard settings.holdsNotificationsWhileSharingScreen else {
            return sendBanner(subject: subject, activity: activity, title: title, subtitle: subtitle)
        }
        // Drops a banner of this session that is still waiting for the check below. It would go out first
        // and make this one count as outdated.
        notifier.invalidate(sessionID: subject.id)
        let revision = notifier.revision(of: subject.id)
        Task {
            let isShared = await screenSharing.refresh()
            // The user may have looked at the session meanwhile, or its state moved on.
            guard notifier.revision(of: subject.id) == revision, attentionSubject(subject.id) != nil, !isBeingViewed(subject.id) else { return }
            guard isShared else { return sendBanner(subject: subject, activity: activity, title: title, subtitle: subtitle) }
            // What the session's older notification said is out of date, and the summary will cover it.
            notifier.clear(sessionID: subject.id)
            notifier.held.hold(subject.id)
            watchForSharingToEnd()
        }
    }

    private func sendBanner(subject: AttentionSubject, activity: SessionActivity, title: String, subtitle: String) {
        // While the Live Activity shows, it speaks up in place of the notification.
        if liveActivity.alert(about: subject.id, playsSound: settings.playsNotificationSound) {
            notifier.clear(sessionID: subject.id)
            return
        }
        // A run's banner only opens it. What it waits for is decided in its tab, with the plan in view.
        let category: AttentionNotifier.Category? = switch subject {
        case .session(let session): notificationCategory(for: session, activity: activity)
        case .run: nil
        }
        notifier.post(
            sessionID: subject.id,
            title: title,
            subtitle: subtitle,
            body: notificationBody(for: subject.id, activity: activity),
            playsSound: settings.playsNotificationSound,
            status: activity.status,
            request: activity.pendingRequest,
            category: category
        )
    }

    func notificationBody(for id: UUID, activity: SessionActivity) -> String? {
        // A request without a summary must not borrow the text of whatever came before it.
        activity.pendingRequest.map(\.summary) ?? attentionLine(for: id, activity: activity) ?? activity.lastMessage
    }

    /// Buttons only where the app knows how to answer: an agent prompt, not a shell or a script (which
    /// always runs as one), since those could take a reply as a command.
    func notificationCategory(for session: Session, activity: SessionActivity) -> AttentionNotifier.Category? {
        let agent = effectiveAgent(for: session)
        guard agent.acceptsPrompts else { return nil }
        // A banner that does not show all of what is asked, or cannot say which of several
        // prompts the terminal is on, only opens the session.
        if activity.needsUser, !activity.canAnswerUnseen { return nil }
        guard !activity.isOutOfTouch else { return nil }
        switch activity.status {
        case .needsAttention(.permission):
            if let chat = chat(of: session.id) {
                guard case .permission(let request)? = chat.openRequest(activity.pendingRequest?.id) else { return nil }
                return Self.allowAndDeny(request) == nil ? nil : .permission
            }
            // An agent whose prompt we cannot read gets a notification that only opens the session. So does
            // a request that says too little to recognize its prompt on screen.
            guard agent.adapter.capabilities.answersApprovalsInTerminal, RequestSubject(activity.pendingRequest?.summary) != nil else { return nil }
            return .permission
        case .needsAttention(.question):
            // A chat takes no prompt while it asks something, so a reply has to be an answer. Signing in
            // and pages to open are questions as well, and have none.
            if let chat = chat(of: session.id) {
                guard case .elicitation(let question)? = chat.openRequest(activity.pendingRequest?.id) else { return nil }
                return question.replyField == nil ? nil : .reply
            }
            return .reply
        case .finished:
            return .reply
        default:
            return nil
        }
    }

    // MARK: Answering

    /// Types the user's answer into the agent's terminal, without bringing Archipel forward. Anything
    /// that no longer matches what the notification was about opens the session instead, so the user
    /// sees what is really there rather than having a keypress land on a different prompt.
    func answer(_ response: AttentionNotifier.Response) {
        guard notifier.isCurrent(response) else { return bringForward(insteadOf: response) }
        answer(response, about: notifier.request(answeredBy: response))
    }

    /// Also for the Live Activity's buttons, which carry their own token. `request` is the one the
    /// user was shown.
    func answer(_ response: AttentionNotifier.Response, about request: SessionActivity.PendingRequest?) {
        let id = response.sessionID
        let current = activity(for: id)
        let status = current.status
        guard let session = workspace.session(id: id), effectiveAgent(for: session).acceptsPrompts,
              AttentionNotifier.statusKey(status) == response.status,
              // The banner named one request. Another may have taken its place without the status
              // changing, and the key would then answer something the user never read.
              request.map({ current.pendingRequest?.isSame(as: $0) == true }) ?? (current.pendingRequest == nil),
              !current.needsUser || current.canAnswerUnseen,
              // The key would only arrive once the machine is back. By then the prompt may have been
              // answered elsewhere, and another one be up.
              canReach(id, doing: current)
        else { return bringForward(insteadOf: response) }
        if let chat = chat(of: id) { return answer(response, in: chat, about: request) }
        guard let terminal = terminal(of: id),
              // A hand-started Claude may have exited since, and the shell would run the answer as a command.
              detectedAgentHoldsTerminal(id)
        else { return bringForward(id) }

        // The live grid, not the viewport: if the user scrolled back, the viewport may show an old,
        // already answered menu, or hide the one that is really waiting. Not being able to read it
        // at all means not knowing what a keypress would do.
        guard let screen = terminal.readActiveScreenText() else { return bringForward(id) }

        switch response.choice {
        case .allow, .deny:
            // The hooks may have missed something, so check that the prompt is the one the user read about.
            guard status == .needsAttention(.permission), let prompt = ApprovalPrompt.parse(screen: screen),
                  let subject = RequestSubject(request?.summary), prompt.isAbout(subject)
            else { return bringForward(id) }
            let allowing = if case .allow = response.choice { true } else { false }
            guard terminal.sendKey(TerminalKey(allowing ? prompt.allow : prompt.deny)) else { return bringForward(id) }
            // Denying makes both agents drop the turn and wait at their prompt.
            resolveAttention(of: id, to: allowing ? .working : .finished)

        case .reply(let text):
            let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return }
            // A question can come as a menu (Claude's elicitation forms, for one), where pasted text
            // would be taken as choices and the Return after it would pick the focused row. Checked
            // whatever the status says, since a menu can appear after the notification was posted.
            if ApprovalPrompt.trailingMenu(in: screen) != nil {
                return bringForward(id)
            }
            // Return would send what the user was typing along with the reply.
            if live(id)?.process.isPromptHalfTyped == true, !PromptLine.isEmpty(screen: screen) {
                terminal.sendText(" " + message)
                return bringForward(id)
            }
            terminal.sendText(message)
            Task { [weak self] in
                try? await Task.sleep(for: Self.replySubmitDelay)
                // A restart in the meantime would send Return to a fresh process, and if a hand-started
                // Claude exited, the shell would run the reply as a command.
                guard let self, self.terminal(of: id) === terminal, self.detectedAgentHoldsTerminal(id) else { return }
                terminal.sendKey(.enter)
            }
            resolveAttention(of: id, to: .working)
        }
    }

    /// Whether an answer to the session's terminal or chat would arrive right away.
    private func canReach(_ id: Session.ID, doing activity: SessionActivity) -> Bool {
        guard !activity.isOutOfTouch else { return false }
        // A lost connection is known a while before the session counts as out of touch. A Claude on this
        // Mac can be answered without the machine.
        guard let state = remote(of: id), !state.isChat, state.claude == nil else { return true }
        return isHeard(id)
    }

    /// A chat's request carries its own options, so there is no screen to read and nothing to type.
    private func answer(_ response: AttentionNotifier.Response, in chat: ChatSession, about request: SessionActivity.PendingRequest?) {
        let id = response.sessionID
        switch response.choice {
        case .allow, .deny:
            // By its id: the chat can have others open, and the user only read this one.
            guard case .permission(let request)? = chat.openRequest(request?.id), let options = Self.allowAndDeny(request)
            else { return bringForward(id) }
            let allowing = if case .allow = response.choice { true } else { false }
            Task { await chat.respond(to: request, optionId: allowing ? options.allow : options.deny) }
            // Working either way: some agents carry on after a denial and others end the turn, and
            // the chat reports which. A subagent's request can be all that is left of a turn.
            resolveAttention(of: id, to: chat.isTurnRunning ? .working : .finished)

        case .reply(let text):
            let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return }
            if let request {
                guard case .elicitation(let question)? = chat.openRequest(request.id), let values = question.values(forReply: message)
                else { return bringForward(insteadOf: response) }
                Task { await chat.submit(question, values: values) }
                return resolveAttention(of: id, to: chat.isTurnRunning ? .working : .finished)
            }
            // A chat that is starting, signed out or busy takes no prompt, and the user should see why.
            guard chat.send(text: message) else { return bringForward(insteadOf: response) }
            resolveAttention(of: id, to: .working)
        }
    }

    /// The options behind Allow and Deny. Only a request offering both a one-time allow and a
    /// one-time reject gets the buttons: "always" choices change the agent's rules, which a button
    /// in a notification should not do behind the user's back.
    private static func allowAndDeny(_ request: ChatPermissionRequest) -> (allow: String, deny: String)? {
        guard let allow = request.options.first(where: { $0.kind == .allowOnce }),
              let deny = request.options.first(where: { $0.kind == .rejectOnce })
        else { return nil }
        return (allow.optionId, deny.optionId)
    }

    private func bringForward(_ id: Session.ID) {
        jump(to: id)
    }

    /// For an answer that can't be given. A reply is kept in the chat's composer.
    private func bringForward(insteadOf response: AttentionNotifier.Response) {
        if case .reply(let text) = response.choice, let chat = chat(of: response.sessionID) {
            let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty { chat.addToDraft(message) }
        }
        bringForward(response.sessionID)
    }

    /// Keeps track of whether a terminal's prompt holds something the user has not sent.
    func noteInput(_ input: TerminalInput, in id: Session.ID) {
        let holdsText = input == .text
        guard holdsText != (live(id)?.process.isPromptHalfTyped ?? false) else { return }
        // A key that answers the agent's menu leaves the prompt as it is. The status alone can't tell:
        // without hooks, the same key press has already marked the request as seen.
        guard activity(for: id).status != .needsAttention(.permission),
              terminal(of: id)?.readActiveScreenText().flatMap(ApprovalPrompt.trailingMenu) == nil
        else { return }
        ensureLive(id).process.isPromptHalfTyped = holdsText
    }

    // MARK: Holding back while sharing

    private func watchForSharingToEnd() {
        guard notifier.holdWatch == nil else { return }
        notifier.holdWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.sharingPollInterval)
                guard let self else { return }
                // Turning the setting off counts as the end, so nothing stays held indefinitely.
                if self.settings.holdsNotificationsWhileSharingScreen, await self.screenSharing.refresh() { continue }
                self.notifier.holdWatch = nil
                self.releaseHeldNotifications()
                return
            }
        }
    }

    private func releaseHeldNotifications() {
        let held = notifier.held
        notifier.held.removeAll()
        guard let summary = held.summary(activities: activities), let target = summary.sessionID else { return }
        if settings.suppressesNotificationsWhileActive, NSApp.isActive { return }
        notifier.postSummary(
            title: String(localized: "While you were busy"),
            body: summary.text,
            sessionID: target,
            covering: summary.covered,
            playsSound: settings.playsNotificationSound
        )
    }
}

private extension TerminalKey {
    init(_ key: PromptKey) {
        switch key {
        case .escape: self = .escape
        case .enter: self = .enter
        case .character(let character): self = .character(character)
        }
    }
}
