import SuggestionKit
import SwiftUI

/// An optional part of Archipel, turned on in the Features pane. A new feature starts off, so the
/// setting behind a new case must default to false. Fix Failing Checks is the exception: it was
/// there before it could be turned off.
enum Feature: String, CaseIterable, Identifiable {
    case orchestrator
    case suggestions
    case fixChecks
    case resolveConflicts

    var id: Self { self }

    var title: String {
        switch self {
        case .orchestrator: String(localized: "Orchestrator")
        case .suggestions: String(localized: "Smart Suggestions")
        case .fixChecks: String(localized: "Fix Failing Checks")
        case .resolveConflicts: String(localized: "Resolve Conflicts")
        }
    }

    var summary: String {
        switch self {
        case .orchestrator:
            String(localized: "Give a goal and a planner splits it into tasks, agents work through them and a reviewer checks their work. Experimental, expect bugs.")
        case .suggestions:
            String(localized: "Branches get real names, commits a message, sessions a title and notifications a plain sentence, written on this Mac by Apple Intelligence or by a model of one of your agents.")
        case .fixChecks:
            String(localized: "When a pull request's checks fail, one click pastes their logs and the open review comments into an agent's prompt, followed by your own instructions.")
        case .resolveConflicts:
            String(localized: "When a pull request conflicts with its base branch, one click sends an agent the conflicting files and how to bring the branch up to date, followed by your own instructions.")
        }
    }

    var symbolName: String {
        switch self {
        case .orchestrator: OrchestratorTab.symbolName
        case .suggestions: SuggestionsFeaturePreview.symbolName
        case .fixChecks: FixChecksFeaturePreview.symbolName
        case .resolveConflicts: ResolveConflictsFeaturePreview.symbolName
        }
    }

    var tint: Color {
        switch self {
        case .orchestrator: .indigo
        case .suggestions: .purple
        case .fixChecks: .orange
        case .resolveConflicts: .teal
        }
    }

    /// The setting that turns it on. It must default to false.
    var isOn: ReferenceWritableKeyPath<AppSettings, Bool> {
        switch self {
        case .orchestrator: \.orchestratorEnabled
        case .suggestions: \.suggestionsEnabled
        case .fixChecks: \.fixChecksEnabled
        case .resolveConflicts: \.resolveConflictsEnabled
        }
    }

    /// Kept as it was before the Features pane, so tests that launch with it still find it.
    var accessibilityIdentifier: String {
        switch self {
        case .orchestrator: "settings.orchestrator.enabled"
        case .suggestions: "settings.suggestions.enabled"
        case .fixChecks: "settings.fixChecks.enabled"
        case .resolveConflicts: "settings.resolveConflicts.enabled"
        }
    }

    /// Whether the feature has more to set than on and off, which an Options sheet shows.
    var hasOptions: Bool {
        switch self {
        case .orchestrator: true
        case .suggestions: true
        case .fixChecks: true
        case .resolveConflicts: true
        }
    }

    @ViewBuilder func preview(isOn: Bool) -> some View {
        switch self {
        case .orchestrator: OrchestratorFeaturePreview(isOn: isOn)
        case .suggestions: SuggestionsFeaturePreview(isOn: isOn)
        case .fixChecks: FixChecksFeaturePreview(isOn: isOn)
        case .resolveConflicts: ResolveConflictsFeaturePreview(isOn: isOn)
        }
    }

    @ViewBuilder var options: some View {
        switch self {
        case .orchestrator: OrchestratorSettingsView()
        case .suggestions: SuggestionsSettingsView()
        case .fixChecks: FixChecksSettingsView()
        case .resolveConflicts: ResolveConflictsSettingsView()
        }
    }

    /// What `unavailableReason(in:)` depends on, so the card asks again when it changes.
    func availabilityKey(_ settings: AppSettings) -> AnyHashable {
        switch self {
        case .orchestrator: AnyHashable(settings.orchestratorEnabled)
        case .suggestions: AnyHashable(settings.suggestionsAvailabilityKey)
        case .fixChecks: AnyHashable(settings.fixChecksEnabled)
        case .resolveConflicts: AnyHashable(settings.resolveConflictsEnabled)
        }
    }

    /// Why the feature, though on, cannot do its work right now. Shown under the card and nothing
    /// more: the switch stays usable, since the cause is often outside Archipel and passes.
    func unavailableReason(in model: AppModel) async -> String? {
        switch self {
        case .orchestrator: return nil
        case .suggestions: return await model.suggestionsUnavailableReason()
        case .fixChecks: return nil
        case .resolveConflicts: return nil
        }
    }
}

/// Optional features, one card each: name and switch, then what it does beside a picture of it.
struct FeatureSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var optionsFor: Feature?

    var body: some View {
        Form {
            ForEach(Feature.allCases) { feature in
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

/// A pull request's checks in miniature: one fails, is sent to an agent and comes back passing. It
/// plays when the feature is turned on and again on hover. Off, it waits in gray.
struct FixChecksFeaturePreview: View {
    static let symbolName = "wrench.adjustable"

    let isOn: Bool
    @State private var step: Int
    @State private var playback = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isOn: Bool) {
        self.isOn = isOn
        // Opened with the feature on, the check shows as fixed instead of playing every time.
        _step = State(initialValue: isOn ? Self.lastStep : 0)
    }

    /// Failing, then with the agent, then passing.
    private static let lastStep = 2
    private static let checkWidths: [CGFloat] = [52, 70, 40]
    private static let failingIndex = 1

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
                ForEach(Self.checkWidths.indices, id: \.self) { index in
                    let isFailing = index == Self.failingIndex
                    HStack(spacing: 6) {
                        Image(systemName: isFailing ? symbol : "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isFailing ? color : AnyShapeStyle(.green))
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.pulse, isActive: isFailing && step == 1 && !reduceMotion)
                            .frame(width: 12)
                        Capsule().fill(.tertiary).frame(width: Self.checkWidths[index], height: 4)
                    }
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

    private var symbol: String {
        switch step {
        case 0: "xmark.circle.fill"
        case 1: Self.symbolName
        default: "checkmark.circle.fill"
        }
    }

    private var color: AnyShapeStyle {
        switch step {
        case 0: AnyShapeStyle(.red)
        case 1: AnyShapeStyle(.tint)
        default: AnyShapeStyle(.green)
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
            // The agent's turn is held longer, since a fix takes a while.
            do { try await Task.sleep(for: next == 1 ? .milliseconds(600) : .milliseconds(1100)) } catch { return }
            guard isOn else { return }
            withAnimation(Motion.selection) { step = next }
        }
    }
}

/// A pull request's files in miniature: one conflicts, is sent to an agent and comes back merged. It
/// plays when the feature is turned on and again on hover. Off, it waits in gray.
struct ResolveConflictsFeaturePreview: View {
    static let symbolName = "arrow.triangle.merge"

    let isOn: Bool
    @State private var step: Int
    @State private var playback = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isOn: Bool) {
        self.isOn = isOn
        // Opened with the feature on, the conflict shows as resolved instead of playing every time.
        _step = State(initialValue: isOn ? Self.lastStep : 0)
    }

    /// Conflicted, then with the agent, then resolved.
    private static let lastStep = 2
    private static let fileWidths: [CGFloat] = [52, 70, 40]
    private static let conflictedIndex = 1
    /// The two sides of the conflict, thinner than a file's line so both fit in its height.
    private static let sideWidths: (ours: CGFloat, theirs: CGFloat) = (62, 44)
    private static let sideHeight: CGFloat = 2.5
    private static let sideGap: CGFloat = 1.5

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
                ForEach(Self.fileWidths.indices, id: \.self) { index in
                    if index == Self.conflictedIndex {
                        conflictedRow(width: Self.fileWidths[index])
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "doc")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 12)
                            Capsule().fill(.tertiary).frame(width: Self.fileWidths[index], height: 4)
                        }
                    }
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

    /// The glyph's frame is as tall as in the other rows, so the row keeps its height in every step.
    /// Both sides share one stack that closes up and one of them fades, so the lines read as
    /// merging into one rather than being swapped.
    private func conflictedRow(width: CGFloat) -> some View {
        let isResolved = step >= Self.lastStep
        return HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.pulse, isActive: step == 1 && !reduceMotion)
                .frame(width: 12)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.tint)
                    .frame(width: isResolved ? width : Self.sideWidths.ours, height: isResolved ? 4 : Self.sideHeight)
                    .offset(y: isResolved ? 0 : -(Self.sideHeight + Self.sideGap) / 2)
                    .opacity(isResolved ? 0 : 1)
                Capsule()
                    .fill(.orange)
                    .frame(width: isResolved ? width : Self.sideWidths.theirs, height: isResolved ? 4 : Self.sideHeight)
                    .offset(y: isResolved ? 0 : (Self.sideHeight + Self.sideGap) / 2)
                    .opacity(isResolved ? 0 : 1)
                Capsule()
                    .fill(.tertiary)
                    .frame(width: width, height: 4)
                    .opacity(isResolved ? 1 : 0)
            }
            .frame(height: 12)
        }
    }

    private var symbol: String {
        switch step {
        case 0: "exclamationmark.triangle.fill"
        case 1: Self.symbolName
        default: "checkmark.circle.fill"
        }
    }

    private var color: AnyShapeStyle {
        switch step {
        case 0: AnyShapeStyle(.orange)
        case 1: AnyShapeStyle(.tint)
        default: AnyShapeStyle(.green)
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
            // The agent's turn is held longer, since a merge takes a while.
            do { try await Task.sleep(for: next == 1 ? .milliseconds(600) : .milliseconds(1100)) } catch { return }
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

#Preview("Fix Failing Checks animation") {
    HStack(spacing: 16) {
        FixChecksFeaturePreview(isOn: false)
        FixChecksFeaturePreview(isOn: true)
    }
    .padding()
}

#Preview("Resolve Conflicts animation") {
    HStack(spacing: 16) {
        ResolveConflictsFeaturePreview(isOn: false)
        ResolveConflictsFeaturePreview(isOn: true)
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
