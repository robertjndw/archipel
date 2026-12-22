import AppIntents
import ArchipelCore
import SwiftUI
import WidgetKit

struct WorkspaceLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkspaceActivityAttributes.self) { context in
            // On the Mac this is the banner the system drops below the menu bar for an update that
            // asks for attention. Archipel never sends one, but the system requires the view.
            ActivityBanner(state: context.state)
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
                            ActivityEntryList(state: state) { entry, row in
                                Link(destination: WorkspaceActivityLink.url(for: entry.id)) { row }
                            } answer: { answerable, allows, label in
                                Button(intent: AnswerWorkspaceActivityIntent(
                                    sessionID: answerable.sessionID, token: answerable.token, allow: allows
                                )) { label }
                                    .buttonStyle(.plain)
                            }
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

    /// Where a click on the pill leads: whatever is most pressing. Nil when names are hidden, and
    /// the app then picks the session itself.
    private static func topLink(of state: WorkspaceActivityState) -> URL? {
        state.entries.first.map { WorkspaceActivityLink.url(for: $0.id) }
    }
}
