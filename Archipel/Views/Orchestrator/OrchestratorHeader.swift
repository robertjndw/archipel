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

    /// When the line is short of room, what gives way: first the title truncates, down to a
    /// short minimum; then the progress drops its count and keeps the bar; then the autonomy setting
    /// keeps only its symbol. The primary action, the pill and the run's own controls never clip.
    /// Each step is a layout priority: higher ones are measured first, at their full size, and the
    /// title's minimum is held back for it.
    private enum Priority {
        static let title: Double = 0
        static let progress: Double = 1
        static let autonomy: Double = 2
        static let fixed: Double = 3
    }

    var body: some View {
        HStack(spacing: 10) {
            if summary.hasStarted {
                RunStatusGlyph(status: summary.status, restingSymbol: summary.statusSymbol)
                    .help(summary.statusLabel)
                    .layoutPriority(Priority.fixed)
            }
            title
                .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
                .layoutPriority(Priority.title)
            if summary.total > 0 {
                progress
                    .layoutPriority(Priority.progress)
                    .transition(.opacity)
            }
            if let picker = summary.picker {
                itemPicker(picker)
                    .layoutPriority(Priority.progress)
            }
            if !summary.waiting.isEmpty {
                needsYou
                    .layoutPriority(Priority.fixed)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            if summary.hasStarted, summary.isActive {
                autonomy
                    .layoutPriority(Priority.autonomy)
            }
            if summary.isEditingPlan {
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
                    .fixedSize()
                    .disabled(!summary.canApprove)
                    .help(summary.canApprove ? "Approve the plan and start working through it" : "The plan has no tasks yet")
                    .accessibilityIdentifier("orchestrator.approve")
                    .layoutPriority(Priority.fixed)
                    .transition(.opacity)
            }
            controls
                .fixedSize()
                .layoutPriority(Priority.fixed)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .animation(reduceMotion ? nil : Motion.hover, value: summary.waiting.isEmpty)
        .animation(reduceMotion ? nil : Motion.hover, value: summary.isEditingPlan)
        .animation(reduceMotion ? nil : Motion.page, value: summary.total > 0)
        .animation(reduceMotion ? nil : Motion.hover, value: summary.isActive)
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
        .animation(reduceMotion ? nil : Motion.page, value: summary.done)
        .animation(reduceMotion ? nil : Motion.page, value: summary.total)
        .help("\(summary.done) of \(summary.total) tasks done")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(summary.done) of \(summary.total) tasks done")
        .accessibilityIdentifier("orchestrator.progress")
    }

    // MARK: Waiting

    /// A quiet capsule in the color the app gives everything that waits for the user, the same
    /// orange as a tab's or a sidebar row's waiting glyph. Never a filled button: the header's one
    /// prominent control is its primary action.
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
                    .foregroundStyle(.primary)
                if count > 1 {
                    Text(count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(count)))
                }
            }
            .font(.callout)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(.orange.opacity(0.15), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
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
                RunBarChevron()
            }
            .foregroundStyle(.secondary)
            .runBarItem()
        }
        .buttonStyle(.plain)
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

    /// How much the run asks of the user, drawn like the chat composer's mode: a setting, not an
    /// action, so text and a chevron rather than a button with a fill.
    private var autonomy: some View {
        Button {
            showAutonomyMenu()
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: summary.autonomy.symbolName)
                    Text(summary.autonomy.shortTitle)
                        .lineLimit(1)
                        .fixedSize()
                    RunBarChevron()
                }
                HStack(spacing: 4) {
                    Image(systemName: summary.autonomy.symbolName)
                    RunBarChevron()
                }
            }
            .foregroundStyle(.secondary)
            .runBarItem()
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(anchor: autonomyAnchor))
        .help("\(summary.autonomy.title): \(summary.autonomy.subtitle)")
        .accessibilityLabel("Autonomy")
        .accessibilityValue(summary.autonomy.title)
        .accessibilityIdentifier("orchestrator.autonomy")
    }

    /// Only what can act now: nothing to pause before the plan is approved, and nothing that
    /// steers a run that has ended. Settings go with it, since they only shape work still to come.
    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 0) {
            if summary.isActive {
                Button("Run Settings", systemImage: "slider.horizontal.3") { showsSettings.toggle() }
                    .help("Run Settings")
                    .accessibilityIdentifier("orchestrator.settings")
                    .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                        RunSettingsPopover(engine: engine, settings: summary.settings, canChangeCheckpoints: summary.canChangeCheckpoints)
                    }
            }
            if summary.hasStarted, summary.isActive {
                if summary.isPlanApproved {
                    pauseButton
                }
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
private func previewHeader(_ summary: OrchestratorHeader.Summary, width: CGFloat = 900) -> some View {
    OrchestratorHeader(engine: OrchestratorStore.Entry.preview(.preview(.running)).engine, summary: summary, select: { _ in }, follow: { _ in })
        .environment(AppModel.preview())
        .frame(width: width)
        .background(Color(nsColor: .textBackgroundColor))
}

private let longTitle = "Add offline mode to the sync engine, queue changes and replay them on reconnect"

/// The states with the most in the line: a plan waiting for approval with something else waiting
/// too, and a run at work with progress and two things waiting.
private func previewWidths(_ width: CGFloat) -> some View {
    VStack(spacing: 0) {
        previewHeader(.init(
            title: longTitle, hasStarted: true, status: .needsUser, done: 0, total: 5, isEditingPlan: true, canApprove: true,
            waiting: [.planner]
        ), width: width)
        Divider()
        previewHeader(.init(
            title: longTitle, hasStarted: true, status: .working, done: 3, total: 8,
            isPlanApproved: true, waiting: [.task("T2"), .planner], canPause: true
        ), width: width)
        Divider()
        previewHeader(.init(title: longTitle, hasStarted: true, isActive: false, status: .done, done: 8, total: 8, isPlanApproved: true), width: width)
    }
}

#Preview("Header, 1200") { previewWidths(1200) }
#Preview("Header, 900") { previewWidths(900) }
#Preview("Header, 700") { previewWidths(700) }
#Preview("Header, 700, Dark") { previewWidths(700).preferredColorScheme(.dark) }
#Preview("Header, No Goal") { previewHeader(.init(title: OrchestratorTab.defaultTitle)) }
#endif
