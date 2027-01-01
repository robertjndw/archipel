import Foundation

/// What a request is about, parsed from the line the user read. The app only answers if the agent's prompt
/// shows the same: calls run side by side, so another request can be the one on screen.
public struct RequestSubject: Equatable, Sendable {
    private let tool: String
    private let detail: String?

    /// `summary` is a `ToolRequestSummary`, or the text of Codex's own notification, which also puts the command
    /// after a colon. Nil for a line that names no call, such as "Claude needs your permission".
    public init?(_ summary: String?) {
        guard let summary else { return nil }
        // Codex's own notification for a patch. One for several files only says how many.
        if let edit = summary.wholeMatch(of: /Codex wants to edit (.+)/), edit.1.wholeMatch(of: /\d+ files/) == nil {
            tool = "Edit"
            detail = String(edit.1)
        } else if let colon = summary.firstRange(of: ": "), colon.lowerBound > summary.startIndex, colon.upperBound < summary.endIndex {
            tool = String(summary[..<colon.lowerBound])
            detail = String(summary[colon.upperBound...])
        } else if !summary.isEmpty, !summary.contains(where: \.isWhitespace) {
            // The tools of an MCP server are "mcp__server__tool", and shown by the last part.
            tool = summary.firstRange(of: /^mcp__.+__/).map { String(summary[$0.upperBound...]) } ?? summary
            detail = nil
        } else {
            return nil
        }
    }

    /// The tools that name a file. Agents show its path relative to the worktree or the home folder.
    private static let fileTools: Set<String> = ["Edit", "MultiEdit", "Write", "Read", "NotebookEdit", "Glob", "Grep", "LS"]

    /// `lines` are those of the prompt above its menu.
    fileprivate func isShown(in lines: [String]) -> Bool {
        guard let detail else { return Self.words(of: lines).contains { $0.caseInsensitiveCompare(tool) == .orderedSame } }
        if Self.fileTools.contains(tool), detail.hasPrefix("/") { return Self.isPath(detail, shownIn: lines) }
        return Self.isText(detail, shownIn: lines) || Self.isDestination(detail, shownIn: lines)
    }

    /// Whole lines, or a string in quotes as in the arguments of an MCP tool: "git status" must not be taken
    /// for "cd x && git status". Compared without spaces, since a narrow pane breaks it anywhere.
    private static func isText(_ text: String, shownIn lines: [String]) -> Bool {
        let text = compact(text)
        guard !text.isEmpty else { return false }
        if compact(lines.joined()).contains("\"\(text)\"") { return true }
        for start in lines.indices {
            var rest = text[...]
            // Codex puts a shell's prompt in front of a command.
            var first = lines[start].hasPrefix("$ ") ? lines[start].dropFirst(2) : lines[start][...]
            // Claude lists what it fetches as "url: https://...".
            if text.hasPrefix("http"), first.hasPrefix("url: ") { first = first.dropFirst(5) }
            for line in [first] + lines[(start + 1)...].map({ $0[...] }) {
                let part = compact(line)
                guard !part.isEmpty, rest.hasPrefix(part) else { break }
                rest = rest.dropFirst(part.count)
                if rest.isEmpty { return true }
            }
        }
        return false
    }

    /// Codex shows the whole path of an edited file on the lines below "Destination:", broken anywhere.
    private static func isDestination(_ path: String, shownIn lines: [String]) -> Bool {
        guard let label = lines.firstIndex(of: "Destination:") else { return false }
        return compact(lines[(label + 1)...].prefix { !$0.isEmpty }.joined()).hasSuffix("/" + compact(path))
    }

    /// Every path shown with that file name has to be the end of `path`. Otherwise it is another file.
    private static func isPath(_ path: String, shownIn lines: [String]) -> Bool {
        let components = path.split(separator: "/")
        guard let name = components.last else { return false }
        let shown = words(of: lines).map { $0.split(separator: "/").filter { ![".", "..", "~"].contains($0) } }.filter { $0.last == name }
        return !shown.isEmpty && shown.allSatisfy { components.reversed().starts(with: $0.reversed()) }
    }

    private static func words(of lines: [String]) -> [Substring] {
        let marks = CharacterSet(charactersIn: "?!:;,()[]{}\"'`")
        return lines.flatMap { $0.split { $0.isWhitespace || $0.unicodeScalars.allSatisfy(marks.contains) } }
            // The period at the end of a sentence doesn't belong to the name before it.
            .map { $0.hasSuffix(".") ? $0.dropLast() : $0 }
    }

    private static func compact(_ text: some StringProtocol) -> String { String(text.filter { !$0.isWhitespace }) }
}

extension ApprovalPrompt {
    /// Whether the prompt shows that it is about `subject`. False when that can't be told.
    public func isAbout(_ subject: RequestSubject) -> Bool { subject.isShown(in: question) }
}
