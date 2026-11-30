import Foundation

/// How a host that uses the chat for something more specific than a conversation wants it worded.
/// An orchestrator's planner is a chat whose first message is a goal, and whose replies end in a
/// block of JSON meant for the app, not for the reader.
public struct ChatPresentation: Sendable, Equatable {
    /// Stands in for "Chat with <agent>" before anything was said.
    public var welcomeTitle: String?
    /// Stands in for "Message <agent>" until the first message is sent.
    public var composerPlaceholder: String?
    /// Fenced code blocks to show as one line each: the block's info string, and what to say
    /// instead. The agent writes these for the app to read, and pages of JSON in the middle of
    /// a reply bury what it wrote for the person.
    public var foldedBlocks: [String: String]

    public init(welcomeTitle: String? = nil, composerPlaceholder: String? = nil, foldedBlocks: [String: String] = [:]) {
        self.welcomeTitle = welcomeTitle
        self.composerPlaceholder = composerPlaceholder
        self.foldedBlocks = foldedBlocks
    }

    /// `text` with every block named in `foldedBlocks` replaced by its line, in italics.
    ///
    /// A block that is still being written has no closing fence yet and is folded to the end of
    /// the text, so the JSON never flashes by while a reply streams in.
    public func folding(_ text: String) -> String {
        guard !foldedBlocks.isEmpty, text.contains("```") || text.contains("~~~") else { return text }
        var output: [Substring] = []
        var open: (marker: Character, length: Int)?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if let fence = open {
                // Only a fence of the same character and at least the opening length closes it,
                // which is what lets JSON strings carry shorter runs of backticks.
                let run = trimmed.prefix { $0 == fence.marker }
                if run.count >= fence.length, trimmed.dropFirst(run.count).allSatisfy(\.isWhitespace) { open = nil }
                continue
            }
            guard let marker = trimmed.first, marker == "`" || marker == "~" else {
                output.append(line)
                continue
            }
            let run = trimmed.prefix { $0 == marker }
            let tag = trimmed.dropFirst(run.count).split(whereSeparator: \.isWhitespace).first.map(String.init)
            guard run.count >= 3, let tag, let label = foldedBlocks[tag] else {
                output.append(line)
                continue
            }
            open = (marker, run.count)
            output.append(Substring("*\(label)*"))
        }
        return output.joined(separator: "\n")
    }
}
