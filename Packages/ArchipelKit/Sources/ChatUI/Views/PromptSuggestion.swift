import ACPKit
import AppKit
import SwiftUI
import UISupport

// The agent's guess at the next prompt, drawn as ghost text in the empty composer. Tab or Right
// Arrow puts it into the draft, where it is the user's to send, edit or throw away; nothing is
// ever sent that the user did not take. The protocol side is a draft (see `ACPDraft.swift`), so
// everything the composer needs for it is kept here.

/// One of the agent's suggestions, ready for the composer.
struct ChatPromptSuggestion: Sendable, Hashable, Identifiable {
    /// Its place among the suggestions offered.
    var id: Int
    /// The prompt on one line, as it goes into the draft.
    var text: String

    /// Longer than this is not a prompt anyone was about to type, and on one line nobody could
    /// read it before taking it.
    static let maximumLength = 1_000
    /// Tab goes round these; more would be a list nobody reads one at a time.
    static let maximumCount = 5

    /// The suggestions the composer can offer, most likely first. Only text is offered: a
    /// suggestion with a linked file or any other block goes whole, since its text alone would
    /// ask for something else. So do empty ones and repeats.
    static func offered(_ suggestions: [PromptSuggestion]) -> [ChatPromptSuggestion] {
        var texts: [String] = []
        for suggestion in suggestions {
            guard let text = text(of: suggestion), !texts.contains(text) else { continue }
            texts.append(text)
            if texts.count == maximumCount { break }
        }
        return texts.enumerated().map { ChatPromptSuggestion(id: $0.offset, text: $0.element) }
    }

    static func text(of suggestion: PromptSuggestion) -> String? {
        var text = ""
        for block in suggestion.prompt {
            guard case let .text(part) = block else { return nil }
            text += part
        }
        let typed = typeable(text)
        guard !typed.isEmpty, typed.count <= maximumLength else { return nil }
        return typed
    }

    /// `text` as someone could have typed it into the composer for the ghost to show it whole:
    /// one line, no control characters, nothing around it. The ghost is a single line, and what
    /// Tab puts in the draft must be what was on screen.
    static func typeable(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var scalars = String.UnicodeScalarView()
        for scalar in lines.joined(separator: " ").unicodeScalars {
            if scalar == "\t" {
                scalars.append(" ")
            } else if scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }
}

extension ChatSession {
    /// The agent's suggestions as the composer offers them. Empty when it has none for the
    /// conversation as it stands.
    var promptSuggestions: [ChatPromptSuggestion] {
        ChatPromptSuggestion.offered(transcript.promptSuggestions)
    }
}

/// When the ghost may show: only where it is the one thing on offer and cannot be mistaken for
/// anything typed. Every condition is its own field so the rule can be tested whole.
struct SuggestionVisibility: Equatable {
    var isReady = true
    /// No draft and no attachments.
    var isComposerEmpty = true
    var isTurnRunning = false
    /// A permission card or a question is open; answering it comes first.
    var isAwaitingUser = false
    var hasQueuedPrompts = false
    /// A slash command's argument hint is drawn where the ghost would go.
    var hasCommandHint = false
    var isHistoryVisible = false
    var isFindVisible = false
    /// The host words the composer itself, as an orchestrator pane does, and directs what is
    /// written there.
    var hasHostPlaceholder = false

    var allowsSuggestion: Bool {
        isReady && isComposerEmpty && !isTurnRunning && !isAwaitingUser && !hasQueuedPrompts
            && !hasCommandHint && !isHistoryVisible && !isFindVisible && !hasHostPlaceholder
    }

    /// The one of `suggestions` the composer shows now, if any.
    @MainActor
    static func shown(
        _ suggestions: [ChatPromptSuggestion], in session: ChatSession, presentation: ChatPresentation, hasCommandHint: Bool
    ) -> ChatPromptSuggestion? {
        let visibility = SuggestionVisibility(
            isReady: session.phase.isReady,
            isComposerEmpty: session.draft.isEmpty && session.attachments.isEmpty,
            isTurnRunning: session.isTurnRunning,
            isAwaitingUser: session.isAwaitingUser,
            hasQueuedPrompts: !session.queuedPrompts.isEmpty,
            hasCommandHint: hasCommandHint,
            isHistoryVisible: session.isShowingHistory,
            isFindVisible: session.viewState.find.isPresented,
            hasHostPlaceholder: presentation.composerPlaceholder != nil
        )
        return visibility.allowsSuggestion ? suggestions.first : nil
    }
}

/// What Tab does with the suggestions: the first into the empty draft, then, as long as the
/// draft is still exactly what Tab put there, the next one in its place, round and round. Any
/// edit makes the draft the user's own, and Tab is a tab again.
struct SuggestionCycle: Equatable {
    struct Shown: Equatable {
        var index: Int
        var text: String
    }

    private(set) var shown: Shown?

    func canCycle(draft: String, suggestions: [ChatPromptSuggestion]) -> Bool {
        guard let shown, shown.text == draft, suggestions.count > 1,
              suggestions.indices.contains(shown.index), suggestions[shown.index].text == draft
        else { return false }
        return true
    }

    /// The draft after Tab, or nil when Tab has nothing to put there.
    mutating func advance(draft: String, suggestions: [ChatPromptSuggestion]) -> String? {
        let index: Int
        if canCycle(draft: draft, suggestions: suggestions), let shown {
            index = (shown.index + 1) % suggestions.count
        } else if draft.isEmpty, !suggestions.isEmpty {
            index = 0
        } else {
            return nil
        }
        shown = Shown(index: index, text: suggestions[index].text)
        return suggestions[index].text
    }

    /// Puts the next suggestion in through the text view, as if typed: Undo takes it back out and
    /// the cursor ends behind it. Nil, changing nothing, when there is none or an input method is
    /// composing.
    @MainActor
    mutating func fill(_ editor: ComposerEditor, draft: String, suggestions: [ChatPromptSuggestion]) -> String? {
        var next = self
        guard let text = next.advance(draft: draft, suggestions: suggestions),
              editor.replace(NSRange(location: 0, length: (draft as NSString).length), with: text)
        else { return nil }
        self = next
        return text
    }

    /// The composer's label while `suggestion` shows. The ghost is drawn outside the text
    /// VoiceOver reads, so the label carries it.
    static func accessibilityLabel(placeholder: String, suggestion: ChatPromptSuggestion?) -> String {
        guard let suggestion else { return placeholder }
        return String(localized: "\(placeholder). Suggestion: \(suggestion.text), press Tab to accept")
    }
}

/// The suggestion in the empty composer, where the placeholder would be and in its style, with
/// the key that takes it.
struct PromptSuggestionGhost: View {
    let text: String

    var body: some View {
        // At the start of the empty draft, which is where the placeholder sits. The text view's
        // own end-of-text rect trails a change of the draft by a run loop turn.
        ComposerGhostText(text: text, caret: .zero) {
            Image(systemName: "arrow.right.to.line")
                .imageScale(.small)
                .foregroundStyle(.quaternary)
        }
    }
}

extension View {
    /// Lays the suggestion over the composer's text view while it shows. The caller leaves out
    /// its placeholder meanwhile.
    func promptSuggestionGhost(_ suggestion: ChatPromptSuggestion?) -> some View {
        modifier(PromptSuggestionOverlay(suggestion: suggestion))
    }
}

private struct PromptSuggestionOverlay: ViewModifier {
    let suggestion: ChatPromptSuggestion?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if let suggestion {
                    PromptSuggestionGhost(text: suggestion.text)
                        // Fades in, but leaves at once: a keystroke must not land on top of it.
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
            // The placeholder fades out under the same animation as the ghost comes.
            .animation(reduceMotion ? nil : Motion.hover, value: suggestion)
            // Read out when it comes, since VoiceOver's cursor stays in the text.
            .onChange(of: suggestion?.text) { _, text in
                if let text { ChatAnnouncement.post(String(localized: "Suggestion: \(text). Press Tab to accept.")) }
            }
    }
}
