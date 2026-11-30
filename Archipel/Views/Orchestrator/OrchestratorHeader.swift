import AppKit
import ArchipelCore
import SwiftUI

/// The run's one line of chrome: where it stands, how far it got, what waits for the user, and
/// the controls that steer it.
///
/// It takes a summary of the run rather than the run, and is Equatable on it, so a turn in some
/// chat or an edit to a task's text does not redraw it. Its menus are AppKit menus: the header
/// redraws whenever a task finishes, and SwiftUI rewrites an open menu on each redraw.
struct OrchestratorHeader: View, Equatable {
    nonisolated struct Summary: Equatable {
        var title: String
        var hasStarted = false
        var isActive = true
        var status: RunItemStatus?
        var statusSymbol: String?
        var statusLabel = ""
        var done = 0
        var total = 0
        var isEditingPlan = false
        var canApprove = false
        var isPlanApproved = false
        /// The rows that wait for the user, in the order the pill steps through them.
        var waiting: [RunItemID] = []
        var autonomy = RunAutonomy.Choice.milestoneSignOff
        /// From `OrchestratorTab.pauseAction(for:)`, so the menus and this button agree.
        var canPause = false
        var canResume = false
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
    /// Pressing the pill turns following back on, unlike a row the user picks.
    let follow: (RunItemID) -> Void

    nonisolated static func == (lhs: OrchestratorHeader, rhs: OrchestratorHeader) -> Bool {
        lhs.engine === rhs.engine && lhs.summary == rhs.summary
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRenaming = false
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool
    @State private var showsSettings = false
    @State private var confirmsStop = false
    @State private var waitingStep = 0
    @State private var autonomyAnchor = MenuAnchor()
    @State private var pickerAnchor = MenuAnchor()

    var body: some View {
        HStack(spacing: 10) {
            if summary.hasStarted {
                RunStatusGlyph(status: summary.status, restingSymbol: summary.statusSymbol)
                    .help(summary.statusLabel)
            }
            title
                .layoutPriority(1)
            if summary.total > 0 {
                progress
                    .transition(.opacity)
            }
            if let picker = summary.picker {
                itemPicker(picker)
            }
            Spacer(minLength: 8)
            if !summary.waiting.isEmpty {
                needsYou
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            if summary.isEditingPlan {
                Button("Start Run", systemImage: "play.fill") { engine.approvePlan() }
                    .buttonStyle(.glassProminent)
                    .disabled(!summary.canApprove)
                    .help(summary.canApprove ? "Approve the plan and start working through it" : "The plan has no tasks yet")
                    .accessibilityIdentifier("orchestrator.approve")
                    .transition(.opacity)
            }
            controls
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .animation(reduceMotion ? nil : Motion.hover, value: summary.waiting.isEmpty)
        .animation(reduceMotion ? nil : Motion.hover, value: summary.isEditingPlan)
        .animation(reduceMotion ? nil : Motion.page, value: summary.total > 0)
        .confirmationDialog("Stop this run?", isPresented: $confirmsStop) {
            Button("Stop Run", role: .destructive) { engine.stop() }
            Button("Cancel", role: .cancel) {}
                .untinted()
        } message: {
            Text("The agents stop now, and a stopped run can't be resumed. Changes made so far stay in the worktree.")
        }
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
                .help(summary.hasStarted ? "Double-click to rename" : "")
                .accessibilityAddTraits(.isHeader)
                .accessibilityAction(named: "Rename") { startRenaming() }
                .accessibilityIdentifier("orchestrator.title")
        }
    }

    private func startRenaming() {
        guard summary.hasStarted else { return }
        renameText = summary.title
        isRenaming = true
    }

    private func commitRename() {
        guard isRenaming else { return }
        isRenaming = false
        let text = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != summary.title else { return }
        // Empty goes back to the title made from the goal.
        engine.rename(text.isEmpty ? nil : text)
    }

    private var progress: some View {
        HStack(spacing: 6) {
            Text("\(summary.done) of \(summary.total)")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(value: Double(summary.done)))
            ProgressView(value: Double(summary.done), total: Double(max(summary.total, 1)))
                .progressViewStyle(.linear)
                .controlSize(.small)
                .frame(width: 56)
        }
        .animation(reduceMotion ? nil : Motion.page, value: summary.done)
        .animation(reduceMotion ? nil : Motion.page, value: summary.total)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(summary.done) of \(summary.total) tasks done")
        .accessibilityIdentifier("orchestrator.progress")
    }

    // MARK: Waiting

    private var needsYou: some View {
        let count = summary.waiting.count
        return Button {
            let item = summary.waiting[waitingStep % count]
            waitingStep += 1
            follow(item)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                    .symbolEffect(.bounce, options: .nonRepeating, value: count)
                Text("Needs You")
                if count > 1 {
                    Text(count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(count)))
                }
            }
        }
        .buttonStyle(.glass)
        .fixedSize()
        .help(count > 1 ? "Show the next of \(count) things waiting for you" : "Show what is waiting for you")
        .accessibilityLabel("Needs You")
        .accessibilityValue(count == 1 ? "1 item" : "\(count) items")
        .accessibilityIdentifier("orchestrator.needsYou")
    }

    // MARK: Item picker

    private func itemPicker(_ picker: ItemPicker) -> some View {
        let current = picker.outline.allRows.first { $0.id == picker.current }
        return Button {
            showItemMenu(picker)
        } label: {
            HStack(spacing: 4) {
                Text(current?.title ?? "Planner")
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .background(MenuAnchorView(anchor: pickerAnchor))
        .help("Show another part of the run")
        .accessibilityLabel("Shown Item")
        .accessibilityValue(current?.title ?? "Planner")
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

    // MARK: Controls

    @ViewBuilder
    private var controls: some View {
        if summary.hasStarted {
            Button {
                showAutonomyMenu()
            } label: {
                HStack(spacing: 4) {
                    Text(summary.autonomy.shortTitle)
                    Image(systemName: "chevron.down")
                        .imageScale(.small)
                }
            }
            .buttonStyle(.glass)
            .fixedSize()
            .background(MenuAnchorView(anchor: autonomyAnchor))
            .help("How much the run asks of you")
            .accessibilityLabel("Autonomy")
            .accessibilityValue(summary.autonomy.title)
            .accessibilityIdentifier("orchestrator.autonomy")
        }

        HStack(spacing: 0) {
            Button("Run Settings", systemImage: "slider.horizontal.3") { showsSettings.toggle() }
                .help("Run Settings")
                .accessibilityIdentifier("orchestrator.settings")
                .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                    RunSettingsPopover(engine: engine, settings: summary.settings, canChangeCheckpoints: summary.canChangeCheckpoints)
                }
            if summary.hasStarted, summary.isActive {
                pauseButton
                Button("Stop Run", systemImage: "stop.circle") { confirmsStop = true }
                    .help("Stop Run")
                    .accessibilityIdentifier("orchestrator.stop")
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(GlyphButtonStyle())
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var pauseButton: some View {
        if summary.canResume {
            Button("Resume Run", systemImage: "play.fill") { engine.resume() }
                .help("Resume Run")
                .accessibilityIdentifier("orchestrator.resume")
                .transition(.opacity)
        } else {
            Button("Pause Run", systemImage: "pause.fill") {
                // Option pauses at once, cancelling the turns at work; the plain click lets the
                // task at hand finish first.
                engine.pause(now: NSEvent.modifierFlags.contains(.option))
            }
            .disabled(!summary.canPause)
            .help("Pause after the task at hand finishes. Option-click to pause now.")
            .accessibilityIdentifier("orchestrator.pause")
            .transition(.opacity)
        }
    }

    private func showAutonomyMenu() {
        let actions = MenuActions()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let engine = engine
        for choice in RunAutonomy.Choice.allCases {
            // Starting without approval is about the approval, which is behind a running plan.
            if choice == .startWithoutApproval, summary.isPlanApproved { continue }
            menu.addItem(actions.choice(choice.title, subtitle: choice.subtitle, isCurrent: choice == summary.autonomy) {
                var settings = engine.run.settings
                choice.apply(to: &settings)
                engine.updateSettings(settings)
            })
        }
        autonomyAnchor.popUp(menu)
    }
}

#if DEBUG
private func previewHeader(_ summary: OrchestratorHeader.Summary) -> some View {
    OrchestratorHeader(engine: OrchestratorStore.Entry.preview(.preview(.running)).engine, summary: summary, select: { _ in }, follow: { _ in })
        .environment(AppModel.preview())
        .frame(width: 820)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Header") {
    VStack(spacing: 0) {
        previewHeader(.init(title: OrchestratorTab.defaultTitle))
        Divider()
        previewHeader(.init(title: "Add offline mode to the sync engine", hasStarted: true, status: .needsUser, isEditingPlan: true, canApprove: true))
        Divider()
        previewHeader(.init(
            title: "Add offline mode to the sync engine", hasStarted: true, status: .working, done: 3, total: 8,
            isPlanApproved: true, waiting: [.task("T2"), .planner], canPause: true
        ))
        Divider()
        previewHeader(.init(
            title: "Add offline mode to the sync engine", hasStarted: true, status: .interrupted, done: 3, total: 8,
            isPlanApproved: true, canResume: true
        ))
    }
}

#Preview("Header, Dark") {
    previewHeader(.init(
        title: "Add offline mode to the sync engine", hasStarted: true, status: .working, done: 5, total: 8,
        isPlanApproved: true, waiting: [.task("T2")], canPause: true
    ))
    .preferredColorScheme(.dark)
}
#endif
