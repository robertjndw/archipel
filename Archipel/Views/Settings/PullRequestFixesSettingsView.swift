import GitKit
import SwiftUI

/// What Pull Request Fixes adds to its prompts and how it brings a conflicting branch up to date,
/// shown from the feature's card in Features. Each problem has its own prompt, so each gets a section.
struct PullRequestFixesSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                instructions($settings.fixChecksInstructions, identifier: "settings.fixChecks.instructions")
            } header: {
                Text("Failing Checks")
            } footer: {
                Text("Instructions are added to the end of the prompt, after the failing logs and review comments. Say how to run the tests, what to leave alone or when to push.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Update the Branch By", selection: $settings.resolveConflictsStrategy) {
                    ForEach(ConflictPrompt.Strategy.allCases, id: \.self) { strategy in
                        Text(strategy.title).tag(strategy)
                    }
                }
                .accessibilityIdentifier("settings.resolveConflicts.strategy")
                instructions($settings.resolveConflictsInstructions, identifier: "settings.resolveConflicts.instructions")
            } header: {
                Text("Conflicts")
            } footer: {
                Text("Merging adds one merge commit, like Update Branch on GitHub. Rebasing replays your commits onto the base branch and needs a forced push. Instructions are added to the end of the prompt, after the conflicting files.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// The editor has no label of its own, and below the picker it would not say what it is for.
    private func instructions(_ text: Binding<String>, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Instructions")
            ScriptEditor(text: text, label: "Instructions")
                .accessibilityIdentifier(identifier)
        }
    }
}

private extension ConflictPrompt.Strategy {
    var title: String {
        switch self {
        case .merge: String(localized: "Merging")
        case .rebase: String(localized: "Rebasing")
        }
    }
}

#if DEBUG
#Preview("Pull Request Fixes options") {
    let model = AppModel.preview()
    model.settings.fixChecksInstructions = "Run `swift test` before you push, and don't touch the UI tests."
    model.settings.resolveConflictsInstructions = "In generated files, keep the base branch's version."
    return PullRequestFixesSettingsView()
        .environment(model)
        .frame(width: 560, height: 480)
}
#endif
