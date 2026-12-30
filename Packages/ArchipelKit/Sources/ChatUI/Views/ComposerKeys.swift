import ACPKit
import Foundation

/// A key command as it reaches the composer's text view, after the input method had its turn.
enum ComposerCommand: Equatable, Sendable {
    /// Return. `modified` when Shift or Option is held.
    case newline(modified: Bool)
    case tab
    /// Shift-Tab.
    case backtab
    case escape
    case up
    case down
    case left
    case right
    /// A digit from 1 to 9 typed into an empty draft. Only reaches the keys then, and only
    /// typed, not pasted or composed by an input method.
    case digit(Int)
    /// A space typed into an empty draft, on the same terms as `digit`.
    case space
}

/// What the composer does with a key command.
enum ComposerAction: Equatable, Sendable {
    case send
    case insertNewline
    case cancelTurn
    case allowPermission
    case rejectPermission
    /// A key for the open question's card. The composer hands it on, and when the question has
    /// no use for it, does with the key what it would do without a question.
    case answerQuestion(QuestionKey)
    /// Skip the open question, or for a page to open, cancel it.
    case declineQuestion
    /// Close the conversation history panel.
    case dismissHistory
    case moveCompletion(Int)
    case acceptCompletion
    case dismissCompletion
    /// Close Find in the conversation.
    case dismissFind
    /// Take the newest queued prompt back into the composer.
    case editQueuedPrompt
    /// Put an earlier prompt, or with `false` a later one, into the composer.
    case recallPrompt(older: Bool)
    /// Move on to the agent's next mode.
    case cycleMode
    /// Put the agent's suggestion into the draft, or the next one in place of it.
    case acceptSuggestion
    /// Take the key and do nothing: a Return that cannot send yet must not put a line break into
    /// the prompt, and an Esc with nothing to cancel must not reach the text view.
    case swallow
    /// Leave the key to the text view.
    case passThrough
}

struct ComposerKeyContext: Equatable, Sendable {
    /// An input method is composing. Every key belongs to it until it commits.
    var hasMarkedText = false
    var isCompletionVisible = false
    /// The find bar is open over the conversation, with the cursor back in the composer.
    var isFindVisible = false
    var canSend = false
    /// Esc has a reply to stop, asked for or not.
    var isAgentReplying = false
    var isDraftEmpty = true
    /// A permission card is showing an allow-once button.
    var canAllowPermission = false
    /// A permission card is showing a reject button.
    var canRejectPermission = false
    /// The card above the composer is a question from the agent.
    var isQuestionOpen = false
    /// The card has been up long enough to be what the key is for. See `AskSettling`.
    var isAskSettled = true
    /// The key is held down, and the first press may already have answered a card.
    var isRepeat = false
    /// The conversation history panel is open over the composer.
    var isHistoryVisible = false
    var hasQueuedPrompts = false
    /// Up would bring back an earlier prompt: the draft is empty, or still the recalled prompt
    /// with an earlier one left. Never while the user's own text is in the composer, where the
    /// arrows move the cursor.
    var canRecallOlder = false
    /// The draft is a recalled prompt, so Down moves back toward the present.
    var canRecallNewer = false
    var canCycleMode = false
    /// The agent's suggestion shows in the empty composer.
    var isSuggestionShowing = false
    /// The draft is still the suggestion Tab put there, and there is another one to go on to.
    var canCycleSuggestion = false
}

/// How long the card above the composer has been up. A card can open between two keystrokes, and
/// an answered one makes room for the next at once: for a moment, a key is not yet an answer to it.
struct AskSettling: Equatable {
    /// Shorter than it takes to read a card, longer than between two keys of someone typing.
    static let delay: Duration = .milliseconds(500)

    /// A request, by its chat too: agents number their requests from the start, and tabs of one
    /// pane share their views.
    struct Ask: Hashable {
        var session: ObjectIdentifier
        var request: JSONRPCID
    }

    private var ask: Ask?
    private var shown = ContinuousClock.now

    mutating func show(_ ask: Ask?, at now: ContinuousClock.Instant = .now) {
        self.ask = ask
        shown = now
    }

    /// False as well for a request `show` has not heard of, which cannot have been up for long.
    func isSettled(_ ask: Ask?, at now: ContinuousClock.Instant = .now) -> Bool {
        self.ask == ask && shown.duration(to: now) >= Self.delay
    }
}

enum ComposerKeys {
    static func action(for command: ComposerCommand, in context: ComposerKeyContext) -> ComposerAction {
        if context.hasMarkedText { return .passThrough }
        if case .newline(modified: true) = command { return .insertNewline }

        if context.isCompletionVisible {
            switch command {
            case .up: return .moveCompletion(-1)
            case .down: return .moveCompletion(1)
            case .newline, .tab: return .acceptCompletion
            case .escape: return .dismissCompletion
            case .backtab, .left, .right, .digit, .space: break
            }
        }

        // With nothing typed, the keys answer the question; with a draft they keep their usual
        // meaning, so a message can still be written while the card is open.
        let mayAnswer = context.isAskSettled && !context.isRepeat
        if context.isQuestionOpen, context.isDraftEmpty, let key = Self.questionKey(for: command) {
            switch key {
            case .up, .down, .left, .right: return .answerQuestion(key)
            // The start of a message, when the card came up under the user's hands.
            case .digit: return mayAnswer ? .answerQuestion(key) : .passThrough
            case .space, .confirm: return mayAnswer ? .answerQuestion(key) : .swallow
            }
        }

        switch command {
        case .newline:
            // Only with nothing typed: someone finishing a sentence as the card appears must not
            // approve a tool call with the Return that was meant for the message.
            if context.canAllowPermission, context.isDraftEmpty { return mayAnswer ? .allowPermission : .swallow }
            return context.canSend ? .send : .swallow
        case .escape:
            // Esc closes the cheapest thing first: the completion list, then Find, and only then
            // answers a card or stops the agent. Closing Find must not stop a turn.
            if context.isFindVisible { return .dismissFind }
            if context.isHistoryVisible { return .dismissHistory }
            // Like Return above: an Esc meant for the message being written must not reject a tool
            // call or skip a question. It must not fall through to stopping the turn either, which
            // would answer the card with a no and throw away the turn with it.
            if context.canRejectPermission { return context.isDraftEmpty && mayAnswer ? .rejectPermission : .swallow }
            if context.isQuestionOpen { return context.isDraftEmpty && mayAnswer ? .declineQuestion : .swallow }
            // Never left to the text view, where Esc opens the word completion list.
            return context.isAgentReplying && !context.isRepeat ? .cancelTurn : .swallow
        case .up:
            // The queue comes before the history: it holds what was typed last.
            if context.isDraftEmpty, context.hasQueuedPrompts { return .editQueuedPrompt }
            return context.canRecallOlder ? .recallPrompt(older: true) : .passThrough
        case .down:
            return context.canRecallNewer ? .recallPrompt(older: false) : .passThrough
        case .backtab:
            return context.canCycleMode ? .cycleMode : .passThrough
        case .tab:
            return context.isSuggestionShowing || context.canCycleSuggestion ? .acceptSuggestion : .passThrough
        case .right:
            return context.isSuggestionShowing ? .acceptSuggestion : .passThrough
        case .left, .digit, .space:
            return .passThrough
        }
    }

    private static func questionKey(for command: ComposerCommand) -> QuestionKey? {
        switch command {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case let .digit(number): (1...9).contains(number) ? .digit(number) : nil
        case .space: .space
        case .newline(modified: false): .confirm
        case .newline(modified: true), .tab, .backtab, .escape: nil
        }
    }
}

/// Which row of a completion list is selected. The list changes under the selection with every
/// keystroke, so the index is only ever read through here.
enum CompletionSelection {
    /// The row to show as selected in a list of `count`: the last one when the list got shorter.
    static func index(_ index: Int, count: Int) -> Int {
        max(0, min(index, count - 1))
    }

    /// The row an arrow key moves to. Wraps around, like the system's own completion lists.
    static func index(_ index: Int, movedBy step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((Self.index(index, count: count) + step) % count + count) % count
    }
}

/// Completion of the agent's slash commands in the composer.
enum SlashCommands {
    /// What to filter commands by, or nil when the draft is not a command being typed: it has to
    /// start with a slash and still be one word.
    static func query(in draft: String) -> String? {
        guard draft.hasPrefix("/") else { return nil }
        let query = draft.dropFirst()
        guard !query.contains(where: \.isWhitespace) else { return nil }
        return String(query)
    }

    /// Commands whose name starts with the query, then those that merely contain it, each in the
    /// agent's order.
    static func matches(_ commands: [AvailableCommand], query: String) -> [AvailableCommand] {
        guard !query.isEmpty else { return commands }
        let query = query.lowercased()
        var prefixed: [AvailableCommand] = []
        var containing: [AvailableCommand] = []
        for command in commands {
            let name = displayName(command).lowercased()
            if name.hasPrefix(query) {
                prefixed.append(command)
            } else if name.contains(query) {
                containing.append(command)
            }
        }
        return prefixed + containing
    }

    /// The name without a leading slash, which some agents include.
    static func displayName(_ command: AvailableCommand) -> String {
        command.name.hasPrefix("/") ? String(command.name.dropFirst()) : command.name
    }

    /// The draft after choosing a command: ready for its arguments.
    static func insertion(for command: AvailableCommand) -> String {
        "/\(displayName(command)) "
    }

    /// What the command just put in the draft takes as its argument, while the draft is still
    /// exactly that command. The first keystroke after it is the argument, or something else.
    static func inputHint(for draft: String, in commands: [AvailableCommand]) -> String? {
        guard draft.hasPrefix("/"), draft.hasSuffix(" ") else { return nil }
        guard let command = commands.first(where: { insertion(for: $0) == draft }),
              let hint = command.inputHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty
        else { return nil }
        return hint
    }
}

/// Going back through the prompts already sent with the arrow keys, the way a shell does.
struct PromptRecall: Equatable {
    /// The sent prompts, oldest first, without ones repeated back to back.
    var history: [String]
    /// Which of them is in the composer, with the text put there. Editing that text ends the
    /// recall: from then on it is the user's own draft.
    var shown: (index: Int, text: String)?

    static func == (lhs: PromptRecall, rhs: PromptRecall) -> Bool {
        lhs.history == rhs.history && lhs.shown?.index == rhs.shown?.index && lhs.shown?.text == rhs.shown?.text
    }

    static func history(of items: [ChatItem]) -> [String] {
        var history: [String] = []
        for case let .userMessage(message) in items {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text != history.last { history.append(text) }
        }
        return history
    }

    private func index(for draft: String) -> Int? {
        guard let shown, shown.text == draft, history.indices.contains(shown.index) else { return nil }
        return shown.index
    }

    func canRecallOlder(draft: String) -> Bool {
        if let index = index(for: draft) { return index > 0 }
        return draft.isEmpty && !history.isEmpty
    }

    func canRecallNewer(draft: String) -> Bool {
        index(for: draft) != nil
    }

    /// The draft after the key, or nil when there is nowhere to go. Past the newest prompt the
    /// composer is empty again, as it was before the first Up.
    mutating func move(older: Bool, draft: String) -> String? {
        let current = index(for: draft)
        if older {
            guard canRecallOlder(draft: draft) else { return nil }
            let index = current.map { $0 - 1 } ?? history.count - 1
            shown = (index, history[index])
            return history[index]
        }
        guard let current else { return nil }
        guard current + 1 < history.count else {
            shown = nil
            return ""
        }
        shown = (current + 1, history[current + 1])
        return history[current + 1]
    }
}
