import AgentKit
import ChatUI
import SwiftUI

/// The models an agent offers, or a field to type one into while it has not said what it offers:
/// it is not signed in, or its chat was never installed. Its label is hidden, so put it in a row
/// that names it.
struct AgentModelControl: View {
    let agent: any AgentAdapter
    let catalog: AgentModelCatalog?
    let title: String
    /// Fixed, with the pop-up at its trailing edge, so controls in a column line up whatever is chosen.
    let width: CGFloat
    /// Nil is the agent's own default.
    @Binding var selection: String?

    var body: some View {
        if let catalog {
            let current = selection.flatMap(catalog.model(matching:))?.value
            let shortlist = catalog.modelShortlist(current: current, agentName: agent.displayName)
            CatalogPicker(
                title: title, defaultTitle: String(localized: "Agent Default"), shown: shortlist.shown, others: shortlist.others,
                selection: $selection, resolve: catalog.model(matching:)
            )
            .labelsHidden()
            .fixedSize()
            .frame(width: width, alignment: .trailing)
        } else {
            TextField(title, text: text, prompt: Text("Agent Default"))
                .labelsHidden()
                .autocorrectionDisabled()
                .frame(width: width)
        }
    }

    /// An empty field is no choice.
    private var text: Binding<String> {
        Binding {
            selection ?? ""
        } set: { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            selection = trimmed.isEmpty ? nil : trimmed
        }
    }
}

#if DEBUG
#Preview("Agent model control") {
    @Previewable @State var selection: String?
    let agent = ClaudeAdapter()
    Form {
        LabeledContent("From the catalog") {
            AgentModelControl(agent: agent, catalog: AgentModelCatalog.previews[agent.id], title: "Model",
                              width: 170, selection: $selection)
        }
        LabeledContent("Not asked yet") {
            AgentModelControl(agent: agent, catalog: nil, title: "Model", width: 170, selection: $selection)
        }
    }
    .formStyle(.grouped)
    .frame(width: 420)
}
#endif
