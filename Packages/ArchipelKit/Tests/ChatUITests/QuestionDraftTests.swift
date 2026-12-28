import ACPKit
import AppKit
@testable import ChatUI
import Foundation
import Testing

/// The answer state behind the question card: how a form is laid out, what the keys do, and
/// what goes to the agent.
@Suite struct QuestionLayoutTests {
    private func question(_ fields: [ElicitationField], message: String = "Which?") -> ChatElicitation {
        ChatElicitation(id: .int(1), message: message, content: .form(ElicitationSchema(fields: fields)))
    }

    private let choice = ElicitationField(name: "question_0", title: "Fruit", kind: .singleChoice(.init(options: [
        ElicitationOption(value: "Apple", title: "Apple"),
        ElicitationOption(value: "Pear", title: "Pear"),
    ])))

    @Test func claudesQuestionIsOnePageWithSomethingElse() throws {
        guard case let .choices(pages) = QuestionLayout(ChatPreviewSamples.choiceQuestion) else { Issue.record("expected choices"); return }
        #expect(pages.count == 1)
        #expect(pages[0].field.name == "question_0")
        #expect(pages[0].custom?.name == "question_0_custom")
        #expect(pages[0].rowCount == 3)
        #expect(pages[0].otherRow == 2)
        // The message is the question.
        #expect(pages[0].prompt == nil)
    }

    @Test func severalQuestionsArePagesAskedByTheirDescriptions() throws {
        guard case let .choices(pages) = QuestionLayout(ChatPreviewSamples.severalQuestions) else { Issue.record("expected choices"); return }
        #expect(pages.map(\.field.name) == ["question_0", "question_1", "question_2"])
        #expect(pages.map(\.custom?.name) == ["question_0_custom", "question_1_custom", "question_2_custom"])
        #expect(pages.map(\.allowsSeveral) == [false, true, false])
        #expect(pages[0].prompt == "Which database should the app use?")
    }

    @Test func anOptionalOtherAfterAChoiceIsItsCompanionWhateverItsName() {
        let other = ElicitationField(name: "note", title: "Other", kind: .text(.init()))
        guard case let .choices(pages) = QuestionLayout(question([choice, other])) else { Issue.record("expected choices"); return }
        #expect(pages[0].custom == other)
    }

    @Test func aChoiceWithoutCompanionIsStillChoices() {
        guard case let .choices(pages) = QuestionLayout(question([choice])) else { Issue.record("expected choices"); return }
        #expect(pages[0].custom == nil)
        #expect(pages[0].rowCount == 2)
    }

    @Test func anythingElseIsAForm() {
        let required = ElicitationField(name: "question_0_custom", title: "Other", isRequired: true, kind: .text(.init()))
        let dated = ElicitationField(name: "question_0_custom", kind: .text(.init(format: .date)))
        let text = ElicitationField(name: "name", kind: .text(.init()))
        for fields in [[choice, required], [choice, dated], [text], [choice, text]] {
            guard case .form = QuestionLayout(question(fields)) else {
                Issue.record("expected a form for \(fields.map(\.name))")
                continue
            }
        }
    }

    @Test func optionalUnknownFieldsAreLeftOutAndCounted() {
        let unknown = ElicitationField(name: "color", kind: .unknown(type: "color"))
        let text = ElicitationField(name: "name", kind: .text(.init()))
        #expect(QuestionLayout(question([text, unknown])) == .form(fields: [text], hidden: 1))
    }

    @Test func aRequiredUnknownFieldCannotBeAnswered() {
        #expect(QuestionLayout(ChatPreviewSamples.unanswerableQuestion) == .unanswerable)
    }

    @Test func aPageIsALink() {
        #expect(QuestionLayout(ChatPreviewSamples.linkQuestion) == .link(URL(string: "https://mcp.linear.app/authorize?client=archipel")!))
    }
}

@Suite struct QuestionDraftTests {
    @Test func choosingAnswersAQuestionOfOneChoice() {
        var draft = QuestionDraft(ChatPreviewSamples.choiceQuestion)
        #expect(draft.answersOnChoice)
        #expect(draft.handle(.digit(2)) == .submit)
        #expect(draft.submission == ["question_0": .string("On submit")])
    }

    @Test func returnChoosesTheHighlightedRow() {
        var draft = QuestionDraft(ChatPreviewSamples.choiceQuestion)
        #expect(draft.handle(.down) == .moved)
        #expect(draft.highlight == 1)
        #expect(draft.handle(.confirm) == .submit)
        #expect(draft.submission == ["question_0": .string("On submit")])
    }

    @Test func arrowsWrapAroundTheRowsIncludingSomethingElse() {
        var draft = QuestionDraft(ChatPreviewSamples.choiceQuestion)
        _ = draft.handle(.up)
        #expect(draft.highlight == 2)
        _ = draft.handle(.down)
        #expect(draft.highlight == 0)
    }

    @Test func keysTheQuestionHasNoUseForAreLeftToTheComposer() {
        var draft = QuestionDraft(ChatPreviewSamples.choiceQuestion)
        // One page: nowhere to go. A single choice: nothing to tick. Past the last row.
        #expect(draft.handle(.left) == nil)
        #expect(draft.handle(.right) == nil)
        #expect(draft.handle(.space) == nil)
        #expect(draft.handle(.digit(4)) == nil)
        #expect(draft.submission.isEmpty)
    }

    @Test func somethingElseSendsOnlyItsText() {
        var draft = QuestionDraft(ChatPreviewSamples.choiceQuestion)
        let custom = draft.pages[0].custom!
        #expect(draft.handle(.digit(3)) == .focusOther)
        draft.setText("  Only after a failed sign-in ", for: custom)
        #expect(draft.isOtherChosen(on: 0))
        #expect(draft.confirmOther() == .submit)
        #expect(draft.submission == ["question_0_custom": .string("Only after a failed sign-in")])
    }

    @Test func anEmptySomethingElseAnswersNothing() {
        var draft = QuestionDraft(ChatPreviewSamples.choiceQuestion)
        #expect(draft.confirmOther() == nil)
        #expect(draft.submission.isEmpty)
    }

    @Test func choosingAnOptionAfterTypingDropsTheText() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        draft.setText("CockroachDB", for: draft.pages[0].custom!)
        #expect(draft.isOtherChosen(on: 0))
        _ = draft.activate(row: 0)
        #expect(!draft.isOtherChosen(on: 0))
        #expect(draft.submission == ["question_0": .string("PostgreSQL")])
    }

    @Test func multipleChoiceTicksInTheOptionsOrderAndKeepsTheNote() {
        var draft = QuestionDraft(ChatPreviewSamples.multipleChoiceQuestion)
        #expect(!draft.answersOnChoice)
        #expect(draft.handle(.digit(3)) == .chose)
        #expect(draft.handle(.digit(1)) == .chose)
        _ = draft.handle(.down)
        #expect(draft.highlight == 1)
        #expect(draft.handle(.space) == .chose)
        #expect(draft.handle(.space) == .chose)
        draft.setText("And the snapshot tests", for: draft.pages[0].custom!)
        #expect(draft.submission == [
            "question_0": .strings(["Lint", "UI tests"]),
            "question_0_custom": .string("And the snapshot tests"),
        ])
        // Return on a list of ticks means done.
        #expect(draft.handle(.confirm) == .submit)
    }

    @Test func severalQuestionsPageForwardAndKeepTheirAnswers() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        #expect(draft.handle(.digit(2)) == .paged)
        #expect(draft.page == 1)
        #expect(draft.direction == 1)
        #expect(draft.handle(.space) == .chose)
        #expect(draft.handle(.confirm) == .paged)
        #expect(draft.page == 2)
        // The last answer leads to the review, not straight to the agent.
        #expect(draft.handle(.digit(1)) == .paged)
        #expect(draft.isReviewing)
        #expect(draft.handle(.left) == .paged)
        #expect(draft.page == 2)
        #expect(draft.direction == -1)
        #expect(draft.handle(.left) == .paged)
        #expect(draft.handle(.left) == .paged)
        #expect(draft.page == 0)
        #expect(draft.highlight == 1)
        #expect(draft.handle(.left) == nil)
        #expect(draft.handle(.right) == .paged)
        #expect(draft.handle(.right) == .paged)
        #expect(draft.handle(.right) == .paged)
        #expect(draft.isReviewing)
        #expect(draft.handle(.right) == nil)
        #expect(draft.handle(.confirm) == .submit)
        #expect(draft.submission == [
            "question_0": .string("SQLite"),
            "question_1": .strings(["Schema"]),
            "question_2": .string("In memory"),
        ])
    }

    @Test func unansweredQuestionsSendNothing() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        draft.show(page: 2)
        #expect(draft.handle(.digit(2)) == .paged)
        #expect(draft.isReviewing)
        #expect(draft.submission == ["question_2": .string("In a container")])
    }

    @Test func formsLinksAndUnanswerableQuestionsTakeOnlyReturn() {
        var form = QuestionDraft(ChatPreviewSamples.formQuestion)
        #expect(form.handle(.confirm) == .focusForm)
        #expect(form.handle(.down) == nil)
        #expect(form.handle(.digit(1)) == nil)
        var link = QuestionDraft(ChatPreviewSamples.linkQuestion)
        #expect(link.handle(.confirm) == .open)
        #expect(link.handle(.space) == nil)
        var unanswerable = QuestionDraft(ChatPreviewSamples.unanswerableQuestion)
        #expect(unanswerable.handle(.confirm) == nil)
    }

    @Test func defaultsArePrefilled() {
        let draft = QuestionDraft(ChatPreviewSamples.formQuestion)
        let build = draft.schema!.field(named: "build")!
        #expect(draft.text(of: build) == "42")
        #expect(draft.submission == ["build": .integer(42), "public": .bool(false)])
    }

    @Test func aChoiceWithADefaultStartsOnIt() {
        let field = ElicitationField(name: "size", kind: .singleChoice(.init(options: [
            ElicitationOption(value: "s", title: "Small"), ElicitationOption(value: "m", title: "Medium"),
        ], defaultValue: "m")))
        let draft = QuestionDraft(ChatElicitation(id: .int(1), message: "Size?", content: .form(ElicitationSchema(fields: [field]))))
        #expect(draft.highlight == 1)
        #expect(draft.submission == ["size": .string("m")])
    }

    @Test func numbersAreParsedAndWhatIsNoNumberIsCalledSo() {
        var draft = QuestionDraft(ChatPreviewSamples.formQuestion)
        let build = draft.schema!.field(named: "build")!
        draft.setText("7", for: build)
        #expect(draft.value(of: build) == .integer(7))
        draft.setText("4.5", for: build)
        #expect(draft.allProblems["build"] == .notAnInteger)
        draft.setText("seven", for: build)
        #expect(draft.allProblems["build"] == .wrongType)
        #expect(draft.text(of: build) == "seven")
        draft.setText("", for: build)
        #expect(draft.value(of: build) == nil)
    }

    @Test func problemsShowOnceTouchedOrAfterASubmit() {
        var draft = QuestionDraft(ChatPreviewSamples.formQuestion)
        let title = draft.schema!.field(named: "title")!
        let platforms = draft.schema!.field(named: "platforms")!
        draft.setText("Ok", for: title)
        #expect(draft.allProblems["title"] == .tooShort(minimum: 3))
        #expect(draft.shownProblem(for: title) == nil)
        draft.touch(title.name)
        #expect(draft.shownProblem(for: title) == .tooShort(minimum: 3))
        #expect(draft.shownProblem(for: platforms) == nil)

        // Ticked and unticked again: an empty list is no answer, which an optional field may give.
        draft.toggle(ElicitationOption(value: "ios", title: "iOS"), in: platforms)
        draft.toggle(ElicitationOption(value: "ios", title: "iOS"), in: platforms)
        let email = draft.schema!.field(named: "email")!
        draft.setText("not an address", for: email)
        #expect(draft.shownProblem(for: email) == nil)

        let first = draft.revealProblems(draft.allProblems)
        #expect(first == title)
        #expect(draft.shownProblem(for: email) == .invalidFormat(.email))
        #expect(draft.shownProblem(for: platforms) == nil)
        #expect(draft.fieldNeedingAttention == title)

        draft.setText("Release 2", for: title)
        draft.setText("", for: email)
        #expect(draft.allProblems.isEmpty)
    }

    @Test func aProblemOnAnotherPageShowsThatPage() {
        let required = ElicitationField(name: "b", isRequired: true, kind: .singleChoice(.init(options: [ElicitationOption(value: "x", title: "X")])))
        let optional = ElicitationField(name: "a", kind: .singleChoice(.init(options: [ElicitationOption(value: "y", title: "Y")])))
        var draft = QuestionDraft(ChatElicitation(id: .int(1), message: "Two", content: .form(ElicitationSchema(fields: [optional, required]))))
        #expect(draft.handle(.digit(1)) == .paged)
        draft.show(page: 0)
        let problems = draft.allProblems
        #expect(problems == ["b": .required])
        #expect(draft.revealProblems(problems) == required)
        #expect(draft.page == 1)
    }

    @Test func returnInAFormGoesToTheFirstFieldThatNeedsIt() {
        var draft = QuestionDraft(ChatPreviewSamples.formQuestion)
        #expect(draft.fieldNeedingAttention?.name == "title")
        draft.setText("Release", for: draft.schema!.field(named: "title")!)
        #expect(draft.fieldNeedingAttention?.name == "email")
    }

    /// The bytes Claude's adapter sent, through the same path a live question takes.
    @Test func claudesRecordedQuestionSubmitsWhatClaudeExpects() throws {
        let fixture = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "ACPKitTests/Fixtures/claude-request-elicitation-create-ask-user-question.json")
        let text = try String(contentsOf: fixture, encoding: .utf8)
        let line = Data((text.split(separator: "\n").map { $0.drop { $0 == " " } }.joined() + "\n").utf8)
        let request = try CreateElicitationRequest(line: line)
        guard case let .form(schema) = request.mode else { Issue.record("expected a form"); return }
        let elicitation = ChatElicitation(id: .int(0), message: request.message, content: .form(schema))

        var draft = QuestionDraft(elicitation)
        guard case let .choices(pages) = draft.layout else { Issue.record("expected choices"); return }
        #expect(pages.count == 1)
        #expect(pages[0].options.map(\.title) == ["Apple", "Pear"])
        #expect(pages[0].custom?.name == "question_0_custom")
        #expect(draft.handle(.digit(2)) == .submit)
        #expect(draft.submission == ["question_0": .string("Pear")])
        #expect(schema.problems(in: draft.submission).isEmpty)
        #expect(schema.content(for: draft.submission) == ["question_0": .string("Pear")])

        var typed = QuestionDraft(elicitation)
        #expect(typed.handle(.digit(3)) == .focusOther)
        typed.setText("Quince", for: pages[0].custom!)
        #expect(typed.confirmOther() == .submit)
        #expect(typed.submission == ["question_0_custom": .string("Quince")])
    }
}

/// The steps of a card that asks several things, and the review that ends it.
@Suite struct QuestionStepsTests {
    private func answered(_ draft: QuestionDraft) -> [Bool] {
        draft.steps.map(\.isAnswered)
    }

    @Test func eachQuestionIsAStepNamedByItsHeaderAndTheReviewComesLast() {
        let draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        #expect(draft.hasReview)
        #expect(draft.stepCount == 4)
        #expect(draft.reviewPage == 3)
        #expect(draft.steps.map(\.title) == ["Database", "Migrations", "Tests", "Review"])
        #expect(draft.steps.map(\.isReview) == [false, false, false, true])
        #expect(answered(draft) == [false, false, false, false])
    }

    @Test func aQuestionWithoutAHeaderIsNamedByItsPlace() {
        let options = ElicitationField.SingleChoice(options: [ElicitationOption(value: "x", title: "X")])
        let fields = [
            ElicitationField(name: "a", title: "First", kind: .singleChoice(options)),
            ElicitationField(name: "b", kind: .singleChoice(options)),
            ElicitationField(name: "c", title: "  ", kind: .singleChoice(options)),
        ]
        let draft = QuestionDraft(ChatElicitation(id: .int(1), message: "Three", content: .form(ElicitationSchema(fields: fields))))
        #expect(draft.steps.map(\.title) == ["First", "Question 2", "Question 3", "Review"])
    }

    @Test func oneQuestionHasNoStepsAndNoReview() {
        for question in [ChatPreviewSamples.choiceQuestion, ChatPreviewSamples.multipleChoiceQuestion] {
            var draft = QuestionDraft(question)
            #expect(!draft.hasReview)
            #expect(draft.steps.isEmpty)
            #expect(draft.stepCount == 1)
            #expect(draft.nextPage == nil)
            draft.show(page: 1)
            #expect(draft.page == 0)
        }
        // Still sent from the question itself.
        var several = QuestionDraft(ChatPreviewSamples.multipleChoiceQuestion)
        _ = several.handle(.digit(1))
        #expect(several.handle(.confirm) == .submit)
    }

    @Test func aStepIsAnsweredWhenSomethingWouldBeSentForIt() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        _ = draft.activate(row: 1)
        #expect(answered(draft) == [true, false, false, false])
        // Ticked and unticked again is no answer.
        _ = draft.activate(row: 0)
        _ = draft.activate(row: 0)
        #expect(answered(draft) == [true, false, false, false])
        // Text in "Something else" answers a multiple choice on its own, and clearing it takes
        // the answer back.
        let custom = draft.pages[1].custom!
        draft.setText("Views", for: custom)
        #expect(answered(draft) == [true, true, false, false])
        draft.setText("", for: custom)
        #expect(answered(draft) == [true, false, false, false])
        // Spaces are not an answer.
        draft.setText("   ", for: draft.pages[2].custom!)
        #expect(answered(draft) == [true, false, false, false])
    }

    @Test func anAnswerLeadsToTheNextQuestionAndTheLastOneToTheReview() {
        var draft = QuestionDraft(ChatPreviewSamples.fourQuestions)
        #expect(draft.handle(.digit(1)) == .paged)
        #expect(draft.page == 1)
        // A list of ticks is done with Return, and Return leads on too.
        #expect(draft.handle(.space) == .chose)
        #expect(draft.page == 1)
        #expect(draft.handle(.confirm) == .paged)
        #expect(draft.page == 2)
        // "Something else" confirmed with Return is an answer like any other.
        #expect(draft.handle(.digit(3)) == .focusOther)
        draft.setText("On CI only", for: draft.pages[2].custom!)
        #expect(draft.confirmOther() == .paged)
        #expect(draft.page == 3)
        #expect(draft.nextPage == 4)
        #expect(draft.handle(.digit(2)) == .paged)
        #expect(draft.isReviewing)
        #expect(draft.nextPage == nil)
        #expect(draft.currentPage == nil)
    }

    @Test func nothingIsSentFromAQuestionPage() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        draft.show(page: 2)
        // Return on the last question chooses the highlighted row and shows the review.
        #expect(draft.handle(.confirm) == .paged)
        #expect(draft.isReviewing)
        var skipped = QuestionDraft(ChatPreviewSamples.severalQuestions)
        skipped.show(page: 2)
        #expect(skipped.confirmOther() == .paged)
        #expect(skipped.isReviewing)
        #expect(skipped.submission.isEmpty)
    }

    @Test func afterTheReviewAnAnswerGoesBackToIt() {
        var draft = QuestionDraft(ChatPreviewSamples.fourQuestions)
        draft.show(page: 4)
        #expect(draft.hasReviewed)
        // Back to the first question to change it: answering it returns to the review rather
        // than walking through the other three again.
        #expect(draft.handle(.digit(1)) == .paged)
        #expect(draft.page == 0)
        #expect(draft.handle(.digit(2)) == .paged)
        #expect(draft.isReviewing)
        // The same for a list of ticks done with Return.
        _ = draft.handle(.digit(2))
        #expect(draft.page == 1)
        _ = draft.handle(.space)
        #expect(draft.handle(.confirm) == .paged)
        #expect(draft.isReviewing)
        // Moving through the questions is not answering them: the arrows go on page by page.
        draft.show(page: 0)
        #expect(draft.handle(.right) == .paged)
        #expect(draft.page == 1)
    }

    @Test func onTheReviewNumbersGoBackAndReturnSends() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        draft.show(page: 3)
        #expect(draft.handle(.right) == nil)
        // Taken, so the composer does not bring back an earlier prompt.
        #expect(draft.handle(.up) == .unchanged)
        #expect(draft.handle(.down) == .unchanged)
        #expect(draft.handle(.space) == nil)
        #expect(draft.handle(.digit(4)) == nil)
        #expect(draft.isReviewing)
        #expect(draft.activate(row: 0) == nil)
        #expect(draft.handle(.digit(2)) == .paged)
        #expect(draft.page == 1)
        #expect(draft.direction == -1)
        draft.show(page: 3)
        #expect(draft.handle(.left) == .paged)
        #expect(draft.page == 2)
        draft.show(page: 3)
        #expect(draft.handle(.confirm) == .submit)
    }

    @Test func theReviewShowsAnswersAsTheUserReadsThem() {
        var draft = QuestionDraft(ChatPreviewSamples.fourQuestions)
        _ = draft.activate(row: 1)
        _ = draft.activate(row: 0)
        _ = draft.activate(row: 2)
        draft.setText("  Keep the old file ", for: draft.pages[1].custom!)
        _ = draft.handle(.confirm)
        _ = draft.handle(.right)
        _ = draft.activate(row: 0)
        #expect(draft.isReviewing)
        #expect(draft.reviewRows == [
            QuestionReviewRow(id: 0, title: "Database", answer: "SQLite"),
            QuestionReviewRow(id: 1, title: "Migrations", answer: "Schema, Indexes, Keep the old file"),
            QuestionReviewRow(id: 2, title: "Tests", answer: nil),
            // The option's title, not the value that goes to the agent.
            QuestionReviewRow(id: 3, title: "Hosting", answer: "A managed service"),
        ])
        #expect(draft.submission["question_3"] == .string("Managed"))
    }

    @Test func aTypedAnswerShowsAsTyped() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        _ = draft.activate(row: 0)
        draft.show(page: 0)
        draft.setText("CockroachDB", for: draft.pages[0].custom!)
        #expect(draft.answer(on: 0) == "CockroachDB")
        #expect(draft.submission == ["question_0_custom": .string("CockroachDB")])
    }

    @Test func aProblemFoundOnTheReviewShowsItsQuestion() {
        let required = ElicitationField(name: "b", isRequired: true, kind: .singleChoice(.init(options: [ElicitationOption(value: "x", title: "X")])))
        let optional = ElicitationField(name: "a", kind: .singleChoice(.init(options: [ElicitationOption(value: "y", title: "Y")])))
        var draft = QuestionDraft(ChatElicitation(id: .int(1), message: "Two", content: .form(ElicitationSchema(fields: [optional, required]))))
        draft.show(page: 2)
        #expect(draft.revealProblems(draft.allProblems) == required)
        #expect(draft.page == 1)
    }

    @Test func voiceOverHearsWhichStepAndWhetherItIsAnswered() {
        var draft = QuestionDraft(ChatPreviewSamples.severalQuestions)
        _ = draft.activate(row: 0)
        let steps = draft.steps
        #expect(QuestionWording.stepLabel(steps[0], of: 3) == "Database, question 1 of 3, answered")
        #expect(QuestionWording.stepLabel(steps[1], of: 3) == "Migrations, question 2 of 3, not answered")
        #expect(QuestionWording.stepLabel(steps[3], of: 3) == "Review answers")
        #expect(QuestionWording.pageAnnouncement(in: draft) == "Migrations, question 2 of 3: What should the first migration set up?")
        draft.show(page: 3)
        #expect(QuestionWording.pageAnnouncement(in: draft) == "Review answers, 1 of 3 answered")
    }
}

@Suite struct QuestionWordingTests {
    private let text = ElicitationField(name: "t", kind: .text(.init()))

    @Test func everyProblemHasAShortSentence() {
        let problems: [ElicitationProblem] = [
            .required, .wrongType, .tooShort(minimum: 1), .tooShort(minimum: 3), .tooLong(maximum: 10),
            .patternMismatch(pattern: "^a"), .invalidFormat(.email), .invalidFormat(.uri), .invalidFormat(.date),
            .invalidFormat(.dateTime), .invalidFormat(.unknown("x")), .notAnOption("z"), .notAnInteger,
            .belowMinimum(1), .aboveMaximum(2.5), .tooFewItems(minimum: 2), .tooManyItems(maximum: 1), .unsupported,
        ]
        for problem in problems {
            let sentence = QuestionWording.text(for: problem, in: text)
            #expect(sentence.hasSuffix("."))
            #expect(!sentence.contains("\u{2013}") && !sentence.contains("\u{2014}"))
        }
        #expect(QuestionWording.text(for: .tooShort(minimum: 3), in: text) == "Enter at least 3 characters.")
        #expect(QuestionWording.text(for: .belowMinimum(1), in: text) == "Enter 1 or more.")
        #expect(QuestionWording.text(for: .wrongType, in: ElicitationField(name: "n", kind: .integer(.init()))) == "Enter a whole number.")
        #expect(QuestionWording.text(for: .required, in: ElicitationField(name: "c", kind: .singleChoice(.init(options: [])))) == "Choose an option.")
    }

    @Test func theRecordSaysHowTheQuestionEnded() {
        func record(_ outcome: ChatQuestionRecord.Outcome) -> ChatQuestionRecord {
            ChatQuestionRecord(id: "q", message: "Which?", outcome: outcome)
        }
        #expect(QuestionWording.outcome(of: record(.pending)) == nil)
        #expect(QuestionWording.outcome(of: record(.answered([ChatQuestionAnswer(label: "Database", value: "PostgreSQL")]))) == "PostgreSQL")
        let two = record(.answered([ChatQuestionAnswer(label: "A", value: "PostgreSQL"), ChatQuestionAnswer(label: "B", value: "Schema, Indexes")]))
        #expect(QuestionWording.outcome(of: two) == "PostgreSQL, Schema, Indexes")
        #expect(QuestionWording.showsAnswers(of: two))
        #expect(!QuestionWording.showsAnswers(of: record(.answered([ChatQuestionAnswer(label: "A", value: "x")]))))
        #expect(QuestionWording.outcome(of: record(.answered([]))) == "Answered")
        #expect(QuestionWording.outcome(of: record(.declined)) == "Skipped")
        #expect(QuestionWording.outcome(of: record(.cancelled)) == "Dismissed")
        #expect(QuestionWording.outcome(of: record(.openedLink)) == "Opened link")
    }

    @Test func findSearchesTheQuestionAndItsAnswers() {
        let record = ChatQuestionRecord(id: "q", message: "Which database?\nIt matters for hosting.", outcome: .answered([
            ChatQuestionAnswer(label: "Database", value: "PostgreSQL"), ChatQuestionAnswer(label: "Other", value: "Keep SQLite"),
        ]))
        let fields = ChatFindSearch.fields(of: .question(record), workingDirectory: nil)
        #expect(fields.map(\.text) == ["Which database?", "PostgreSQL, Keep SQLite", "PostgreSQL", "Keep SQLite"])
        #expect(fields.map(\.isInDetails) == [false, false, true, true])
    }
}

@MainActor
@Suite struct QuestionDraftsTests {
    @Test func readingDoesNotStoreAndAnswersAreKeptUntilTheQuestionLeaves() {
        let store = QuestionDrafts()
        let question = ChatPreviewSamples.severalQuestions
        #expect(store.draft(for: question).page == 0)
        store.update(question) { _ = $0.activate(row: 1) }
        #expect(store.draft(for: question).page == 1)
        store.keep(only: [question.id])
        #expect(store.draft(for: question).page == 1)
        store.keep(only: [])
        #expect(store.draft(for: question).page == 0)
    }

    @Test func aDraftIsNotAppliedToAnotherQuestionWithTheSameID() {
        let store = QuestionDrafts()
        let question = ChatPreviewSamples.severalQuestions
        store.update(question) { _ = $0.activate(row: 1) }
        #expect(store.draft(for: question).page == 1)

        // A restarted agent numbers its requests from the start again.
        var asked = question
        asked.message = "Something else entirely?"
        store.keep(only: [asked.id])
        #expect(store.draft(for: asked).page == 0)
        var other = question
        other.content = .form(ElicitationSchema(fields: [ElicitationField(name: "name", title: "Name", kind: .text(.init()))]))
        #expect(store.draft(for: other) == QuestionDraft(other))

        // What changes while the same question is open keeps the answers.
        var waiting = question
        waiting.isAwaitingCompletion = true
        #expect(store.draft(for: waiting).page == 1)
    }

    @Test func removingAllForgetsEveryDraft() {
        let store = QuestionDrafts()
        let question = ChatPreviewSamples.severalQuestions
        store.update(question) { _ = $0.activate(row: 1) }
        store.removeAll()
        #expect(store.draft(for: question).page == 0)
    }

    @Test func aFocusRequestForTheSameFieldCountsAgain() {
        let store = QuestionDrafts()
        store.requestFocus("a")
        let first = store.focusRequest
        store.requestFocus("a")
        #expect(store.focusRequest != first)
        #expect(store.focusRequest?.field == "a")
    }
}

@Suite struct ComposerQuestionKeysTests {
    private func action(_ command: ComposerCommand, _ configure: (inout ComposerKeyContext) -> Void = { _ in }) -> ComposerAction {
        var context = ComposerKeyContext(isQuestionOpen: true)
        configure(&context)
        return ComposerKeys.action(for: command, in: context)
    }

    @Test func withNothingTypedTheKeysAnswerTheQuestion() {
        #expect(action(.up) == .answerQuestion(.up))
        #expect(action(.down) == .answerQuestion(.down))
        #expect(action(.left) == .answerQuestion(.left))
        #expect(action(.right) == .answerQuestion(.right))
        #expect(action(.digit(3)) == .answerQuestion(.digit(3)))
        #expect(action(.space) == .answerQuestion(.space))
        #expect(action(.newline(modified: false)) == .answerQuestion(.confirm))
        #expect(action(.escape) == .declineQuestion)
        #expect(action(.newline(modified: true)) == .insertNewline)
        #expect(action(.tab) == .passThrough)
    }

    @Test func withADraftTheKeysKeepTheirMeaning() {
        let typed: (inout ComposerKeyContext) -> Void = { $0.isDraftEmpty = false; $0.canSend = true; $0.isAgentReplying = true }
        #expect(action(.digit(1), typed) == .passThrough)
        #expect(action(.space, typed) == .passThrough)
        #expect(action(.left, typed) == .passThrough)
        #expect(action(.newline(modified: false), typed) == .send)
        // Not stopping the turn: that would answer the question with a no and lose the turn too.
        #expect(action(.escape, typed) == .swallow)
    }

    @Test func aCardThatJustOpenedTakesNoAnswerYet() {
        let fresh: (inout ComposerKeyContext) -> Void = { $0.isAskSettled = false; $0.isAgentReplying = true }
        #expect(action(.newline(modified: false), fresh) == .swallow)
        #expect(action(.space, fresh) == .swallow)
        #expect(action(.escape, fresh) == .swallow)
        // The first character of a message, such as "2 things first".
        #expect(action(.digit(2), fresh) == .passThrough)
        #expect(action(.down, fresh) == .answerQuestion(.down))
        #expect(action(.newline(modified: true), fresh) == .insertNewline)
    }

    @Test func aHeldKeyMovesButDoesNotAnswer() {
        let held: (inout ComposerKeyContext) -> Void = { $0.isRepeat = true; $0.isAgentReplying = true }
        #expect(action(.newline(modified: false), held) == .swallow)
        #expect(action(.escape, held) == .swallow)
        #expect(action(.down, held) == .answerQuestion(.down))
    }

    @Test func escClosesFindAndHistoryBeforeSkipping() {
        #expect(action(.escape) { $0.isFindVisible = true } == .dismissFind)
        #expect(action(.escape) { $0.isHistoryVisible = true } == .dismissHistory)
    }

    @Test func withoutAQuestionTheNewKeysAreTheTextViewsAndPermissionsAnswerAsBefore() {
        var context = ComposerKeyContext(canAllowPermission: true, canRejectPermission: true)
        #expect(ComposerKeys.action(for: .newline(modified: false), in: context) == .allowPermission)
        #expect(ComposerKeys.action(for: .escape, in: context) == .rejectPermission)
        context = ComposerKeyContext()
        for command: ComposerCommand in [.left, .right, .digit(2), .space] {
            #expect(ComposerKeys.action(for: command, in: context) == .passThrough)
        }
    }

    @Test func onlyPlainDigitsAndASpaceAreCommands() {
        #expect(ComposerNSTextView.typedCommand(for: "1") == .digit(1))
        #expect(ComposerNSTextView.typedCommand(for: "9") == .digit(9))
        #expect(ComposerNSTextView.typedCommand(for: " ") == .space)
        #expect(ComposerNSTextView.typedCommand(for: "0") == nil)
        #expect(ComposerNSTextView.typedCommand(for: "\u{FF11}") == nil)
        #expect(ComposerNSTextView.typedCommand(for: "12") == nil)
        #expect(ComposerNSTextView.typedCommand(for: "a") == nil)
    }
}

/// The composer's text view handing a typed digit to the question, in an offscreen window.
@MainActor
@Suite struct ComposerTypedKeyTests {
    private func makeTextView() -> (NSWindow, ComposerNSTextView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        let textView = ComposerNSTextView(frame: window.contentView?.bounds ?? .zero)
        window.contentView?.addSubview(textView)
        window.makeFirstResponder(textView)
        return (window, textView)
    }

    private func press(_ character: String, isRepeat: Bool = false, in textView: NSTextView, window: NSWindow) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: isRepeat, keyCode: 0
        ))
        textView.keyDown(with: event)
    }

    @Test func aDigitTypedIntoTheEmptyDraftIsOfferedAndTakenWhenWanted() throws {
        let (window, textView) = makeTextView()
        var offered: [ComposerCommand] = []
        textView.onTypedCommand = { command in
            offered.append(command)
            return true
        }
        try press("2", in: textView, window: window)
        #expect(offered == [.digit(2)])
        #expect(textView.string.isEmpty)
    }

    @Test func aHeldDigitAnswersOnceAndTypesNothing() throws {
        let (window, textView) = makeTextView()
        var offered: [ComposerCommand] = []
        textView.onTypedCommand = { command in
            offered.append(command)
            return offered.count == 1
        }
        try press("2", in: textView, window: window)
        try press("2", isRepeat: true, in: textView, window: window)
        try press("2", isRepeat: true, in: textView, window: window)
        #expect(offered == [.digit(2)])
        #expect(textView.string.isEmpty)
    }

    @Test func aDigitNobodyWantsIsTyped() throws {
        let (window, textView) = makeTextView()
        textView.onTypedCommand = { _ in false }
        try press("2", in: textView, window: window)
        #expect(textView.string == "2")
    }

    @Test func aDigitAfterOtherTextOrPastedIsNeverOffered() throws {
        let (window, textView) = makeTextView()
        var offered: [ComposerCommand] = []
        textView.onTypedCommand = { command in
            offered.append(command)
            return true
        }
        try press("a", in: textView, window: window)
        try press("2", in: textView, window: window)
        #expect(textView.string == "a2")
        textView.string = ""
        // What Paste and an input method's commit do: no key press around it.
        textView.insertText("3", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(textView.string == "3")
        #expect(offered.isEmpty)
    }
}
