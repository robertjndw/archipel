import Foundation

// Parts of the protocol that are still drafts and may change or go away. Everything about them
// on the wire lives here, so following a change to the draft touches this file and no other:
// the updates arrive as `SessionUpdate.unknown` and are read from there instead of having cases
// of their own.
//
// Prompt suggestions (`prompt_suggestions_update`, unstable schema, RFD "Prompt Suggestions"):
// the agent predicts what the user sends next. The client advertises `session.promptSuggestions`
// as `{}`, which allows `text` and `resource_link` blocks; the `image`, `audio` and
// `embeddedContext` sub-flags are never sent. Each update replaces the whole list, an empty list
// withdraws it, and suggestions are not part of history.

/// A prompt the agent predicts the user will send next. Never sent without the user's say-so.
public struct PromptSuggestion: Sendable, Hashable {
    /// What `session/prompt` would take, as the agent wrote it. At least one block.
    public var prompt: [ContentBlock]

    public init(prompt: [ContentBlock]) {
        self.prompt = prompt
    }
}

extension PromptSuggestion {
    static let updateKind = "prompt_suggestions_update"

    /// The suggestion in `raw`, or nil when it is not one: no `prompt`, an empty one, or a block
    /// that does not decode. The whole suggestion goes then, since sending what is left of it
    /// would ask for something else.
    init?(raw: JSONValue) {
        guard let blocks = raw["prompt"]?.arrayValue, !blocks.isEmpty else { return nil }
        var prompt: [ContentBlock] = []
        for block in blocks {
            guard let decoded = try? block.decode(as: ContentBlock.self) else { return nil }
            prompt.append(decoded)
        }
        self.init(prompt: prompt)
    }
}

extension SessionUpdate {
    /// The agent's new list of prompt suggestions, most likely first, when this is a
    /// `prompt_suggestions_update`; nil for any other update. A suggestion that cannot be read is
    /// left out and the rest kept. An update without a readable `suggestions` list counts as an
    /// empty one: the list it was meant to replace is out of date either way.
    public var draftPromptSuggestions: [PromptSuggestion]? {
        guard case let .unknown(kind, raw) = self, kind == PromptSuggestion.updateKind else { return nil }
        return (raw["suggestions"]?.arrayValue ?? []).compactMap(PromptSuggestion.init(raw:))
    }
}

extension ChatTranscript {
    /// Folds the draft updates `apply(_:)` hands on. Suggestions are only for the conversation
    /// as it stands now, so replayed ones are dropped: a loaded session starts without any.
    mutating func applyDraftUpdate(_ update: SessionUpdate) {
        guard let suggestions = update.draftPromptSuggestions, !isReplaying else { return }
        promptSuggestions = suggestions
    }

    /// Drops the agent's suggestions, for when they no longer fit the conversation and the agent
    /// cannot be relied on to say so: a turn starting, or the agent gone.
    public mutating func dropPromptSuggestions() {
        if !promptSuggestions.isEmpty { promptSuggestions = [] }
    }
}
