import Foundation

/// Something git started in a worktree and waits to have finished, usually because of conflicts.
public enum GitUnfinishedOperation: Equatable, Sendable, CaseIterable {
    // In the order they are looked for: a rebase stops on merges and cherry-picks of its own, which
    // leave their markers beside it.
    case rebase, merge, cherryPick, revert

    /// What git keeps in the worktree's git directory for as long as it is unfinished.
    var markers: [String] {
        switch self {
        case .rebase: ["rebase-merge", "rebase-apply"]
        case .merge: ["MERGE_HEAD"]
        case .cherryPick: ["CHERRY_PICK_HEAD"]
        case .revert: ["REVERT_HEAD"]
        }
    }

    init?(marker: String) {
        guard let operation = Self.allCases.first(where: { $0.markers.contains(marker) }) else { return nil }
        self = operation
    }
}

extension GitClient {
    /// Looks at the disk instead of asking git, since every poll of every worktree comes through here.
    static func unfinishedOperation(in folder: URL) -> (operation: GitUnfinishedOperation, message: String?)? {
        guard let directory = gitDirectory(of: folder),
              let operation = GitUnfinishedOperation.allCases.first(where: { $0.markers.contains { itemExists(at: directory.appending(path: $0)) } })
        else { return nil }
        guard operation == .merge else { return (operation, nil) }
        let message = try? String(contentsOf: directory.appending(path: "MERGE_MSG"), encoding: .utf8)
        return (operation, message.flatMap(GitParser.preparedMessage))
    }

    /// The worktree's own git directory, which for a linked worktree is not the shared one.
    private static func gitDirectory(of folder: URL) -> URL? {
        var folder = folder.standardizedFileURL
        while !itemExists(at: folder.appending(path: ".git")) {
            guard folder.path != "/" else { return nil }
            folder = folder.deletingLastPathComponent()
        }
        let entry = folder.appending(path: ".git")
        guard let contents = try? String(contentsOf: entry, encoding: .utf8) else { return entry }
        guard let line = contents.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        // Relative in a submodule, and with `worktree.useRelativePaths`.
        return URL(filePath: line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces), relativeTo: folder.appending(path: "", directoryHint: .isDirectory)).absoluteURL
    }
}

extension GitParser {
    /// `MERGE_MSG` without what git adds for the editor, the list of conflicted files. `commit -m`
    /// takes comments for part of the message. The comment character is the user's choice.
    static func preparedMessage(_ text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let end = lines.firstIndex { line in
            line.wholeMatch(of: /[^\p{L}\p{N}\s]+ Conflicts:/) != nil || line.contains("------------------------ >8 ------------------------")
        }
        let message = lines[..<(end ?? lines.endIndex)].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }
}
