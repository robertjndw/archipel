import SwiftUI

/// An optional part of Archipel, turned on in the Features pane. Every feature starts off, so the
/// setting behind a new case must default to false.
enum Feature: String, CaseIterable, Identifiable {
    case orchestrator

    var id: Self { self }

    var title: String {
        switch self {
        case .orchestrator: "Orchestrator"
        }
    }

    var summary: String {
        switch self {
        case .orchestrator:
            "Give a goal and a planner splits it into tasks, agents work through them and a reviewer checks their work. Experimental, expect bugs."
        }
    }

    var symbolName: String {
        switch self {
        case .orchestrator: OrchestratorTab.symbolName
        }
    }

    var tint: Color {
        switch self {
        case .orchestrator: .indigo
        }
    }

    /// The setting that turns it on. It must default to false.
    var isOn: ReferenceWritableKeyPath<AppSettings, Bool> {
        switch self {
        case .orchestrator: \.orchestratorEnabled
        }
    }

    /// Kept as it was before the Features pane, so tests that launch with it still find it.
    var accessibilityIdentifier: String {
        switch self {
        case .orchestrator: "settings.orchestrator.enabled"
        }
    }

    /// Whether the feature has more to set than on and off, which an Options sheet shows.
    var hasOptions: Bool {
        switch self {
        case .orchestrator: true
        }
    }

    @ViewBuilder func preview(isOn: Bool) -> some View {
        switch self {
        case .orchestrator: OrchestratorFeaturePreview(isOn: isOn)
        }
    }

    @ViewBuilder var options: some View {
        switch self {
        case .orchestrator: OrchestratorSettingsView()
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
    }
}

/// A white symbol on a tinted tile, the way System Settings marks its panes.
private struct FeatureIcon: View {
    let feature: Feature

    var body: some View {
        Image(systemName: feature.symbolName)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(feature.tint.gradient, in: .rect(cornerRadius: Chrome.controlRadius, style: .continuous))
    }
}

/// The rest of a feature's settings, in a sheet so the pane stays short however many features
/// it lists.
private struct FeatureOptionsSheet: View {
    let feature: Feature
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        feature.options
            .frame(width: 560, height: 480)
            .navigationTitle("\(feature.title) Options")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.\(feature.rawValue).options.done")
                }
            }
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
#endif
