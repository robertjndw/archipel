import AgentKit
import ArchipelCore
import SwiftUI
import UISupport

/// The strip under the content area: subscription usage and the focused session's context on the
/// leading end, the agents across every island and the stay awake cup on the trailing end. It spans
/// the content column only, so the glass sidebar and the inspector keep running to the bottom of the
/// window.
struct StatusBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let settings = model.settings
        // The strip stays when every item is off: its height lines up with the island switcher.
        StatusBarStrip(items: AppSettings.StatusBarItem.allCases.filter(settings.shows)) { item in
            switch item {
            case .usage:
                // Once a minute is enough for "resets in" and for a window that has just reset.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    UsageItems(now: context.date)
                }
            case .context: ContextItem(showsModel: settings.shows(.model), showsContext: settings.shows(.context))
            // Drawn by the context slot, see StatusBarStrip.
            case .model: EmptyView()
            case .agents: AgentsItem()
            case .resources: ResourcesItem()
            case .stayAwake: StayAwakeButton()
            }
        }
        .frame(height: 2 * Chrome.bottomLineInset)
        .background(Chrome.windowSurface)
        // Over the whole strip, so a right-click between the items gets the menu too, as it does on
        // the menu bar or a toolbar.
        .accessibilityElement(children: .contain)
        .statusBarMenu(settings) {
            SettingsView.select(.appearance)
            openSettings()
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: settings.hiddenStatusBarItems)
        .modifier(StatusBarItemMotion())
        // Reaches up into the cards' bottom gap, so the items sit on the bottom line. The gap is
        // window surface like the bar, so nothing shows the overlap.
        .padding(.top, -Chrome.paneGap(for: model.settings.paneStyle))
    }
}

/// The trailing items grow toward the leading side, so an item that gains or loses text moves the
/// ones before it. Animated over the whole strip so they move together: an animation inside the
/// item only reaches the item, and its neighbours jump to their new places.
///
/// A modifier of its own, so a change in these values re-runs this and nothing else of the bar.
private struct StatusBarItemMotion: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // The whole summary, since reading a finished session changes nothing but its unread count.
        let agents = model.workspaceAttention
        content
            .animation(reduceMotion ? nil : Motion.disclosure, value: agents)
            .animation(reduceMotion ? nil : Motion.disclosure, value: model.resources.alerts.count)
    }
}

/// The status bar's layout without its data, shared with the live preview in Settings so the two
/// cannot drift apart.
struct StatusBarStrip<Item: View>: View {
    let items: [AppSettings.StatusBarItem]
    @ViewBuilder let item: (AppSettings.StatusBarItem) -> Item

    /// The model is part of the context item, so it never gets a slot of its own: the context slot
    /// stands in for it when only the model is on. One button and one popover for both.
    static func slots(for items: [AppSettings.StatusBarItem]) -> [AppSettings.StatusBarItem] {
        items.compactMap { entry in
            guard entry == .model else { return entry }
            return items.contains(.context) ? nil : .context
        }
    }

    var body: some View {
        let slots = Self.slots(for: items)
        HStack(spacing: 12) {
            HStack(spacing: 14) {
                ForEach(slots.filter(\.isLeading)) { entry in
                    item(entry).motionTransition(Self.transition, reduced: .fadeIn)
                }
            }
            // The first to give way, cut off at its end.
            .frame(minWidth: 0, alignment: .leading)
            .clipped()
            .layoutPriority(-1)
            Spacer(minLength: 8)
            ForEach(slots.filter { !$0.isLeading }) { entry in
                item(entry)
                    // Room rather than a hairline between the agents and the machine's items.
                    .padding(.trailing, entry == .agents ? 6 : 0)
                    .motionTransition(Self.transition, reduced: .fadeIn)
            }
        }
        .font(StatusBarMetrics.font)
        .monospacedDigit()
        // Extra room at the edges because the window's bottom corners are rounded.
        .padding(.horizontal, 14)
        // Takes the width it is given, even one its items don't fit in. A strip that insisted on
        // them would push the sidebar and the inspector out of a narrow window.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        .clipped()
    }

    private static var transition: AnyTransition { .opacity.combined(with: .scale(scale: 0.8)) }
}

private struct UsageItems: View {
    @Environment(AppModel.self) private var model
    let now: Date
    @State private var showsDetails = false

    var body: some View {
        let readings = model.agentRegistry.ordered(model.usage)
        Button {
            showsDetails.toggle()
        } label: {
            Group {
                if readings.isEmpty {
                    Text("Usage shows up after the first agent reply")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    HStack(spacing: 14) {
                        ForEach(readings, id: \.provider) { reading in
                            UsageItem(reading: reading, now: now, display: model.settings.usageDisplay, fill: model.settings.usageBarFill)
                        }
                    }
                }
            }
            // A plain button only takes clicks on drawn pixels, and the bars are a few points tall with
            // gaps between them. The shape has to sit on the label, not the button, and spans the
            // bar's full height so the whole strip around the usage is clickable.
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Show Usage Details")
        .accessibilityIdentifier("statusBar.usage")
        .popover(isPresented: $showsDetails, arrowEdge: .top) {
            UsageDetails(readings: readings)
        }
    }
}

struct UsageItem: View {
    @Environment(AppModel.self) private var model
    let reading: ProviderUsage
    let now: Date
    let display: AppSettings.UsageDisplay
    let fill: AppSettings.UsageBarFill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let subscription = UsageSubscription(reading.provider, in: model.agentRegistry)
        HStack(spacing: 6) {
            Image(symbol: subscription.symbolName)
            switch display {
            case .numbers:
                ForEach(reading.windows, id: \.windowMinutes) { window in
                    let percent = window.usedPercent(at: now)
                    HStack(spacing: 3) {
                        Text(window.shortLabel)
                            .foregroundStyle(.secondary)
                        Text("\(Int(percent.rounded()))%")
                            .foregroundStyle(UsageColor.style(for: percent, calm: .secondary))
                            .contentTransition(.numericText(value: percent.rounded()))
                            .animation(reduceMotion ? nil : Motion.change, value: Int(percent.rounded()))
                    }
                }
            case .bars:
                // Stacked like CodexBar's icon: the short window on top, a little thicker since it is
                // the one you hit first.
                VStack(spacing: 2) {
                    ForEach(Array(reading.windows.enumerated()), id: \.element.windowMinutes) { index, window in
                        UsageBar(usedPercent: window.usedPercent(at: now), fill: fill, height: index == 0 ? 4 : 3)
                    }
                }
                .frame(width: 44)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .help("\(subscription.name) usage")
        .accessibilityLabel("\(subscription.name) usage")
        .accessibilityValue(reading.windows.map { String(localized: "\($0.longLabel) \(Int($0.usedPercent(at: now).rounded())) percent") }.joined(separator: ", "))
    }
}

/// How the status bar presents one provider's limits, as the agent that reports them describes it.
private struct UsageSubscription {
    /// The agent the limits come from, which is asked to read them again.
    var adapter: (any AgentAdapter)?
    var name: String
    /// The agent logo the sidebar uses.
    var symbolName: String
    /// Nil for limits that only come in live, which have nothing to re-read.
    var refresh: UsageRefresh?

    /// A reading kept from an agent the app no longer offers still shows, under its provider's id.
    init(_ provider: UsageProvider, in registry: AgentRegistry) {
        let adapter = registry.adapter(forUsage: provider)
        let usage = adapter?.capabilities.usage
        self.adapter = adapter
        name = usage?.name ?? provider.rawValue.capitalized
        symbolName = adapter?.symbolName ?? "gauge.with.dots.needle.33percent"
        refresh = usage?.refresh
    }
}

enum StatusBarMetrics {
    /// Every item in the strip, and the previews that stand in for it, reads at this one size.
    static let font = Font.system(size: 11)
}

/// A capsule filled to what is used, or to what is left. The color always follows what is used, so a
/// nearly empty "remaining" bar turns red just like a nearly full "used" one.
struct UsageBar: View {
    let usedPercent: Double
    let fill: AppSettings.UsageBarFill
    let height: CGFloat
    /// The fill below 75%. Subscription limits use the tint; the context stays neutral.
    var calm: AnyShapeStyle = AnyShapeStyle(.tint)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let used = min(max(usedPercent, 0), 100)
        let filled = fill == .used ? used : 100 - used
        Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(UsageColor.style(for: used, calm: calm))
                        // A sliver at 0% would read as something being there, so an empty bar stays empty.
                        .frame(width: filled > 0 ? max(height, proxy.size.width * filled / 100) : 0)
                }
            }
            .frame(height: height)
            // The curve of the percentage beside it, so both parts of the reading arrive together.
            .animation(reduceMotion ? nil : Motion.change, value: filled)
    }
}

/// Orange from 75% and red from 90%, so a limit only stands out once it is worth watching.
enum UsageColor {
    static func style(for percent: Double, calm: some ShapeStyle) -> AnyShapeStyle {
        switch percent {
        case 90...: AnyShapeStyle(.red)
        case 75...: AnyShapeStyle(.orange)
        default: AnyShapeStyle(calm)
        }
    }
}

/// What a click on the usage shows: every window, when it resets, and whether the current pace runs out before then.
private struct UsageDetails: View {
    @Environment(AppModel.self) private var model
    let readings: [ProviderUsage]

    var body: some View {
        let settings = model.settings
        let reporters = model.agentRegistry.usageReporters
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 14) {
                if readings.isEmpty {
                    Text("No usage yet")
                        .font(.headline)
                    Text(Self.whenLimitsShowUp(reporters) + String(localized: " Accounts that pay per token have no limits to show."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // Limits written to disk can be looked for without a running session.
                    ForEach(reporters.filter { $0.capabilities.usage?.refresh != nil }, id: \.id) { adapter in
                        Button("Check \(adapter.capabilities.usage?.name ?? adapter.displayName) Again") { model.refreshUsage(of: adapter) }
                            .buttonStyle(.link)
                    }
                } else {
                    ForEach(readings, id: \.provider) { reading in
                        // Percentages have no fill setting, so the popover reads like the item that opened it.
                        ProviderDetails(reading: reading, now: context.date, fill: settings.usageDisplay == .bars ? settings.usageBarFill : .used)
                        if reading.provider != readings.last?.provider { Divider() }
                    }
                }
            }
            .padding(16)
            .frame(width: 320)
        }
    }
}

extension UsageDetails {
    /// "Claude reports its limits once a session has answered, Codex after its first turn."
    static func whenLimitsShowUp(_ reporters: [any AgentAdapter]) -> String {
        let parts = reporters.compactMap(\.capabilities.usage).enumerated().map { index, usage in
            index == 0 ? String(localized: "\(usage.name) reports its limits \(usage.firstReading)") : String(localized: "\(usage.name) \(usage.firstReading)")
        }
        return parts.isEmpty ? "" : parts.joined(separator: ", ") + "."
    }
}

private struct ProviderDetails: View {
    @Environment(AppModel.self) private var model
    let reading: ProviderUsage
    let now: Date
    let fill: AppSettings.UsageBarFill
    @State private var refreshes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let subscription = UsageSubscription(reading.provider, in: model.agentRegistry)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                // The status bar only shows the logo, so spell out the name here.
                Label(subscription.name, symbol: subscription.symbolName)
                    .font(.headline)
                Spacer()
                Text("Updated \(reading.updatedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let adapter = subscription.adapter, let refresh = subscription.refresh {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        if !reduceMotion { refreshes += 1 }
                        model.refreshUsage(of: adapter)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .symbolEffect(.rotate, value: refreshes)
                    .help("Read \(subscription.name)'s limits from \(refresh.source) again")
                }
            }
            ForEach(reading.windows, id: \.windowMinutes) { window in
                WindowDetails(window: window, now: now, fill: fill)
            }
        }
    }
}

private struct WindowDetails: View {
    let window: UsageWindow
    let now: Date
    let fill: AppSettings.UsageBarFill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let percent = window.usedPercent(at: now)
        // The digits roll toward the number on screen, which falls as usage rises when it says what is left.
        let shown = fill == .used ? percent : 100 - percent
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(window.longLabel) limit")
                Spacer()
                // Says the same thing the bar below shows.
                Text(fill == .used ? "\(Int(shown.rounded()))% used" : "\(Int(shown.rounded()))% left")
                    .monospacedDigit()
                    .foregroundStyle(UsageColor.style(for: percent, calm: .primary))
                    .contentTransition(.numericText(value: shown.rounded()))
                    .animation(reduceMotion ? nil : Motion.change, value: Int(shown.rounded()))
            }
            .font(.callout)
            UsageBar(usedPercent: percent, fill: fill, height: 6)
                .overlay(alignment: .leading) { paceMarker }
            Group {
                if let reset = resetText { Text(reset) }
                if let pace { Text(pace.text).foregroundStyle(pace.runsOut ? .orange : .secondary) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// A tick where the bar would be if usage were spread evenly over the window. A used bar past it,
    /// or a remaining bar short of it, means the limit is going faster than it refills.
    @ViewBuilder private var paceMarker: some View {
        if let elapsed = window.elapsedFraction(at: now), elapsed > 0, elapsed < 1 {
            let position = fill == .used ? elapsed : 1 - elapsed
            GeometryReader { proxy in
                Rectangle()
                    .fill(.primary.opacity(0.5))
                    .frame(width: 1.5, height: 10)
                    .offset(x: proxy.size.width * position - 0.75, y: -2)
            }
            .help("Even pace: \(Int((elapsed * 100).rounded()))% of the window has passed")
        }
    }

    private var resetText: String? {
        guard let resetsAt = window.resetsAt, resetsAt > now else { return nil }
        let relative = resetsAt.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
        let time = resetsAt.timeIntervalSince(now) < 20 * 60 * 60
            ? resetsAt.formatted(date: .omitted, time: .shortened)
            : resetsAt.formatted(.dateTime.weekday(.wide).hour().minute())
        return String(localized: "Resets \(time), \(relative)")
    }

    private var pace: (text: String, runsOut: Bool)? {
        // Projecting from a full window would say it ran out "0 seconds ago". The reset line above says when it is back.
        if window.usedPercent(at: now) >= 100 { return (String(localized: "The limit is reached until it resets"), true) }
        if let exhaustion = window.projectedExhaustion(at: now) {
            let relative = exhaustion.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
            return (String(localized: "At this pace it runs out \(relative), before the reset"), true)
        }
        guard window.elapsedFraction(at: now) != nil, window.usedPercent(at: now) > 0 else { return nil }
        return (String(localized: "At this pace it lasts until the reset"), false)
    }
}

/// What every agent is doing, across all islands, not only the one on screen.
private struct AgentsItem: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window

    var body: some View {
        let summary = model.workspaceAttention
        Button {
            window.selectNextNeedingAttention()
        } label: {
            AgentsLabel(summary: summary)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // Not disabled when nothing is waiting: that would dim the working count as well.
        .help(help(for: summary))
        .accessibilityLabel("Agents")
        .accessibilityValue(summary.accessibilityDescription.isEmpty ? String(localized: "None working") : summary.accessibilityDescription)
        .accessibilityIdentifier("statusBar.agents")
    }

    /// Where the click goes.
    private func help(for summary: AttentionSummary) -> LocalizedStringKey {
        switch summary.next {
        case .needsUser: "Go to the next session waiting for you (⇧⌘U)"
        case .failed: "Go to the next session stopped by an error (⇧⌘U)"
        case .unread: "Go to the next finished session (⇧⌘U)"
        case .working, nil: "Agents in all islands"
        }
    }
}

struct AgentsLabel: View {
    let summary: AttentionSummary
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            if summary.dominant == nil {
                Text("No agents working")
                    .foregroundStyle(.secondary)
                    .transition(swap)
            }
            if summary.working > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(.tint)
                        .breathing(isActive: appearsActive)
                        .accessibilityHidden(true)
                    Text("\(summary.working) working")
                        .contentTransition(.numericText(value: Double(summary.working)))
                        .animation(reduceMotion ? nil : Motion.disclosure, value: summary.working)
                }
                .foregroundStyle(.secondary)
                .transition(swap)
            }
            count(summary.needsAttention, "\(summary.needsAttention) waiting", symbol: "exclamationmark.circle.fill", color: StatusPulse.needsInput.color)
            count(summary.failed, "\(summary.failed) stopped", symbol: "exclamationmark.triangle.fill", color: StatusPulse.failed.color)
            count(summary.unread, "\(summary.unread) finished", symbol: "checkmark.circle.fill", color: StatusPulse.finished.color)
        }
        .lineLimit(1)
        .fixedSize()
    }

    /// Same symbols as in the Live Activity.
    @ViewBuilder
    private func count(_ value: Int, _ text: LocalizedStringKey, symbol: String, color: Color) -> some View {
        if value > 0 {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .foregroundStyle(color)
                Text(text)
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText(value: Double(value)))
                    .animation(reduceMotion ? nil : Motion.disclosure, value: value)
            }
            .transition(swap)
        }
    }

    /// "No agents working" and "1 working" take the same spot, so a plain fade shows both texts
    /// over each other for a moment.
    private var swap: AnyTransition {
        reduceMotion ? .fadeIn : AnyTransition(.blurReplace)
    }
}

#if DEBUG
private extension AppModel {
    static func previewNearLimit() -> AppModel {
        let model = AppModel.preview()
        model.usage = [
            ClaudeAdapter.usageProvider: ProviderUsage(
                provider: ClaudeAdapter.usageProvider,
                windows: [
                    UsageWindow(usedPercent: 96, windowMinutes: 300, resetsAt: .now.addingTimeInterval(40 * 60)),
                    UsageWindow(usedPercent: 78, windowMinutes: 7 * 24 * 60, resetsAt: .now.addingTimeInterval(2 * 86400)),
                ],
                updatedAt: .now
            ),
            CodexAdapter.usageProvider: ProviderUsage(
                provider: CodexAdapter.usageProvider,
                windows: [UsageWindow(usedPercent: 100, windowMinutes: 300, resetsAt: .now.addingTimeInterval(90 * 60))],
                updatedAt: .now.addingTimeInterval(-15 * 60)
            ),
        ]
        return model
    }
}

private func previewStatusBars() -> some View {
    // The fixture's focused Claude session is working, so its cache hides; this one has finished.
    let idle = AppModel.preview()
    idle.activeWindow.select(session: PreviewFixtures.reviewSessionID)
    let barsOnly = AppModel.preview()
    barsOnly.activeWindow.select(session: PreviewFixtures.reviewSessionID)
    barsOnly.settings.usageDisplay = .bars
    return VStack(spacing: 16) {
        StatusBar().previewEnvironment(AppModel.preview())
        StatusBar().previewEnvironment(idle)
        StatusBar().previewEnvironment(barsOnly)
        StatusBar().previewEnvironment(AppModel.previewNearLimit())
        StatusBar().previewEnvironment(AppModel.emptyPreview())
    }
    .frame(width: 760)
    .padding(.vertical)
}

#Preview("Status Bar") {
    previewStatusBars()
}

#Preview("Status Bar, Dark") {
    previewStatusBars()
        .preferredColorScheme(.dark)
}

#Preview("Agents") {
    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        ForEach([
            ("Nothing going on", AttentionSummary()),
            ("Working", AttentionSummary(working: 2)),
            ("Stopped by an error", AttentionSummary(failed: 1)),
            ("Finished, not seen", AttentionSummary(unread: 1)),
            ("All of it", AttentionSummary(needsAttention: 1, failed: 1, unread: 3, working: 2)),
        ], id: \.0) { name, summary in
            GridRow {
                Text(name).foregroundStyle(.secondary)
                AgentsLabel(summary: summary)
            }
        }
    }
    .font(.caption)
    .padding()
}

#Preview("Usage Items") {
    let low = PreviewFixtures.usage[ClaudeAdapter.usageProvider]!
    let high = AppModel.previewNearLimit().usage[ClaudeAdapter.usageProvider]!
    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
        GridRow {
            Text("Numbers").foregroundStyle(.secondary)
            UsageItem(reading: low, now: .now, display: .numbers, fill: .used)
            UsageItem(reading: high, now: .now, display: .numbers, fill: .used)
        }
        GridRow {
            Text("Bars, used").foregroundStyle(.secondary)
            UsageItem(reading: low, now: .now, display: .bars, fill: .used)
            UsageItem(reading: high, now: .now, display: .bars, fill: .used)
        }
        GridRow {
            Text("Bars, left").foregroundStyle(.secondary)
            UsageItem(reading: low, now: .now, display: .bars, fill: .remaining)
            UsageItem(reading: high, now: .now, display: .bars, fill: .remaining)
        }
    }
    .font(StatusBarMetrics.font)
    .padding()
    .environment(AppModel.preview())
}

#Preview("Usage Details") {
    let model = AppModel.preview()
    HStack(alignment: .top, spacing: 24) {
        UsageDetails(readings: model.agentRegistry.ordered(model.usage))
        UsageDetails(readings: model.agentRegistry.ordered(AppModel.previewNearLimit().usage))
        UsageDetails(readings: [])
    }
    .environment(model)
    .padding()
}
#endif
