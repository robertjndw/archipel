import AgentKit
import SwiftUI

/// Whether an agent runs Archipel's hooks, going by its latest sessions, for an agent that only runs
/// hooks the user trusted. Until the user has confirmed them, and again after the trust was taken
/// back, the agent's status comes from its fallback sources; `inactiveExplanation` says so.
struct HookTrustStatusRows: View {
    @Environment(AppModel.self) private var model
    let agent: any AgentAdapter
    let inactiveExplanation: String
    let accessibilityIdentifier: String

    private var isActive: Bool { model.hooksAreTrusted(by: agent) }

    var body: some View {
        LabeledContent("Hooks") {
            if isActive {
                Label("Active", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.multicolor)
            } else {
                Label {
                    Text("Not active")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier(accessibilityIdentifier)
        if !isActive {
            Text(inactiveExplanation)
                .foregroundStyle(.secondary)
        }
    }
}
