import ArchipelCore
import SwiftUI
import UISupport

/// Status bar icon for the resources popover. It only shows text when there is a warning: processes
/// left running by closed tabs, a worktree using a lot of memory, or a process busy for minutes.
struct ResourcesItem: View {
    @Environment(AppModel.self) private var model
    @State private var showsDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let alerts = model.resources.alerts
        Button {
            showsDetails.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: alerts.isEmpty ? "memorychip" : "exclamationmark.triangle.fill")
                    .foregroundStyle(alerts.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.orange))
                    .contentTransition(.symbolEffect(.replace))
                if let first = alerts.first {
                    Text(ResourceFormat.summary(of: first))
                        .foregroundStyle(.primary)
                    if alerts.count > 1 {
                        Text("+\(alerts.count - 1)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .lineLimit(1)
            .fixedSize()
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            // The status bar moves its neighbours on this same curve, see StatusBarItemMotion.
            .animation(reduceMotion ? nil : Motion.disclosure, value: alerts.isEmpty)
        }
        .buttonStyle(.plain)
        .help(alerts.isEmpty ? String(localized: "CPU and memory of your tabs") : alerts.map(ResourceFormat.detail).joined(separator: "\n"))
        .accessibilityLabel("Resources")
        .accessibilityValue(alerts.isEmpty ? String(localized: "No warnings") : alerts.map(ResourceFormat.detail).joined(separator: ", "))
        .popover(isPresented: $showsDetails, arrowEdge: .top) {
            ResourcesPopover()
        }
    }
}

enum ResourceFormat {
    static func memory(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .memory, spellsOutZero: false))
    }

    static func cpu(_ percent: Double?) -> String {
        guard let percent else { return "-" }
        return percent < 0.5 ? "0%" : "\(Int(percent.rounded()))%"
    }

    static func summary(of alert: ResourceMonitor.Alert) -> String {
        switch alert {
        case .leftovers(let count): String(localized: "\(count) left running")
        case .memory(let name, let bytes): "\(name) \(memory(bytes))"
        case .cpu(let label, let percent): String(localized: "\(label) \(cpu(percent)) CPU")
        }
    }

    static func detail(of alert: ResourceMonitor.Alert) -> String {
        switch alert {
        case .leftovers(let count):
            count == 1 ? String(localized: "A process is still running after its tab closed") : String(localized: "\(count) processes are still running after their tabs closed")
        case .memory(let name, let bytes):
            String(localized: "\(name) uses \(memory(bytes)) of memory")
        case .cpu(let label, let percent):
            String(localized: "\(label) has used \(cpu(percent)) CPU for over \(Int(ResourceMonitor.cpuWarningDuration / 60)) minutes")
        }
    }
}

// MARK: Popover

private enum ResourceSort: String {
    case name, cpu, memory
}

/// Usage per project, worktree and tab. Rows start collapsed, so the popover opens with one line
/// per project and you expand the ones you want to look at.
private struct ResourcesPopover: View {
    @Environment(AppModel.self) private var model
    /// The window whose status bar this is. Nil in Settings, which draws the status bar as a preview.
    @Environment(WindowModel.self) private var window: WindowModel?
    @AppStorage("resources.sort") private var sort: ResourceSort = .memory
    /// Expanded rows, keyed by project, worktree, tab or leftover id.
    @State private var expanded: Set<UUID> = []
    @State private var rowsHeight: CGFloat?
    /// The usage the rows are sorted by while the pointer is over them. A new reading then changes
    /// the numbers but not the order, so no row moves away from under a click.
    @State private var heldUsage: [Session.ID: ResourceMonitor.Usage]?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let projects = projectGroups
        let leftovers = model.resources.leftovers
        VStack(alignment: .leading, spacing: 0) {
            summary(projects: projects, leftovers: leftovers)
            Divider()
            columnHeader
            Divider()
            ScrollView {
                // Not lazy: a lazy stack reports a height change in steps, so the popover and the
                // rows below an opening section would stutter. A few dozen rows is all it ever holds.
                VStack(alignment: .leading, spacing: 0) {
                    if !leftovers.isEmpty {
                        LeftoversRows(leftovers: leftovers, isExpanded: binding(for: Self.leftoversID))
                        Divider()
                    }
                    if projects.isEmpty, leftovers.isEmpty {
                        Text("Nothing is running in your tabs")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                    }
                    ForEach(projects) { project in
                        projectRows(project)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // The first measurement lands before the popover is shown and must not animate,
                    // or it would open at the cap and shrink.
                    let animation = rowsHeight == nil || reduceMotion ? nil : Motion.disclosure
                    withTransaction(Transaction(animation: animation)) { rowsHeight = height }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onHover { heldUsage = $0 ? model.resources.sessions : nil }
            // A scroll view takes all the height it is offered, so give it the rows' height or the
            // popover never shrinks. Past the cap it scrolls.
            .modifier(AnimatedHeight(height: min(rowsHeight ?? Self.maxRowsHeight, Self.maxRowsHeight)))
            Divider()
            ResourceRow(level: 0) {
                Text("Archipel and its terminals")
                    .foregroundStyle(.secondary)
            } metrics: {
                MetricPair(cpu: model.resources.app.cpu, memory: model.resources.app.memory)
            }
        }
        .frame(width: 400)
        .font(.callout)
        .monospacedDigit()
        // Here rather than in the chevron's action: mouse clicks can skip a withAnimation in a
        // Button action. Covers the chevron's rotation and the rows below sliding too.
        .animation(reduceMotion ? nil : Motion.disclosure, value: expanded)
        // Only a click on a column header moves rows, not every new reading.
        .animation(reduceMotion ? nil : Motion.disclosure, value: sort)
        .onAppear { model.resources.isWatched = true }
        .onDisappear { model.resources.isWatched = false }
    }

    private static let leftoversID = UUID()
    private static let maxRowsHeight: CGFloat = 420

    private func summary(projects: [ProjectGroup], leftovers: [ResourceMonitor.Leftover]) -> some View {
        let memory = projects.reduce(0) { $0 + $1.memory } + leftovers.reduce(0) { $0 + $1.usage.memory }
        let cpu = projects.reduce(0) { $0 + $1.cpu } + leftovers.reduce(0) { $0 + $1.usage.cpu }
        return HStack(alignment: .firstTextBaseline, spacing: 16) {
            SummaryMetric(symbol: "cpu", label: "CPU") {
                Text(ResourceFormat.cpu(cpu))
                    .fontWeight(.medium)
                    .contentTransition(.numericText(value: cpu))
            }
            SummaryMetric(symbol: "memorychip", label: "Memory") {
                Text("\(Text(ResourceFormat.memory(memory)).fontWeight(.medium)) \(Text("of \(ResourceFormat.memory(ProcessInfo.processInfo.physicalMemory))").foregroundStyle(.secondary))")
                    .contentTransition(.numericText(value: Double(memory)))
            }
            Spacer()
        }
        .animation(reduceMotion ? nil : Motion.change, value: cpu)
        .animation(reduceMotion ? nil : Motion.change, value: memory)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .help("Memory is the footprint Activity Monitor shows. CPU above 100% means more than one core is busy.")
    }

    private var columnHeader: some View {
        HStack(spacing: 8) {
            sortButton("Name", .name)
            Spacer()
            sortButton("CPU", .cpu)
                .frame(width: MetricPair.cpuWidth, alignment: .trailing)
            sortButton("Mem", .memory)
                .frame(width: MetricPair.memoryWidth, alignment: .trailing)
            Color.clear.frame(width: resourceRowGutter, height: 1)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func sortButton(_ title: String, _ option: ResourceSort) -> some View {
        Button { sort = option } label: {
            HStack(spacing: 2) {
                Text(title)
                // Name runs A to Z, the numbers run largest first.
                if sort == option {
                    Image(systemName: option == .name ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.bold))
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityValue(sort == option ? (option == .name ? String(localized: "Sorted ascending") : String(localized: "Sorted descending")) : "")
        .accessibilityAddTraits(sort == option ? .isSelected : [])
        .buttonStyle(.plain)
        .fontWeight(sort == option ? .semibold : .regular)
        .foregroundStyle(sort == option ? .primary : .secondary)
    }

    @ViewBuilder private func projectRows(_ project: ProjectGroup) -> some View {
        let isExpanded = binding(for: project.id)
        ResourceRow(level: 0, isExpanded: isExpanded) {
            Text(project.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } metrics: {
            MetricPair(cpu: project.cpu, memory: project.memory)
        }
        if isExpanded.wrappedValue {
            VStack(spacing: 0) {
                ForEach(project.worktrees) { worktree in
                    worktreeRows(worktree)
                }
            }
            .motionTransition(.disclosure, reduced: .fadeIn)
        }
        Divider()
    }

    @ViewBuilder private func worktreeRows(_ group: WorktreeGroup) -> some View {
        let isExpanded = binding(for: group.id)
        ResourceRow(level: 1, isExpanded: isExpanded, action: { (window ?? model.activeWindow).select(worktree: group.id) }) {
            Text(group.worktree.displayName)
                .lineLimit(1)
        } metrics: {
            Sparkline(values: model.resources.memoryHistory[group.id] ?? [])
                .frame(width: 44, height: 12)
            MetricPair(cpu: group.cpu, memory: group.memory, warnsAbove: ResourceMonitor.memoryWarning)
        }
        .help("Show this worktree")
        if isExpanded.wrappedValue {
            VStack(spacing: 0) {
                ForEach(group.sessions) { entry in
                    sessionRows(entry)
                }
            }
            .motionTransition(.disclosure, reduced: .fadeIn)
        }
    }

    @ViewBuilder private func sessionRows(_ entry: SessionGroup) -> some View {
        let isExpanded = binding(for: entry.id)
        ResourceRow(
            level: 2,
            isExpanded: entry.usage.processes.isEmpty ? nil : isExpanded,
            action: { (window ?? model.activeWindow).select(session: entry.id) }
        ) {
            HStack(spacing: 6) {
                Circle()
                    .fill(entry.usage.processes.contains(where: \.isHot) ? AnyShapeStyle(.orange) : AnyShapeStyle(.green))
                    .frame(width: 6, height: 6)
                Text(entry.title)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                BackgroundTaskBadge(count: model.activity(for: entry.id).backgroundTasks)
                SubagentBadge(count: model.activity(for: entry.id).subagents.count)
            }
        } metrics: {
            MetricPair(cpu: entry.usage.cpu, memory: entry.usage.memory)
                .foregroundStyle(.secondary)
        }
        .help("Show this tab")
        if isExpanded.wrappedValue {
            VStack(spacing: 0) {
                ForEach(sorted(entry.usage.processes, by: entry.ranked)) { process in
                    ProcessRowView(row: process, level: 3, owner: entry.title)
                }
            }
            .motionTransition(.disclosure, reduced: .fadeIn)
        }
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } }
        )
    }

    // MARK: Grouping and sorting

    private var projectGroups: [ProjectGroup] {
        let usage = model.resources.sessions
        func group(_ id: Session.ID, title: String) -> SessionGroup? {
            usage[id].map { SessionGroup(id: id, title: title, usage: $0, ranked: heldUsage?[id] ?? $0) }
        }
        var groups: [ProjectGroup] = []
        for island in model.workspace.islands {
            for project in island.projects {
                let worktrees: [WorktreeGroup] = project.worktrees.compactMap { worktree in
                    let sessions = worktree.sessions.compactMap { session in
                        group(session.id, title: session.displayTitle)
                    } + worktree.orchestratorRunIDs.compactMap { run in
                        group(run, title: model.runTitle(run))
                    }
                    guard !sessions.isEmpty else { return nil }
                    return WorktreeGroup(worktree: worktree, sessions: sorted(sessions, name: \.title, cpu: \.ranked.cpu, memory: \.ranked.memory))
                }
                guard !worktrees.isEmpty else { continue }
                groups.append(ProjectGroup(id: project.id, name: project.name,
                                           worktrees: sorted(worktrees, name: \.worktree.displayName, cpu: \.rankedCPU, memory: \.rankedMemory)))
            }
        }
        return sorted(groups, name: \.name, cpu: \.rankedCPU, memory: \.rankedMemory)
    }

    private func sorted<T>(_ items: [T], name: KeyPath<T, String>, cpu: KeyPath<T, Double>, memory: KeyPath<T, UInt64>) -> [T] {
        switch sort {
        case .name: items.sorted { $0[keyPath: name].localizedStandardCompare($1[keyPath: name]) == .orderedAscending }
        case .cpu: items.sorted { $0[keyPath: cpu] > $1[keyPath: cpu] }
        case .memory: items.sorted { $0[keyPath: memory] > $1[keyPath: memory] }
        }
    }

    private func sorted(_ processes: [ResourceMonitor.ProcessRow], by usage: ResourceMonitor.Usage) -> [ResourceMonitor.ProcessRow] {
        let held = Dictionary(usage.processes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func ranked(_ process: ResourceMonitor.ProcessRow) -> ResourceMonitor.ProcessRow { held[process.id] ?? process }
        return switch sort {
        case .name: processes.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        case .cpu: processes.sorted { (ranked($0).cpu ?? 0) > (ranked($1).cpu ?? 0) }
        case .memory: processes.sorted { ranked($0).memory > ranked($1).memory }
        }
    }
}

private struct ProjectGroup: Identifiable {
    var id: Project.ID
    var name: String
    var worktrees: [WorktreeGroup]
    var memory: UInt64 { worktrees.reduce(0) { $0 + $1.memory } }
    var cpu: Double { worktrees.reduce(0) { $0 + $1.cpu } }
    var rankedMemory: UInt64 { worktrees.reduce(0) { $0 + $1.rankedMemory } }
    var rankedCPU: Double { worktrees.reduce(0) { $0 + $1.rankedCPU } }
}

private struct WorktreeGroup: Identifiable {
    var worktree: Worktree
    var sessions: [SessionGroup]
    var id: Worktree.ID { worktree.id }
    var memory: UInt64 { sessions.reduce(0) { $0 + $1.usage.memory } }
    var cpu: Double { sessions.reduce(0) { $0 + $1.usage.cpu } }
    var rankedMemory: UInt64 { sessions.reduce(0) { $0 + $1.ranked.memory } }
    var rankedCPU: Double { sessions.reduce(0) { $0 + $1.ranked.cpu } }
}

/// A session or a run.
private struct SessionGroup: Identifiable {
    var id: Session.ID
    var title: String
    var usage: ResourceMonitor.Usage
    /// What it is sorted by: `usage`, or an earlier reading while the order is held.
    var ranked: ResourceMonitor.Usage
}

// MARK: Rows

/// Room for a row's quit button, kept on every row so the metric columns line up.
private let resourceRowGutter: CGFloat = 16

/// A number in the summary line with its symbol in front. VoiceOver reads it as "CPU, 12%".
private struct SummaryMetric<Value: View>: View {
    var symbol: String
    var label: LocalizedStringKey
    @ViewBuilder var value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(label))
            value
        }
        .accessibilityElement(children: .combine)
    }
}

/// A fixed height that is laid out again on every animation frame. A plain `frame(height:)` only
/// animates the drawing, so the popover window would jump to its new size while the rows still slide.
private struct AnimatedHeight: ViewModifier, Animatable {
    var height: CGFloat

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func body(content: Content) -> some View {
        content.frame(height: height)
    }
}

/// One line of the tree: indent, an optional disclosure chevron, the name, then the metric columns.
/// `action` makes the name clickable; the chevron always only folds.
private struct ResourceRow<Label: View, Metrics: View, Trailing: View>: View {
    let level: Int
    var isExpanded: Binding<Bool>?
    var action: (() -> Void)?
    @ViewBuilder let label: Label
    @ViewBuilder let metrics: Metrics
    @ViewBuilder let trailing: Trailing
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                if let isExpanded {
                    Button {
                        isExpanded.wrappedValue.toggle()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                            .frame(width: 12, height: 16)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded.wrappedValue ? "Collapse" : "Expand")
                } else {
                    Color.clear.frame(width: 12, height: 1)
                }
                if let action {
                    Button(action: action) { label.contentShape(.rect) }
                        .buttonStyle(.plain)
                } else {
                    label
                }
            }
            .padding(.leading, CGFloat(level) * 14)
            Spacer(minLength: 8)
            metrics
            trailing
                .frame(width: resourceRowGutter)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        // One style at two opacities, which is sure to fade; two erased styles may just swap.
        .background(.quinary.opacity(isHovered && action != nil ? 1 : 0))
        .contentShape(.rect)
        .onHover { hovering in withAnimation(reduceMotion ? nil : Motion.hover) { isHovered = hovering } }
    }
}

extension ResourceRow where Trailing == EmptyView {
    init(level: Int, isExpanded: Binding<Bool>? = nil, action: (() -> Void)? = nil,
         @ViewBuilder label: () -> Label, @ViewBuilder metrics: () -> Metrics) {
        self.init(level: level, isExpanded: isExpanded, action: action, label: label, metrics: metrics, trailing: { EmptyView() })
    }
}

private struct LeftoversRows: View {
    @Environment(AppModel.self) private var model
    let leftovers: [ResourceMonitor.Leftover]
    @Binding var isExpanded: Bool
    @State private var confirmingQuitAll = false

    var body: some View {
        let count = leftovers.reduce(0) { $0 + $1.usage.processes.count }
        VStack(spacing: 0) {
            ResourceRow(level: 0, isExpanded: $isExpanded) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(count == 1 ? "1 process left running" : "\(count) processes left running")
                        .fontWeight(.medium)
                    Button("Quit All") { confirmingQuitAll = true }
                        .controlSize(.mini)
                    Button("Ignore All") {
                        model.resources.ignore(leftovers.flatMap { $0.usage.processes.map(\.id) })
                    }
                    .controlSize(.mini)
                    .help("Keep them running and stop warning about them")
                }
            } metrics: {
                MetricPair(cpu: leftovers.reduce(0) { $0 + $1.usage.cpu }, memory: leftovers.reduce(0) { $0 + $1.usage.memory })
            }
            .help("Still running after the tab that started them closed")
            .confirmationDialog(
                count == 1 ? "Quit 1 process?" : "Quit \(count) processes?",
                isPresented: $confirmingQuitAll
            ) {
                Button("Quit", role: .destructive) {
                    model.resources.quit(leftovers.flatMap { $0.usage.processes.map(\.id) })
                }
            } message: {
                Text("They are asked to stop, and killed if they don't.")
            }
            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(leftovers) { leftover in
                        ResourceRow(level: 1) {
                            Text(leftover.origin)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } metrics: {
                            MetricPair(cpu: leftover.usage.cpu, memory: leftover.usage.memory)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(leftover.usage.processes) { process in
                            ProcessRowView(row: process, level: 2, owner: leftover.origin,
                                           onIgnore: { model.resources.ignore([process.id]) })
                        }
                    }
                }
                .motionTransition(.disclosure, reduced: .fadeIn)
            }
        }
        .background(.orange.opacity(0.12))
    }
}

private struct ProcessRowView: View {
    @Environment(AppModel.self) private var model
    let row: ResourceMonitor.ProcessRow
    let level: Int
    let owner: String
    /// Set for leftovers, which can be kept running instead of quit.
    var onIgnore: (() -> Void)?
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirming = false

    var body: some View {
        ResourceRow(level: level) {
            HStack(spacing: 6) {
                Text(row.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Text(verbatim: "\(row.id.pid)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if row.isHot {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(.orange)
                        .help("Above \(Int(ResourceMonitor.cpuWarning))% CPU for over \(Int(ResourceMonitor.cpuWarningDuration / 60)) minutes")
                }
                if let onIgnore, isHovered {
                    Button("Ignore", action: onIgnore)
                        .controlSize(.mini)
                        .help("Keep \(row.label) running and stop warning about it")
                }
            }
        } metrics: {
            MetricPair(cpu: row.cpu, memory: row.memory)
                .foregroundStyle(.secondary)
        } trailing: {
            Button {
                if row.isForeground { confirming = true } else { model.resources.quit([row.id]) }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            // Hidden rather than removed so the columns do not shift under the pointer.
            .opacity(isHovered || confirming ? 1 : 0)
            .help("Quit \(row.label)")
            .accessibilityLabel("Quit \(row.label)")
        }
        .onHover { hovering in withAnimation(reduceMotion ? nil : Motion.hover) { isHovered = hovering } }
        .contextMenu {
            if let onIgnore { Button("Ignore", action: onIgnore) }
        }
        .confirmationDialog("Quit “\(row.label)”?", isPresented: $confirming) {
            Button("Quit", role: .destructive) { model.resources.quit([row.id]) }
        } message: {
            switch row.role {
            case .helper: Text("\(owner) is using it and may not work without it.")
            case .command: Text("\(owner) is running it. The command stops, the tab stays open.")
            case .program, .background: Text("\(owner) is running it, so the tab stops too.")
            }
        }
    }
}

private struct MetricPair: View {
    static let cpuWidth: CGFloat = 40
    static let memoryWidth: CGFloat = 64
    let cpu: Double?
    let memory: UInt64
    var warnsAbove: UInt64?

    var body: some View {
        HStack(spacing: 8) {
            Text(ResourceFormat.cpu(cpu))
                .frame(width: Self.cpuWidth, alignment: .trailing)
            Text(ResourceFormat.memory(memory))
                .foregroundStyle(warnsAbove.map { memory >= $0 } == true ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                .frame(width: Self.memoryWidth, alignment: .trailing)
        }
        .lineLimit(1)
    }
}

/// The shape of a worktree's recent memory. Scaled to its own range, so it shows a trend, not a size.
private struct Sparkline: View {
    let values: [UInt64]

    var body: some View {
        Canvas { context, size in
            guard values.count > 1, let low = values.min(), let high = values.max() else { return }
            let range = Double(high - low)
            var path = Path()
            for (index, value) in values.enumerated() {
                let x = size.width * Double(index) / Double(values.count - 1)
                // A flat line sits in the middle instead of on the floor.
                let fraction = range > 0 ? Double(value - low) / range : 0.5
                let point = CGPoint(x: x, y: size.height * (1 - fraction))
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .style(.secondary), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

#if DEBUG
private extension AppModel {
    static func previewResources(alerts: Bool) -> AppModel {
        let model = AppModel.preview()
        let gb: UInt64 = 1 << 30
        let mb: UInt64 = 1 << 20
        func row(_ pid: Int32, _ label: String, cpu: Double?, memory: UInt64, foreground: Bool = false, hot: Bool = false) -> ResourceMonitor.ProcessRow {
            ResourceMonitor.ProcessRow(
                id: ProcessIdentity(pid: pid, startTime: UInt64(pid)), label: label,
                cpu: cpu, memory: memory, role: foreground ? .program : .background, isHot: hot
            )
        }
        func usage(_ rows: [ResourceMonitor.ProcessRow]) -> ResourceMonitor.Usage {
            ResourceMonitor.Usage(processes: rows, cpu: rows.reduce(0) { $0 + ($1.cpu ?? 0) }, memory: rows.reduce(0) { $0 + $1.memory })
        }
        let claude = usage([
            row(4101, "claude", cpu: 12, memory: 420 * mb, foreground: true),
            row(4188, "node vite", cpu: alerts ? 96 : 4, memory: 310 * mb, hot: alerts),
        ])
        let codex = usage([
            row(5120, "codex", cpu: 3, memory: alerts ? 3 * gb + 700 * mb : 380 * mb, foreground: true),
            row(5133, "cargo build", cpu: nil, memory: 900 * mb),
        ])
        let review = usage([row(5240, "claude", cpu: 0.2, memory: 260 * mb, foreground: true)])
        let shell = usage([row(4302, "zsh", cpu: 0, memory: 6 * mb, foreground: true)])
        let leftovers = alerts
            ? [ResourceMonitor.Leftover(
                id: UUID(), origin: "fix/login-crash · Claude Code",
                usage: usage([row(6001, "node server.js", cpu: 1, memory: 140 * mb), row(6002, "esbuild", cpu: 0, memory: 40 * mb)])
            )]
            : []
        model.resources.showForPreview(
            sessions: [
                PreviewFixtures.claudeSessionID: claude,
                PreviewFixtures.shellSessionID: shell,
                PreviewFixtures.codexSessionID: codex,
                PreviewFixtures.reviewSessionID: review,
            ],
            leftovers: leftovers,
            app: ResourceMonitor.Usage(cpu: 6, memory: 640 * mb),
            alerts: alerts
                ? [.leftovers(count: 2), .memory(name: "feat/offline-mode", bytes: 4 * gb + 600 * mb), .cpu(label: "node vite", percent: 96)]
                : [],
            memoryHistory: [
                PreviewFixtures.mainWorktreeID: [600, 620, 650, 640, 700, 720, 736].map { $0 * mb },
                PreviewFixtures.featureWorktreeID: [1200, 1300, 1500, 1900, 2400, 3100, 4700].map { $0 * mb },
            ]
        )
        return model
    }
}

#Preview("Status Item") {
    VStack(alignment: .leading, spacing: 12) {
        ResourcesItem().environment(AppModel.previewResources(alerts: false))
        ResourcesItem().environment(AppModel.previewResources(alerts: true))
    }
    .font(StatusBarMetrics.font)
    .frame(height: 80)
    .padding()
}

#Preview("Popover") {
    ResourcesPopover()
        .environment(AppModel.previewResources(alerts: false))
}

#Preview("Popover, Warnings") {
    ResourcesPopover()
        .environment(AppModel.previewResources(alerts: true))
}

#Preview("Popover, Nothing Running") {
    ResourcesPopover()
        .environment(AppModel.emptyPreview())
}
#endif
