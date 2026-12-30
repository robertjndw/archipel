import Testing
@testable import SuggestionKit

struct BranchNameSanitizerTests {
    @Test func aCleanSlugIsKept() {
        #expect(SuggestionSanitizer.branchName("fix-login-crash") == "fix-login-crash")
    }

    @Test func wordsAreLowercasedAndJoinedBySingleHyphens() {
        #expect(SuggestionSanitizer.branchName("Fix  Login -- Crash") == "fix-login-crash")
        #expect(SuggestionSanitizer.branchName("fix_login.crash") == "fix-login-crash")
        #expect(SuggestionSanitizer.branchName("-fix-login-") == "fix-login")
    }

    @Test func camelCaseIsSplitIntoWords() {
        #expect(SuggestionSanitizer.branchName("fixLoginCrash") == "fix-login-crash")
    }

    @Test func quotesFencesAndLabelsAreRemoved() {
        #expect(SuggestionSanitizer.branchName("\"add-dark-mode\"") == "add-dark-mode")
        #expect(SuggestionSanitizer.branchName("`add-dark-mode`") == "add-dark-mode")
        #expect(SuggestionSanitizer.branchName("```\nadd-dark-mode\n```") == "add-dark-mode")
        #expect(SuggestionSanitizer.branchName("Branch name: add-dark-mode") == "add-dark-mode")
    }

    @Test func aPrefixBeforeASlashIsDropped() {
        #expect(SuggestionSanitizer.branchName("feature/add-dark-mode") == "add-dark-mode")
    }

    @Test func onlyTheFirstFiveWordsAreKept() {
        #expect(SuggestionSanitizer.branchName("update-readme-install-steps-for-linux-users") == "update-readme-install-steps-for")
    }

    @Test func aSentenceIsRejected() {
        let sentence = "This change fixes the crash that happened when the user tried to log in twice in a row"
        #expect(SuggestionSanitizer.branchName(sentence) == nil)
    }

    @Test func accentsAreFoldedAndOtherScriptsTransliterated() {
        #expect(SuggestionSanitizer.branchName("Café menü") == "cafe-menu")
        #expect(SuggestionSanitizer.branchName("fix 🐛 crash") == "fix-crash")
    }

    @Test func emptyOrSymbolOnlyRepliesAreRejected() {
        #expect(SuggestionSanitizer.branchName("") == nil)
        #expect(SuggestionSanitizer.branchName("   \n\n  ") == nil)
        #expect(SuggestionSanitizer.branchName("--- / ---") == nil)
        #expect(SuggestionSanitizer.branchName("🐛") == nil)
    }

    @Test func refusalsAreRejected() {
        #expect(SuggestionSanitizer.branchName("Sorry, I can't help with that.") == nil)
        #expect(SuggestionSanitizer.branchName("I can suggest fix-login") == nil)
    }
}

struct CommitMessageSanitizerTests {
    @Test func aCleanSubjectIsKept() {
        #expect(SuggestionSanitizer.commitMessage("fix: handle an empty session list") == "fix: handle an empty session list")
    }

    @Test func theTrailingPeriodIsRemoved() {
        #expect(SuggestionSanitizer.commitMessage("Fix the crash.") == "Fix the crash")
        #expect(SuggestionSanitizer.commitMessage("Fix the crash...") == "Fix the crash")
    }

    @Test func quotesAndFencesAreRemoved() {
        #expect(SuggestionSanitizer.commitMessage("\"Fix the crash\"") == "Fix the crash")
        #expect(SuggestionSanitizer.commitMessage("\u{201C}Fix the crash\u{201D}") == "Fix the crash")
        #expect(SuggestionSanitizer.commitMessage("```text\nFix the crash\n```") == "Fix the crash")
        #expect(SuggestionSanitizer.commitMessage("Commit message: Fix the crash") == "Fix the crash")
    }

    @Test func theFirstNonEmptyLineWins() {
        #expect(SuggestionSanitizer.commitMessage("\n\nFix the crash\n\nThe list was empty.") == "Fix the crash")
    }

    @Test func aSlightlyLongSubjectIsCutAtAWord() throws {
        let long = "Fix the crash that happens when the session list is empty after a reload of it"
        #expect(long.count > 72)
        let message = try #require(SuggestionSanitizer.commitMessage(long))
        #expect(message.count <= 72)
        #expect(long.hasPrefix(message))
        #expect(message.last != " ")
        #expect(long[long.index(long.startIndex, offsetBy: message.count)] == " ")
    }

    @Test func aFarTooLongReplyIsRejected() {
        #expect(SuggestionSanitizer.commitMessage(String(repeating: "word ", count: 40)) == nil)
    }

    @Test func refusalsAreRejected() {
        #expect(SuggestionSanitizer.commitMessage("I'm sorry, but I can't see the diff.") == nil)
        #expect(SuggestionSanitizer.commitMessage("I\u{2019}m unable to do that") == nil)
        #expect(SuggestionSanitizer.commitMessage("\"Sorry, no.\"") == nil)
        #expect(SuggestionSanitizer.commitMessage("As an AI, I cannot") == nil)
    }

    @Test func wordsThatMerelyStartLikeARefusalSurvive() {
        #expect(SuggestionSanitizer.commitMessage("Icandy: add the shop") == "Icandy: add the shop")
        #expect(SuggestionSanitizer.commitMessage("Sorrył") != nil)
    }

    @Test func emptyRepliesAreRejected() {
        #expect(SuggestionSanitizer.commitMessage("") == nil)
        #expect(SuggestionSanitizer.commitMessage("\"\"") == nil)
        #expect(SuggestionSanitizer.commitMessage("...") == nil)
        #expect(SuggestionSanitizer.commitMessage("```\n```") == nil)
    }

    @Test func unicodeIsKept() {
        #expect(SuggestionSanitizer.commitMessage("Übersetze die Einstellungen ins Deutsche") == "Übersetze die Einstellungen ins Deutsche")
    }
}

struct SessionTitleSanitizerTests {
    @Test func aCleanTitleIsKept() {
        #expect(SuggestionSanitizer.sessionTitle("Fix login crash") == "Fix login crash")
    }

    @Test func trailingPunctuationAndQuotesAreRemoved() {
        #expect(SuggestionSanitizer.sessionTitle("\"Fix login crash.\"") == "Fix login crash")
        #expect(SuggestionSanitizer.sessionTitle("'Why is the build slow?'") == "Why is the build slow")
        #expect(SuggestionSanitizer.sessionTitle("Title: Add dark mode!") == "Add dark mode")
    }

    @Test func markdownIsRemoved() {
        #expect(SuggestionSanitizer.sessionTitle("## **Add dark mode**") == "Add dark mode")
        #expect(SuggestionSanitizer.sessionTitle("`Explain the build script`") == "Explain the build script")
    }

    @Test func aLongTitleIsCutAtAWordWithoutDanglingPunctuation() throws {
        let title = try #require(SuggestionSanitizer.sessionTitle("Refactor the settings window, then add tests"))
        #expect(title.count <= 40)
        #expect(title == "Refactor the settings window, then add")
        let comma = try #require(SuggestionSanitizer.sessionTitle("Refactor the settings window today, thereafter add tests"))
        #expect(comma == "Refactor the settings window today")
    }

    @Test func aFarTooLongTitleIsRejected() {
        #expect(SuggestionSanitizer.sessionTitle(String(repeating: "long ", count: 20)) == nil)
    }

    @Test func multiLineRepliesKeepTheFirstLine() {
        #expect(SuggestionSanitizer.sessionTitle("Add dark mode\nThis title describes the request.") == "Add dark mode")
    }

    @Test func refusalsAndEmptyRepliesAreRejected() {
        #expect(SuggestionSanitizer.sessionTitle("Sorry") == nil)
        #expect(SuggestionSanitizer.sessionTitle("I cannot title this") == nil)
        #expect(SuggestionSanitizer.sessionTitle("") == nil)
        #expect(SuggestionSanitizer.sessionTitle("?!") == nil)
    }

    @Test func unicodeIsKept() {
        #expect(SuggestionSanitizer.sessionTitle("Réparer le menu 🍔") == "Réparer le menu 🍔")
    }
}

struct AttentionLineSanitizerTests {
    @Test func markdownMarkersAreStripped() {
        #expect(SuggestionSanitizer.attentionLine("**Fixed** the `login` crash in [AuthView](Sources/AuthView.swift).")
            == "Fixed the login crash in AuthView.")
        #expect(SuggestionSanitizer.attentionLine("- Added *two* tests") == "Added two tests")
        #expect(SuggestionSanitizer.attentionLine("> Needs your review") == "Needs your review")
        #expect(SuggestionSanitizer.attentionLine("1. Ran the tests") == "Ran the tests")
    }

    @Test func underscoresInsideWordsAndLoneStarsSurvive() {
        #expect(SuggestionSanitizer.attentionLine("Renamed snake_case_name to a * b") == "Renamed snake_case_name to a * b")
    }

    @Test func aLongLineIsCutToTheLimit() throws {
        let long = String(repeating: "Updated the parser ", count: 9)
        let line = try #require(SuggestionSanitizer.attentionLine(long))
        #expect(line.count <= 120)
        #expect(line.hasSuffix("parser") || line.hasSuffix("the") || line.hasSuffix("Updated"))
    }

    @Test func aFarTooLongLineIsRejected() {
        #expect(SuggestionSanitizer.attentionLine(String(repeating: "a ", count: 200)) == nil)
    }

    @Test func refusalsAndEmptyRepliesAreRejected() {
        #expect(SuggestionSanitizer.attentionLine("I can't summarize this message.") == nil)
        #expect(SuggestionSanitizer.attentionLine("**Sorry**, no.") == nil)
        #expect(SuggestionSanitizer.attentionLine("") == nil)
        #expect(SuggestionSanitizer.attentionLine("**") == nil)
    }
}

struct ReplyOpeningTests {
    @Test func anOpeningBeforeTheAnswerIsSkipped() {
        #expect(SuggestionSanitizer.commitMessage("Here is a commit message for this change:\n\nfix: keep the draft") == "fix: keep the draft")
        #expect(SuggestionSanitizer.commitMessage("Sure! Here's a commit subject:\n```\nfix: keep the draft\n```") == "fix: keep the draft")
        #expect(SuggestionSanitizer.commitMessage("**Commit message:**\nfix: keep the draft") == "fix: keep the draft")
        #expect(SuggestionSanitizer.branchName("Here's a branch name:\nkeep-draft") == "keep-draft")
        #expect(SuggestionSanitizer.sessionTitle("Here's a title:\nKeep the draft") == "Keep the draft")
        #expect(SuggestionSanitizer.attentionLine("Here is a one-sentence summary:\nKept the draft.") == "Kept the draft.")
    }

    @Test func thinkingIsSkipped() {
        #expect(SuggestionSanitizer.commitMessage("<think>\nThe user wants a subject.\n</think>\n\nfix: keep the draft") == "fix: keep the draft")
        #expect(SuggestionSanitizer.commitMessage("<think>short</think>fix: keep the draft") == "fix: keep the draft")
        #expect(SuggestionSanitizer.commitMessage("<thinking>\nIt never came to an") == nil)
        #expect(SuggestionSanitizer.commitMessage("fix: strip <think> from replies") == "fix: strip <think> from replies")
    }

    @Test func anExplanationAfterTheAnswerStillEndsIt() {
        #expect(SuggestionSanitizer.commitMessage("fix: keep the draft\nThis does the following:\n- a") == "fix: keep the draft")
    }
}
