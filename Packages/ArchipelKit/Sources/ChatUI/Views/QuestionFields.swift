import ACPKit
import SwiftUI
import UISupport

/// A question that is not a list of choices: each field under its label, in the agent's order.
struct QuestionForm: View {
    let fields: [ElicitationField]
    /// Optional fields of kinds this client cannot show, left out.
    let hidden: Int
    let draft: QuestionDraft
    let controller: QuestionController
    let focus: FocusState<String?>.Binding
    let leaveField: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let description = draft.schema?.description, !description.isEmpty {
                Text(verbatim: description)
                    .zoomedFont(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(fields) { field in
                QuestionFieldView(
                    field: field, draft: draft, controller: controller, focus: focus,
                    submitField: { submit(from: field) }, leaveField: leaveField
                )
            }
            if hidden > 0 {
                Text(hidden == 1 ? "One optional field can't be shown here." : "\(hidden) optional fields can't be shown here.")
                    .zoomedFont(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .chatDetailIndent()
        .animation(reduceMotion ? nil : Motion.hover, value: draft.showsAllProblems)
    }

    /// Return in a field: on to the next box, and from the last one the form is sent.
    private func submit(from field: ElicitationField) {
        let boxes = fields.filter(\.isTypedInto)
        if let index = boxes.firstIndex(where: { $0.name == field.name }), boxes.indices.contains(index + 1) {
            focus.wrappedValue = boxes[index + 1].name
        } else {
            controller.update { $0.touch(field.name) }
            controller.submit()
        }
    }
}

/// One field: its label, what it is for, the control, and what is wrong with the answer.
private struct QuestionFieldView: View {
    let field: ElicitationField
    let draft: QuestionDraft
    let controller: QuestionController
    let focus: FocusState<String?>.Binding
    let submitField: @MainActor () -> Void
    let leaveField: @MainActor () -> Void

    var body: some View {
        let problem = draft.shownProblem(for: field).map { QuestionWording.text(for: $0, in: field) }
        VStack(alignment: .leading, spacing: 4) {
            if case .boolean = field.kind {
                // A switch reads with its label on one line, at the far end as in Settings.
                HStack {
                    label
                    Spacer(minLength: 8)
                    Toggle(field.label, isOn: Binding(
                        get: { if case let .bool(isOn)? = controller.draft.value(of: field) { isOn } else { false } },
                        set: { isOn in controller.update { $0.setValue(.bool(isOn), for: field) } }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .accessibilityIdentifier("chat.question.field.\(field.name)")
                }
            } else {
                label
                control
            }
            if let description = field.description, !description.isEmpty {
                Text(verbatim: description)
                    .zoomedFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem {
                ProblemCaption(text: problem)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var label: some View {
        Text(verbatim: field.label)
            .zoomedFont(.callout, weight: .medium)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var control: some View {
        switch field.kind {
        case let .text(rules) where rules.format == .date || rules.format == .dateTime:
            QuestionDateField(field: field, includesTime: rules.format == .dateTime, draft: draft, controller: controller)
        case .text, .number, .integer:
            textField
        case let .singleChoice(choice):
            choiceRows(choice.options, allowsSeveral: false)
        case let .multipleChoice(choice):
            choiceRows(choice.options, allowsSeveral: true)
        case .boolean, .unknown:
            EmptyView()
        }
    }

    private var prompt: String {
        switch field.kind {
        case let .text(rules):
            switch rules.format {
            case .email?: "name@example.com"
            case .uri?: "https://example.com"
            default: ""
            }
        case .integer: "0"
        case .number: "0.0"
        default: ""
        }
    }

    private var isNumeric: Bool {
        switch field.kind {
        case .number, .integer: true
        default: false
        }
    }

    private var textField: some View {
        let hasProblem = draft.shownProblem(for: field) != nil
        return TextField(field.label, text: Binding(
            get: { controller.draft.text(of: field) },
            set: { text in controller.update { $0.setText(text, for: field) } }
        ), prompt: Text(verbatim: prompt))
        .textFieldStyle(.plain)
        .zoomedFont(.body, monospacedDigit: isNumeric)
        .labelsHidden()
        .focused(focus, equals: field.name)
        .onSubmit(submitField)
        .onExitCommand(perform: leaveField)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quinary, in: .rect(cornerRadius: CornerRadius.control))
        .accessibilityLabel(field.label)
        .accessibilityValue(hasProblem ? "Has a problem" : "")
        .accessibilityIdentifier("chat.question.field.\(field.name)")
    }

    private func choiceRows(_ options: [ElicitationOption], allowsSeveral: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                let isOn = isChosen(option)
                Button {
                    controller.update { draft in
                        if allowsSeveral {
                            draft.toggle(option, in: field)
                        } else {
                            draft.setValue(.string(option.value), for: field)
                        }
                    }
                } label: {
                    QuestionOptionRow(
                        number: nil, title: option.title, detail: option.description,
                        marker: allowsSeveral ? .check(isOn) : .radio(isOn), isHighlighted: false
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel([option.title, option.description].compactMap(\.self).joined(separator: ", "))
                .accessibilityValue("\(index + 1) of \(options.count)")
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("chat.question.option.\(field.name).\(index + 1)")
            }
        }
        .padding(.horizontal, -QuestionRowMetrics.inset)
    }

    private func isChosen(_ option: ElicitationOption) -> Bool {
        switch draft.value(of: field) {
        case let .string(value)?: value == option.value
        case let .strings(values)?: values.contains(option.value)
        default: false
        }
    }
}

/// A date, or a date and time, picked rather than typed. Empty until the user sets one, so a
/// date nobody chose is never sent.
private struct QuestionDateField: View {
    let field: ElicitationField
    let includesTime: Bool
    let draft: QuestionDraft
    let controller: QuestionController

    var body: some View {
        let date = Self.date(from: draft.text(of: field), includesTime: includesTime)
        HStack(spacing: 8) {
            if let date {
                DatePicker(
                    field.label,
                    selection: Binding(
                        get: { date },
                        set: { picked in
                            controller.update { $0.setValue(.string(Self.text(of: picked, includesTime: includesTime)), for: field) }
                        }
                    ),
                    displayedComponents: includesTime ? [.date, .hourAndMinute] : [.date]
                )
                .datePickerStyle(.compact)
                .labelsHidden()
                if !field.isRequired {
                    Button("Clear", systemImage: "xmark.circle.fill") {
                        controller.update { $0.setValue(nil, for: field) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help("Clear")
                }
            } else {
                Button(includesTime ? "Set Date and Time" : "Set Date") {
                    controller.update { $0.setValue(.string(Self.text(of: .now, includesTime: includesTime)), for: field) }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
            }
        }
        .accessibilityIdentifier("chat.question.field.\(field.name)")
    }

    static func date(from text: String, includesTime: Bool) -> Date? {
        guard !text.isEmpty else { return nil }
        if includesTime {
            return (try? Date.ISO8601FormatStyle().parse(text)) ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
        }
        return try? Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash).parse(text)
    }

    /// `YYYY-MM-DD` for a date, in the user's time zone; ISO 8601 with its offset for a time.
    static func text(of date: Date, includesTime: Bool) -> String {
        if includesTime { return date.formatted(Date.ISO8601FormatStyle(timeZone: .current)) }
        return date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash))
    }
}
