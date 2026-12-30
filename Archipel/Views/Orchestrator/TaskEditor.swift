import ArchipelCore
import SwiftUI
import UISupport

/// A task of the proposed plan, open for changes before the run starts.
///
/// Typing edits a copy here, and the copy goes to the run a moment after the typing stops: every
/// change the run takes is saved to disk, which is too much for every keystroke.
struct TaskEditor: View {
    let engine: RunEngine
    let task: PlanTask

    @State private var title: String
    @State private var kind: TaskKind
    @State private var instructions: String
    @State private var checks: [CheckDraft]
    /// The task as this editor last sent it or took it in. A task that arrives different from
    /// this was changed elsewhere, by a new proposal or a revert, and replaces the copy.
    @State private var lastSynced: PlanTask
    @FocusState private var focus: Field?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field: Hashable {
        case title, instructions, check(UUID)
    }

    struct CheckDraft: Identifiable, Equatable {
        let id = UUID()
        var text: String
    }

    private struct Draft: Equatable {
        var title: String
        var kind: TaskKind
        var instructions: String
        var checks: [CheckDraft]
    }

    init(engine: RunEngine, task: PlanTask) {
        self.engine = engine
        self.task = task
        _title = State(initialValue: task.title)
        _kind = State(initialValue: task.kind)
        _instructions = State(initialValue: task.instructions)
        _checks = State(initialValue: task.acceptanceChecks.map { CheckDraft(text: $0) })
        _lastSynced = State(initialValue: task)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Title", text: $title, prompt: Text("Task Name"))
                        .textFieldStyle(.plain)
                        .font(.title3.weight(.semibold))
                        .focused($focus, equals: .title)
                        .onSubmit { commit() }
                        .accessibilityIdentifier("orchestrator.task.title")
                    RunSegmentedSwitch(
                        segments: [.init(title: String(localized: "Edits Code"), value: TaskKind.write), .init(title: String(localized: "Read-Only"), value: TaskKind.readOnly)],
                        selection: $kind,
                        label: String(localized: "Kind")
                    )
                    .help("A read-only task may look but not change files, and can run next to other read-only tasks.")
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    RunSectionTitle(String(localized: "Instructions"))
                    TextEditor(text: $instructions)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .scrollDisabled(true)
                        .frame(minHeight: 120)
                        .focused($focus, equals: .instructions)
                        .accessibilityLabel("Instructions")
                        // The editor's text starts a few points in; the titles above line up with it.
                        .padding(.horizontal, -5)
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    RunSectionTitle(String(localized: "Acceptance Checks"))
                    ForEach($checks) { $check in
                        checkRow($check)
                            .transition(reduceMotion ? .fadeIn : .disclosure)
                    }
                    Button("Add Check", systemImage: "plus") { addCheck() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("orchestrator.task.addCheck")
                    if checks.allSatisfy({ $0.text.trimmingCharacters(in: .whitespaces).isEmpty }) {
                        Text("Each task needs at least one check the worker can run or verify.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .animation(reduceMotion ? nil : Motion.disclosure, value: checks.map(\.id))
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        // The copy goes to the run once the typing pauses, and at once for the switches.
        .task(id: Draft(title: title, kind: kind, instructions: instructions, checks: checks)) {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            commit()
        }
        .onChange(of: kind) { commit() }
        .onChange(of: focus) { commit() }
        .onChange(of: task) { _, task in
            guard task != lastSynced else { return }
            take(task)
        }
        .onDisappear { commit() }
    }

    private func checkRow(_ check: Binding<CheckDraft>) -> some View {
        let id = check.wrappedValue.id
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark.circle")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            TextField("Check", text: check.text, prompt: Text("What must be true when the task is done"), axis: .vertical)
                .textFieldStyle(.plain)
                .focused($focus, equals: .check(id))
                .onSubmit { addCheck(after: id) }
                .accessibilityIdentifier("orchestrator.task.check")
            Button("Remove Check", systemImage: "minus.circle") { removeCheck(id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove Check")
        }
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) {
            Divider().padding(.leading, 24)
        }
    }

    private func addCheck(after id: UUID? = nil) {
        let draft = CheckDraft(text: "")
        if let id, let index = checks.firstIndex(where: { $0.id == id }) {
            checks.insert(draft, at: index + 1)
        } else {
            checks.append(draft)
        }
        focus = .check(draft.id)
    }

    private func removeCheck(_ id: UUID) {
        checks.removeAll { $0.id == id }
        commit()
    }

    private func take(_ task: PlanTask) {
        title = task.title
        kind = task.kind
        instructions = task.instructions
        checks = task.acceptanceChecks.map { CheckDraft(text: $0) }
        lastSynced = task
    }

    private func commit() {
        var plan = engine.run.plan
        guard let current = plan.task(id: task.id) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != current.title { PlanEdits.renameTask(task.id, to: trimmed, in: &plan) }
        if kind != current.kind { PlanEdits.setKind(kind, ofTask: task.id, in: &plan) }
        if instructions != current.instructions { PlanEdits.setInstructions(instructions, ofTask: task.id, in: &plan) }
        PlanEdits.setChecks(checks.map(\.text), ofTask: task.id, in: &plan)
        guard plan != engine.run.plan else { return }
        // Recorded before the edit lands, so the task coming back from the run is known as ours
        // and a blank check row being typed into is not thrown away.
        lastSynced = plan.task(id: task.id) ?? current
        engine.editDraft(plan)
    }
}

/// The small title over a part of a detail, the way the inspector heads its groups.
struct RunSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

#if DEBUG
#Preview("Task Editor") {
    let run = OrchestratorRun.preview(.planProposed)
    TaskEditor(engine: OrchestratorStore.Entry.preview(run).engine, task: run.plan.task(id: "T2")!)
        .frame(width: 640, height: 560)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Task Editor, Dark") {
    let run = OrchestratorRun.preview(.planProposed)
    TaskEditor(engine: OrchestratorStore.Entry.preview(run).engine, task: run.plan.task(id: "T1")!)
        .frame(width: 640, height: 560)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}
#endif
