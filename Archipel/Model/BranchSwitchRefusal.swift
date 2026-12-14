import Foundation

/// A refused switch, split into the parts the branch list shows. git reports it as one block of
/// text with the file list in the middle.
struct BranchSwitchRefusal: Equatable {
    var branch: String
    /// What is in the way and what to do about it.
    var explanation: String
    /// The files git named, as paths from the worktree's root.
    var files: [String]

    var title: String {
        String(localized: "Can’t Switch to \u{201C}\(branch)\u{201D}")
    }

    /// Everything in one string, for VoiceOver.
    var spokenSummary: String {
        ([title, explanation] + files).joined(separator: ". ")
    }

    /// `message` is what `GitError(switchFailure:)` made of git's output: prose lines, with the
    /// file list indented between them.
    init(branch: String, message: String) {
        self.branch = branch
        let lines = message.split(whereSeparator: \.isNewline)
        let prose = lines.filter { $0.first?.isWhitespace == false }.map(String.init)
        files = lines.filter { $0.first?.isWhitespace == true }.map { $0.trimmingCharacters(in: .whitespaces) }
        let headers = prose.filter { $0.hasSuffix(":") }
        // Only the two refusals that list files are reworded, and only when there is one list:
        // git can report changed and untracked files together, each with its own advice. git also
        // runs in the user's language here, so anything we don't recognize keeps its wording.
        if !files.isEmpty, headers.count == 1, let header = headers.first {
            let count = files.count
            if header.contains("local changes") {
                explanation = count == 1
                    ? String(localized: "Your uncommitted changes to this file would be overwritten. Commit or stash them first.")
                    : String(localized: "Your uncommitted changes to these \(count) files would be overwritten. Commit or stash them first.")
                return
            }
            if header.contains("untracked") {
                explanation = count == 1
                    ? String(localized: "This untracked file would be overwritten. Move or remove it first.")
                    : String(localized: "These \(count) untracked files would be overwritten. Move or remove them first.")
                return
            }
        }
        explanation = prose.joined(separator: " ")
    }
}
