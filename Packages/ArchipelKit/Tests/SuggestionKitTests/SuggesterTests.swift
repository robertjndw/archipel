import Foundation
import Synchronization
import Testing
@testable import SuggestionKit

/// Remembers what a `FakeGenerator` was asked.
final class Requests: Sendable {
    private let storage = Mutex<[(instructions: String, prompt: String)]>([])

    var all: [(instructions: String, prompt: String)] {
        storage.withLock { $0 }
    }

    func generator(reply: String, inputBudget: Int = 6000) -> FakeGenerator {
        FakeGenerator(inputBudget: inputBudget) { instructions, prompt in
            self.storage.withLock { $0.append((instructions, prompt)) }
            return reply
        }
    }
}

private struct ProviderFailure: Error {}

struct SuggesterTests {
    private let branchContext = BranchNameContext(
        sessionTitles: ["Fix the login crash"],
        changedFiles: ["Sources/Auth/LoginView.swift"],
        diff: fileDiff("Sources/Auth/LoginView.swift")
    )

    private let commitContext = CommitMessageContext(
        changedFiles: ["Sources/Auth/LoginView.swift"],
        diff: fileDiff("Sources/Auth/LoginView.swift"),
        recentSubjects: ["feat: add a settings window", "fix: keep the sidebar width"],
        branchName: "rj/quiet-harbor"
    )

    @Test func eachKindReturnsTheSanitizedReply() async {
        let branch = Suggester(generator: FakeGenerator(reply: "\"Fix-Login-Crash\""))
        #expect(await branch.branchName(branchContext) == "fix-login-crash")
        let commit = Suggester(generator: FakeGenerator(reply: "fix: handle an empty login form."))
        #expect(await commit.commitMessage(commitContext) == "fix: handle an empty login form")
        let title = Suggester(generator: FakeGenerator(reply: "Login crash fix."))
        #expect(await title.sessionTitle(firstPrompt: "The app crashes when I log in") == "Login crash fix")
        let line = Suggester(generator: FakeGenerator(reply: "**Fixed** the crash"))
        #expect(await line.attentionLine(lastMessage: "## Done\nI fixed the crash.") == "Fixed the crash")
    }

    @Test func anUnavailableProviderGivesNothingAndIsNotAsked() async {
        let generator = FakeGenerator(availability: .unavailable(reason: "Off.")) { _, _ in
            Issue.record("An unavailable generator was asked")
            return "fix-login"
        }
        let suggester = Suggester(generator: generator)
        #expect(await suggester.availability == .unavailable(reason: "Off."))
        #expect(await suggester.branchName(branchContext) == nil)
        #expect(await suggester.commitMessage(commitContext) == nil)
        #expect(await suggester.sessionTitle(firstPrompt: "Fix it") == nil)
        #expect(await suggester.attentionLine(lastMessage: "Done") == nil)
    }

    /// What was refused for want of a sign-in is asked again: signing in happens elsewhere, and
    /// nothing but another request can notice it.
    @Test func aRefusedProviderIsAskedAgain() async {
        let suggester = Suggester(generator: FakeGenerator(reply: "Fix login", availability: .refused(reason: "Sign in.")))
        #expect(await suggester.availability.reason == "Sign in.")
        #expect(await suggester.sessionTitle(firstPrompt: "Fix the login") == "Fix login")
    }

    @Test func secretsAreNotSent() async throws {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "x", inputBudget: 24_000))
        let diff = """
            diff --git a/.env b/.env
            index 1..2 100644
            --- a/.env
            +++ b/.env
            @@ -1 +1 @@
            -PASSWORD=old-hunter
            +PASSWORD=new-hunter
            @@ -9 +9 @@
            +OTHER=third-hunter
            diff --git a/a.swift b/a.swift
            index 1..2 100644
            --- a/a.swift
            +++ b/a.swift
            @@ -1 +1 @@
            +let kept = "ghp_\(String(repeating: "a1", count: 18))"

            """
        _ = await suggester.commitMessage(CommitMessageContext(changedFiles: [".env", "a.swift"], diff: diff))
        _ = await suggester.branchName(BranchNameContext(changedFiles: [".env", "a.swift"], diff: diff))
        _ = await suggester.sessionTitle(firstPrompt: "Use sk-ant-api03-\(String(repeating: "b2", count: 20)) for it")
        try #require(requests.all.count == 3)
        for request in requests.all {
            #expect(!request.prompt.contains("hunter"))
            #expect(!request.prompt.contains("ghp_") && !request.prompt.contains("sk-ant"))
            #expect(request.prompt.contains("[redacted]"))
        }
        #expect(requests.all[0].prompt.contains("diff --git a/.env b/.env\n(contents left out)\ndiff --git a/a.swift"))
        #expect(requests.all[0].prompt.contains("let kept = "))
    }

    @Test func anErrorGivesNothing() async {
        let suggester = Suggester(generator: FakeGenerator(error: ProviderFailure()))
        #expect(await suggester.branchName(branchContext) == nil)
        #expect(await suggester.commitMessage(commitContext) == nil)
        #expect(await suggester.sessionTitle(firstPrompt: "Fix it") == nil)
        #expect(await suggester.attentionLine(lastMessage: "Done") == nil)
    }

    @Test func aRefusalGivesNothing() async {
        let suggester = Suggester(generator: FakeGenerator(reply: "I'm sorry, but I can't help with that request."))
        #expect(await suggester.branchName(branchContext) == nil)
        #expect(await suggester.commitMessage(commitContext) == nil)
        #expect(await suggester.sessionTitle(firstPrompt: "Fix it") == nil)
        #expect(await suggester.attentionLine(lastMessage: "Done") == nil)
    }

    @Test func aCancelledCallerGetsNothing() async {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "Fix login"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await suggester.sessionTitle(firstPrompt: "Fix the login")
        }
        #expect(await task.value == nil)
    }

    @Test func aCancellationDuringGenerationGivesNothing() async {
        let suggester = Suggester(generator: FakeGenerator { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return "Fix login"
        })
        #expect(await suggester.sessionTitle(firstPrompt: "Fix the login") == nil)
    }

    @Test func emptyInputIsNotSentToTheModel() async {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "Something"))
        #expect(await suggester.branchName(BranchNameContext()) == nil)
        #expect(await suggester.commitMessage(CommitMessageContext(recentSubjects: ["fix: a"], branchName: "main")) == nil)
        #expect(await suggester.sessionTitle(firstPrompt: "  \n ") == nil)
        #expect(await suggester.attentionLine(lastMessage: "") == nil)
        #expect(requests.all.isEmpty)
    }

    @Test func theContextGoesIntoThePromptAndNeverIntoTheInstructions() async throws {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "x"))
        _ = await suggester.branchName(branchContext)
        _ = await suggester.commitMessage(commitContext)
        _ = await suggester.sessionTitle(firstPrompt: "The app crashes when I log in")
        _ = await suggester.attentionLine(lastMessage: "I fixed the crash in LoginView.")
        let all = requests.all
        try #require(all.count == 4)

        let contextTexts: [[String]] = [
            ["Fix the login crash", "Sources/Auth/LoginView.swift", "Sources/Auth/LoginView.swift h0 l0"],
            ["feat: add a settings window", "fix: keep the sidebar width", "rj/quiet-harbor",
             "Sources/Auth/LoginView.swift", "Sources/Auth/LoginView.swift h0 l2"],
            ["The app crashes when I log in"],
            ["I fixed the crash in LoginView."],
        ]
        for (request, texts) in zip(all, contextTexts) {
            for text in texts {
                #expect(request.prompt.contains(text), "prompt is missing \(text)")
                #expect(!request.instructions.contains(text), "instructions contain \(text)")
            }
        }
        #expect(all.map(\.instructions) == [
            SuggestionPrompts.branchNameInstructions,
            SuggestionPrompts.commitMessageInstructions(conventional: true),
            SuggestionPrompts.sessionTitleInstructions,
            SuggestionPrompts.attentionLineInstructions,
        ])
    }

    @Test func commitSubjectsAloneAreEnoughForABranchName() async throws {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "fix-login-crash"))
        let name = await suggester.branchName(BranchNameContext(commitSubjects: ["fix: handle an empty login form", "two\nlines"]))
        #expect(name == "fix-login-crash")
        let prompt = try #require(requests.all.first?.prompt)
        #expect(prompt.hasPrefix("Commits on the branch:\n- fix: handle an empty login form\n- two lines"))
        #expect(!requests.all[0].instructions.contains("handle an empty login form"))
    }

    @Test func titlesAndCommitSubjectsShareTheirHalfOfTheBudget() async throws {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "x", inputBudget: 800))
        let hugeText = String(repeating: "word ", count: 1000)
        _ = await suggester.branchName(BranchNameContext(
            sessionTitles: ["Fix the login crash"], commitSubjects: Array(repeating: hugeText, count: 10),
            changedFiles: ["a.swift"], diff: fileDiff("a.swift", hunks: 30, linesPerHunk: 30)
        ))
        let prompt = try #require(requests.all.first?.prompt)
        #expect(prompt.count <= 800)
        #expect(prompt.contains("- Fix the login crash"))
        #expect(prompt.contains("diff --git a/a.swift"))
    }

    @Test func theRepositoryHistoryPicksTheCommitStyle() {
        #expect(SuggestionPrompts.usesConventionalCommits(["feat: add x", "fix(ui): keep y", "Merge branch 'main'"]))
        #expect(SuggestionPrompts.usesConventionalCommits(["feat!: drop z"]))
        #expect(!SuggestionPrompts.usesConventionalCommits(["Add x", "Keep y", "fix: one outlier"]))
        #expect(!SuggestionPrompts.usesConventionalCommits(["Note: this is prose"]))
        #expect(!SuggestionPrompts.usesConventionalCommits([]))
    }

    @Test func promptsStayWithinTheInputBudget() async {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "x", inputBudget: 800))
        let hugeDiff = fileDiff("a.swift", hunks: 30, linesPerHunk: 30) + fileDiff("b.swift", hunks: 30, linesPerHunk: 30)
        let hugeText = String(repeating: "word ", count: 1000)
        _ = await suggester.branchName(BranchNameContext(sessionTitles: [hugeText], changedFiles: ["a.swift", "b.swift"], diff: hugeDiff))
        _ = await suggester.commitMessage(CommitMessageContext(
            changedFiles: ["a.swift", "b.swift"], diff: hugeDiff,
            recentSubjects: Array(repeating: hugeText, count: 20), branchName: hugeText
        ))
        _ = await suggester.sessionTitle(firstPrompt: hugeText)
        _ = await suggester.attentionLine(lastMessage: hugeText)
        #expect(requests.all.count == 4)
        for request in requests.all {
            #expect(request.prompt.count <= 800)
        }
        #expect(requests.all[0].prompt.contains("diff --git a/b.swift"))
        #expect(requests.all[1].prompt.contains("diff --git a/b.swift"))
    }

    @Test func multiLineContextIsFlattened() async throws {
        let requests = Requests()
        let suggester = Suggester(generator: requests.generator(reply: "x"))
        _ = await suggester.commitMessage(CommitMessageContext(
            changedFiles: ["a"], diff: fileDiff("a"), recentSubjects: ["one\ntwo"], branchName: "main"
        ))
        let prompt = try #require(requests.all.first?.prompt)
        #expect(prompt.contains("- one two\n"))
    }
}

struct AppleIntelligenceAvailabilityTests {
    @Test func everyReasonHasItsOwnSentence() {
        let reasons = [
            AppleIntelligenceGenerator.availability(.unavailable(.deviceNotEligible)),
            AppleIntelligenceGenerator.availability(.unavailable(.appleIntelligenceNotEnabled)),
            AppleIntelligenceGenerator.availability(.unavailable(.modelNotReady)),
        ]
        #expect(Set(reasons.map { "\($0)" }).count == 3)
        #expect(!reasons.contains(.available))
        #expect(AppleIntelligenceGenerator.availability(.available) == .available)
    }
}
