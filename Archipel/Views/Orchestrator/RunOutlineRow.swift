import ArchipelCore
import ChatUI
import SwiftUI
import UISupport

/// One row of the run's outline. An Equatable value from `RunOutline`, so a run that changes one
/// task redraws that task's row and no other.
struct RunOutlineRow: View, Equatable {
    let row: RunOutline.Row

    var body: some View {
        let isWorking = row.status == .working
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // A hidden line of text gives the glyph one line's height to center in and a baseline
            // to share with the title's first line, however many lines the title wraps to.
            Text(" ")
                .hidden()
                .frame(width: 18)
                .overlay { RunStatusGlyph(status: glyphStatus, restingSymbol: row.symbolName) }
            Text(row.title)
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                // The same band of light a chat's status line carries, so a task at work and the
                // chat it runs in read as the same thing.
                .shimmer(isActive: isWorking, base: isWorking ? .secondary : .primary, highlight: .primary)
            Spacer(minLength: 4)
            if let detail = row.detail {
                Text(detail)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.title)
        .accessibilityValue(row.status?.word ?? row.detail ?? "")
        .accessibilityCustomContent("Kind", row.id.kindName)
        .accessibilityIdentifier("orchestrator.item")
    }

    /// Rows that are not tasks show their own symbol while nothing about them needs a glance.
    private var glyphStatus: RunItemStatus? {
        guard row.symbolName != nil else { return row.status }
        switch row.status {
        case .done, .queued, nil: return nil
        default: return row.status
        }
    }
}

/// A milestone's name over its rows, with how many of its tasks are done.
struct RunOutlineSectionHeader: View {
    let title: String
    let progress: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let progress {
                Text(progress)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : Motion.disclosure, value: progress)
                    .accessibilityLabel(Self.spoken(progress))
            }
        }
        // A sidebar list lays its headers out wider than its rows, by the selection's inset. Taking
        // that back ends the count where the rows' details end, as in Settings' agent list.
        .padding(.trailing, 12)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// "2/4" reads as a date to VoiceOver.
    private static func spoken(_ progress: String) -> String {
        let parts = progress.split(separator: "/")
        guard parts.count == 2 else { return progress }
        return String(localized: "\(parts[0]) of \(parts[1]) done")
    }
}

/// Stands in for the plan while a run has none: a few empty task rows and a line saying what
/// goes there. While the planner is at work it shimmers the way a working row does.
struct RunPlanPlaceholder: View {
    let isDrafting: Bool

    /// Uneven, like task titles are.
    private static let widths: [CGFloat] = [132, 96, 116]

    /// With a line of text per row this gives the rows the list's own pitch, so the tasks that
    /// replace them land where they were instead of spreading out.
    private static let rowGap: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: Self.rowGap) {
                ForEach(Self.widths, id: \.self) { width in
                    HStack(spacing: 8) {
                        // The glyph's slot in `RunOutlineRow`.
                        Text(" ")
                            .hidden()
                            .frame(width: 18)
                            .overlay { RunStatusGlyph(status: .queued) }
                        Capsule()
                            .frame(maxWidth: width)
                            .frame(height: 8)
                            .shimmer(
                                isActive: isDrafting,
                                base: Color(nsColor: .quaternaryLabelColor),
                                highlight: Color(nsColor: .tertiaryLabelColor)
                            )
                    }
                }
            }
            .accessibilityHidden(true)
            Text(isDrafting ? "The planner is working out the tasks." : "Tasks appear here once the planner has a plan.")
                .font(.callout)
                .foregroundStyle(.tertiary)
                // A sidebar row keeps its text to one line unless told otherwise.
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("orchestrator.planPlaceholder")
        }
        .padding(.vertical, 4)
    }
}

#if DEBUG
#Preview("Plan Placeholder") {
    List {
        Section("Plan") { RunPlanPlaceholder(isDrafting: false) }
        Section("Plan") { RunPlanPlaceholder(isDrafting: true) }
    }
    .listStyle(.sidebar)
    .scrollContentBackground(.hidden)
    .frame(width: 260, height: 320)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Rows") {
    List {
        RunOutlineRow(row: .init(id: .planner, title: "Planner", status: .done, symbolName: "sparkles"))
        RunOutlineRow(row: .init(id: .task("T1"), title: "Add the schema", status: .done))
        RunOutlineRow(row: .init(id: .task("T2"), title: "Write the migration", status: .working))
        RunOutlineRow(row: .init(id: .task("T3"), title: "Backfill old rows", status: .needsUser(.permission), detail: "read-only"))
        RunOutlineRow(row: .init(id: .task("T4"), title: "Fix the index name", status: .queued, detail: "fix"))
        RunOutlineRow(row: .init(id: .review(milestoneID: "M1", round: 1), title: "Review", status: .done, symbolName: "checkmark.seal", detail: "2 findings"))
        RunOutlineRow(row: .init(id: .revision(1), title: "Plan revised", symbolName: "arrow.triangle.2.circlepath", detail: "+2 -1"))
    }
    .listStyle(.sidebar)
    .scrollContentBackground(.hidden)
    .frame(width: 280, height: 320)
    .background(Color(nsColor: .textBackgroundColor))
}
#endif
