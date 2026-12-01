import AgentKit
import ArchipelCore
import SwiftUI

/// Turns the orchestrator on, and sets what a new run starts with. Each of these can be changed
/// for one run in its tab, so this pane only sets where runs begin.
struct OrchestratorSettingsView: View {
    @Environment(AppModel.self) private var model

    private static let efforts: [RunEffort] = [.economy, .balanced, .thorough]
    private static let roles: [RunRole] = [.planner, .worker, .reviewer]
    /// The tag of "Default Agent" in a role's picker. No agent has an empty id.
    private static let defaultAgentTag = ""

    var body: some View {
        @Bindable var settings = model.settings
        let agents = model.enabledAgents.filter { $0.acp != nil }
        Form {
            Section {
                Toggle(isOn: $settings.orchestratorEnabled) {
                    Text("Enable Orchestrator")
                    Text("Experimental. A run plans a goal, gives the tasks to agents and reviews their work. Expect bugs.")
                }
                .accessibilityIdentifier("settings.orchestrator.enabled")
            }

            if settings.orchestratorEnabled {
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
                } footer: {
                    Text("A run never pushes, merges or opens a pull request.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Section("Agents") {
                    if agents.isEmpty {
                        Text("A run needs an agent that can chat. Enable one under Agents.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Self.roles, id: \.self) { role in
                            Picker(role.title, selection: agent(for: role)) {
                                Text("Default Agent").tag(Self.defaultAgentTag)
                                Divider()
                                ForEach(agents, id: \.id) { agent in
                                    Label(agent.displayName, symbol: agent.symbolName).tag(agent.id)
                                }
                            }
                            .accessibilityIdentifier("settings.orchestrator.\(role.rawValue).agent")
                        }
                    }
                }

                ForEach(agents, id: \.id) { agent in
                    Section {
                        ForEach(Self.efforts, id: \.self) { effort in
                            LabeledContent(effort.title) {
                                TextField("Model", text: tier(agent.id, effort, \.model), prompt: Text("Agent Default"))
                                    .labelsHidden()
                                    .frame(minWidth: 150)
                                    .accessibilityIdentifier("settings.orchestrator.\(agent.id).\(effort.rawValue).model")
                                TextField("Thinking", text: tier(agent.id, effort, \.thoughtLevel), prompt: Text("Thinking"))
                                    .labelsHidden()
                                    .frame(width: 90)
                                    .accessibilityLabel("Thinking level")
                            }
                            .autocorrectionDisabled()
                        }
                    } header: {
                        Text("\(agent.displayName) Models")
                    } footer: {
                        if agent.id == agents.last?.id {
                            Text("Use a model's name or the agent's id for it. One the agent does not offer falls back to its default. The planner and the reviewer run one level above the run's effort.")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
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

    private func agent(for role: RunRole) -> Binding<String> {
        Binding {
            model.settings.orchestratorRoleAgents[role.rawValue] ?? Self.defaultAgentTag
        } set: { id in
            model.settings.orchestratorRoleAgents[role.rawValue] = id == Self.defaultAgentTag ? nil : id
        }
    }

    /// One field of one tier. An empty field means the agent's own default, stored as nil.
    private func tier(_ agent: String, _ effort: RunEffort, _ field: WritableKeyPath<RunEffortProfile.Tier, String?>) -> Binding<String> {
        Binding {
            model.settings.orchestratorEffortProfile.tiers[agent]?[effort]?[keyPath: field] ?? ""
        } set: { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var tier = model.settings.orchestratorEffortProfile.tiers[agent]?[effort] ?? RunEffortProfile.Tier()
            tier[keyPath: field] = trimmed.isEmpty ? nil : trimmed
            model.settings.orchestratorEffortProfile.tiers[agent, default: [:]][effort] = tier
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
