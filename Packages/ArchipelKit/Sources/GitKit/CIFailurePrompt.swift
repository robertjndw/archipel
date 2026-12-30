import Foundation

/// Cuts a failed CI log down to what an agent needs to see.
public enum FailedLogTrimmer {
    public static let defaultMaxLines = 120
    /// Minified bundles and one-line JSON dumps can make a single line longer than the rest of the
    /// prompt, so each line is capped too.
    static let maxLineLength = 400

    /// At most `maxLines` lines of `log`, chosen to contain what failed.
    ///
    /// The tail is not enough on its own: a job keeps running cleanup and later steps after the one
    /// that failed, and a test runner prints its passing tests after the first failure, so the error
    /// can sit thousands of lines before the end. When lines that look like errors come before the
    /// tail, half the budget goes to them, with a little context around each, earliest first since
    /// the first failure tends to cause the rest. Color codes are stripped because the agent reads
    /// them as noise, and many CI tools force color on even without a terminal.
    public static func trim(_ log: String, maxLines: Int = defaultMaxLines) -> String {
        // Logs from Windows runners end their lines in \r\n, which Swift sees as one character that
        // splitting on \n would never find.
        var lines = withoutEscapeSequences(log).replacing("\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.count > maxLineLength ? $0.prefix(maxLineLength) + "..." : String($0) }
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        let budget = max(0, maxLines)
        guard lines.count > budget else { return lines.joined(separator: "\n") }

        var kept = IndexSet(integersIn: (lines.count - budget)..<lines.count)
        let tailCount = (budget + 1) / 2
        let tailStart = lines.count - tailCount
        let errors = lines.indices.filter { $0 < tailStart && lines[$0].contains(errorLine) }
        if !errors.isEmpty {
            kept = IndexSet(integersIn: tailStart..<lines.count)
            var excerptBudget = budget - tailCount
            for error in errors where excerptBudget > 0 {
                for index in max(0, error - contextBefore)...min(tailStart - 1, error + contextAfter)
                where excerptBudget > 0 && !kept.contains(index) {
                    kept.insert(index)
                    excerptBudget -= 1
                }
            }
            // A few errors leave budget over, which goes back to the tail rather than to waste.
            var index = tailStart - 1
            while excerptBudget > 0, index >= 0, !kept.contains(index) {
                kept.insert(index)
                excerptBudget -= 1
                index -= 1
            }
        }
        return render(lines, keeping: kept)
    }

    static let contextBefore = 2
    static let contextAfter = 4

    /// Markers tools print for a failure, across common runners and languages. A false positive
    /// costs a few lines of budget; a miss falls back to the tail, which is what there was before.
    nonisolated(unsafe) static let errorLine = /✘|✗|❌|##\[error\]|\b(?:error|Error|ERROR|fatal|panic)(?:\[[^\]]*\])?:|\bERROR\b|\bFAIL(?:ED|URE)?\b|Traceback \(most recent call last\)|Expectation failed|exit code [1-9]/

    /// The kept lines in order, with a marker wherever lines were left out, so the agent knows the
    /// excerpts are not one continuous stretch.
    private static func render(_ lines: [String], keeping kept: IndexSet) -> String {
        var output: [String] = []
        var next = 0
        for index in kept {
            if index > next {
                output.append(next == 0 ? "... (\(index) earlier lines cut)" : "... (\(index - next) lines cut)")
            }
            output.append(lines[index])
            next = index + 1
        }
        if kept.isEmpty, !lines.isEmpty { output.append("... (\(lines.count) earlier lines cut)") }
        return output.joined(separator: "\n")
    }

    /// CSI sequences (`ESC [ ... letter`, colors and cursor moves) and OSC sequences (`ESC ] ... BEL`
    /// or `ESC ] ... ESC \`, window titles and hyperlinks). A lone escape character is dropped too.
    nonisolated(unsafe) private static let escapeSequence = /\u{1B}\[[0-?]*[ -\/]*[@-~]|\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)?|\u{1B}/

    static func withoutEscapeSequences(_ text: String) -> String {
        text.replacing(escapeSequence, with: "")
    }
}

/// The text sent to an agent to fix a change request's failing checks and answer its open review
/// comments. Not localized: it is written for the agent, like `ReviewPrompt`.
public enum CIFailurePrompt {
    public struct Failure: Equatable, Sendable {
        public var check: CICheck
        /// The failed part of the log as the host gave it, untrimmed; nil when there was none to fetch.
        public var log: String?
        public var fullLogCommand: String?
        /// The host should have had a log but fetching it failed, which the agent is told so it does
        /// not take the missing log as "nothing went wrong".
        public var logFailed: Bool

        public init(check: CICheck, log: String? = nil, fullLogCommand: String? = nil, logFailed: Bool = false) {
            self.check = check
            self.log = log
            self.fullLogCommand = fullLogCommand
            self.logFailed = logFailed
        }
    }

    /// The whole prompt, at most `maxCharacters` long as far as the logs can make it so.
    ///
    /// Agent inputs have a practical size limit, so when the text is too long the logs give way:
    /// each gets the same, smaller line budget, spent the way `FailedLogTrimmer` spends it. Review
    /// comments are never cut, since a half comment can ask for the opposite of the whole one.
    ///
    /// `instructions` are the user's own words for fixing checks, such as which command runs the
    /// tests. They close the prompt, where agents weigh them most, and only when there are failures,
    /// since they are written for that.
    public static func text(
        request: GitPullRequest, failures: [Failure], threads: [ReviewThread], instructions: String? = nil, maxCharacters: Int = 24_000
    ) -> String {
        let instructions = failures.isEmpty ? nil : instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        func rendered(maxLines: Int) -> String {
            render(
                request: request, failures: failures, logs: failures.map { $0.log.map { FailedLogTrimmer.trim($0, maxLines: maxLines) } },
                threads: threads, instructions: instructions
            )
        }
        let full = rendered(maxLines: FailedLogTrimmer.defaultMaxLines)
        guard full.count > maxCharacters else { return full }

        // The largest per-log line budget that still fits, found by bisection. Cutting by lines
        // rather than characters keeps the trimmer's choice of error excerpts plus tail at every size.
        var low = 0
        var high = FailedLogTrimmer.defaultMaxLines
        while low < high {
            let middle = (low + high + 1) / 2
            if rendered(maxLines: middle).count <= maxCharacters { low = middle } else { high = middle - 1 }
        }
        return rendered(maxLines: low)
    }

    private static func render(request: GitPullRequest, failures: [Failure], logs: [String?], threads: [ReviewThread], instructions: String?) -> String {
        let name = "\(request.host.changeRequestNoun) \(request.displayNumber)"
        var lines: [String] = []
        switch (failures.isEmpty, threads.isEmpty) {
        case (false, false):
            lines.append("CI is failing on \(name). Please fix these failures and address the unresolved review comments.")
        case (false, true):
            lines.append("CI is failing on \(name). Please fix these failures.")
        case (true, _):
            lines.append("Please address the unresolved review comments on \(name).")
        }

        for (failure, log) in zip(failures, logs) {
            lines.append("")
            let check = failure.check
            let origin = [check.workflow, check.event.map { "(\($0))" }].compactMap(\.self).joined(separator: " ")
            lines.append("Failing check: " + (origin.isEmpty ? check.name : "\(origin) / \(check.name)"))
            if let url = check.detailsURL { lines.append(url.absoluteString) }
            if let command = failure.fullLogCommand { lines.append("Full log: \(command)") }
            if failure.logFailed { lines.append("The log couldn't be downloaded.") }
            if let log, !log.isEmpty {
                let fence = fence(for: log)
                lines.append(fence + "log")
                lines.append(log)
                lines.append(fence)
            }
        }

        if !threads.isEmpty {
            lines.append("")
            lines.append("Unresolved review comments:")
            for thread in threads {
                lines.append("")
                lines.append(location(of: thread))
                // The first author is already named with the location; later replies say who wrote
                // them, since a thread is often the reviewer and the author arguing back and forth.
                for (index, comment) in thread.comments.enumerated() {
                    lines += quoted(comment.body, author: index == 0 ? nil : comment.author)
                }
            }
        }
        if let instructions, !instructions.isEmpty {
            lines.append("")
            lines.append(instructions)
        }
        return lines.joined(separator: "\n")
    }

    private static func location(of thread: ReviewThread) -> String {
        let place = thread.line.map { "\(thread.path):\($0)" } ?? thread.path
        guard let author = thread.comments.first?.author else { return place }
        return "\(place) (\(author))"
    }

    private static func quoted(_ body: String, author: String?) -> [String] {
        var bodyLines = body.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        if let author { bodyLines[0] = "\(author): \(bodyLines[0])" }
        return bodyLines.map { $0.isEmpty ? ">" : "> \($0)" }
    }

    /// A log can contain fences of its own (a test printing Markdown, say), which would close ours
    /// early, so the fence is always longer than any backtick run inside.
    static func fence(for log: String) -> String {
        var longest = 0
        var run = 0
        for character in log {
            if character == "`" {
                run += 1
                longest = max(longest, run)
            } else {
                run = 0
            }
        }
        return String(repeating: "`", count: max(3, longest + 1))
    }
}
