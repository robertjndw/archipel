import ArchipelCore
import SwiftUI

/// Asks what the planner should change in the rest of the plan. The words go to it as they are.
struct RequestChangesSheet: View {
    /// A failed or blocked task is reason enough to ask, without a word from the user.
    let isOptional: Bool
    let send: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var fieldFocused: Bool

    static func isOptional(for hold: RunHold?) -> Bool {
        switch hold {
        case .checkFailed, .blocker: true
        default: false
        }
    }

    var body: some View {
        Form {
            Section {
                TextField("Changes", text: $text, prompt: Text("What should be different, and why"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(4...12)
                    .focused($fieldFocused)
                    .onAppear { fieldFocused = true }
                    .accessibilityLabel("Changes")
                    .accessibilityIdentifier("orchestrator.changes.text")
            } footer: {
                Text(isOptional
                    ? "The planner revises the tasks that aren't done. It sees what the task reported, so you can leave this empty."
                    : "The planner revises the tasks that aren't done. What is done changes through new tasks.")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .sheetTitle("Request Changes")
        .frame(width: SheetLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .untinted()
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Send to Planner") {
                    send(text)
                    dismiss()
                }
                .disabled(!isOptional && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("orchestrator.changes.send")
            }
        }
        .sheetButtons()
    }
}

#if DEBUG
#Preview("Request Changes") { RequestChangesSheet(isOptional: false) { _ in } }
#Preview("Request Changes, Failed Task") { RequestChangesSheet(isOptional: true) { _ in } }
#endif
