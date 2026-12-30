import ArchipelCore
import Foundation

/// What stopping whole worktrees at once would cut short, and how the questions about it word that.
extension AppModel {
    func ongoingWork(in worktree: Worktree) -> OngoingWork {
        var work = OngoingWork()
        for session in worktree.sessions {
            work.addSession(
                titled: session.displayTitle,
                activity: activity(for: session.id),
                foregroundCommand: {
                    // "Its script" needs a tab to refer to, and here the name stands among others.
                    foregroundCommand(of: session.id).map { scriptSessions[session.id] == nil ? $0 : String(localized: "a project script") }
                },
                isUnseenAtWork: { unseenWork(of: session) != nil }
            )
        }
        for run in worktree.orchestratorRunIDs {
            let isAtWork = activity(for: run).hasWorkInFlight
            // A new run nobody has sent a goal to has nothing to lose.
            let isUnfinished = orchestrator.engine(for: run).map { $0.run.isActive && !$0.run.agentSessions.isEmpty } ?? false
            work.addRun(isActive: isAtWork || isUnfinished, isAtWork: isAtWork)
        }
        return work
    }

    /// The sessions and runs whose status says they are at work: the part of `ongoingWork` that
    /// SwiftUI can observe.
    func idsAtWork(in worktrees: [Worktree]) -> Set<Session.ID> {
        Set(worktrees.flatMap(\.attentionIDs).filter { activity(for: $0).hasWorkInFlight })
    }

    func ongoingWork(in worktrees: some Sequence<Worktree>) -> OngoingWork {
        worktrees.reduce(into: OngoingWork()) { $0.add(ongoingWork(in: $1)) }
    }
}

extension OngoingWork {
    /// "This stops an agent that is still working and npm run dev." Nil when nothing is.
    var stopWarning: String? {
        guard !isEmpty else { return nil }
        var parts: [String] = []
        switch agents {
        case 0: break
        case 1: parts.append(String(localized: "an agent that is still working"))
        default: parts.append(String(localized: "\(agents) agents that are still working"))
        }
        switch restingRuns {
        case 0: break
        case 1: parts.append(String(localized: "an Orchestrator run that isn't finished"))
        default: parts.append(String(localized: "\(restingRuns) Orchestrator runs that aren't finished"))
        }
        parts += commands
        switch unseen {
        case 0: break
        case 1: parts.append(String(localized: "a session that may still be working on its machine"))
        default: parts.append(String(localized: "\(unseen) sessions that may still be working on their machines"))
        }
        return String(localized: "This stops \(parts.formatted(.list(type: .and))).")
    }
}
