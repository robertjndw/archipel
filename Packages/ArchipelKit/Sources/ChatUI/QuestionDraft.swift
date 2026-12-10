import ACPKit
import Foundation
import Observation

/// One question of a card laid out as choices: a choice field, and the free-text answer that
/// may go with it.
struct QuestionPage: Equatable, Sendable {
    /// The single or multiple choice field.
    var field: ElicitationField
    /// An optional text field right after the choice, for an answer of the user's own: Claude's
    /// `question_N_custom`, titled "Other". Shown as the last row, "Something else".
    var custom: ElicitationField?
    var options: [ElicitationOption]
    var allowsSeveral: Bool
    /// What this page asks, shown above its rows. Nil when the card's message is the question,
    /// as it is when Claude asks one thing.
    var prompt: String?

    var rowCount: Int { options.count + (custom == nil ? 0 : 1) }

    /// The "Something else" row, when there is one.
    var otherRow: Int? { custom == nil ? nil : options.count }
}

/// How a card shows what the agent asks.
enum QuestionLayout: Equatable, Sendable {
    /// One question per page, each a list of choices. Claude's ask-a-question tool, and any form
    /// that is nothing but choices.
    case choices([QuestionPage])
    /// Fields under their labels. `hidden` counts optional fields of kinds this client cannot
    /// show, which are left out.
    case form(fields: [ElicitationField], hidden: Int)
    /// A page to open in the browser.
    case link(URL)
    /// A required field cannot be shown: skipping or dismissing is all that is honest.
    case unanswerable

    init(_ elicitation: ChatElicitation) {
        switch elicitation.content {
        case let .url(url, _):
            self = .link(url)
        case let .form(schema):
            guard elicitation.isAnswerable else {
                self = .unanswerable
                return
            }
            if let pages = Self.pages(in: schema, message: elicitation.message) {
                self = .choices(pages)
            } else {
                let shown = schema.fields.filter(\.canBeAnswered)
                self = .form(fields: shown, hidden: schema.fields.count - shown.count)
            }
        }
    }

    /// The form as pages of choices, or nil when anything in it is not a choice or the text that
    /// goes with one. Claude sends each question as a choice field followed by `<name>_custom`;
    /// another agent's optional text titled "Other" right after a choice is taken as the same.
    static func pages(in schema: ElicitationSchema, message: String) -> [QuestionPage]? {
        let fields = schema.fields
        var pages: [QuestionPage] = []
        var index = 0
        while index < fields.count {
            let field = fields[index]
            let options: [ElicitationOption]
            let allowsSeveral: Bool
            switch field.kind {
            case let .singleChoice(choice):
                options = choice.options
                allowsSeveral = false
            case let .multipleChoice(choice):
                options = choice.options
                allowsSeveral = true
            default:
                return nil
            }
            guard !options.isEmpty else { return nil }
            var custom: ElicitationField?
            if fields.indices.contains(index + 1), isCompanion(fields[index + 1], of: field) {
                custom = fields[index + 1]
                index += 1
            }
            pages.append(QuestionPage(field: field, custom: custom, options: options, allowsSeveral: allowsSeveral, prompt: nil))
            index += 1
        }
        guard !pages.isEmpty else { return nil }
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        for page in pages.indices {
            let field = pages[page].field
            let description = field.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            if pages.count == 1 {
                // The message already asks it. A description that says something else is kept.
                pages[page].prompt = description.flatMap { $0.isEmpty || $0 == trimmedMessage ? nil : $0 }
            } else {
                pages[page].prompt = description.flatMap { $0.isEmpty ? nil : $0 } ?? field.label
            }
        }
        return pages
    }

    static func isCompanion(_ candidate: ElicitationField, of choice: ElicitationField) -> Bool {
        // A formatted text is a question of its own, such as a date.
        guard case let .text(rules) = candidate.kind, rules.format == nil, !candidate.isRequired else { return false }
        if candidate.name == choice.name + "_custom" { return true }
        return candidate.title?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Other") == .orderedSame
    }
}

/// One step of a card with several questions, as the strip above its pages shows it: a question,
/// or the review of all answers that comes last.
struct QuestionStep: Equatable, Sendable, Identifiable {
    /// The page the step shows.
    var id: Int
    var title: String
    var isAnswered: Bool
    var isReview: Bool
}

/// A question's line on the review page: what it was about, and the answer as it will be sent.
struct QuestionReviewRow: Equatable, Sendable, Identifiable {
    /// The question's page.
    var id: Int
    var title: String
    /// Nil when the question is left unanswered.
    var answer: String?
}

/// A key the composer hands to an open question, while the draft is empty.
enum QuestionKey: Equatable, Sendable {
    case up
    case down
    case left
    case right
    /// 1 to 9: the row with that number.
    case digit(Int)
    case space
    /// Return.
    case confirm
}

/// What follows from a change to the draft, for the view to carry out.
enum QuestionEffect: Equatable, Sendable {
    /// The highlighted row changed.
    case moved
    /// Another question's page is showing.
    case paged
    /// A row was ticked or unticked, or chosen without anything else following.
    case chose
    /// Put the cursor into the "Something else" field of the page showing.
    case focusOther
    /// Put the cursor into the form's first field that needs attention.
    case focusForm
    case submit
    /// Open the question's page in the browser.
    case open
    /// The key is the question's, but there is nothing for it to do here. Taken all the same, so
    /// the composer does not do its own thing with it, like bringing back an earlier prompt.
    case unchanged
}

/// The answers to one question while the user gives them. Pure: the card and the composer's keys
/// both change it, and `submission` is what goes to the agent.
struct QuestionDraft: Equatable, Sendable {
    let id: JSONRPCID
    let layout: QuestionLayout
    let schema: ElicitationSchema?
    /// Answers by field name, as given. For a number field, text that is no number stays text,
    /// which validation then calls the wrong type.
    private(set) var values: [String: ElicitationValue] = [:]
    /// Number fields as typed, so "1." is not turned into "1" under the cursor.
    private(set) var texts: [String: String] = [:]
    /// Pages of a single choice whose answer is the "Something else" text.
    private(set) var usesOther: Set<Int> = []
    private(set) var page = 0
    /// The row the keyboard is on, on the page showing.
    private(set) var highlight = 0
    /// +1 after moving to a later page, -1 after moving back, so the pages slide the right way.
    private(set) var direction = 1
    /// The review page was shown once. From then on an answer leads back to it: the user went
    /// back to change one thing, not to walk through the later questions again.
    private(set) var hasReviewed = false
    /// Fields the user has been in. Their problems show as they type.
    private(set) var touched: Set<String> = []
    /// After a submit with problems: every field's show.
    private(set) var showsAllProblems = false

    init(_ elicitation: ChatElicitation) {
        id = elicitation.id
        layout = QuestionLayout(elicitation)
        if case let .form(schema) = elicitation.content { self.schema = schema } else { schema = nil }
        for field in schema?.fields ?? [] {
            guard let value = field.defaultValue else { continue }
            values[field.name] = value
            switch value {
            case let .integer(number): texts[field.name] = String(number)
            case let .number(number): texts[field.name] = Self.text(of: number)
            default: break
            }
        }
        highlight = initialHighlight(on: 0)
    }

    // MARK: Pages

    var pages: [QuestionPage] {
        if case let .choices(pages) = layout { pages } else { [] }
    }

    /// The question showing, or nil on the review page.
    var currentPage: QuestionPage? {
        let pages = pages
        return pages.indices.contains(page) ? pages[page] : nil
    }

    /// Whether the card ends on a page that lists every answer before anything is sent. Only
    /// with several questions: one is its own review.
    var hasReview: Bool { pages.count > 1 }

    /// The review page comes after the questions.
    var reviewPage: Int? { hasReview ? pages.count : nil }

    var isReviewing: Bool { page == reviewPage }

    /// Pages to go through, the review page included.
    var stepCount: Int { pages.count + (hasReview ? 1 : 0) }

    /// Whether the card asks one thing with one answer, where choosing is answering and there
    /// are no buttons.
    var answersOnChoice: Bool {
        pages.count == 1 && pages[0].allowsSeveral == false
    }

    mutating func show(page target: Int) {
        guard (0..<stepCount).contains(target), target != page else { return }
        direction = target > page ? 1 : -1
        page = target
        highlight = initialHighlight(on: target)
        if isReviewing { hasReviewed = true }
    }

    /// The page "Next" leads to: the next question, after the last one the review.
    var nextPage: Int? {
        page + 1 < stepCount ? page + 1 : nil
    }

    mutating func setHighlight(_ row: Int) {
        guard let current = currentPage, (0..<current.rowCount).contains(row) else { return }
        highlight = row
    }

    private func initialHighlight(on page: Int) -> Int {
        let pages = pages
        guard pages.indices.contains(page) else { return 0 }
        let current = pages[page]
        if usesOther.contains(page), let other = current.otherRow { return other }
        if case let .string(chosen)? = values[current.field.name], let index = current.options.firstIndex(where: { $0.value == chosen }) {
            return index
        }
        return 0
    }

    // MARK: Choices

    func isChosen(_ option: ElicitationOption, on page: Int) -> Bool {
        let pages = pages
        guard pages.indices.contains(page) else { return false }
        let current = pages[page]
        switch values[current.field.name] {
        case let .string(chosen)?: return !current.allowsSeveral && !usesOther.contains(page) && chosen == option.value
        case let .strings(chosen)?: return chosen.contains(option.value)
        default: return false
        }
    }

    /// Whether the "Something else" row counts as the answer: its text is what goes out.
    func isOtherChosen(on page: Int) -> Bool {
        let pages = pages
        guard pages.indices.contains(page), let custom = pages[page].custom else { return false }
        guard case let .string(text)? = values[custom.name], !text.isEmpty else { return false }
        return pages[page].allowsSeveral || usesOther.contains(page)
    }

    /// Chooses or ticks a row of the page showing, as a click or a number key does. A single
    /// choice moves on to the next page; on a card that asks one thing it answers.
    mutating func activate(row: Int) -> QuestionEffect? {
        activate(row: row, submitsOnLastPage: answersOnChoice)
    }

    private mutating func activate(row: Int, submitsOnLastPage: Bool) -> QuestionEffect? {
        guard let current = currentPage, (0..<current.rowCount).contains(row) else { return nil }
        highlight = row
        if row == current.otherRow {
            if !current.allowsSeveral, isOtherTextEmpty(current) == false { usesOther.insert(page) }
            return .focusOther
        }
        let option = current.options[row]
        touched.insert(current.field.name)
        if current.allowsSeveral {
            var chosen = if case let .strings(list)? = values[current.field.name] { list } else { [String]() }
            if let index = chosen.firstIndex(of: option.value) {
                chosen.remove(at: index)
            } else {
                // In the options' order, whatever order they were ticked in.
                chosen.append(option.value)
                let order = current.options.map(\.value)
                chosen.sort { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }
            }
            values[current.field.name] = .strings(chosen)
            return .chose
        }
        values[current.field.name] = .string(option.value)
        usesOther.remove(page)
        return advance(submitsOnLastPage: submitsOnLastPage)
    }

    private func isOtherTextEmpty(_ page: QuestionPage) -> Bool {
        guard let custom = page.custom, case let .string(text)? = values[custom.name] else { return true }
        return text.isEmpty
    }

    /// Return in the "Something else" field: its text is the answer, and the card moves on.
    mutating func confirmOther() -> QuestionEffect? {
        guard let current = currentPage, current.custom != nil else { return nil }
        if !current.allowsSeveral {
            if isOtherTextEmpty(current) {
                // Nothing typed: nothing answered, and on a card that asks one thing nothing to send.
                usesOther.remove(page)
                if answersOnChoice { return nil }
            } else {
                usesOther.insert(page)
            }
        }
        return advance(submitsOnLastPage: true)
    }

    /// Where an answer leads. With several questions nothing is sent from a question's page: the
    /// last one leads to the review, and so does every one once the review was seen.
    private mutating func advance(submitsOnLastPage: Bool) -> QuestionEffect? {
        if let reviewPage {
            show(page: hasReviewed ? reviewPage : page + 1)
            return .paged
        }
        return submitsOnLastPage ? .submit : .chose
    }

    // MARK: Keys

    /// What a key does to the draft. Nil when the question has no use for it, and the composer
    /// should do what it does otherwise.
    mutating func handle(_ key: QuestionKey) -> QuestionEffect? {
        switch layout {
        case let .choices(pages):
            if isReviewing { return handleOnReview(key) }
            let current = pages[min(page, pages.count - 1)]
            switch key {
            case .up, .down:
                highlight = CompletionSelection.index(highlight, movedBy: key == .up ? -1 : 1, count: current.rowCount)
                return .moved
            case .left:
                guard page > 0 else { return nil }
                show(page: page - 1)
                return .paged
            case .right:
                guard let next = nextPage else { return nil }
                show(page: next)
                return .paged
            case let .digit(number):
                return activate(row: number - 1)
            case .space:
                guard current.allowsSeveral else { return nil }
                return activate(row: highlight, submitsOnLastPage: false)
            case .confirm:
                // Ticking is Space's job: Return on a list of ticks means done with it.
                if current.allowsSeveral { return advance(submitsOnLastPage: true) }
                return activate(row: highlight, submitsOnLastPage: true)
            }
        case .form:
            return key == .confirm ? .focusForm : nil
        case .link:
            return key == .confirm ? .open : nil
        case .unanswerable:
            return nil
        }
    }

    /// On the review page a number goes back to that question, and Return sends.
    private mutating func handleOnReview(_ key: QuestionKey) -> QuestionEffect? {
        switch key {
        case .left:
            show(page: page - 1)
            return .paged
        case .right, .space:
            return nil
        case .up, .down:
            return .unchanged
        case let .digit(number):
            guard pages.indices.contains(number - 1) else { return nil }
            show(page: number - 1)
            return .paged
        case .confirm:
            return .submit
        }
    }

    // MARK: Steps

    /// The question's short header, as Claude sends one with each ("Database"), or its place.
    func stepTitle(of page: Int) -> String {
        let pages = pages
        let title = pages.indices.contains(page) ? pages[page].field.title?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if let title, !title.isEmpty { return title }
        return String(localized: "Question \(page + 1)")
    }

    /// The strip's steps: every question, then the review. Empty on a card with one question.
    var steps: [QuestionStep] {
        guard hasReview else { return [] }
        let questions = pages.indices.map { index in
            QuestionStep(id: index, title: stepTitle(of: index), isAnswered: isAnswered(index), isReview: false)
        }
        return questions + [QuestionStep(id: pages.count, title: String(localized: "Review"), isAnswered: false, isReview: true)]
    }

    /// Whether anything would be sent for the question.
    func isAnswered(_ page: Int) -> Bool {
        answer(on: page) != nil
    }

    /// The answer to a question as the user reads it: the chosen options by their titles, and the
    /// text typed into "Something else" as typed. Nil when nothing would be sent for it.
    func answer(on page: Int) -> String? {
        let pages = pages
        guard pages.indices.contains(page) else { return nil }
        let current = pages[page]
        let sent = submission(for: current, at: page)
        func title(_ value: String) -> String {
            current.options.first { $0.value == value }?.title ?? value
        }
        var parts: [String] = []
        switch sent[current.field.name] {
        case let .string(value)?: parts.append(title(value))
        case let .strings(values)?: parts += values.map(title)
        default: break
        }
        if let custom = current.custom, case let .string(text)? = sent[custom.name] { parts.append(text) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    var reviewRows: [QuestionReviewRow] {
        pages.indices.map { QuestionReviewRow(id: $0, title: stepTitle(of: $0), answer: answer(on: $0)) }
    }

    // MARK: Values

    func value(of field: ElicitationField) -> ElicitationValue? {
        values[field.name]
    }

    /// What a text, number or date field shows.
    func text(of field: ElicitationField) -> String {
        if let text = texts[field.name] { return text }
        if case let .string(text)? = values[field.name] { return text }
        return ""
    }

    mutating func setText(_ text: String, for field: ElicitationField) {
        switch field.kind {
        case .number, .integer:
            texts[field.name] = text
            values[field.name] = Self.number(from: text, integer: { if case .integer = field.kind { true } else { false } }())
        default:
            values[field.name] = text.isEmpty ? nil : .string(text)
        }
        // Typing in "Something else" of a single choice makes it the answer; clearing it does not.
        if let index = pages.firstIndex(where: { $0.custom?.name == field.name }), !pages[index].allowsSeveral {
            if text.isEmpty { usesOther.remove(index) } else { usesOther.insert(index) }
        }
    }

    mutating func setValue(_ value: ElicitationValue?, for field: ElicitationField) {
        values[field.name] = value
        texts[field.name] = nil
        touched.insert(field.name)
    }

    /// Ticks or unticks an option of a multiple choice field of a form.
    mutating func toggle(_ option: ElicitationOption, in field: ElicitationField) {
        var chosen = if case let .strings(list)? = values[field.name] { list } else { [String]() }
        if let index = chosen.firstIndex(of: option.value) { chosen.remove(at: index) } else { chosen.append(option.value) }
        if case let .multipleChoice(choice) = field.kind {
            let order = choice.options.map(\.value)
            chosen.sort { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }
        }
        values[field.name] = .strings(chosen)
        touched.insert(field.name)
    }

    mutating func touch(_ name: String) {
        touched.insert(name)
    }

    /// The cursor left a field. Only a field with something in it counts as touched: passing
    /// through an empty one, or the cursor being taken away, is not reason to call it missing.
    mutating func leave(_ name: String) {
        if values[name] != nil || texts[name]?.isEmpty == false { touched.insert(name) }
    }

    static func number(from text: String, integer: Bool) -> ElicitationValue? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if integer, let value = Int(trimmed) { return .integer(value) }
        if let value = Double(trimmed), value.isFinite { return .number(value) }
        return .string(trimmed)
    }

    static func text(of number: Double) -> String {
        if let integer = Int(exactly: number) { return String(integer) }
        return String(number)
    }

    /// The answer as it goes to the agent. For choices: the chosen option's value under the
    /// choice field's name, the custom text under its own name only when there is some, lists
    /// for multiple choices, and nothing at all for a question left unanswered.
    var submission: [String: ElicitationValue] {
        switch layout {
        case let .choices(pages):
            var result: [String: ElicitationValue] = [:]
            for (index, current) in pages.enumerated() {
                result.merge(submission(for: current, at: index)) { _, new in new }
            }
            return result
        case .form:
            return values.filter { !$0.value.isBlank }
        case .link, .unanswerable:
            return [:]
        }
    }

    private func submission(for current: QuestionPage, at index: Int) -> [String: ElicitationValue] {
        var result: [String: ElicitationValue] = [:]
        let customText: String? = current.custom.flatMap { custom in
            if case let .string(text)? = values[custom.name] {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        if current.allowsSeveral {
            if case let .strings(chosen)? = values[current.field.name], !chosen.isEmpty {
                result[current.field.name] = .strings(chosen)
            }
            if let custom = current.custom, let customText { result[custom.name] = .string(customText) }
        } else if usesOther.contains(index) {
            if let custom = current.custom, let customText { result[custom.name] = .string(customText) }
        } else if let value = values[current.field.name], !value.isBlank {
            result[current.field.name] = value
        }
        return result
    }

    /// What is wrong with the answer as it stands, by field name.
    var allProblems: [String: ElicitationProblem] {
        schema?.problems(in: submission) ?? [:]
    }

    /// The problem to show under a field: once it was touched, or after a submit that failed.
    func shownProblem(for field: ElicitationField) -> ElicitationProblem? {
        guard showsAllProblems || touched.contains(field.name) else { return nil }
        return allProblems[field.name]
    }

    /// The fields whose problem shows; what changes when a caption comes or goes.
    var fieldsShowingProblems: Set<String> {
        Set(allProblems.keys.filter { showsAllProblems || touched.contains($0) })
    }

    /// After a submit that found problems: shows them all, and for choices goes to the first
    /// page with one. Returns the first field with a problem, in the form's order.
    @discardableResult
    mutating func revealProblems(_ problems: [String: ElicitationProblem]) -> ElicitationField? {
        showsAllProblems = true
        guard let first = schema?.fields.first(where: { problems[$0.name] != nil }) else { return nil }
        if let index = pages.firstIndex(where: { $0.field.name == first.name || $0.custom?.name == first.name }) {
            show(page: index)
        }
        return first
    }

    /// The field Return in the composer puts the cursor in: the first with a problem showing,
    /// else the first one typed into.
    var fieldNeedingAttention: ElicitationField? {
        guard case let .form(fields, _) = layout else { return nil }
        let typed = fields.filter(\.isTypedInto)
        return typed.first { shownProblem(for: $0) != nil } ?? typed.first { value(of: $0) == nil } ?? typed.first
    }
}

private extension ElicitationValue {
    /// No answer, as the protocol counts it: an empty string or list.
    var isBlank: Bool {
        switch self {
        case let .string(value): value.isEmpty
        case let .strings(value): value.isEmpty
        case .integer, .number, .bool: false
        }
    }
}

extension ElicitationField {
    /// Whether the field is a box the cursor goes into.
    var isTypedInto: Bool {
        switch kind {
        case let .text(rules): rules.format != .date && rules.format != .dateTime
        case .number, .integer: true
        default: false
        }
    }
}

// MARK: - Wording

enum QuestionWording {
    /// A short sentence for what is wrong with an answer, shown under its field.
    static func text(for problem: ElicitationProblem, in field: ElicitationField) -> String {
        switch problem {
        case .required:
            switch field.kind {
            case .singleChoice: return String(localized: "Choose an option.")
            case .multipleChoice: return String(localized: "Choose at least one option.")
            default: return String(localized: "This is required.")
            }
        case .wrongType:
            switch field.kind {
            case .number: return String(localized: "Enter a number.")
            case .integer: return String(localized: "Enter a whole number.")
            default: return String(localized: "This answer doesn't fit here.")
            }
        case let .tooShort(minimum):
            return minimum == 1 ? String(localized: "Enter at least 1 character.") : String(localized: "Enter at least \(minimum) characters.")
        case let .tooLong(maximum):
            return maximum == 1 ? String(localized: "Enter at most 1 character.") : String(localized: "Enter at most \(maximum) characters.")
        case .patternMismatch:
            return String(localized: "This isn't in the expected format.")
        case let .invalidFormat(format):
            switch format {
            case .email: return String(localized: "Enter an email address.")
            case .uri: return String(localized: "Enter a full URL, such as https://example.com.")
            case .date: return String(localized: "Enter a date.")
            case .dateTime: return String(localized: "Enter a date and time.")
            case .unknown: return String(localized: "This isn't in the expected format.")
            }
        case .notAnOption:
            return String(localized: "Choose one of the options.")
        case .notAnInteger:
            return String(localized: "Enter a whole number.")
        case let .belowMinimum(minimum):
            return String(localized: "Enter \(number(minimum)) or more.")
        case let .aboveMaximum(maximum):
            return String(localized: "Enter \(number(maximum)) or less.")
        case let .tooFewItems(minimum):
            return minimum == 1 ? String(localized: "Choose at least one option.") : String(localized: "Choose at least \(minimum) options.")
        case let .tooManyItems(maximum):
            return maximum == 1 ? String(localized: "Choose only one option.") : String(localized: "Choose at most \(maximum) options.")
        case .unsupported:
            return String(localized: "This can't be answered here.")
        }
    }

    /// "Database, question 1 of 3, answered", as VoiceOver reads a step of the strip.
    static func stepLabel(_ step: QuestionStep, of questions: Int) -> String {
        if step.isReview { return String(localized: "Review answers") }
        return String(localized: "\(step.title), question \(step.id + 1) of \(questions), \(step.isAnswered ? String(localized: "answered") : String(localized: "not answered"))")
    }

    /// What VoiceOver hears when another page shows: the cursor stays in the composer, so
    /// nothing else would say where the card went.
    static func pageAnnouncement(in draft: QuestionDraft) -> String? {
        if draft.isReviewing {
            let answered = draft.pages.indices.filter(draft.isAnswered).count
            return String(localized: "Review answers, \(answered) of \(draft.pages.count) answered")
        }
        guard let page = draft.currentPage else { return nil }
        let place = String(localized: "\(draft.stepTitle(of: draft.page)), question \(draft.page + 1) of \(draft.pages.count)")
        guard let prompt = page.prompt else { return place }
        return "\(place): \(prompt)"
    }

    private static func number(_ value: Double) -> String {
        if let integer = Int(exactly: value) { return String(integer) }
        return value.formatted()
    }

    /// How a question ended, as the transcript row says it after the question. Nil while it is
    /// open.
    static func outcome(of record: ChatQuestionRecord) -> String? {
        switch record.outcome {
        case .pending: nil
        case let .answered(answers): answers.isEmpty ? String(localized: "Answered") : answers.map(\.value).joined(separator: ", ")
        case .declined: String(localized: "Skipped")
        case .cancelled: String(localized: "Dismissed")
        case .openedLink: String(localized: "Opened link")
        }
    }

    /// Whether the row opens onto the answers one by one: only when there are several.
    static func showsAnswers(of record: ChatQuestionRecord) -> Bool {
        if case let .answered(answers) = record.outcome { answers.count > 1 } else { false }
    }
}

// MARK: - Store

/// The drafts of the chat's open questions, kept with the session rather than in the card: the
/// composer's keys change them too, and answers given survive a switch of tabs.
@MainActor @Observable
final class QuestionDrafts {
    /// A request for the cursor to go into a field of the card. The serial makes asking twice
    /// for the same field count.
    struct FocusRequest: Equatable {
        var field: String
        var serial: Int
    }

    /// By the agent's request id, with the question each was made for. An id says little on its
    /// own: an agent that was started again numbers its requests from the start, so the id of an
    /// old question can come back with another one.
    private var drafts: [JSONRPCID: (asked: ChatElicitation, draft: QuestionDraft)] = [:]
    private(set) var focusRequest: FocusRequest?
    /// A page question the agent just said is done, shown as done for a moment before the card
    /// leaves.
    private(set) var finished: ChatElicitation?
    @ObservationIgnored private var focusSerial = 0

    /// How long "Done" stays.
    static let finishedDuration: Duration = .milliseconds(800)

    /// The draft for `elicitation`, fresh when nothing was given yet. Reading never stores, so
    /// it is safe in a view's body.
    func draft(for elicitation: ChatElicitation) -> QuestionDraft {
        stored(for: elicitation) ?? QuestionDraft(elicitation)
    }

    @discardableResult
    func update<Result>(_ elicitation: ChatElicitation, _ body: (inout QuestionDraft) -> Result) -> Result {
        let stored = stored(for: elicitation)
        var draft = stored ?? QuestionDraft(elicitation)
        let result = body(&draft)
        if stored != draft { drafts[elicitation.id] = (elicitation, draft) }
        return result
    }

    /// The draft kept for `elicitation`, nil when there is none or it was made for another
    /// question under the same id.
    private func stored(for elicitation: ChatElicitation) -> QuestionDraft? {
        guard let entry = drafts[elicitation.id], Self.isSameQuestion(entry.asked, elicitation) else { return nil }
        return entry.draft
    }

    /// Whether `a` and `b` ask the same thing in the same place. What changes while a question is
    /// open, such as waiting for a page to finish, does not count.
    static func isSameQuestion(_ a: ChatElicitation, _ b: ChatElicitation) -> Bool {
        a.id == b.id && a.message == b.message && a.content == b.content && a.sessionId == b.sessionId
            && a.toolCallId == b.toolCallId && a.subagentID == b.subagentID
    }

    func requestFocus(_ field: String) {
        focusSerial += 1
        focusRequest = FocusRequest(field: field, serial: focusSerial)
    }

    /// Drops the drafts of questions no longer open.
    func keep(only ids: Set<JSONRPCID>) {
        let stale = drafts.keys.filter { !ids.contains($0) }
        for id in stale { drafts[id] = nil }
    }

    /// Drops every draft, for when the agent that asked is gone.
    func removeAll() {
        if !drafts.isEmpty { drafts = [:] }
    }

    func completed(_ elicitation: ChatElicitation) {
        finished = elicitation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.finishedDuration)
            guard let self, self.finished?.id == elicitation.id else { return }
            self.finished = nil
        }
    }
}
