import ArchipelCore
import SwiftUI
import UISupport

/// Next to a session's status while its agent has shells or other tasks running in the background.
/// Looks like `SubagentBadge` with a symbol in front, so the two read as a pair when both show.
struct BackgroundTaskBadge: View {
    let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if count > 0 {
            HStack(spacing: 2) {
                Image(systemName: "terminal")
                    .font(.system(size: 8, weight: .bold))
                Text(verbatim: "\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: .capsule)
            .fixedSize()
            .transition(reduceMotion ? .fadeIn : .scale(scale: 0.6).combined(with: .opacity))
            .help(Self.description(count))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.description(count))
        }
    }

    static func description(_ count: Int) -> String {
        count == 1 ? String(localized: "1 background task running") : String(localized: "\(count) background tasks running")
    }
}

#if DEBUG
#Preview {
    // Laid out like a session row: title, badges, then the status glyph.
    let running: SessionActivity = {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "tests")]), isBeingViewed: false)
        return activity
    }()
    let serving: SessionActivity = {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "server")]), isBeingViewed: false)
        activity.apply(.backgroundTasksAreServers(["server"]), isBeingViewed: false)
        return activity
    }()
    let failed: SessionActivity = {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFailed(message: "API Error: Rate limit reached"), isBeingViewed: false)
        return activity
    }()
    let rows: [(title: String, activity: SessionActivity, subagents: Int)] = [
        ("Run the test suite", running, 0),
        ("Start the dev server", serving, 0),
        ("Refactor the importer", SessionActivity(status: .working), 3),
        ("Migrate the database", failed, 0),
        ("Bump dependencies", SessionActivity(status: .finished, completedTurn: true), 0),
    ]
    VStack(alignment: .leading, spacing: 10) {
        ForEach(rows, id: \.title) { row in
            HStack(spacing: 7) {
                Image(systemName: "sparkle").foregroundStyle(.secondary).frame(width: 16)
                Text(row.title).font(.callout).lineLimit(1)
                Spacer(minLength: 4)
                BackgroundTaskBadge(count: row.activity.backgroundTasks)
                SubagentBadge(count: row.subagents)
                StatusGlyph(activity: row.activity)
            }
        }
    }
    .padding()
    .frame(width: 320)
}
#endif
