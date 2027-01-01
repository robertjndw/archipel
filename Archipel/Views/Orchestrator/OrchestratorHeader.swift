import AppKit
import ArchipelCore
import SwiftUI
import UISupport

/// The run's one line of chrome: where it stands, how far it got, and one menu with what steers
/// it. It is there before the goal is sent, with Start Run disabled until there is a plan, so a
/// new run does not look like a chat. Asking for the user is left to the bar under the detail;
/// here it only colors the status glyph.
///
/// It takes a summary of the run rather than the run, and is Equatable on it, so a turn in some
/// chat or an edit to a task's text does not redraw it. Its menus are AppKit menus: the header
/// redraws whenever a task finishes, and SwiftUI rewrites an open menu on each redraw.
struct OrchestratorHeader: View, Equatable {
    nonisolated struct Summary: Equatable {
        var title: String
        var isActive = true
        /// False while the tab still asks for the goal.
        var hasStarted = true
        var status: RunItemStatus?
        var statusSymbol: String?
        var statusLabel = ""
        var done = 0
        var total = 0
        var isEditingPlan = false
        var canApprove = false
        var isPlanApproved = false
        var autonomy = RunAutonomy.Choice.milestoneSignOff
        /// From `OrchestratorTab.pauseAction(for:)`, so the app's menus and this one agree.
        var canPause = false
        var canResume = false
        /// Paused with a turn still under way, which can be cut short.
        var isPausing = false
        var canRequestChanges = false
        var settings = RunSettings()
        var canChangeCheckpoints = true
        /// Set when the outline is hidden for want of room, so the header picks the item instead.
        var picker: ItemPicker?
    }

    nonisolated struct ItemPicker: Equatable {
        var outline: RunOutline
        var current: RunItemID
    }

    let engine: RunEngine
    let summary: Summary
    let select: (RunItemID) -> Void
    let requestChanges: () -> Void

    nonisolated static func == (lhs: OrchestratorHeader, rhs: OrchestratorHeader) -> Bool {
        lhs.engine === rhs.engine && lhs.summary == rhs.summary
    }

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRenaming = false
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool
    @State private var showsSettings = false
    @State private var confirmsStop = false
    @State private var optionsAnchor = MenuAnchor()
    @State private var pickerAnchor = MenuAnchor()

    /// When the line is short of room, the title gives way last: first the progress drops its count
    /// and keeps the bar, then the item picker truncates down to a word or two, then the title. The
    /// glyph, the primary action and the options button never clip. Higher priorities are measured
    /// first. The spacer is lowest: level with the progress it would share the room with it and cost
    /// the count too early.
    private enum Priority {
        static let spacer: Double = 0
        static let progress: Double = 1
        static let picker: Double = 2
        static let title: Double = 3
        static let fixed: Double = 4
    }

    var body: some View {
        HStack(spacing: 10) {
            RunStatusGlyph(status: summary.status, restingSymbol: summary.statusSymbol)
                .help(summary.statusLabel)
                // The glyph keeps itself out of accessibility, as it should in the outline's rows,
                // where the row reads its state. Here nothing else says where the run stands.
                .accessibilityElement(children: .ignore)
                // On macOS 27.0.1 a plain group drops its value, so VoiceOver never heard it. As
                // static text it keeps it, like the outline's rows.
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel("Status")
                .accessibilityValue(summary.statusLabel)
                .accessibilityIdentifier("orchestrator.status")
                .layoutPriority(Priority.fixed)
            // No maxWidth: a title that took all the room would leave the progress and the
            // picker their minimum even when there is plenty.
            title
                .frame(minWidth: 160, alignment: .leading)
                .layoutPriority(Priority.title)
            // Before the start the goal page shows its own notice.
            if summary.isActive, summary.hasStarted {
                SharedWorktreeNote(runID: engine.run.id, commitsTasks: summary.settings.checkpointMode == .commits)
                    .layoutPriority(Priority.fixed)
            }
            Spacer(minLength: 0)
                .layoutPriority(Priority.spacer)
            if summary.total > 0 {
                progress
                    .layoutPriority(Priority.progress)
                    .transition(reduceMotion ? .fadeIn : .opacity)
            }
            if let picker = summary.picker {
                itemPicker(picker)
                    // Enough of the name to say what is shown, and that this is where to change it.
                    .frame(minWidth: 104, alignment: .trailing)
                    .layoutPriority(Priority.picker)
                    .transition(reduceMotion ? .fadeIn : .opacity)
            }
            if showsStart {
                Button("Start Run", systemImage: "play.fill") {
                    // A task being edited hands its text over when its field loses the keyboard.
                    // The button does not take the keyboard by itself, so without this the last
                    // words typed before the click would stay behind and the run would start
                    // without them.
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(50))
                        engine.approvePlan()
                    }
                }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .disabled(!canStart)
                    .help(startHelp)
                    .accessibilityIdentifier("orchestrator.approve")
                    .layoutPriority(Priority.fixed)
                    .transition(reduceMotion ? .fadeIn : .opacity)
            }
            // Nothing steers a run that has ended.
            if summary.isActive {
                options
                    .fixedSize()
                    .layoutPriority(Priority.fixed)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // One spring for everything that comes and goes here: the rest of the line slides to make
        // room, and the picker arrives with the outline sliding away under the header.
        .animation(reduceMotion ? nil : Motion.page, value: showsStart)
        .animation(reduceMotion ? nil : Motion.page, value: summary.total > 0)
        .animation(reduceMotion ? nil : Motion.page, value: summary.isActive)
        .animation(reduceMotion ? nil : Motion.page, value: summary.picker != nil)
        .confirmationDialog("Stop this run?", isPresented: $confirmsStop) {
            Button("Stop Run", role: .destructive) { engine.stop() }
            Button("Cancel", role: .cancel) {}
                .untinted()
        } message: {
            Text("The agents stop now, and a stopped run can't be resumed. Changes made so far stay in the worktree.")
        }
    }

    // MARK: Start

    /// Start Run is shown until the plan is approved. A run set to start without approval does
    /// not show it, unless its plan ended up waiting for the user anyway.
    private var showsStart: Bool {
        guard summary.isActive, !summary.isPlanApproved else { return false }
        return summary.isEditingPlan || summary.settings.requiresPlanApproval
    }

    private var canStart: Bool { summary.isEditingPlan && summary.canApprove }

    private var startHelp: String {
        if canStart { return String(localized: "Approve the plan and start working through it") }
        if summary.isEditingPlan { return String(localized: "The plan has no tasks yet") }
        return summary.hasStarted
            ? String(localized: "Available once the planner has proposed a plan")
            : String(localized: "Describe the goal first. The planner then proposes a plan for you to start")
    }

    // MARK: Title and progress

    @ViewBuilder
    private var title: some View {
        if isRenaming {
            TextField("Run Name", text: $renameText, prompt: Text(summary.title))
                .textFieldStyle(.plain)
                .font(.headline)
                .focused($renameFocused)
                .onSubmit(commitRename)
                .onExitCommand { isRenaming = false }
                .onAppear { renameFocused = true }
                .onChange(of: renameFocused) { _, focused in
                    if !focused { commitRename() }
                }
                .accessibilityIdentifier("orchestrator.title")
        } else {
            Text(summary.title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
                .onTapGesture(count: 2) { startRenaming() }
                .help("Double-click to rename")
                .accessibilityAddTraits(.isHeader)
                .accessibilityAction(named: "Rename") { startRenaming() }
                .accessibilityIdentifier("orchestrator.title")
        }
    }

    private func startRenaming() {
        renameText = summary.title
        isRenaming = true
    }

    private func commitRename() {
        guard isRenaming else { return }
        isRenaming = false
        let text = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != summary.title else { return }
        // Empty goes back to the title made from the goal.
        model.renameRun(engine.run.id, to: text.isEmpty ? nil : text)
    }

    private var progress: some View {
        let bar = ProgressView(value: Double(summary.done), total: Double(max(summary.total, 1)))
            .progressViewStyle(.linear)
            .controlSize(.small)
            .frame(width: 56)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                Text("\(summary.done) of \(summary.total)")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(summary.done)))
                    .fixedSize()
                bar
            }
            bar
        }
        .animation(reduceMotion ? nil : Motion.change, value: summary.done)
        .animation(reduceMotion ? nil : Motion.change, value: summary.total)
        .help("\(summary.done) of \(summary.total) tasks done")
        .accessibilityElement(children: .ignore)
        // Static text so it keeps its value, as with the status glyph.
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(summary.done) of \(summary.total) tasks done")
        .accessibilityIdentifier("orchestrator.progress")
    }

    // MARK: Item picker

    private func itemPicker(_ picker: ItemPicker) -> some View {
        let current = picker.outline.allRows.first { $0.id == picker.current }
        return Button {
            showItemMenu(picker)
        } label: {
            HStack(spacing: 4) {
                Text(current?.title ?? String(localized: "Planner"))
                    .lineLimit(1)
                RunBarChevron()
            }
            .foregroundStyle(.secondary)
            .runBarItem()
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(anchor: pickerAnchor))
        .help("Show another part of the run")
        .accessibilityLabel("Shown Item")
        .accessibilityValue(current?.title ?? String(localized: "Planner"))
    }

    private func showItemMenu(_ picker: ItemPicker) {
        let actions = MenuActions()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, section) in picker.outline.sections.enumerated() {
            if let title = section.title {
                if index > 0 { menu.addItem(.separator()) }
                menu.addItem(.sectionHeader(title: title))
            }
            for row in section.rows {
                let select = select
                menu.addItem(actions.choice(row.title, subtitle: row.status?.word, isCurrent: row.id == picker.current) {
                    select(row.id)
                })
            }
        }
        // popUp blocks until the menu closes, so `actions` lives long enough.
        pickerAnchor.popUp(menu)
    }

    // MARK: Options

    /// Everything that steers the run, behind one button like a toolbar's overflow, so the line
    /// keeps a single point of emphasis. The settings popover hangs off the same button, since its
    /// menu item is gone by the time the popover opens.
    private var options: some View {
        Button("Run Options", systemImage: "ellipsis") { showOptionsMenu() }
            .labelStyle(.iconOnly)
            .buttonStyle(GlyphButtonStyle())
            .foregroundStyle(.secondary)
            .background(MenuAnchorView(anchor: optionsAnchor))
            .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                RunSettingsPopover(engine: engine, settings: summary.settings, canChangeCheckpoints: summary.canChangeCheckpoints)
            }
            .help("Run Options")
            .accessibilityIdentifier("orchestrator.more")
    }

    private func showOptionsMenu() {
        let actions = MenuActions()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let engine = engine
        // Nothing to pause before the plan is approved.
        if summary.isPlanApproved {
            if summary.canResume {
                menu.addItem(Self.identified(actions.item(String(localized: "Resume Run")) { engine.resume() }, "orchestrator.resume"))
                if summary.isPausing {
                    menu.addItem(Self.identified(actions.item(String(localized: "Pause Now")) { engine.pause(now: true) }, "orchestrator.pauseNow"))
                }
            } else {
                let pause = actions.item(String(localized: "Pause Run"), enabled: summary.canPause) { engine.pause(now: false) }
                pause.toolTip = String(localized: "Pause after the task at hand finishes. Hold Option to pause now.")
                pause.keyEquivalentModifierMask = []
                menu.addItem(Self.identified(pause, "orchestrator.pause"))
                // Shown in place of Pause Run while Option is held: it cancels the turns at work
                // instead of letting the task at hand finish.
                let now = actions.item(String(localized: "Pause Now"), enabled: summary.canPause) { engine.pause(now: true) }
                now.keyEquivalentModifierMask = .option
                now.isAlternate = true
                menu.addItem(Self.identified(now, "orchestrator.pauseNow"))
            }
            let changes = actions.item(String(localized: "Request Changes…"), enabled: summary.canRequestChanges, action: requestChanges)
            changes.toolTip = summary.canRequestChanges
                ? String(localized: "Tell the planner what to change in the rest of the plan.")
                : String(localized: "Available once no task or review is under way. Pause the run to get there.")
            menu.addItem(Self.identified(changes, "orchestrator.requestChanges"))
            menu.addItem(.separator())
        }
        menu.addItem(.sectionHeader(title: String(localized: "Autonomy")))
        for choice in RunAutonomy.Choice.allCases {
            // Starting without approval is about the approval, which is behind a running plan.
            if choice == .startWithoutApproval, summary.isPlanApproved { continue }
            let item = actions.choice(choice.title, subtitle: choice.subtitle, isCurrent: choice == summary.autonomy) {
                var settings = engine.run.settings
                choice.apply(to: &settings)
                engine.updateSettings(settings)
            }
            menu.addItem(Self.identified(item, "orchestrator.autonomy.\(choice)"))
        }
        menu.addItem(.separator())
        menu.addItem(Self.identified(actions.item(String(localized: "Run Settings…")) { showsSettings = true }, "orchestrator.settings"))
        // A run without a goal has nothing to stop; closing the tab is how it goes away.
        if summary.hasStarted {
            menu.addItem(.separator())
            menu.addItem(Self.identified(actions.item(String(localized: "Stop Run…")) { confirmsStop = true }, "orchestrator.stop"))
        }
        // popUp blocks until the menu closes, so `actions` lives long enough.
        optionsAnchor.popUp(menu)
    }

    /// The UI tests look the items up by these rather than by their titles.
    private static func identified(_ item: NSMenuItem, _ identifier: String) -> NSMenuItem {
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        return item
    }
}

/// Shown while another agent or run is working in the run's worktree. Only a note, since sharing it
/// may be intended. A separate view because it reads what every session is doing, which changes far
/// more often than the header.
private struct SharedWorktreeNote: View {
    let runID: UUID
    let commitsTasks: Bool
    @Environment(AppModel.self) private var model
    @State private var showsDetails = false

    var body: some View {
        let isShared = model.sharesWorktree(run: runID)
        // The stack is always there, so the button can animate in and out.
        ZStack {
            if isShared {
                Button("Worktree Is Shared", systemImage: "exclamationmark.triangle.fill") { showsDetails.toggle() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(GlyphButtonStyle())
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.orange)
                    .help(message)
                    .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                        Text(message)
                            .frame(width: 260, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(16)
                    }
                    .accessibilityIdentifier("orchestrator.sharesWorktree")
                    .motionTransition(.opacity, reduced: .fadeIn)
            }
        }
        .motion(Motion.status, value: isShared)
    }

    private var message: String {
        let sharing = String(localized: "Another agent is working in this worktree. Both may change the same files.")
        guard commitsTasks else { return sharing }
        return sharing + " " + String(localized: "Each finished task's commit will include the other agent's changes too.")
    }
}

#if DEBUG
private func previewHeader(_ summary: OrchestratorHeader.Summary, width: CGFloat = 900) -> some View {
    OrchestratorHeader(engine: OrchestratorStore.Entry.preview(.preview(.running)).engine, summary: summary, select: { _ in }, requestChanges: {})
        .environment(AppModel.preview())
        .frame(width: width)
        .background(Color(nsColor: .textBackgroundColor))
}

private let longTitle = "Add offline mode to the sync engine, queue changes and replay them on reconnect"

/// A new run, a run being planned, and the states with the most in the line: a plan waiting for
/// approval, a run at work, the same run in a pane too narrow for the outline so the header picks
/// the item, and a run that has ended.
private func previewWidths(_ width: CGFloat) -> some View {
    let outline = RunOutline(OrchestratorStore.Entry.preview(.preview(.running)).engine.run)
    return VStack(spacing: 0) {
        previewHeader(.init(title: "New Run", hasStarted: false, statusSymbol: "circle.dashed", statusLabel: "Not started"), width: width)
        Divider()
        previewHeader(.init(title: longTitle, status: .working, statusLabel: "Planning"), width: width)
        Divider()
        previewHeader(.init(
            title: longTitle, status: .needsUser(.question), statusLabel: "Needs you", done: 0, total: 5, isEditingPlan: true, canApprove: true
        ), width: width)
        Divider()
        previewHeader(.init(
            title: longTitle, status: .working, statusLabel: "Working", done: 3, total: 8, isPlanApproved: true, canPause: true
        ), width: width)
        Divider()
        previewHeader(.init(
            title: longTitle, status: .needsUser(.question), statusLabel: "Needs you", done: 3, total: 8, isPlanApproved: true, canPause: true,
            picker: .init(outline: outline, current: .planner)
        ), width: width)
        Divider()
        previewHeader(.init(title: longTitle, isActive: false, status: .done, statusLabel: "Finished", done: 8, total: 8, isPlanApproved: true), width: width)
    }
}

#Preview("Header, 1200") { previewWidths(1200) }
#Preview("Header, 900") { previewWidths(900) }
#Preview("Header, 700") { previewWidths(700) }
#Preview("Header, 480") { previewWidths(480) }
#Preview("Header, 700, Dark") { previewWidths(700).preferredColorScheme(.dark) }
#endif
