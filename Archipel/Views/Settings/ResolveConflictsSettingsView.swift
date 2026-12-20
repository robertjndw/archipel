import GitKit
import SwiftUI

/// How Resolve Conflicts brings the branch up to date and what it adds to its prompt, shown from
/// the feature's card in Features.
struct ResolveConflictsSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Picker("Update the Branch By", selection: $settings.resolveConflictsStrategy) {
                    ForEach(ConflictPrompt.Strategy.allCases, id: \.self) { strategy in
                        Text(strategy.title).tag(strategy)
                    }
                }
                .accessibilityIdentifier("settings.resolveConflicts.strategy")
            } footer: {
                Text("Merging adds one merge commit, like Update Branch on GitHub. Rebasing replays your commits onto the base branch and needs a forced push.")
                    .foregroundStyle(.secondary)
            }

            Section {
                ScriptEditor(text: $settings.resolveConflictsInstructions, label: "Instructions")
                    .accessibilityIdentifier("settings.resolveConflicts.instructions")
            } header: {
                Text("Instructions")
            } footer: {
                Text("Added to the end of the prompt, after the conflicting files. Say how to run the tests, which side wins in generated files or when to push. Leave it empty to add nothing.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
#Preview("Resolve Conflicts options") {
    let model = AppModel.preview()
    model.settings.resolveConflictsInstructions = "Run `swift test` before you push. In generated files, keep the base branch's version."
    return ResolveConflictsSettingsView()
        .environment(model)
        .frame(width: 560, height: 420)
}
#endif
