import Foundation
import Testing
@testable import GitKit

struct CheckSummaryTests {
    private func checks(_ statuses: CICheck.Status...) -> [CICheck] {
        statuses.enumerated().map { CICheck(name: "c\($0.offset)", status: $0.element) }
    }

    @Test func failingWinsOverRunningWhichWinsOverPassing() {
        #expect(CheckSummary(checks(.passed, .pending, .failed)) == .failing(failed: 1, total: 3))
        #expect(CheckSummary(checks(.passed, .pending, .skipped)) == .running(pending: 1, total: 3))
        #expect(CheckSummary(checks(.passed, .skipped)) == .passing(total: 2))
        #expect(CheckSummary(checks(.skipped)) == .passing(total: 1))
        #expect(CheckSummary([]) == nil)
    }

    @Test func hostKindNamesTheRequest() {
        #expect(CodeHostKind.gitHub.changeRequestNoun == "pull request")
        #expect(CodeHostKind.gitHub.displayNumber(86) == "#86")
    }
}

struct FailedLogTrimmerTests {
    @Test func stripsEscapeSequences() {
        let log = "\u{1B}[1;31merror\u{1B}[0m here\n\u{1B}]8;;https://x.test\u{07}link\u{1B}]8;;\u{1B}\\ done\u{1B}[2K"
        #expect(FailedLogTrimmer.trim(log) == "error here\nlink done")
    }

    @Test func keepsTheTailAndSaysWhatWasCut() {
        let log = (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n\n  \n"
        #expect(FailedLogTrimmer.trim(log, maxLines: 3) == "... (7 earlier lines cut)\nline 8\nline 9\nline 10")
        #expect(FailedLogTrimmer.trim(log, maxLines: 10) == (1...10).map { "line \($0)" }.joined(separator: "\n"))
        #expect(FailedLogTrimmer.trim("a\r\nb\r\n") == "a\nb")
    }

    /// The shape of a real Actions run: the failing test, then thousands of lines of later steps.
    @Test func keepsErrorsLongBeforeTheTail() {
        var lines = (1...3000).map { "ok \($0)" }
        lines[1000] = "✘ Test hangs() recorded an issue at A.swift:9: Expectation failed"
        lines += (1...500).map { "cleanup \($0)" }
        let trimmed = FailedLogTrimmer.trim(lines.joined(separator: "\n"), maxLines: 20).components(separatedBy: "\n")
        #expect(trimmed.first == "... (998 earlier lines cut)")
        #expect(Array(trimmed[1...7]) == ["ok 999", "ok 1000", lines[1000], "ok 1002", "ok 1003", "ok 1004", "ok 1005"])
        #expect(trimmed[8] == "... (2482 lines cut)")
        #expect(trimmed.suffix(10) == (491...500).map { "cleanup \($0)" })
        #expect(trimmed.count { !$0.hasPrefix("...") } == 20)
    }

    @Test func spendsTheExcerptBudgetOnTheEarliestErrorsAndCapsLongLines() {
        var lines = (1...200).map { "ok \($0)" }
        lines[10] = "error: first"
        lines[50] = "error: second"
        lines[100] = String(repeating: "x", count: 1_000)
        let trimmed = FailedLogTrimmer.trim(lines.joined(separator: "\n"), maxLines: 10)
        #expect(trimmed.contains("error: first"))
        #expect(!trimmed.contains("error: second"))
        let capped = FailedLogTrimmer.trim(lines[100])
        #expect(capped.count == FailedLogTrimmer.maxLineLength + 3)
    }

    @Test func recognisesCommonFailureMarkers() {
        for line in ["error: no such module", "error[E0308]: mismatched types", "##[error]Process completed with exit code 1.",
                     "FAILED tests/test_x.py::test_y", "--- FAIL: TestX", "Traceback (most recent call last):", "fatal: bad object", "✘ Suite X failed"] {
            #expect(line.contains(FailedLogTrimmer.errorLine), "\(line)")
        }
        for line in ["◇ Test failedPromptShowsAnInlineError() started.", "✔ Test authenticationRequiredError() passed", "ErrorHandling.swift compiled"] {
            #expect(!line.contains(FailedLogTrimmer.errorLine), "\(line)")
        }
    }
}

struct CIFailurePromptTests {
    let request = GitPullRequest(number: 86, url: URL(string: "https://github.com/o/r/pull/86")!, title: "T", state: .open, isDraft: false)
    let build = CICheck(
        name: "build", workflow: "CI", status: .failed,
        detailsURL: URL(string: "https://github.com/o/r/actions/runs/1/job/2"), logReference: "2"
    )
    let thread = ReviewThread(id: "t", path: "a.swift", line: 12, comments: [
        .init(author: "rev", body: "Rename this.\nIt is confusing."),
        .init(author: "me", body: "Which name?"),
    ])

    @Test func fullPrompt() {
        let text = CIFailurePrompt.text(
            request: request,
            failures: [.init(check: build, log: "setup\nerror: boom\n", fullLogCommand: "gh run view --job 2 --log-failed")],
            threads: [thread]
        )
        #expect(text == """
            CI is failing on pull request #86. Please fix these failures and address the unresolved review comments.

            Failing check: CI / build
            https://github.com/o/r/actions/runs/1/job/2
            Full log: gh run view --job 2 --log-failed
            ```log
            setup
            error: boom
            ```

            Unresolved review comments:

            a.swift:12 (rev)
            > Rename this.
            > It is confusing.
            > me: Which name?
            """)
    }

    @Test func checkWithoutLogAndFailedDownloadWithoutThreads() {
        let external = CICheck(name: "ci/circleci", status: .failed, detailsURL: URL(string: "https://circleci.com/x"))
        let text = CIFailurePrompt.text(
            request: request,
            failures: [.init(check: external), .init(check: build, fullLogCommand: "gh run view --job 2 --log-failed", logFailed: true)],
            threads: []
        )
        #expect(text == """
            CI is failing on pull request #86. Please fix these failures.

            Failing check: ci/circleci
            https://circleci.com/x

            Failing check: CI / build
            https://github.com/o/r/actions/runs/1/job/2
            Full log: gh run view --job 2 --log-failed
            The log couldn't be downloaded.
            """)
    }

    @Test func twoRunsOfOneJobAreToldApart() {
        let runs = ["push", "pull_request"].map { event in
            var check = build
            check.event = event
            return CIFailurePrompt.Failure(check: check)
        }
        let text = CIFailurePrompt.text(request: request, failures: runs, threads: [])
        #expect(text.contains("Failing check: CI (push) / build\n"))
        #expect(text.contains("Failing check: CI (pull_request) / build\n"))
    }

    @Test func fenceOutgrowsBackticksInTheLog() {
        #expect(CIFailurePrompt.fence(for: "no ticks") == "```")
        #expect(CIFailurePrompt.fence(for: "a ``` b") == "````")
        #expect(CIFailurePrompt.fence(for: "`````") == "``````")
        let text = CIFailurePrompt.text(request: request, failures: [.init(check: build, log: "```swift\nx\n```")], threads: [])
        #expect(text.hasSuffix("````log\n```swift\nx\n```\n````"))
    }

    @Test func overLongTextCutsLogsEvenlyKeepingTailsAndComments() {
        let long = (1...100).map { "first log line \($0)" }.joined(separator: "\n")
        let other = (1...100).map { "second log line \($0)" }.joined(separator: "\n")
        let failures: [CIFailurePrompt.Failure] = [.init(check: build, log: long), .init(check: CICheck(name: "test", status: .failed), log: other)]
        let text = CIFailurePrompt.text(request: request, failures: failures, threads: [thread], maxCharacters: 1_500)
        #expect(text.count <= 1_500)
        #expect(text.contains("first log line 100\n"))
        #expect(text.contains("second log line 100\n"))
        #expect(!text.contains("first log line 1\n"))
        #expect(!text.contains("second log line 1\n"))
        #expect(text.components(separatedBy: "earlier lines cut)").count == 3)
        #expect(text.hasSuffix("a.swift:12 (rev)\n> Rename this.\n> It is confusing.\n> me: Which name?"))
        // Even.
        let firstKept = text.components(separatedBy: "\n").count { $0.hasPrefix("first log line") }
        let secondKept = text.components(separatedBy: "\n").count { $0.hasPrefix("second log line") }
        #expect(abs(firstKept - secondKept) <= 2)
        #expect(firstKept > 5)
    }

    @Test func instructionsCloseThePromptOnlyWhenChecksFail() {
        let failure = CIFailurePrompt.Failure(check: build, log: "error: boom")
        let text = CIFailurePrompt.text(request: request, failures: [failure], threads: [thread], instructions: "  Run `make test` first.\n\n")
        #expect(text.hasSuffix("> me: Which name?\n\nRun `make test` first."))
        #expect(CIFailurePrompt.text(request: request, failures: [failure], threads: [], instructions: " \n ")
            == CIFailurePrompt.text(request: request, failures: [failure], threads: []))
        #expect(!CIFailurePrompt.text(request: request, failures: [], threads: [thread], instructions: "Run `make test` first.").contains("make test"))
    }

    @Test func instructionsSurviveCuttingTheLogs() {
        let long = (1...200).map { "log line \($0)" }.joined(separator: "\n")
        let text = CIFailurePrompt.text(request: request, failures: [.init(check: build, log: long)], threads: [], instructions: "Keep it small.", maxCharacters: 800)
        #expect(text.count <= 800)
        #expect(text.hasSuffix("\n\nKeep it small."))
    }

    @Test func onlyThreads() {
        let text = CIFailurePrompt.text(request: request, failures: [], threads: [ReviewThread(path: "b.swift", line: nil, comments: [.init(author: "x", body: "Hm")])])
        #expect(text == "Please address the unresolved review comments on pull request #86.\n\nUnresolved review comments:\n\nb.swift (x)\n> Hm")
    }
}
