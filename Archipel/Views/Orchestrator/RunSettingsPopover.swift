import AgentKit
import ArchipelCore
import SwiftUI

/// How the run works: how much effort it spends, which agent plays each part, and how its work is
/// recorded in git.
///
/// It edits a copy taken when it opens and hands each change to the run. Bound to the run itself,
/// every change would come back as a new run and rebuild the controls under the pointer.
struct RunSettingsPopover: View {
    @Environment(AppModel.self) private var model
    let engine: RunEngine
    /// A run that has started tasks keeps the way it records them.
    let canChangeCheckpoints: Bool

    @State private var settings: RunSettings

    init(engine: RunEngine, settings: RunSettings, canChangeCheckpoints: Bool) {
        self.engine = engine
        self.canChangeCheckpoints = canChangeCheckpoints
        _settings = State(initialValue: settings)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            EffortSlider(effort: $settings.effort)

            Divider()

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach([RunRole.planner, .worker, .reviewer], id: \.self) { role in
                    GridRow {
                        Text(role.title)
                            .gridColumnAlignment(.trailing)
                        agentPicker(for: role)
                        TextField("Model", text: modelBinding(for: role), prompt: Text("Decided by effort"))
                            .frame(width: 130)
                            .accessibilityLabel("\(role.title) Model")
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Checkpoints")
                Picker("Checkpoints", selection: $settings.checkpointMode) {
                    choice("Snapshots", caption: "Your branch stays untouched; you commit at the end.")
                        .tag(CheckpointMode.snapshots)
                    choice("Commits", caption: "Each finished task is committed on this branch.")
                        .tag(CheckpointMode.commits)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(!canChangeCheckpoints)
            }
            .help(canChangeCheckpoints ? "" : "A run keeps the way it records its tasks once the first one has started.")

            Text("Applies from the next task.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 400)
        // Effort also sets how many review rounds a milestone gets, as it does for a new run.
        .onChange(of: settings.effort) { _, effort in
            settings.limits.reviewRounds = RunLimits.defaults(for: effort).reviewRounds
        }
        .onChange(of: settings) { _, settings in engine.updateSettings(settings) }
        .accessibilityIdentifier("orchestrator.settings.popover")
    }

    private func choice(_ title: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(caption)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 4)
    }

    private func agentPicker(for role: RunRole) -> some View {
        let agents = model.orchestratorAgents
        let current = settings.roles[role]?.agent
        return Picker("\(role.title) Agent", selection: Binding(
            get: { current?.rawValue ?? "" },
            set: { id in
                var assignment = settings.roles[role] ?? RoleAssignment(agent: AgentKind(rawValue: id))
                assignment.agent = AgentKind(rawValue: id)
                settings.roles[role] = assignment
            }
        )) {
            ForEach(agents, id: \.id) { agent in
                Label(agent.displayName, symbol: agent.symbolName)
                    .tag(agent.id)
            }
            // An agent turned off since the run began stays named rather than shown as blank.
            if let current, !agents.contains(where: { $0.id == current.rawValue }) {
                Text(current.adapter.displayName).tag(current.rawValue)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    private func modelBinding(for role: RunRole) -> Binding<String> {
        Binding(
            get: { settings.roles[role]?.model ?? "" },
            set: { text in
                guard var assignment = settings.roles[role] else { return }
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                assignment.model = trimmed.isEmpty ? nil : text
                settings.roles[role] = assignment
            }
        )
    }
}

/// Effort as three stops, laid out like the chat's thinking slider: the name and the chosen stop
/// above, the track with its ticks below.
private struct EffortSlider: View {
    @Binding var effort: RunEffort

    private static let stops: [RunEffort] = [.economy, .balanced, .thorough]

    var body: some View {
        let index = Self.stops.firstIndex(of: effort) ?? 1
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Effort")
                Spacer(minLength: 12)
                Text(effort.title)
                    .foregroundStyle(.secondary)
            }
            .help("Higher effort picks stronger models and more review rounds. The planner and reviewer run one step above the workers.")
            Slider(
                value: Binding(
                    get: { Double(index) },
                    set: { effort = Self.stops[min(max(Int($0.rounded()), 0), Self.stops.count - 1)] }
                ),
                in: 0...Double(Self.stops.count - 1),
                step: 1,
                label: { Text("Effort") },
                tick: { SliderTick($0) }
            )
            .labelsHidden()
            .sensoryFeedback(.levelChange, trigger: index)
            .accessibilityValue(effort.title)
            .accessibilityIdentifier("orchestrator.settings.effort")
        }
    }
}

#if DEBUG
#Preview("Settings") {
    RunSettingsPopover(engine: OrchestratorStore.Entry.preview(.preview(.planning)).engine, settings: OrchestratorPreviews.settings, canChangeCheckpoints: true)
        .environment(AppModel.preview())
}

#Preview("Settings, Dark, Started") {
    RunSettingsPopover(engine: OrchestratorStore.Entry.preview(.preview(.running)).engine, settings: OrchestratorPreviews.settings, canChangeCheckpoints: false)
        .environment(AppModel.preview())
        .preferredColorScheme(.dark)
}
#endif
