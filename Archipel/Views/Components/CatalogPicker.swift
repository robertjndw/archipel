import ACPKit
import ChatUI
import SwiftUI

/// A pop-up over what an agent offers for one setting, led by an entry that leaves the choice
/// open. What is stored is text: the agent's id once picked here, but also a name from the
/// built-in defaults or one typed before the agent had been asked, so the selection is whatever
/// that text means to the agent.
///
/// A long list shows a few choices and keeps the rest under "Other Models", as the chat's model
/// menu does.
struct CatalogPicker: View {
    let title: String
    /// What leaving the choice open is called, such as "Agent Default".
    let defaultTitle: String
    let shown: [ConfigOptionValue]
    var others: [AgentModelCatalog.Group] = []
    @Binding var selection: String?
    let resolve: (String) -> ConfigOptionValue?

    /// The tag of the open choice. No agent has an empty id for anything.
    private static let open = ""
    /// From here on, the providers behind "Other Models" each get a submenu: one list of them
    /// all would run off the screen.
    private static let submenuThreshold = 16

    private var tag: Binding<String> {
        Binding {
            selection.map { resolve($0)?.value ?? $0 } ?? Self.open
        } set: { value in
            selection = value == Self.open ? nil : value
        }
    }

    /// Stored text the agent has nothing for. It stays listed, since dropping it would show the
    /// open choice as selected while the stored one still applies.
    private var unavailable: String? {
        selection.flatMap { resolve($0) == nil ? $0 : nil }
    }

    var body: some View {
        if others.isEmpty {
            Picker(title, selection: tag) { leadingChoices }
        } else {
            // A pop-up cannot hold a submenu, so this is a menu of pickers that share the selection.
            Menu {
                Picker(title, selection: tag) { leadingChoices }
                    .pickerStyle(.inline)
                    .labelsHidden()
                Menu("Other Models") { otherChoices }
            } label: {
                Text(selection.map { resolve($0)?.name ?? $0 } ?? defaultTitle)
            }
            .accessibilityLabel(title)
        }
    }

    @ViewBuilder private var leadingChoices: some View {
        Text(defaultTitle).tag(Self.open)
        if let unavailable {
            Text("\(unavailable) (Unavailable)").tag(unavailable)
        }
        Divider()
        choices(shown)
    }

    @ViewBuilder private var otherChoices: some View {
        let usesSubmenus = others.count > 1 && others.reduce(0) { $0 + $1.choices.count } >= Self.submenuThreshold
        ForEach(Array(others.enumerated()), id: \.offset) { _, group in
            let picker = Picker(group.name ?? String(localized: "Other"), selection: tag) { choices(group.choices) }
                .pickerStyle(.inline)
            if usesSubmenus {
                Menu(group.name ?? String(localized: "Other")) { picker.labelsHidden() }
            } else if group.name != nil, others.count > 1 {
                picker
            } else {
                picker.labelsHidden()
            }
        }
    }

    private func choices(_ choices: [ConfigOptionValue]) -> some View {
        ForEach(choices, id: \.value) { choice in
            Text(verbatim: choice.name).tag(choice.value)
        }
    }
}
