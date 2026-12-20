import SwiftUI

/// What Fix Failing Checks adds to its prompt, shown from the feature's card in Features.
struct FixChecksSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                ScriptEditor(text: $settings.fixChecksInstructions, label: "Instructions")
                    .accessibilityIdentifier("settings.fixChecks.instructions")
            } header: {
                Text("Instructions")
            } footer: {
                Text("Added to the end of the prompt, after the failing logs and review comments. Say how to run the tests, what to leave alone or when to push. Leave it empty to add nothing.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

#if DEBUG
#Preview("Fix Failing Checks options") {
    let model = AppModel.preview()
    model.settings.fixChecksInstructions = "Run `swift test` before you push, and don't touch the UI tests."
    return FixChecksSettingsView()
        .environment(model)
        .frame(width: 560, height: 360)
}
#endif
