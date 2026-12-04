import ArchipelCore
import Foundation

/// Whether an agent runs the app's hooks, for an agent that only does once the user has trusted
/// them. Settings shows the answer, and the app keeps it across launches.
public enum HookTrustVerdict: Equatable, Sendable {
    case trusted
    case untrusted
}

/// The trust of one agent, judged from what its sessions send. Only an agent with
/// `fallbackHookSources` can tell: those stand in for the hooks it skips while untrusted.
struct HookTrust: Equatable, Sendable {
    /// When a hook last proved the trust, in this run of the app.
    private var confirmedAt: ContinuousClock.Instant?

    /// What a message a session of `adapter`'s agent was admitted with says about the trust, or
    /// nil when it says nothing. `launchedAt` is when that session's agent was started.
    mutating func judge(
        _ message: HookMessage,
        admission: HookedSessions.Admission,
        adapter: any AgentAdapter,
        launchedAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant
    ) -> HookTrustVerdict? {
        switch admission {
        case .dropped, .foreign:
            return nil
        case .accepted, .firstHook:
            break
        }
        guard !adapter.fallbackHookSources.isEmpty, let source = message.source else { return nil }
        if !adapter.fallbackHookSources.contains(source) {
            confirmedAt = now
            return .trusted
        }
        guard case .turnFinished? = message.event else { return nil }
        // A whole turn went by without a hook, so this session runs without them. That only
        // speaks against the trust if the session started after it was last proven: the agent
        // reads its trust at startup, and one started before the user granted it stays hookless
        // for good. With nothing proven in this run, the trust on record is from an earlier one,
        // and every session is newer than that.
        guard let launchedAt else { return nil }
        if let confirmedAt, launchedAt <= confirmedAt { return nil }
        return .untrusted
    }
}
