import ArchipelCore
import Foundation

/// What a chat's composer held and never sent.
public struct UnsentPrompt: Equatable, Sendable {
    public var text: String
    public var attachments: [URL]

    public init(text: String, attachments: [URL] = []) {
        self.text = text
        self.attachments = attachments
    }

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty }
}

/// Unsent prompts of sessions that have no chat right now: one that restarts, runs as a terminal, or
/// went with a closed tab or an archive and may come back. By session, since each of these ends in a
/// new `ChatSession`. In memory only.
@MainActor
public struct UnsentPrompts {
    private var prompts: [Session.ID: UnsentPrompt] = [:]

    public init() {}

    /// Call before the chat is shut down. `keepingQueue` is for one whose agent goes on without it
    /// and still gets what is queued.
    public mutating func take(from chat: ChatSession, of id: Session.ID, keepingQueue: Bool = false) {
        guard let prompt = chat.takeUnsentPrompt(keepingQueue: keepingQueue) else { return }
        add(prompt, to: id)
    }

    /// Puts what is kept for the session into the composer of its chat.
    public mutating func give(to chat: ChatSession, of id: Session.ID) {
        guard let prompt = prompts.removeValue(forKey: id) else { return }
        if !prompt.text.isEmpty { chat.addToDraft(prompt.text) }
        chat.addAttachments(prompt.attachments)
    }

    /// For a session that won't come back because another one has its conversation.
    public mutating func move(from old: Session.ID, to new: Session.ID) {
        guard old != new, let prompt = prompts.removeValue(forKey: old) else { return }
        add(prompt, to: new)
    }

    private mutating func add(_ prompt: UnsentPrompt, to id: Session.ID) {
        guard let kept = prompts[id] else { return prompts[id] = prompt }
        prompts[id] = UnsentPrompt(
            text: [kept.text, prompt.text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            attachments: kept.attachments + prompt.attachments.filter { !kept.attachments.contains($0) }
        )
    }
}
