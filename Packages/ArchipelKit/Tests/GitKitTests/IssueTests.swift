import Foundation
import Testing
import TestSupport
@testable import GitKit

// Swift Testing has an `Issue` of its own.
private typealias Issue = GitKit.Issue

/// Uses ids shaped like another tracker's, so nothing here depends on GitHub's numbers.
struct IssueBranchNameTests {
    private func issue(_ id: String, _ title: String) -> Issue {
        Issue(id: id, label: id, title: title, url: URL(string: "https://tracker.test/\(id)")!)
    }

    @Test func joinsIdAndTitleWords() {
        #expect(issue("42", "Fix login crash").branchName == "42-fix-login-crash")
        #expect(issue("ENG-123", "Fix login crash").branchName == "eng-123-fix-login-crash")
        #expect(issue("42", "  Crash -- when   saving!!  (again) ").branchName == "42-crash-when-saving-again")
    }

    @Test func foldsToASCII() {
        #expect(issue("7", "Crème brûlée für Straße").branchName == "7-creme-brulee-fur-strasse")
        #expect(issue("7", "Ошибка входа").branchName == "7-osibka-vhoda")
        #expect(issue("7", "Ærø and Łódź").branchName == "7-aero-and-lodz")
    }

    @Test func keepsCamelCaseAndApostrophes() {
        #expect(issue("1", "GitHub login can't start").branchName == "1-github-login-cant-start")
        #expect(issue("1", "Don\u{2019}t crash on iOS").branchName == "1-dont-crash-on-ios")
    }

    @Test func fallsBackWhenTitleHasNothingUsable() {
        #expect(issue("42", "🔥🔥🔥").branchName == "issue-42")
        #expect(issue("42", "").branchName == "issue-42")
        #expect(issue("ENG-123", "!!!").branchName == "issue-eng-123")
        #expect(issue("💥", "💥").branchName == "issue")
        #expect(issue("💥", "Fix it").branchName == "issue-fix-it")
    }

    @Test func cutsAtAWordNearFiftyCharacters() {
        let name = issue("42", "Make the sidebar remember which projects were collapsed after a restart").branchName
        #expect(name == "42-make-the-sidebar-remember-which-projects-were")
        #expect(name.count <= 50)

        let oneLongWord = issue("42", String(repeating: "a", count: 80)).branchName
        #expect(oneLongWord == "42-" + String(repeating: "a", count: 47))

        let longID = issue(String(repeating: "x", count: 70), "Title").branchName
        #expect(longID.count <= 50)
        #expect(!longID.hasSuffix("-"))
    }

    @Test func oddIdsBecomeSafe() {
        #expect(issue("--Weird id..lock", "Title").branchName == "weird-id-lock-title")
        #expect(issue("../HEAD~1^:x", "Title").branchName == "head-1-x-title")
    }

    @Test func alwaysValidGitBranchNames() async throws {
        let samples = [
            issue("42", "Fix login crash"), issue("ENG-123", "Crème brûlée"), issue("42", "🔥"), issue("..", ".lock"),
            issue("-x", "-rf /"), issue("@{1}", "a..b @{u} ~^:?*[\\"), issue("HEAD", "HEAD"),
            issue("42", String(repeating: "word ", count: 30)),
        ]
        for sample in samples {
            let name = sample.branchName
            #expect(name.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }, "\(name)")
            #expect(!name.hasPrefix("-") && !name.hasSuffix("-") && !name.contains("--"), "\(name)")
            let check = try await runProcess(URL(filePath: "/usr/bin/git"), ["check-ref-format", "--branch", name])
            #expect(check.status == 0, "\(name)")
        }
    }
}

struct IssuePromptTests {
    private func issue(body: String?, title: String = "Fix login crash") -> Issue {
        Issue(id: "ENG-123", label: "ENG-123", title: title, url: URL(string: "https://tracker.test/ENG-123")!, body: body)
    }

    @Test func containsTheIssueAndQuotesTheBody() {
        let prompt = issue(body: "It crashes.\n\nSteps:\n1. Open").prompt(readMoreCommand: nil)
        #expect(prompt.hasPrefix("Work on this issue"))
        #expect(prompt.contains("Issue: ENG-123"))
        #expect(prompt.contains("Title: Fix login crash"))
        #expect(prompt.contains("URL: https://tracker.test/ENG-123"))
        #expect(prompt.hasSuffix("> It crashes.\n>\n> Steps:\n> 1. Open"))
        #expect(prompt.contains("quoted"))
    }

    @Test func emptyBody() {
        for body in [nil, "", "  \n\r\n\t "] {
            let prompt = issue(body: body).prompt(readMoreCommand: "tracker show ENG-123")
            #expect(prompt.hasSuffix("The issue has no description."))
            #expect(!prompt.contains(">"))
            #expect(!prompt.contains("tracker show"))
        }
    }

    @Test func removesControlCharactersAndNormalisesLineEndings() {
        let prompt = issue(body: "one\r\ntwo\rthree\u{0}four\u{1B}[31mred\tcell\u{7F}", title: "Bad\u{0}\u{7}\ntitle\r\n").prompt(readMoreCommand: nil)
        #expect(!prompt.unicodeScalars.contains { $0 == "\0" || $0 == "\u{1B}" || $0 == "\r" || $0 == "\u{7}" || $0 == "\u{7F}" })
        #expect(prompt.contains("Title: Bad title\n"))
        #expect(prompt.hasSuffix("> one\n> two\n> threefour[31mred\tcell"))
    }

    @Test func capsTheBody() {
        let long = String(repeating: "x", count: Issue.promptBodyLimit + 500)
        let withCommand = issue(body: long).prompt(readMoreCommand: "tracker show ENG-123")
        #expect(withCommand.contains("> " + String(repeating: "x", count: Issue.promptBodyLimit) + "\n"))
        #expect(!withCommand.contains(String(repeating: "x", count: Issue.promptBodyLimit + 1)))
        #expect(withCommand.contains("cut off"))
        #expect(withCommand.hasSuffix("Run tracker show ENG-123 to read all of it."))

        let withoutCommand = issue(body: long).prompt(readMoreCommand: nil)
        #expect(withoutCommand.contains("cut off"))
        #expect(!withoutCommand.contains("Run "))

        let exact = issue(body: String(repeating: "y", count: Issue.promptBodyLimit)).prompt(readMoreCommand: "tracker show ENG-123")
        #expect(!exact.contains("cut off"))
    }

    @Test func neverStartsWithADash() {
        let prompt = Issue(id: "-1", label: "-1", title: "-rf", url: URL(string: "https://tracker.test/-1")!, body: "--help").prompt(readMoreCommand: nil)
        #expect(!prompt.hasPrefix("-"))
    }

    @Test func errorDescriptionIsTheHelp() {
        #expect(IssueSourceError.toolMissing(help: "Install it.").errorDescription == "Install it.")
        #expect(IssueSourceError.signedOut(help: "Sign in.").errorDescription == "Sign in.")
        #expect(IssueSourceError.unsupportedRepository(help: "Not here.").errorDescription == "Not here.")
        #expect(IssueSourceError.failed("Broke.").errorDescription == "Broke.")
    }
}

struct IssueExcerptTests {
    private func excerpt(_ body: String?) -> String? {
        let issue = Issue(id: "42", label: "#42", title: "Fix login crash", url: URL(string: "https://tracker.test/42")!, body: body)
        return issue.excerpt.map { String($0.characters) }
    }

    @Test func joinsLinesWithoutHeadingsAndBlockMarkers() {
        #expect(excerpt("## Steps\r\n\r\n- [ ] Close the lid\n- Open it\n\n> It crashed\n\n---\n```swift\nrefresh()\n```") == "Close the lid Open it It crashed refresh()")
    }

    @Test func leavesOutTemplateCommentsAndImages() {
        #expect(excerpt("<!-- Describe\nthe bug -->\nIt crashes. ![shot](https://tracker.test/a.png)") == "It crashes.")
        #expect(excerpt("It crashes. <!-- never closed") == "It crashes.")
    }

    @Test func keepsTheTextOfInlineMarkdownButNoLinks() throws {
        let issue = Issue(id: "1", label: "#1", title: "t", url: URL(string: "https://tracker.test/1")!, body: "**Bold** and [a link](https://tracker.test)")
        let excerpt = try #require(issue.excerpt)
        #expect(String(excerpt.characters) == "Bold and a link")
        #expect(excerpt.runs.allSatisfy { $0.link == nil })
    }

    @Test func isNilWithoutText() {
        #expect(excerpt(nil) == nil)
        #expect(excerpt("  \n") == nil)
        #expect(excerpt("<!-- only a template -->") == nil)
    }
}
