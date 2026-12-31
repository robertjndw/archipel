import ArchipelCore
import Foundation

/// What a chat's composer held and never sent.
public struct UnsentPrompt: Equatable, Codable, Sendable {
    public var text: String
    public var attachments: [URL]

    public init(text: String, attachments: [URL] = []) {
        self.text = text
        self.attachments = attachments
    }

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty }

    /// Adds what was written after it.
    mutating func append(_ other: UnsentPrompt) {
        text = [text, other.text].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
        attachments += other.attachments.filter { !attachments.contains($0) }
    }
}

/// Unsent prompts of sessions that have no chat right now: one that restarts, runs as a terminal, or
/// went with a closed tab or an archive and may come back. By session, since each of these ends in a
/// new `ChatSession`. `UnsentPromptStore` keeps them while the app is closed.
@MainActor
public struct UnsentPrompts {
    private var prompts: [Session.ID: UnsentPrompt] = [:]

    public init(_ prompts: [Session.ID: UnsentPrompt] = [:]) {
        self.prompts = prompts
    }

    /// Call before the chat is shut down. `keepingQueue` is for one whose agent goes on without it
    /// and still gets what is queued.
    public mutating func take(from chat: ChatSession, of id: Session.ID, keepingQueue: Bool = false) {
        guard let prompt = chat.takeUnsentPrompt(keepingQueue: keepingQueue) else { return }
        add(prompt, to: id)
    }

    /// Keeps a message the app should have sent for the user but couldn't. It comes back as a draft, so the
    /// user decides whether to send it.
    public mutating func add(_ text: String, to id: Session.ID) {
        let prompt = UnsentPrompt(text: text)
        if !prompt.isEmpty { add(prompt, to: id) }
    }

    /// The files attached to any of them.
    public var files: Set<URL> { Set(prompts.values.flatMap(\.attachments)) }

    /// Everything there is, with what `chats` hold now, which they keep. For the next run of the app.
    public func all(with chats: [(id: Session.ID, chat: ChatSession)]) -> [Session.ID: UnsentPrompt] {
        var all = self
        for (id, chat) in chats {
            if let prompt = chat.unsentPrompt { all.add(prompt, to: id) }
        }
        return all.prompts
    }

    /// Puts what is kept for the session into the composer of its chat.
    public mutating func give(to chat: ChatSession, of id: Session.ID) {
        guard let prompt = prompts.removeValue(forKey: id) else { return }
        if !prompt.text.isEmpty { chat.addToDraft(prompt.text) }
        chat.restoreAttachments(prompt.attachments)
    }

    /// For a session that won't come back because another one has its conversation.
    public mutating func move(from old: Session.ID, to new: Session.ID) {
        guard old != new, let prompt = prompts.removeValue(forKey: old) else { return }
        add(prompt, to: new)
    }

    private mutating func add(_ prompt: UnsentPrompt, to id: Session.ID) {
        prompts[id, default: UnsentPrompt(text: "")].append(prompt)
    }
}
