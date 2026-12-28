import AgentKit
import ArchipelCore
import ChatUI
import SwiftUI
import UISupport

/// What a new orchestrator run starts with, shown from the orchestrator's card in Features. Each of
/// these can be changed for one run in its tab, so this only sets where runs begin.
struct OrchestratorSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let efforts: [RunEffort] = [.economy, .balanced, .thorough]
    private static let roles: [RunRole] = [.planner, .worker, .reviewer]
    /// The tag of "Default Agent" in a role's picker. No agent has an empty id.
    private static let defaultAgentTag = ""
    /// Fixed, with each control at its trailing edge, so the two columns line up down the rows
    /// whatever is chosen in each.
    private static let modelWidth: CGFloat = 170
    private static let thinkingWidth: CGFloat = 96

    var body: some View {
        @Bindable var settings = model.settings
        let agents = model.enabledAgents.filter { $0.acp != nil }
        Form {
            Section {
                Picker(selection: $settings.orchestratorEffort) {
                    ForEach(Self.efforts, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text("Effort")
                    Text("Which models a run uses. Higher effort plans and reviews with stronger models and reviews each milestone more often.")
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.orchestrator.effort")

                Picker(selection: autonomy) {
                    ForEach(RunAutonomy.Choice.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text("Autonomy")
                    Text(autonomy.wrappedValue.subtitle)
                }
                .accessibilityIdentifier("settings.orchestrator.autonomy")

                Picker(selection: $settings.orchestratorCheckpointMode) {
                    Text("Snapshots").tag(CheckpointMode.snapshots)
                    Text("Commits").tag(CheckpointMode.commits)
                } label: {
                    Text("Checkpoints")
                    Text(settings.orchestratorCheckpointMode == .commits
                        ? "Each finished task is committed on the run's branch."
                        : "Your branch stays untouched. You review and commit when the run is done.")
                }
                .accessibilityIdentifier("settings.orchestrator.checkpoints")

                Toggle(isOn: $settings.orchestratorUsesMCPServers) {
                    Text("Use MCP servers")
                    Text(model.settings.remoteMachinesEnabled
                        ? "Agents in a run get the servers from MCP Servers settings, except in projects on another machine."
                        : "Agents in a run get the servers from MCP Servers settings.")
                }
                .accessibilityIdentifier("settings.orchestrator.mcpServers")
            } footer: {
                Text("A run never pushes, merges or opens a pull request.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Two sections and not one with a footer that is sometimes empty: an empty footer
            // makes the form draw the section's last row outside its card.
            if agents.isEmpty {
                Section("Agents") {
                    Text("A run needs an agent that can chat. Enable one under Agents.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(Self.roles, id: \.self) { role in
                        Picker(role.title, selection: agent(for: role)) {
                            Text("Default Agent").tag(Self.defaultAgentTag)
                            Divider()
                            ForEach(agents, id: \.id) { agent in
                                Label(agent.displayName, symbol: agent.symbolName).tag(agent.id)
                            }
                            missingChoice(agent(for: role).wrappedValue, among: agents)
                        }
                        .accessibilityIdentifier("settings.orchestrator.\(role.rawValue).agent")
                    }
                } header: {
                    Text("Agents")
                } footer: {
                    Text("The planner and the reviewer run one level above the run's effort.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            ForEach(agents, id: \.id) { agent in
                let catalog = model.modelCatalogs.catalogs[agent.id]
                Section {
                    ForEach(Self.efforts, id: \.self) { effort in
                        LabeledContent(effort.title) {
                            HStack(spacing: 8) {
                                modelControl(agent, effort, catalog: catalog)
                                thinkingControl(agent.id, effort, catalog: catalog)
                            }
                        }
                    }
                } header: {
                    let isAsking = model.modelCatalogs.loading.contains(agent.id)
                    HStack(spacing: 6) {
                        Text("\(agent.displayName) Models")
                        // Faded and not removed, so the header keeps its height when the answer is in.
                        OrbitIndicator()
                            .controlSize(.small)
                            .opacity(isAsking ? 1 : 0)
                            .animation(reduceMotion ? nil : Motion.disclosure, value: isAsking)
                            .accessibilityLabel("Asking \(agent.displayName) for its models")
                            .accessibilityHidden(!isAsking)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { model.loadModelCatalogs() }
    }

    private var autonomy: Binding<RunAutonomy.Choice> {
        Binding {
            RunAutonomy.Choice(RunSettings(
                autonomy: model.settings.orchestratorAutonomy,
                requiresPlanApproval: model.settings.orchestratorRequiresPlanApproval
            ))
        } set: { choice in
            var settings = RunSettings()
            choice.apply(to: &settings)
            model.settings.orchestratorAutonomy = settings.autonomy
            model.settings.orchestratorRequiresPlanApproval = settings.requiresPlanApproval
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

    private func agent(for role: RunRole) -> Binding<String> {
        Binding {
            model.settings.orchestratorRoleAgents[role.rawValue] ?? Self.defaultAgentTag
        } set: { id in
            model.settings.orchestratorRoleAgents[role.rawValue] = id == Self.defaultAgentTag ? nil : id
        }
    }

    private func modelControl(_ adapter: any AgentAdapter, _ effort: RunEffort, catalog: AgentModelCatalog?) -> some View {
        AgentModelControl(agent: adapter, catalog: catalog, title: String(localized: "\(effort.title) Model"), width: Self.modelWidth,
                          selection: tier(adapter.id, effort, \.model))
            .accessibilityIdentifier("settings.orchestrator.\(adapter.id).\(effort.rawValue).model")
    }

    @ViewBuilder
    private func thinkingControl(_ agent: String, _ effort: RunEffort, catalog: AgentModelCatalog?) -> some View {
        if let catalog {
            // An agent without thinking levels gets no control for them: nothing chosen here would apply.
            if !catalog.thoughtLevels.isEmpty {
                CatalogPicker(
                    title: String(localized: "\(effort.title) Thinking"), defaultTitle: String(localized: "Default"), shown: catalog.thoughtLevels,
                    selection: tier(agent, effort, \.thoughtLevel), resolve: catalog.thoughtLevel(matching:)
                )
                .labelsHidden()
                .fixedSize()
                .frame(width: Self.thinkingWidth, alignment: .trailing)
                .accessibilityIdentifier("settings.orchestrator.\(agent).\(effort.rawValue).thinking")
            }
        } else {
            TextField("Thinking", text: text(tier(agent, effort, \.thoughtLevel)), prompt: Text("Thinking"))
                .labelsHidden()
                .autocorrectionDisabled()
                .frame(width: Self.thinkingWidth)
                .accessibilityLabel("Thinking level")
        }
    }

    /// One field of one tier. Nil means the agent's own default.
    private func tier(_ agent: String, _ effort: RunEffort, _ field: WritableKeyPath<RunEffortProfile.Tier, String?>) -> Binding<String?> {
        Binding {
            model.settings.orchestratorEffortProfile.tiers[agent]?[effort]?[keyPath: field]
        } set: { value in
            var tier = model.settings.orchestratorEffortProfile.tiers[agent]?[effort] ?? RunEffortProfile.Tier()
            tier[keyPath: field] = value
            model.settings.orchestratorEffortProfile.tiers[agent, default: [:]][effort] = tier
        }
    }

    /// For a text field: an empty field is no choice.
    private func text(_ value: Binding<String?>) -> Binding<String> {
        Binding {
            value.wrappedValue ?? ""
        } set: { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            value.wrappedValue = trimmed.isEmpty ? nil : trimmed
        }
    }
}

#if DEBUG
#Preview("Orchestrator") {
    OrchestratorSettingsView()
        .environment(AppModel.preview())
        .frame(width: 540)
}

#Preview("Orchestrator, dark") {
    OrchestratorSettingsView()
        .environment(AppModel.preview())
        .frame(width: 540)
        .preferredColorScheme(.dark)
}
#endif
