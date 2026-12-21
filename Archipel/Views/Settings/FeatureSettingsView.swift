import SuggestionKit
import SwiftUI

/// An optional part of Archipel, turned on in the Features pane. A new feature starts off, so the
/// setting behind a new case must default to false. Pull Request Fixes is the exception: sending
/// failing checks to an agent was there before it could be turned off.
enum Feature: String, CaseIterable, Identifiable {
    case orchestrator
    case suggestions
    case pullRequestFixes
    case liveActivity

    var id: Self { self }

    /// What the pane lists: Live Activities came to the Mac with macOS 27.3.
    static var offered: [Feature] {
        allCases.filter { feature in
            guard feature == .liveActivity else { return true }
            if #available(macOS 27.3, *) { return true }
            return false
        }
    }

    var title: String {
        switch self {
        case .orchestrator: String(localized: "Orchestrator")
        case .suggestions: String(localized: "Smart Suggestions")
        case .pullRequestFixes: String(localized: "Pull Request Fixes")
        case .liveActivity: String(localized: "Live Activity")
        }
    }

    var summary: String {
        switch self {
        case .orchestrator:
            String(localized: "Give a goal and a planner splits it into tasks, agents work through them and a reviewer checks their work. Experimental, expect bugs.")
        case .suggestions:
            String(localized: "Branches get real names, commits a message, sessions a title and notifications a plain sentence, written on this Mac by Apple Intelligence or by a model of one of your agents.")
        case .pullRequestFixes:
            String(localized: "When a pull request's checks fail or it conflicts with its base branch, one click sends an agent the failing logs and review comments, or the conflicting files and how to update the branch.")
        case .liveActivity:
            String(localized: "What your agents are doing stays in the menu bar while you work in other apps, and an agent asking for approval can be allowed or denied right there. Experimental, expect bugs.")
        }
    }

    var symbolName: String {
        switch self {
        case .orchestrator: OrchestratorTab.symbolName
        case .suggestions: SuggestionsFeaturePreview.symbolName
        case .pullRequestFixes: PullRequestFixesFeaturePreview.symbolName
        case .liveActivity: LiveActivityFeaturePreview.symbolName
        }
    }

    var tint: Color {
        switch self {
        case .orchestrator: .indigo
        case .suggestions: .purple
        case .pullRequestFixes: .orange
        case .liveActivity: .teal
        }
    }

    /// The setting that turns it on. It must default to false.
    var isOn: ReferenceWritableKeyPath<AppSettings, Bool> {
        switch self {
        case .orchestrator: \.orchestratorEnabled
        case .suggestions: \.suggestionsEnabled
        case .pullRequestFixes: \.pullRequestFixesEnabled
        case .liveActivity: \.liveActivityEnabled
        }
    }

    /// Kept as it was before the Features pane, so tests that launch with it still find it.
    var accessibilityIdentifier: String {
        switch self {
        case .orchestrator: "settings.orchestrator.enabled"
        case .suggestions: "settings.suggestions.enabled"
        case .pullRequestFixes: "settings.fixChecks.enabled"
        case .liveActivity: "settings.liveActivity.enabled"
        }
    }

    /// Whether the feature has more to set than on and off, which an Options sheet shows.
    var hasOptions: Bool {
        switch self {
        case .orchestrator: true
        case .suggestions: true
        case .pullRequestFixes: true
        case .liveActivity: false
        }
    }

    @ViewBuilder func preview(isOn: Bool) -> some View {
        switch self {
        case .orchestrator: OrchestratorFeaturePreview(isOn: isOn)
        case .suggestions: SuggestionsFeaturePreview(isOn: isOn)
        case .pullRequestFixes: PullRequestFixesFeaturePreview(isOn: isOn)
        case .liveActivity: LiveActivityFeaturePreview(isOn: isOn)
        }
    }

    @ViewBuilder var options: some View {
        switch self {
        case .orchestrator: OrchestratorSettingsView()
        case .suggestions: SuggestionsSettingsView()
        case .pullRequestFixes: PullRequestFixesSettingsView()
        case .liveActivity: EmptyView()
        }
    }

    /// What `unavailableReason(in:)` depends on, so the card asks again when it changes.
    func availabilityKey(_ settings: AppSettings) -> AnyHashable {
        switch self {
        case .orchestrator: AnyHashable(settings.orchestratorEnabled)
        case .suggestions: AnyHashable(settings.suggestionsAvailabilityKey)
        case .pullRequestFixes: AnyHashable(settings.pullRequestFixesEnabled)
        case .liveActivity: AnyHashable(settings.liveActivityEnabled)
        }
    }

    /// Why the feature, though on, cannot do its work right now. Shown under the card and nothing
    /// more: the switch stays usable, since the cause is often outside Archipel and passes.
    func unavailableReason(in model: AppModel) async -> String? {
        switch self {
        case .orchestrator: return nil
        case .suggestions: return await model.suggestionsUnavailableReason()
        case .pullRequestFixes: return nil
        case .liveActivity: return nil
        }
    }
}

/// Optional features, one card each: name and switch, then what it does beside a picture of it.
struct FeatureSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var optionsFor: Feature?

    var body: some View {
        Form {
            ForEach(Feature.offered) { feature in
                Section {
                    FeatureCard(feature: feature, settings: model.settings) { optionsFor = feature }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $optionsFor) { feature in
            FeatureOptionsSheet(feature: feature)
        }
    }
}

private struct FeatureCard: View {
    let feature: Feature
    @Bindable var settings: AppSettings
    let showOptions: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var unavailableReason: String?

    var body: some View {
        let isOn = settings[keyPath: feature.isOn]
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $settings[dynamicMember: feature.isOn]) {
                Label {
                    Text(feature.title).font(.headline)
                } icon: {
                    FeatureIcon(feature: feature)
                }
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier(feature.accessibilityIdentifier)

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(feature.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if isOn, let unavailableReason {
                        FeatureUnavailableNote(reason: unavailableReason)
                            .transition(.disclosure)
                    }
                    if isOn, feature.hasOptions {
                        Button("Options…", action: showOptions)
                            .buttonBorderShape(.capsule)
                            .accessibilityIdentifier("settings.\(feature.rawValue).options")
                            .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                feature.preview(isOn: isOn)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 6)
        .animation(reduceMotion ? nil : Motion.disclosure, value: isOn)
        .animation(reduceMotion ? nil : Motion.disclosure, value: unavailableReason)
        .task(id: feature.availabilityKey(settings)) {
            unavailableReason = await feature.unavailableReason(in: model)
        }
    }
}

/// Only the symbol, tinted. On a filled tile it looked like an app icon.
private struct FeatureIcon: View {
    let feature: Feature

    var body: some View {
        Image(systemName: feature.symbolName)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(feature.tint)
            .frame(width: 22)
    }
}

/// The rest of a feature's settings, in a sheet so the pane stays short however many features
/// it lists.
private struct FeatureOptionsSheet: View {
    let feature: Feature
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        feature.options
            .frame(width: SheetLayout.wideWidth, height: 480)
            .navigationTitle("\(feature.title) Options")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.\(feature.rawValue).options.done")
                }
                // Done is the only button and takes Return. Escape needs one of its own, which
                // does not have to be seen to work.
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
            }
            .sheetButtons()
    }
}

/// A run in miniature: the goal, then three tasks that are worked through and checked off. It
/// plays when the feature is turned on and again on hover. Off, it waits in gray.
private struct OrchestratorFeaturePreview: View {
    let isOn: Bool
    @State private var step: Int
    @State private var playback = 0
    @State private var finishes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isOn: Bool) {
        self.isOn = isOn
        // Opened with the feature on, the run shows as done instead of playing every time.
        _step = State(initialValue: isOn ? Self.lastStep : 0)
    }

    static let size = CGSize(width: 156, height: 96)
    private static let taskWidths: [CGFloat] = [58, 76, 46]
    /// Each task takes two steps: working, then done.
    private static let lastStep = 2 * taskWidths.count

    private enum Status { case pending, working, done }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: OrchestratorTab.symbolName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tint)
                    .symbolEffect(.bounce, value: finishes)
                    .frame(width: 12)
                line(width: 84, style: .secondary)
            }
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Self.taskWidths.indices, id: \.self) { index in
                    let status = status(of: index)
                    HStack(spacing: 6) {
                        Image(systemName: symbol(for: status))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(color(for: status))
                            // Magic replace draws the check into the ring instead of swapping glyphs.
                            // A rotating working ring would leave the check tilted, so it pulses.
                            .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                            .symbolEffect(.pulse, isActive: status == .working && !reduceMotion)
                            .frame(width: 12)
                        line(width: Self.taskWidths[index], style: status == .pending ? .quaternary : .tertiary)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        .saturation(isOn ? 1 : 0)
        .opacity(isOn ? 1 : 0.6)
        .animation(reduceMotion ? nil : .smooth, value: isOn)
        .onChange(of: isOn) {
            if isOn {
                playback += 1
            } else {
                withAnimation(reduceMotion ? nil : .smooth) { step = 0 }
            }
        }
        .onHover { inside in
            if inside, isOn, step == Self.lastStep { playback += 1 }
        }
        .task(id: playback) { await play() }
    }

    private func play() async {
        guard playback > 0, isOn else { return }
        if reduceMotion {
            step = Self.lastStep
            return
        }
        withAnimation(.smooth(duration: 0.2)) { step = 0 }
        for next in 1...Self.lastStep {
            // Working is held a little longer than the tick that follows, as real tasks take a while.
            let pause: Duration = next.isMultiple(of: 2) ? .milliseconds(650) : .milliseconds(300)
            do { try await Task.sleep(for: pause) } catch { return }
            // Turning the feature off does not cancel this task, only the switch's own change does.
            guard isOn else { return }
            withAnimation(Motion.selection) { step = next }
        }
        finishes += 1
    }

    private func status(of index: Int) -> Status {
        if step >= 2 * index + 2 { return .done }
        if step == 2 * index + 1 { return .working }
        return .pending
    }

    private func symbol(for status: Status) -> String {
        switch status {
        case .pending: "circle"
        case .working: "circle"
        case .done: "checkmark.circle.fill"
        }
    }

    private func color(for status: Status) -> AnyShapeStyle {
        switch status {
        case .pending: AnyShapeStyle(.tertiary)
        case .working: AnyShapeStyle(.tint)
        case .done: AnyShapeStyle(.green)
        }
    }

    private func line(width: CGFloat, style: some ShapeStyle) -> some View {
        Capsule().fill(style).frame(width: width, height: 4)
    }
}

/// Why a feature that is on cannot do its work, as a footnote rather than an alert: the cause is
/// usually outside Archipel, such as a system setting, and the feature picks up once it passes.
struct FeatureUnavailableNote: View {
    let reason: String

    var body: some View {
        Label {
            Text(reason)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}

/// The blanks Archipel fills in today, a generated branch, an empty commit message, a numbered
/// session and a raw notification, rewritten one after another. It plays when the feature is turned
/// on and again on hover. Off, it waits in gray.
struct SuggestionsFeaturePreview: View {
    static let symbolName = "sparkles"

    let isOn: Bool
    @State private var step: Int
    @State private var playback = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isOn: Bool) {
        self.isOn = isOn
        // Opened with the feature on, everything shows as written instead of playing every time.
        _step = State(initialValue: isOn ? Self.lastStep : 0)
    }

    private struct Row {
        var symbol: String
        /// What shows before the suggestion. Nil is a blank, drawn as a gray line.
        var before: String?
        var blankWidth: CGFloat = 0
        var after: String
        var isCode = false
    }

    private static let rows = [
        Row(symbol: "arrow.triangle.branch", before: "quiet-harbor", after: "fix-login-crash", isCode: true),
        Row(symbol: "checkmark", before: nil, blankWidth: 30, after: "Fix the login crash"),
        Row(symbol: "text.bubble", before: "Claude 2", after: "Login crash"),
        Row(symbol: "bell", before: nil, blankWidth: 100, after: "Crash fixed and tested"),
    ]
    private static let lastStep = rows.count

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Self.rows.indices, id: \.self) { index in
                row(Self.rows[index], isWritten: step > index)
            }
        }
        .padding(12)
        .frame(width: OrchestratorFeaturePreview.size.width, height: OrchestratorFeaturePreview.size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        .saturation(isOn ? 1 : 0)
        .opacity(isOn ? 1 : 0.6)
        .animation(reduceMotion ? nil : .smooth, value: isOn)
        .onChange(of: isOn) {
            if isOn {
                playback += 1
            } else {
                withAnimation(reduceMotion ? nil : .smooth) { step = 0 }
            }
        }
        .onHover { inside in
            if inside, isOn, step == Self.lastStep { playback += 1 }
        }
        .task(id: playback) { await play() }
    }

    private func row(_ row: Row, isWritten: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: row.symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isWritten ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .symbolEffect(.bounce, value: isWritten)
                .frame(width: 12)
            ZStack(alignment: .leading) {
                if isWritten {
                    text(row.after, isCode: row.isCode)
                        .foregroundStyle(.primary)
                        .transition(.blurReplace)
                } else if let before = row.before {
                    text(before, isCode: row.isCode)
                        .foregroundStyle(.tertiary)
                        .transition(.blurReplace)
                } else {
                    Capsule()
                        .fill(.quaternary)
                        .frame(width: row.blankWidth, height: 4)
                        .transition(.blurReplace)
                }
            }
            .frame(height: 12)
        }
    }

    private func text(_ string: String, isCode: Bool) -> some View {
        Text(verbatim: string)
            .font(.system(size: 9, weight: .medium, design: isCode ? .monospaced : .default))
            .lineLimit(1)
    }

    private func play() async {
        guard playback > 0, isOn else { return }
        if reduceMotion {
            step = Self.lastStep
            return
        }
        withAnimation(.smooth(duration: 0.2)) { step = 0 }
        for next in 1...Self.lastStep {
            do { try await Task.sleep(for: .milliseconds(next == 1 ? 400 : 550)) } catch { return }
            guard isOn else { return }
            withAnimation(Motion.selection) { step = next }
        }
    }
}

/// A pull request in miniature. It conflicts and one of its checks fails, then an agent fixes one
/// after the other. It plays when the feature is turned on and again on hover. Off, it waits in gray.
struct PullRequestFixesFeaturePreview: View {
    static let symbolName = "wrench.adjustable"
    private static let conflictSymbolName = "arrow.triangle.merge"

    let isOn: Bool
    @State private var step: Int
    @State private var playback = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isOn: Bool) {
        self.isOn = isOn
        // Opened with the feature on, everything shows as fixed instead of playing every time.
        _step = State(initialValue: isOn ? Self.lastStep : 0)
    }

    /// Conflicts go first, as they do in the Pull Request tab: checks rerun once the branch is up
    /// to date. Each problem takes two steps, with the agent and then fixed.
    private static let lastStep = 4
    private static let passingWidth: CGFloat = 52
    private static let conflictWidth: CGFloat = 70
    private static let failingWidth: CGFloat = 40
    /// The two sides of the conflict, thinner than a row's line so both fit in its height.
    private static let sideWidths: (ours: CGFloat, theirs: CGFloat) = (62, 44)
    private static let sideHeight: CGFloat = 2.5
    private static let sideGap: CGFloat = 1.5

    private enum Status { case broken, working, fixed }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 12)
                Capsule().fill(.secondary).frame(width: 84, height: 4)
            }
            VStack(alignment: .leading, spacing: 7) {
                conflictRow
                HStack(spacing: 6) {
                    glyph("checkmark.circle.fill", color: AnyShapeStyle(.green), isWorking: false)
                    Capsule().fill(.tertiary).frame(width: Self.passingWidth, height: 4)
                }
                HStack(spacing: 6) {
                    glyph(
                        symbol(for: checkStatus, broken: "xmark.circle.fill", working: Self.symbolName),
                        color: color(for: checkStatus, broken: .red), isWorking: checkStatus == .working
                    )
                    Capsule().fill(.tertiary).frame(width: Self.failingWidth, height: 4)
                }
            }
        }
        .padding(12)
        .frame(width: OrchestratorFeaturePreview.size.width, height: OrchestratorFeaturePreview.size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        .saturation(isOn ? 1 : 0)
        .opacity(isOn ? 1 : 0.6)
        .animation(reduceMotion ? nil : .smooth, value: isOn)
        .onChange(of: isOn) {
            if isOn {
                playback += 1
            } else {
                withAnimation(reduceMotion ? nil : .smooth) { step = 0 }
            }
        }
        .onHover { inside in
            if inside, isOn, step == Self.lastStep { playback += 1 }
        }
        .task(id: playback) { await play() }
    }

    private var conflictStatus: Status { status(from: 0) }
    private var checkStatus: Status { status(from: 2) }

    private func status(from first: Int) -> Status {
        if step >= first + 2 { return .fixed }
        if step == first + 1 { return .working }
        return .broken
    }

    /// Both sides share one stack that closes up as they fade, so the lines read as merging into
    /// one rather than being swapped. The stack is as tall as a glyph, so the row keeps its height
    /// in every step.
    private var conflictRow: some View {
        let isResolved = conflictStatus == .fixed
        return HStack(spacing: 6) {
            glyph(
                symbol(for: conflictStatus, broken: "exclamationmark.triangle.fill", working: Self.conflictSymbolName),
                color: color(for: conflictStatus, broken: .orange), isWorking: conflictStatus == .working
            )
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.tint)
                    .frame(width: isResolved ? Self.conflictWidth : Self.sideWidths.ours, height: isResolved ? 4 : Self.sideHeight)
                    .offset(y: isResolved ? 0 : -(Self.sideHeight + Self.sideGap) / 2)
                    .opacity(isResolved ? 0 : 1)
                Capsule()
                    .fill(.orange)
                    .frame(width: isResolved ? Self.conflictWidth : Self.sideWidths.theirs, height: isResolved ? 4 : Self.sideHeight)
                    .offset(y: isResolved ? 0 : (Self.sideHeight + Self.sideGap) / 2)
                    .opacity(isResolved ? 0 : 1)
                Capsule()
                    .fill(.tertiary)
                    .frame(width: Self.conflictWidth, height: 4)
                    .opacity(isResolved ? 1 : 0)
            }
            .frame(height: 12)
        }
    }

    private func glyph(_ symbol: String, color: AnyShapeStyle, isWorking: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .contentTransition(.symbolEffect(.replace))
            .symbolEffect(.pulse, isActive: isWorking && !reduceMotion)
            .frame(width: 12)
    }

    private func symbol(for status: Status, broken: String, working: String) -> String {
        switch status {
        case .broken: broken
        case .working: working
        case .fixed: "checkmark.circle.fill"
        }
    }

    private func color(for status: Status, broken: Color) -> AnyShapeStyle {
        switch status {
        case .broken: AnyShapeStyle(broken)
        case .working: AnyShapeStyle(.tint)
        case .fixed: AnyShapeStyle(.green)
        }
    }

    private func play() async {
        guard playback > 0, isOn else { return }
        if reduceMotion {
            step = Self.lastStep
            return
        }
        withAnimation(.smooth(duration: 0.2)) { step = 0 }
        for next in 1...Self.lastStep {
            // The agent's turn is held longer than the wait before it, since a fix takes a while.
            do { try await Task.sleep(for: next.isMultiple(of: 2) ? .milliseconds(900) : .milliseconds(450)) } catch { return }
            guard isOn else { return }
            withAnimation(Motion.selection) { step = next }
        }
    }
}

/// The menu bar in miniature. The islands glyph gives way to the activity, which then opens to show
/// an agent waiting for approval with its two buttons. It plays when the feature is turned on and
/// again on hover. Off, it waits in gray.
struct LiveActivityFeaturePreview: View {
    static let symbolName = "menubar.rectangle"

    let isOn: Bool
    @State private var step: Int
    @State private var playback = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isOn: Bool) {
        self.isOn = isOn
        // Opened with the feature on, the activity shows open instead of playing every time.
        _step = State(initialValue: isOn ? Self.lastStep : 0)
    }

    /// The glyph alone, then the activity in the menu bar, then opened.
    private static let lastStep = 2

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous)
        VStack(alignment: .trailing, spacing: 6) {
            menuBar
            if step == Self.lastStep {
                expanded
                    .transition(.scale(scale: 0.6, anchor: .topTrailing).combined(with: .opacity))
            }
        }
        .padding(8)
        .frame(width: OrchestratorFeaturePreview.size.width, height: OrchestratorFeaturePreview.size.height, alignment: .topTrailing)
        .background(Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        .saturation(isOn ? 1 : 0)
        .opacity(isOn ? 1 : 0.6)
        .animation(reduceMotion ? nil : .smooth, value: isOn)
        .onChange(of: isOn) {
            if isOn {
                playback += 1
            } else {
                withAnimation(reduceMotion ? nil : .smooth) { step = 0 }
            }
        }
        .onHover { inside in
            if inside, isOn, step == Self.lastStep { playback += 1 }
        }
        .task(id: playback) { await play() }
    }

    private var menuBar: some View {
        HStack(spacing: 6) {
            Capsule().fill(.quaternary).frame(width: 18, height: 4)
            Capsule().fill(.quaternary).frame(width: 12, height: 4)
            Spacer(minLength: 0)
            if step == 0 {
                Image(.menuBarIslands)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: 8)
                    .foregroundStyle(.secondary)
                    .transition(.blurReplace)
            } else {
                HStack(spacing: 4) {
                    Circle().fill(.orange).frame(width: 5, height: 5)
                    Capsule().fill(.secondary).frame(width: 22, height: 3)
                }
                .padding(.horizontal, 6)
                .frame(height: 12)
                .background(.quaternary, in: .capsule)
                .transition(.blurReplace)
            }
            Capsule().fill(.quaternary).frame(width: 14, height: 4)
        }
        .frame(height: 14)
    }

    private var expanded: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.orange)
                Capsule().fill(.secondary).frame(width: 48, height: 4)
            }
            Capsule().fill(.tertiary).frame(width: 70, height: 3)
            HStack(spacing: 4) {
                Capsule().fill(.quaternary).frame(width: 34, height: 11)
                Capsule().fill(.tint).frame(width: 34, height: 11)
            }
        }
        .padding(8)
        .frame(width: 100, alignment: .leading)
        .background(.background.secondary, in: shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
    }

    private func play() async {
        guard playback > 0, isOn else { return }
        if reduceMotion {
            step = Self.lastStep
            return
        }
        withAnimation(.smooth(duration: 0.2)) { step = 0 }
        for next in 1...Self.lastStep {
            do { try await Task.sleep(for: .milliseconds(next == 1 ? 450 : 700)) } catch { return }
            guard isOn else { return }
            withAnimation(Motion.selection) { step = next }
        }
    }
}

#if DEBUG
#Preview("Features") {
    FeatureSettingsView()
        .environment(AppModel.preview())
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 640)
}

#Preview("Features, on, dark") {
    let model = AppModel.preview()
    model.settings.orchestratorEnabled = true
    return FeatureSettingsView()
        .environment(model)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 640)
        .preferredColorScheme(.dark)
}

#Preview("Smart Suggestions card: off, on, unavailable") {
    let off = AppModel.preview()
    let on = AppModel.preview()
    on.settings.suggestionsEnabled = true
    let unavailable = AppModel.preview()
    unavailable.settings.suggestionsEnabled = true
    unavailable.makeSuggestionGenerator = { _ in
        FakeGenerator(reply: "", availability: .unavailable(reason: "Apple Intelligence is turned off in System Settings."))
    }
    return Form {
        ForEach([off, on, unavailable].indices, id: \.self) { index in
            let model = [off, on, unavailable][index]
            Section {
                FeatureCard(feature: .suggestions, settings: model.settings) {}
                    .environment(model)
            }
        }
    }
    .formStyle(.grouped)
    .fixedSize(horizontal: false, vertical: true)
    .frame(width: 640)
}

#Preview("Pull Request Fixes animation") {
    HStack(spacing: 16) {
        PullRequestFixesFeaturePreview(isOn: false)
        PullRequestFixesFeaturePreview(isOn: true)
    }
    .padding()
}

#Preview("Live Activity animation") {
    HStack(spacing: 16) {
        LiveActivityFeaturePreview(isOn: false)
        LiveActivityFeaturePreview(isOn: true)
    }
    .padding()
}

#Preview("Smart Suggestions animation") {
    HStack(spacing: 16) {
        SuggestionsFeaturePreview(isOn: false)
        SuggestionsFeaturePreview(isOn: true)
    }
    .padding()
}
#endif
