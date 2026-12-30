import ArchipelCore
import SwiftUI
import UISupport

/// The run as a list: the planner, each milestone's tasks and reviews, the plan's revisions and
/// the wrap-up. While the plan waits for approval its tasks can be renamed, deleted, added and
/// reordered here.
///
/// Its inputs are values derived from the run, so a turn in some chat, or a change to a task's
/// instructions, does not redraw the list.
struct RunOutlineList: View, Equatable {
    let engine: RunEngine
    let viewState: OrchestratorViewState
    let outline: RunOutline
    let milestoneIDs: [String]
    let isEditing: Bool
    let planProblems: [String]
    /// Shown in place of the tasks while there is no plan.
    var placeholder: PlanPlaceholder?

    nonisolated enum PlanPlaceholder: Equatable {
        /// Nobody is at work on a plan: the run has no goal yet, or is held.
        case empty
        /// The planner is at work on the plan.
        case drafting
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    @FocusState private var renameFocused: Bool
    @State private var renaming: String?
    @State private var renameText = ""

    nonisolated static func == (lhs: RunOutlineList, rhs: RunOutlineList) -> Bool {
        lhs.engine === rhs.engine && lhs.viewState === rhs.viewState && lhs.outline == rhs.outline
            && lhs.milestoneIDs == rhs.milestoneIDs && lhs.isEditing == rhs.isEditing && lhs.planProblems == rhs.planProblems
            && lhs.placeholder == rhs.placeholder
    }

    var body: some View {
        List(selection: selection) {
            if isEditing, !planProblems.isEmpty {
                Section {
                    ForEach(planProblems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.orange)
                            .font(.callout)
                            .selectionDisabled()
                    }
                } header: {
                    Text("Before the run can start")
                }
            }
            ForEach(outline.sections) { section in
                Section {
                    sectionRows(section)
                } header: {
                    if let title = section.title {
                        RunOutlineSectionHeader(title: title, progress: section.progress)
                    }
                }
            }
            if let placeholder {
                Section {
                    RunPlanPlaceholder(isDrafting: placeholder == .drafting)
                        .selectionDisabled()
                        .transition(reduceMotion ? .fadeIn : .opacity)
                } header: {
                    Text("Plan")
                }
            }
        }
        .listStyle(.sidebar)
        // One surface for the whole tab: the list sits on the content's background, not its own.
        .scrollContentBackground(.hidden)
        .animation(reduceMotion ? nil : Motion.disclosure, value: outline.allRows.map(\.id))
        .animation(reduceMotion ? nil : Motion.page, value: placeholder)
        // Neither the problems nor the Add Task rows are part of the ids above, and both push the tasks.
        .animation(reduceMotion ? nil : Motion.disclosure, value: isEditing)
        .animation(reduceMotion ? nil : Motion.disclosure, value: planProblems)
        .contextMenu(forSelectionType: RunItemID.self) { items in
            contextMenu(for: items)
        } primaryAction: { items in
            if let id = items.first?.taskID { startRenaming(id) }
        }
        // The list never takes focus itself, so its selection stays the quiet gray the app's
        // other lists use; the keys go through the focusable wrapper, as in Settings' agent list.
        .focusable(false)
        .accessibilityIdentifier("orchestrator.list")
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onMoveCommand(perform: move)
        .onDeleteCommand {
            if isEditing, let id = viewState.selection?.taskID { delete(id) }
        }
        .onKeyPress(.return) {
            guard isEditing, renaming == nil, let id = viewState.selection?.taskID else { return .ignored }
            startRenaming(id)
            return .handled
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func sectionRows(_ section: RunOutline.Section) -> some View {
        let isMilestone = milestoneIDs.contains(section.id)
        let tasks = section.rows.filter { $0.id.taskID != nil }
        let others = section.rows.filter { $0.id.taskID == nil }
        ForEach(tasks) { row in
            taskRow(row)
                .tag(row.id)
                .transition(reduceMotion ? .fadeIn : .opacity)
        }
        .onMove(perform: mover(for: section.id, visible: tasks, enabled: isEditing && isMilestone))
        ForEach(others) { row in
            RunOutlineRow(row: row)
                .equatable()
                .tag(row.id)
        }
        if isEditing, isMilestone {
            Button {
                addTask(to: section.id)
            } label: {
                Label("Add Task", systemImage: "plus")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .selectionDisabled()
            .accessibilityIdentifier("orchestrator.addTask")
        }
    }

    @ViewBuilder
    private func taskRow(_ row: RunOutline.Row) -> some View {
        if let id = row.id.taskID, id == renaming {
            HStack(spacing: 8) {
                RunStatusGlyph(status: row.status)
                TextField("Task Name", text: $renameText, prompt: Text(row.title))
                    .textFieldStyle(.plain)
                    .focused($renameFocused)
                    .onSubmit { commitRename(id) }
                    .onExitCommand { endRenaming() }
                    .accessibilityIdentifier("orchestrator.task.title")
            }
            .onAppear { renameFocused = true }
            .onChange(of: renameFocused) { _, focused in
                if !focused { commitRename(id) }
            }
        } else {
            RunOutlineRow(row: row)
                .equatable()
        }
    }

    @ViewBuilder
    private func contextMenu(for items: Set<RunItemID>) -> some View {
        let ids = isEditing ? items.compactMap(\.taskID) : []
        if ids.count == 1, let id = ids.first {
            Button("Rename", systemImage: "pencil") { startRenaming(id) }
            Divider()
            Button("Delete Task", systemImage: "trash", role: .destructive) { delete(id) }
        } else if ids.count > 1 {
            Button("Delete \(ids.count) Tasks", systemImage: "trash", role: .destructive) {
                for id in ids { delete(id) }
            }
        }
    }

    // MARK: Selection

    /// A row the user picks stops the selection from following the run, unless it is the row the
    /// run is busy with anyway.
    private var selection: Binding<RunItemID?> {
        let viewState = viewState
        let engine = engine
        return Binding(
            get: { viewState.selection },
            set: { item in
                viewState.selection = item
                viewState.followsActiveItem = item == RunOutline.activeItem(of: engine.run)
            }
        )
    }

    private func move(_ direction: MoveCommandDirection) {
        let ids = outline.allRows.map(\.id)
        guard !ids.isEmpty else { return }
        let current = viewState.selection.flatMap(ids.firstIndex(of:))
        let next: Int? = switch direction {
        case .up: current.map { max($0 - 1, 0) } ?? ids.count - 1
        case .down: current.map { min($0 + 1, ids.count - 1) } ?? 0
        default: nil
        }
        guard let next else { return }
        selection.wrappedValue = ids[next]
    }

    // MARK: Editing

    private func startRenaming(_ id: String) {
        guard isEditing, let task = engine.run.plan.task(id: id) else { return }
        renameText = task.title
        renaming = id
    }

    private func endRenaming() {
        renaming = nil
        isFocused = true
    }

    private func commitRename(_ id: String) {
        guard renaming == id else { return }
        let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != engine.run.plan.task(id: id)?.title {
            edit { PlanEdits.renameTask(id, to: title, in: &$0) }
        }
        endRenaming()
    }

    private func delete(_ id: String) {
        // The row below takes the selection, like deleting in Finder or Mail.
        let ids = outline.allRows.map(\.id)
        if viewState.selection == .task(id), let index = ids.firstIndex(of: .task(id)) {
            let neighbour = ids.indices.contains(index + 1) ? ids[index + 1] : ids[max(index - 1, 0)]
            selection.wrappedValue = neighbour == .task(id) ? .planner : neighbour
        }
        edit { PlanEdits.deleteTask(id, in: &$0) }
    }

    private func addTask(to milestoneID: String) {
        // Ids that attempts or findings may still point at are never handed out again.
        let used = Set(engine.run.attempts.map(\.taskID))
        var plan = engine.run.plan
        guard let id = PlanEdits.addTask(toMilestone: milestoneID, title: "New Task", usedIDs: used, in: &plan) else { return }
        engine.editDraft(plan)
        viewState.selection = .task(id)
        viewState.followsActiveItem = false
        startRenaming(id)
    }

    private func mover(for milestoneID: String, visible: [RunOutline.Row], enabled: Bool) -> ((IndexSet, Int) -> Void)? {
        guard enabled else { return nil }
        return { move(in: milestoneID, visible: visible, from: $0, to: $1) }
    }

    private func move(in milestoneID: String, visible: [RunOutline.Row], from source: IndexSet, to destination: Int) {
        guard let milestone = engine.run.plan.milestones.first(where: { $0.id == milestoneID }) else { return }
        // The list leaves dropped tasks out; offsets into the milestone count them.
        let all = milestone.tasks.map(\.id)
        let visibleIDs = visible.compactMap(\.id.taskID)
        let realSource = IndexSet(source.compactMap { visibleIDs.indices.contains($0) ? all.firstIndex(of: visibleIDs[$0]) : nil })
        let realDestination = visibleIDs.indices.contains(destination) ? all.firstIndex(of: visibleIDs[destination]) ?? all.count : all.count
        edit { PlanEdits.moveTasks(inMilestone: milestoneID, fromOffsets: realSource, toOffset: realDestination, in: &$0) }
    }

    private func edit(_ change: (inout Plan) -> Void) {
        var plan = engine.run.plan
        change(&plan)
        guard plan != engine.run.plan else { return }
        if reduceMotion {
            engine.editDraft(plan)
        } else {
            // The list's own animation keyed on the row ids takes over inside it, so anything
            // else this edit moves has to use the same curve to stay in step with the rows.
            withAnimation(Motion.disclosure) { engine.editDraft(plan) }
        }
    }
}

#if DEBUG
private func previewList(_ state: OrchestratorRun.PreviewState) -> some View {
    let run = OrchestratorRun.preview(state)
    let entry = OrchestratorStore.Entry.preview(run)
    entry.viewState.selection = RunOutline.activeItem(of: run)
    return RunOutlineList(
        engine: entry.engine, viewState: entry.viewState, outline: RunOutline(run),
        milestoneIDs: run.plan.milestones.map(\.id), isEditing: run.isEditingPlan, planProblems: run.planProblems,
        placeholder: run.hasPlan || !run.isActive ? nil : run.hasStarted && run.hold == nil ? .drafting : .empty
    )
    .frame(width: 280, height: 520)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Outline, No Goal") { previewList(.noGoal) }
#Preview("Outline, Planning, Dark") { previewList(.planning).preferredColorScheme(.dark) }
#Preview("Outline, Running") { previewList(.running) }
#Preview("Outline, Editing") { previewList(.planEdited) }
#Preview("Outline, Finished, Dark") { previewList(.finished).preferredColorScheme(.dark) }
#endif
