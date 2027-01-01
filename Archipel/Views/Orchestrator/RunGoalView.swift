import AgentKit
import ArchipelCore
import SwiftUI
import UISupport

/// A new run asking what it is for. It sits where a chat's welcome sits and its field is drawn like
/// the chat's composer, because the goal is the first message of the planner's conversation and
/// that conversation takes over this place once it is sent.
struct RunGoalView: View {
    @Environment(AppModel.self) private var model
    /// Optional, so the previews can go without one.
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(\.openSettings) private var openSettings
    let engine: RunEngine
    let viewState: OrchestratorViewState
    let settings: RunSettings
    let isFocused: Bool
    /// Another agent or run is at work in the same worktree.
    let sharesWorktree: Bool

    @State private var textHeight: CGFloat = 0
    @State private var minimumHeight: CGFloat = 51
    @State private var showsSettings = false
    @FocusState private var fieldFocused: Bool

    /// The field grows with its text up to this, then scrolls.
    private static let maximumFieldHeight: CGFloat = 220

    var body: some View {
        let canStart = model.canStartOrchestrator(on: engine.run.workspaceRoot?.machineID)
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 14) {
                Image(systemName: OrchestratorTab.symbolName)
                    .font(.largeTitle)
                    .imageScale(.large)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("What should this run achieve?")
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.bottom, 24)

            field(canStart: canStart)
                .frame(maxWidth: 560)

            footnote(canStart: canStart)
                .padding(.top, 12)
                .frame(maxWidth: 560)

            if sharesWorktree, canStart {
                sharingNotice
                    .padding(.top, 20)
                    .frame(maxWidth: 560)
            }

            // A little more room below than above, like the chat's welcome: the optical middle is
            // above the real one.
            Spacer(minLength: 0)
            Spacer(minLength: 0)
                .frame(maxHeight: 60)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: isFocused, initial: true) {
            // Not while the user moves past this worktree in the sidebar with the keys, say.
            if isFocused, canStart, window?.nsWindow?.isKeyboardFree() ?? true { fieldFocused = true }
        }
        .onChange(of: viewState.goalFocusRequests) {
            if canStart { fieldFocused = true }
        }
    }

    private func field(canStart: Bool) -> some View {
        let goal = viewState.goalDraft
        let isEmpty = goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            // The editor is as tall as its text, measured by a hidden copy laid out at the same
            // width: three lines to start with, growing a line at a time, then scrolling.
            TextEditor(text: Bindable(viewState).goalDraft)
                .font(.body)
                .scrollContentBackground(.hidden)
                // Left alone, the editor draws a scroll bar even over three empty lines. Only a
                // goal that has outgrown the field has anything to scroll.
                .scrollIndicators(textHeight > Self.maximumFieldHeight ? .automatic : .never)
                .focused($fieldFocused)
                // The editor's text starts a few points in; this lines it up with the placeholder
                // and with the copy it is measured by.
                .padding(.horizontal, -5)
                .onKeyPress(.return, phases: .down) { press in
                    // Shift-Return and Option-Return are new lines, as in the chat.
                    guard press.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                    submit()
                    return .handled
                }
                .accessibilityLabel("Goal")
                .accessibilityIdentifier("orchestrator.goal")
                .frame(height: min(max(textHeight, minimumHeight), Self.maximumFieldHeight))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(goal.isEmpty ? " " : goal + " ")
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
                        Text(verbatim: "1\n2\n3")
                            .fixedSize()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { minimumHeight = $0 }
                    }
                    .font(.body)
                    .hidden()
                    .accessibilityHidden(true)
                }
                .overlay(alignment: .topLeading) {
                    if goal.isEmpty {
                        Text("Describe the outcome, the constraints, and how you'll know it's done")
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(isEmpty || !canStart ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.legibleOnTint))
                    .frame(width: 28, height: 28)
                    .background {
                        Circle()
                            .fill(isEmpty || !canStart ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.tint))
                            // On the fill only, as the chat's button.
                            .motion(Motion.hover, value: isEmpty || !canStart)
                    }
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .disabled(isEmpty || !canStart)
            .help("Start Planning")
            .accessibilityLabel("Start Planning")
            .accessibilityIdentifier("orchestrator.start")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: Chrome.panelRadius))
        .disabled(!canStart)
    }

    private var sharingNotice: some View {
        VStack(spacing: 6) {
            Label {
                Text("Another agent is working in this worktree. Both may change the same files.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.orange)
            }
            .foregroundStyle(.secondary)
            Button("New Worktree…") {
                guard let window, window.readyForSheet(), let worktree = model.workspace.worktree(containingRun: engine.run.id) else { return }
                window.addWorktreeProjectID = model.workspace.project(containingWorktree: worktree.id)?.id
            }
            .buttonStyle(.link)
        }
        .font(.callout)
        .accessibilityIdentifier("orchestrator.sharesWorktree")
    }

    @ViewBuilder
    private func footnote(canStart: Bool) -> some View {
        if canStart {
            HStack(spacing: 6) {
                if let planner = settings.roles[.planner]?.agent.adapter {
                    Label(planner.displayName, symbol: planner.symbolName)
                    Text(verbatim: "·")
                        .accessibilityHidden(true)
                }
                Text("\(settings.effort.title) effort")
                Button("Settings…") { showsSettings = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                        RunSettingsPopover(engine: engine, settings: settings, canChangeCheckpoints: true)
                    }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 6) {
                Text(OrchestratorTab.unavailableHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Agent Settings…") {
                    SettingsView.select(.agents)
                    openSettings()
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
    }

    private func submit() {
        let text = viewState.goalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, model.canStartOrchestrator(on: engine.run.workspaceRoot?.machineID) else { return }
        // The field stays for a moment while it fades out, and the planner's composer only takes the
        // keyboard when nobody has it.
        fieldFocused = false
        engine.submitGoal(text)
        model.unsentTextTaken(of: engine.run.id)
    }
}

#if DEBUG
#Preview("Goal") {
    RunGoalView(engine: OrchestratorStore.Entry.preview(.preview(.noGoal)).engine, viewState: OrchestratorViewState(), settings: OrchestratorPreviews.settings, isFocused: true, sharesWorktree: false)
        .environment(AppModel.preview())
        .frame(width: 760, height: 520)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Goal, Shared Worktree") {
    RunGoalView(engine: OrchestratorStore.Entry.preview(.preview(.noGoal)).engine, viewState: OrchestratorViewState(), settings: OrchestratorPreviews.settings, isFocused: true, sharesWorktree: true)
        .environment(AppModel.preview())
        .frame(width: 760, height: 520)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Goal, Dark") {
    RunGoalView(engine: OrchestratorStore.Entry.preview(.preview(.noGoal)).engine, viewState: OrchestratorViewState(), settings: OrchestratorPreviews.settings, isFocused: false, sharesWorktree: false)
        .environment(AppModel.preview())
        .frame(width: 760, height: 520)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}
#endif
