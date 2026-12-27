import AppIntents
import ArchipelCore
import SwiftUI
import WidgetKit

struct WorkspaceLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkspaceActivityAttributes.self) { context in
            ActivityBanner(state: context.state, row: Self.link, answer: Self.button)
                .widgetURL(Self.topLink(of: context.state))
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                // All in the bottom region, the only one that spans the width with or without a
                // camera housing to make room for.
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        ActivityHeader(state: state)
                        if !state.entries.isEmpty {
                            ActivityEntryList(state: state, row: Self.link, answer: Self.button)
                        }
                    }
                }
            } compactLeading: {
                ActivityCompactLeading(state: state)
            } compactTrailing: {
                ActivityCompactTrailing(state: state)
            } minimal: {
                ActivityMinimal(state: state)
            }
            .widgetURL(Self.topLink(of: state))
            .keylineTint(state.phase.tint)
        }
    }

    private static func link(to entry: WorkspaceActivityState.Entry, row: ActivityEntryRow) -> some View {
        Link(destination: WorkspaceActivityLink.url(for: entry.id)) { row }
    }

    private static func button(
        for answerable: WorkspaceActivityState.Answerable, allows: Bool, label: ActivityAnswerLabel
    ) -> some View {
        Button(intent: AnswerWorkspaceActivityIntent(
            sessionID: answerable.sessionID, token: answerable.token, allow: allows
        )) { label }
            .buttonStyle(.plain)
    }

    /// Where a click on the pill leads: whatever is most pressing. Nil when names are hidden, and
    /// the app then picks the session itself.
    private static func topLink(of state: WorkspaceActivityState) -> URL? {
        state.entries.first.map { WorkspaceActivityLink.url(for: $0.id) }
    }
}
