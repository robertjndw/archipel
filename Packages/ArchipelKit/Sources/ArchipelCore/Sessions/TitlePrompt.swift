import Foundation

/// The user's prompt as far as titling a session goes. The text is only ever passed on to ask for a
/// title once, so nothing here keeps it.
public enum TitlePrompt {
    /// A title is a few words, and the start of a prompt is what says what it is about. Keeping
    /// this short also bounds what travels through the hook socket and into the model's prompt.
    public static let maxLength = 600

    /// The prompt trimmed and cut to `maxLength`, or nil when it is not a string or empty.
    public static func excerpt(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > maxLength ? String(trimmed.prefix(maxLength)) : trimmed
    }

    /// Whether `text` says enough about the work to name the session after it. "hi", "continue" and
    /// slash commands do not, and a later prompt that does then gets to be the one that counts.
    public static func canTitle(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // "/" is a slash command to the agent, "!" a shell command in Claude and Codex.
        guard let first = trimmed.first, first != "/", first != "!" else { return false }
        return trimmed.split(whereSeparator: \.isWhitespace).count >= 3
    }
}
