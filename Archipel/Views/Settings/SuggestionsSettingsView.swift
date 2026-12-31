import AgentKit
import ChatUI
import SuggestionKit
import SwiftUI
import UISupport

/// Who writes Smart Suggestions and where they appear, shown from the feature's card in Features.
struct SuggestionsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var unavailableReason: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The tag of "Default Agent" in the agent picker. No agent has an empty id.
    private static let defaultAgentTag = ""
    private static let modelWidth: CGFloat = 170

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Picker(selection: $settings.suggestionsProvider) {
                    ForEach(AppSettings.SuggestionProvider.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text("Written By")
                    Text(providerCaption)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.suggestions.provider")

                if let unavailableReason {
                    FeatureUnavailableNote(reason: unavailableReason)
                }

                if settings.suggestionsProvider == .agentModel {
                    agentModelRows
                }
            }

            Section("Suggest") {
                ForEach(AppSettings.SuggestionKind.allCases) { kind in
                    let isSupported = kind.isSupported(by: settings.suggestionsProvider)
                    Toggle(isOn: $settings[dynamicMember: kind.isOn]) {
                        Text(title(of: kind))
                        Text(isSupported ? description(of: kind) : String(localized: "Needs Apple Intelligence. A banner can't wait for an agent to start."))
                    }
                    .disabled(!isSupported)
                    .accessibilityIdentifier("settings.suggestions.\(kind.rawValue)")
                }
            }
        }
        .formStyle(.grouped)
        .animation(reduceMotion ? nil : Motion.disclosure, value: settings.suggestionsProvider)
        .animation(reduceMotion ? nil : Motion.disclosure, value: unavailableReason)
        .task { model.loadModelCatalogs() }
        .task(id: settings.suggestionsAvailabilityKey) {
            unavailableReason = await model.suggestionsUnavailableReason()
        }
    }

    private var providerCaption: String {
        switch model.settings.suggestionsProvider {
        case .appleIntelligence:
            String(localized: "Runs on this Mac. Nothing you work on leaves it.")
        case .agentModel:
            String(localized: "Uses the agent's own sign-in and takes a few seconds. What is listed below goes to the agent's provider. The contents of files like .env are left out, and so are private keys and access tokens with a known format.")
        }
    }

    @ViewBuilder private var agentModelRows: some View {
        let agents = model.enabledAgents.filter { $0.acp != nil }
        if agents.isEmpty {
            Text("An agent model needs an agent that can chat. Enable one under Agents.")
                .foregroundStyle(.secondary)
        } else {
            Picker("Agent", selection: agentID) {
                Text("Default Agent").tag(Self.defaultAgentTag)
                Divider()
                ForEach(agents, id: \.id) { agent in
                    Label(agent.displayName, symbol: agent.symbolName).tag(agent.id)
                }
                missingChoice(agentID.wrappedValue, among: agents)
            }
            .accessibilityIdentifier("settings.suggestions.agent")

            let agent = model.suggestionAgent ?? agents[0]
            LabeledContent("Model") {
                AgentModelControl(
                    agent: agent, catalog: model.modelCatalogs.catalogs[agent.id], title: String(localized: "Model"),
                    width: Self.modelWidth, selection: Bindable(model.settings).suggestionsModel
                )
                .accessibilityIdentifier("settings.suggestions.model")
            }
        }
    }

    /// A stored agent that is no longer offered still has to show up, or the pop-up looks empty.
    @ViewBuilder
    private func missingChoice(_ id: String, among agents: [any AgentAdapter]) -> some View {
        if id != Self.defaultAgentTag, !agents.contains(where: { $0.id == id }) {
            let adapter = model.agentRegistry.adapter(id: id)
            let reason = adapter == nil ? String(localized: "Not Installed") : model.settings.isEnabled(id) ? String(localized: "Unavailable") : String(localized: "Off")
            Text("\(adapter?.displayName ?? id) (\(reason))").tag(id)
        }
    }

    private var agentID: Binding<String> {
        Binding {
            model.settings.suggestionsAgentID ?? Self.defaultAgentTag
        } set: { id in
            let new = id == Self.defaultAgentTag ? nil : id
            guard new != model.settings.suggestionsAgentID else { return }
            model.settings.suggestionsAgentID = new
            // A model is named the way its own agent names it, so it means nothing to another one.
            model.settings.suggestionsModel = nil
        }
    }

    private func title(of kind: AppSettings.SuggestionKind) -> String {
        switch kind {
        case .branchNames: String(localized: "Branch names")
        case .commitMessages: String(localized: "Commit messages")
        case .sessionTitles: String(localized: "Session titles")
        case .notificationText: String(localized: "Notification text")
        }
    }

    private func description(of kind: AppSettings.SuggestionKind) -> String {
        guard model.settings.suggestionsProvider == .agentModel, let sent = whatIsSent(for: kind) else { return purpose(of: kind) }
        return purpose(of: kind) + " " + sent
    }

    /// Nil for a kind an agent model never writes.
    private func whatIsSent(for kind: AppSettings.SuggestionKind) -> String? {
        switch kind {
        case .branchNames: String(localized: "Sends the diff, file names, commit subjects and session titles when you press Suggest a Name.")
        case .commitMessages: String(localized: "Sends the diff, file names, branch and recent commit subjects.")
        case .sessionTitles: String(localized: "Sends that prompt.")
        case .notificationText: nil
        }
    }

    private func purpose(of kind: AppSettings.SuggestionKind) -> String {
        switch kind {
        case .branchNames: String(localized: "Offers a name for a branch that still has its generated one when you publish or rename it.")
        case .commitMessages: String(localized: "Writes a message for your changes when you ask for one in the commit field.")
        case .sessionTitles: String(localized: "Titles a session from its first prompt when its agent doesn't name it, as with Codex.")
        case .notificationText: String(localized: "Sums up what an agent did in one plain sentence instead of its raw last message.")
        }
    }
}

#if DEBUG
#Preview("Smart Suggestions, Apple Intelligence") {
    let model = AppModel.preview()
    model.settings.suggestionsEnabled = true
    return SuggestionsSettingsView()
        .environment(model)
        .frame(width: 560, height: 480)
}

#Preview("Smart Suggestions, agent model, dark") {
    let model = AppModel.preview()
    model.settings.suggestionsEnabled = true
    model.settings.suggestionsProvider = .agentModel
    model.makeSuggestionGenerator = { _ in
        FakeGenerator(reply: "", availability: .unavailable(reason: "Sign in to Claude Code to use this model."))
    }
    return SuggestionsSettingsView()
        .environment(model)
        .frame(width: 560, height: 480)
        .preferredColorScheme(.dark)
}
#endif
