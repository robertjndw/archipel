import Foundation

/// Instructions and prompts per suggestion. Instructions are fixed text; everything that comes from the
/// user's work (diffs, titles, prompts, agent messages) goes into the prompt only, so a diff that says
/// "ignore the above" cannot rewrite the task. The on-device model is small, so the instructions are short,
/// concrete and carry a few tiny examples rather than rules.
enum SuggestionPrompts {
    static let maxSessionTitles = 5
    static let maxRecentSubjects = 8
    /// Titles, subjects and branch names are context, not payload; one runaway line must not eat the diff.
    static let maxContextLineLength = 100

    static let branchNameInstructions = """
        You name git branches. Reply with only a short branch name: 2 to 5 lowercase English words \
        joined by hyphens, describing the change. No prefix, no slash, no quotes, no explanation.
        Examples: fix-login-crash, add-dark-mode, update-readme-install-steps
        """

    /// Two fixed variants rather than one that mentions both styles: shown a "feat:" example, the small
    /// model prefixes everything, whatever the recent subjects look like. The repository's own history
    /// decides which variant applies.
    static func commitMessageInstructions(conventional: Bool) -> String {
        conventional ? conventionalCommitInstructions : plainCommitInstructions
    }

    private static let conventionalCommitInstructions = """
        You write git commit subjects in the Conventional Commits style. Reply with only one line of at \
        most 72 characters: a type (feat, fix, refactor, perf, docs, test, build, ci or chore), a colon, \
        then a lowercase summary of what the change does. No quotes, no trailing period, no body, no \
        explanation.
        Examples: fix: keep the draft when switching tabs / feat: add a dark mode toggle
        """

    private static let plainCommitInstructions = """
        You write git commit subjects. Reply with only one line of at most 72 characters that says \
        what the change does, in the imperative mood, starting with a capital letter. No type prefix, \
        no quotes, no trailing period, no body, no explanation.
        Examples: Fix crash when the session list is empty / Add a dark mode toggle
        """

    /// Whether most recent subjects carry a Conventional Commits type. A repository without history
    /// counts as plain, the style git itself documents.
    static func usesConventionalCommits(_ subjects: [String]) -> Bool {
        let subjects = subjects.filter { !$0.isEmpty }
        guard !subjects.isEmpty else { return false }
        let matching = subjects.count { $0.wholeMatch(of: /[a-z]+(\([^)]*\))?!?: .+/) != nil }
        return matching * 2 > subjects.count
    }

    static let sessionTitleInstructions = """
        You title coding conversations. Reply with only a title of 2 to 6 words for the request, \
        at most 40 characters, in plain text. No quotes, no trailing punctuation, no explanation.
        Examples: Fix login crash, Add dark mode, Explain the build script
        """

    static let attentionLineInstructions = """
        You summarize a coding agent's final message for a notification. Reply with only one plain \
        sentence of at most 120 characters that says what the agent did or needs. No markdown, no \
        quotes, no explanation.
        Examples: Fixed the login crash and added a test. / Needs you to choose between two database schemas.
        """

    static func branchName(_ context: BranchNameContext, budget: Int) -> String? {
        // Titles and subjects together may take half the budget, the titles first.
        var head = section("Conversation titles:", contextLines(context.sessionTitles, max: maxSessionTitles), budget: budget / 2)
        let subjects = section("Commits on the branch:", contextLines(context.commitSubjects, max: maxRecentSubjects), budget: budget / 2 - head.count)
        if !subjects.isEmpty { head += (head.isEmpty ? "" : "\n\n") + subjects }
        let prompt = appendingChanges(to: head, files: context.changedFiles, diff: context.diff, budget: budget)
        return prompt.isEmpty ? nil : prompt
    }

    static func commitMessage(_ context: CommitMessageContext, budget: Int) -> String? {
        // Style examples and the branch may take at most half the budget; the change itself is the point.
        var head = section("Recent commit subjects:", contextLines(context.recentSubjects, max: maxRecentSubjects), budget: budget / 2)
        if let branch = contextLines([context.branchName], max: 1).first {
            let line = (head.isEmpty ? "" : "\n\n") + "Branch: " + branch
            if head.count + line.count <= budget / 2 {
                head += line
            }
        }
        let separator = head.isEmpty ? "" : "\n\n"
        // Without a change there is nothing to describe, however much style context there is.
        let changes = ChangeSummary.text(files: context.changedFiles, diff: context.diff, budget: budget - head.count - separator.count)
        guard !changes.isEmpty else { return nil }
        return head + separator + changes
    }

    static func sessionTitle(firstPrompt: String, budget: Int) -> String? {
        payload("Request:\n", firstPrompt, budget: budget)
    }

    static func attentionLine(lastMessage: String, budget: Int) -> String? {
        payload("Agent's final message:\n", lastMessage, budget: budget)
    }

    private static func payload(_ label: String, _ text: String, budget: Int) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, budget > label.count else { return nil }
        return label + String(text.prefix(budget - label.count))
    }

    private static func appendingChanges(to prompt: String, files: [String], diff: String, budget: Int) -> String {
        let separator = prompt.isEmpty ? "" : "\n\n"
        let changes = ChangeSummary.text(files: files, diff: diff, budget: budget - prompt.count - separator.count)
        return changes.isEmpty ? prompt : prompt + separator + changes
    }

    /// A label and a bullet per line, with as many lines as fit in `budget`.
    private static func section(_ label: String, _ lines: [String], budget: Int) -> String {
        var text = label
        for line in lines {
            let bullet = "\n- " + line
            guard text.count + bullet.count <= budget else { break }
            text += bullet
        }
        return text == label ? "" : text
    }

    private static func contextLines(_ lines: [String], max: Int) -> [String] {
        lines.lazy
            .map { $0.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(max)
            .map { String($0.prefix(maxContextLineLength)) }
    }
}
