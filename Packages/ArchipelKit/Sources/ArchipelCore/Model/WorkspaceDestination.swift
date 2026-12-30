import Foundation

/// Where a palette entry takes the user.
public enum WorkspaceDestination: Hashable, Sendable {
    case island(Island.ID)
    case worktree(Worktree.ID)
    case session(Session.ID)
    /// An orchestrator run, by its id.
    case run(UUID)
}

public struct WorkspaceDestinationEntry: Equatable, Sendable {
    public var destination: WorkspaceDestination
    /// What the user sees and what is matched first.
    public var title: String
    /// Context such as "Island / Project / branch", matched after the title.
    public var subtitle: String

    public init(destination: WorkspaceDestination, title: String, subtitle: String) {
        self.destination = destination
        self.title = title
        self.subtitle = subtitle
    }
}

public extension Workspace {
    /// Every island, worktree, session and run in sidebar order: an island, then its worktrees, each followed by
    /// its sessions and runs. A run's title is in its own file, so the caller names it.
    func destinationEntries(runTitle: (UUID) -> String) -> [WorkspaceDestinationEntry] {
        var entries: [WorkspaceDestinationEntry] = []
        for island in islands {
            let count = island.projects.count
            entries.append(WorkspaceDestinationEntry(
                destination: .island(island.id),
                title: island.name,
                subtitle: count == 1 ? String(localized: "1 project") : String(localized: "\(count) projects")
            ))
            for project in island.projects {
                for worktree in project.worktrees {
                    let context = "\(island.name) / \(project.name)"
                    entries.append(WorkspaceDestinationEntry(
                        destination: .worktree(worktree.id),
                        title: worktree.displayName,
                        subtitle: context
                    ))
                    for session in worktree.sessions {
                        entries.append(WorkspaceDestinationEntry(
                            destination: .session(session.id),
                            title: session.displayTitle,
                            subtitle: "\(context) / \(worktree.displayName)"
                        ))
                    }
                    for run in worktree.orchestratorRunIDs {
                        entries.append(WorkspaceDestinationEntry(
                            destination: .run(run),
                            title: runTitle(run),
                            subtitle: "\(context) / \(worktree.displayName)"
                        ))
                    }
                }
            }
        }
        return entries
    }
}
