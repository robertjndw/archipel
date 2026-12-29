import AgentKit
import ArchipelCore
import Foundation
import Testing

/// The intake decides what each hook message changes. These agents are made up, so the decisions
/// can only come from what the adapters declare, never from knowing a vendor.
struct HookIntakeTests {
    /// Reports through hooks from the start, with a status-line-like source that carries limits.
    private static let live = AgentKind(rawValue: "live")
    /// Has to be trusted before its hooks run, and stands in with a fallback until they do. Its
    /// limits are read from disk.
    private static let gated = AgentKind(rawValue: "gated")
    /// Hooks only once seen, but nothing stands in for them.
    private static let plugin = AgentKind(rawValue: "plugin")

    private static let liveUsage = UsageReporting(
        provider: UsageProvider(rawValue: "live"), name: "Live", firstReading: "once it has answered", refresh: nil
    )
    private static let gatedUsage = UsageReporting(
        provider: UsageProvider(rawValue: "gated"), name: "Gated", firstReading: "after its first turn",
        refresh: UsageRefresh(source: "its logs") { _ in nil }
    )

    private static let registry = AgentRegistry(adapters: [
        FakeAdapter(id: live.rawValue, hookSources: ["live", "live-status"], lifecycle: .hooks, usage: liveUsage),
        FakeAdapter(
            id: gated.rawValue, hookSources: ["gated-hooks", "gated-notify"], fallbackHookSources: ["gated-notify"],
            lifecycle: .hooksOnceSeen, usage: gatedUsage
        ),
        FakeAdapter(id: plugin.rawValue, hookSources: ["plugin"], lifecycle: .hooksOnceSeen, usage: nil),
        ShellAdapter(),
    ])

    private let id = UUID()
    private let start = ContinuousClock.now
    private let reading = ProviderUsage(
        provider: UsageProvider(rawValue: "live"), windows: [UsageWindow(usedPercent: 5, windowMinutes: 300, resetsAt: nil)], updatedAt: .distantPast
    )
    private let finished = AgentEvent.turnFinished(message: nil)

    private func at(_ seconds: Int) -> ContinuousClock.Instant { start + .seconds(seconds) }

    private func message(
        _ source: String?,
        _ decoded: DecodedHook = DecodedHook(event: .activity, agentSessionID: nil),
        origin: HookOrigin = .launch,
        session: UUID? = nil
    ) -> HookMessage {
        HookMessage(sessionID: session ?? id, decoded: decoded, origin: origin, source: source)
    }

    private func hook(_ source: String, _ event: AgentEvent?, id: String? = nil, session: UUID? = nil) -> HookMessage {
        message(source, DecodedHook(event: event, agentSessionID: id), session: session)
    }

    private func facts(
        _ agent: AgentKind,
        interface: SessionInterface = .terminal,
        isPlainShell: Bool = false,
        agentSessionID: String? = nil,
        launchedAt: ContinuousClock.Instant? = nil
    ) -> HookIntake.SessionFacts {
        HookIntake.SessionFacts(
            agent: agent, interface: interface, isPlainShell: isPlainShell, agentSessionID: agentSessionID, launchedAt: launchedAt
        )
    }

    private func trust(_ effects: [HookIntake.Effect]) -> HookTrustVerdict? {
        effects.lazy.compactMap { effect -> HookTrustVerdict? in
            if case .hookTrust(let verdict, agent: Self.gated) = effect { return verdict }
            return nil
        }.first
    }

    // MARK: Which messages count

    @Test func limitsCountEvenWhenTheSessionIsGone() {
        var intake = HookIntake(registry: Self.registry)
        let status = message("live-status", DecodedHook(event: nil, agentSessionID: nil, usage: reading, model: "m"))
        #expect(intake.receive(status, session: nil) == [.recordUsage(reading)])
    }

    /// A chat's agent never gets the hook environment, so the hook comes from the terminal it
    /// replaced. Only the account's limits are taken from it.
    @Test func chatsTakeNothingButTheLimits() {
        var intake = HookIntake(registry: Self.registry)
        let decoded = DecodedHook(event: finished, agentSessionID: "conversation", usage: reading)
        #expect(intake.receive(message("live", decoded), session: facts(Self.live, interface: .acp)) == [.recordUsage(reading)])
        #expect(intake.receive(message("gated-hooks"), session: facts(Self.gated, interface: .acp)).isEmpty)
        #expect(!intake.hookedSessions.contains(id))
    }

    @Test func hooksFromTheUsersSettingsGoToPlainShellsOnly() {
        var intake = HookIntake(registry: Self.registry)
        let decoded = DecodedHook(event: finished, agentSessionID: "conversation", usage: reading)
        let fromSettings = message("live", decoded, origin: .userSettings)
        #expect(intake.receive(fromSettings, session: facts(.shell, isPlainShell: true)) == [.recordUsage(reading), .userSettingsHook(agent: Self.live)])
        // A hand-started agent in another agent's tab, or in a script tab.
        #expect(intake.receive(message("live", decoded, origin: .userSettings, session: UUID()), session: facts(Self.gated)) == [.recordUsage(reading)])
        #expect(intake.receive(message("live", decoded, origin: .userSettings, session: UUID()), session: facts(.shell)) == [.recordUsage(reading)])
    }

    /// What the date of an interruption in the transcript is held against.
    @Test func onlyTheMainAgentAtWorkIsTheConversation() {
        for event in [AgentEvent.promptSubmitted, .activity, .toolFinished(call: "Bash: ls"), .turnFailed(message: nil)] {
            #expect(HookIntake.isOfMainConversation(event), "\(event)")
        }
        for event in [AgentEvent?.none, .sessionStarted, .turnInterrupted, .subagentActivity(id: "a"), .subagentStarted(id: "a")] {
            #expect(!HookIntake.isOfMainConversation(event))
        }
    }

    // MARK: Limits

    private func limits(_ windows: UsageWindow...) -> ProviderUsage {
        ProviderUsage(provider: UsageProvider(rawValue: "live"), windows: windows, updatedAt: .distantPast)
    }

    private func status(_ reading: ProviderUsage, from session: UUID) -> HookMessage {
        message("live-status", DecodedHook(event: nil, agentSessionID: nil, usage: reading), session: session)
    }

    /// Every agent repeats the limits of its last reply whenever it redraws. An idle one must not put
    /// back what they were before a busy one learned better.
    @Test func anIdleSessionRepeatingOldLimitsIsIgnored() {
        var intake = HookIntake(registry: Self.registry)
        let idle = UUID(), busy = UUID()
        let old = limits(UsageWindow(usedPercent: 77, windowMinutes: 10080, resetsAt: nil))
        let current = limits(UsageWindow(usedPercent: 42, windowMinutes: 10080, resetsAt: nil))
        #expect(intake.receive(status(old, from: idle), session: nil) == [.recordUsage(old)])
        #expect(intake.receive(status(current, from: busy), session: nil) == [.recordUsage(current)])
        #expect(intake.receive(status(old, from: idle), session: nil).isEmpty)
        #expect(intake.receive(status(current, from: busy), session: nil).isEmpty)
    }

    @Test func aClosedSessionIsForgottenButNotItsLastReading() {
        var intake = HookIntake(registry: Self.registry)
        let old = limits(UsageWindow(usedPercent: 77, windowMinutes: 10080, resetsAt: nil))
        _ = intake.receive(status(old, from: id), session: facts(Self.gated))
        _ = intake.receive(message("gated-hooks"), session: facts(Self.gated))
        #expect(intake.hookedSessions.contains(id))
        intake.sessionClosed(id)
        #expect(intake.hookedSessions == HookedSessions())
        #expect(intake.receive(status(old, from: id), session: nil).isEmpty)
    }

    @Test func aChangedWindowIsNewsAndADroppedOneIsNot() {
        var intake = HookIntake(registry: Self.registry)
        let session = UUID()
        let week = UsageWindow(usedPercent: 40, windowMinutes: 10080, resetsAt: nil)
        let both = limits(UsageWindow(usedPercent: 10, windowMinutes: 300, resetsAt: nil), week)
        let later = limits(UsageWindow(usedPercent: 11, windowMinutes: 300, resetsAt: nil), week)
        #expect(intake.receive(status(both, from: session), session: nil) == [.recordUsage(both)])
        #expect(intake.receive(status(later, from: session), session: nil) == [.recordUsage(later)])
        // The agent drops the 5-hour window by itself once it resets, without asking anyone.
        #expect(intake.receive(status(limits(week), from: session), session: nil).isEmpty)
        let reset = limits(UsageWindow(usedPercent: 1, windowMinutes: 300, resetsAt: nil), week)
        #expect(intake.receive(status(reset, from: session), session: nil) == [.recordUsage(reset)])
    }

    @Test func aRestartedAgentsFirstLimitsAreNews() {
        var intake = HookIntake(registry: Self.registry)
        #expect(intake.receive(status(reading, from: id), session: nil) == [.recordUsage(reading)])
        #expect(intake.receive(status(reading, from: id), session: nil).isEmpty)
        intake.forgetHooks(of: id)
        #expect(intake.receive(status(reading, from: id), session: nil) == [.recordUsage(reading)])
    }

    /// The shell session says nothing about what runs in it, so the agent is whoever the source
    /// belongs to.
    @Test func hooksFromTheUsersSettingsNameTheAgentOfTheirSource() {
        var intake = HookIntake(registry: Self.registry)
        let shell = facts(.shell, isPlainShell: true)
        #expect(intake.receive(message("gated-notify", origin: .userSettings), session: shell) == [.userSettingsHook(agent: Self.gated)])
        #expect(intake.receive(message("plugin", origin: .userSettings), session: shell) == [.userSettingsHook(agent: Self.plugin)])
        // A source nobody claims, as from a newer helper, cannot be tied to an agent.
        #expect(intake.receive(message("gemini", origin: .userSettings), session: shell).isEmpty)
        #expect(intake.receive(message(nil, origin: .userSettings), session: shell).isEmpty)
    }

    /// The app never launches a plain shell with hooks, so this comes from an older helper that
    /// sends no origin. Saving its conversation id would make the shell resume an agent.
    @Test func launchHooksOnAPlainShellAreDropped() {
        var intake = HookIntake(registry: Self.registry)
        let decoded = DecodedHook(event: finished, agentSessionID: "conversation")
        #expect(intake.receive(message("live", decoded), session: facts(.shell, isPlainShell: true)).isEmpty)
    }

    /// Anything started in a tab inherits its session and socket, so another agent's hooks can
    /// report as the session. Its conversation id would break the next resume.
    @Test func hooksOfAnotherAgentChangeNothing() {
        var intake = HookIntake(registry: Self.registry)
        let decoded = DecodedHook(event: finished, agentSessionID: "conversation", context: nil, clearsContext: true)
        #expect(intake.receive(message("live", decoded), session: facts(Self.gated, launchedAt: at(0))).isEmpty)
        #expect(intake.receive(message("gated-notify", decoded), session: facts(Self.live, launchedAt: at(0))).isEmpty)
        #expect(intake.receive(message(nil, decoded), session: facts(Self.live)).isEmpty)
        #expect(intake.receive(message("live", decoded), session: facts(AgentKind(rawValue: "gone"))).isEmpty)
        #expect(!intake.hookedSessions.contains(id))
    }

    @Test func theFallbackIsDroppedOnceTheRealHooksReported() {
        var intake = HookIntake(registry: Self.registry)
        let session = facts(Self.gated)
        let notify = hook("gated-notify", finished, id: "conversation")
        #expect(intake.receive(notify, session: session).contains(.event(finished)))
        _ = intake.receive(message("gated-hooks"), session: session)
        #expect(intake.hookedSessions.contains(id))
        #expect(intake.receive(notify, session: session).isEmpty)
        // A relaunch has to prove the hooks again.
        intake.forgetHooks(of: id)
        #expect(!intake.hookedSessions.contains(id))
        #expect(intake.receive(notify, session: session).contains(.event(finished)))
    }

    // MARK: Hook trust

    @Test func anyRealHookProvesTheTrust() {
        var intake = HookIntake(registry: Self.registry)
        let session = facts(Self.gated, launchedAt: at(0))
        let started = intake.receive(hook("gated-hooks", .sessionStarted), session: session, now: at(1))
        #expect(started == [.hookTrust(.trusted, agent: Self.gated), .event(.sessionStarted)])
        // Not only a session's first: the setting may have been cleared in between.
        #expect(trust(intake.receive(message("gated-hooks"), session: session, now: at(2))) == .trusted)
        let silent = hook("gated-hooks", nil)
        #expect(trust(intake.receive(silent, session: facts(Self.gated), now: at(3))) == .trusted)
    }

    @Test func aTurnThatEndsThroughTheFallbackAloneSpeaksAgainstIt() {
        var intake = HookIntake(registry: Self.registry)
        // Trusted in an earlier run of the app, and the first session of this one has no hooks.
        let effects = intake.receive(hook("gated-notify", finished), session: facts(Self.gated, launchedAt: at(0)), now: at(5))
        #expect(effects.first == .hookTrust(.untrusted, agent: Self.gated))
    }

    /// Started before the user trusted the hooks, such a session never gets them, and each of
    /// its turns would otherwise take back what the newer sessions prove.
    @Test func aSessionLaunchedBeforeTheTrustWasProvenDoesNotCount() {
        var intake = HookIntake(registry: Self.registry)
        let notify = { (session: UUID) in self.hook("gated-notify", self.finished, session: session) }
        let hooked = UUID()
        _ = intake.receive(message("gated-hooks", session: hooked), session: facts(Self.gated, launchedAt: at(10)), now: at(11))
        #expect(trust(intake.receive(notify(UUID()), session: facts(Self.gated, launchedAt: at(0)), now: at(20))) == nil)
        #expect(trust(intake.receive(notify(UUID()), session: facts(Self.gated, launchedAt: at(11)), now: at(20))) == nil)
        // One launched since then ran a whole turn without them: the trust is gone.
        #expect(trust(intake.receive(notify(UUID()), session: facts(Self.gated, launchedAt: at(15)), now: at(30))) == .untrusted)
        // And proven again by the next hook.
        let proof = intake.receive(message("gated-hooks", session: hooked), session: facts(Self.gated, launchedAt: at(40)), now: at(41))
        #expect(trust(proof) == .trusted)
        #expect(trust(intake.receive(notify(UUID()), session: facts(Self.gated, launchedAt: at(15)), now: at(50))) == nil)
    }

    @Test func whatSaysNothingAboutTheTrust() {
        var intake = HookIntake(registry: Self.registry)
        let launched = facts(Self.gated, launchedAt: at(0))
        let notify = hook("gated-notify", finished)
        // A fallback for a session that has hooks now. Its first hook proved the trust at 1.
        let hooked = UUID()
        _ = intake.receive(message("gated-hooks", session: hooked), session: launched, now: at(1))
        let fallback = hook("gated-notify", finished, session: hooked)
        #expect(intake.receive(fallback, session: facts(Self.gated, launchedAt: at(5)), now: at(6)).isEmpty)

        intake = HookIntake(registry: Self.registry)
        // Another agent's message, the fallback outside the end of a turn, and a session whose
        // launch time is unknown.
        #expect(trust(intake.receive(hook("live", finished), session: launched, now: at(1))) == nil)
        #expect(trust(intake.receive(message("gated-notify"), session: launched, now: at(1))) == nil)
        #expect(trust(intake.receive(notify, session: facts(Self.gated), now: at(1))) == nil)
        // None of it counted as proof either.
        #expect(trust(intake.receive(notify, session: launched, now: at(2))) == .untrusted)
    }

    /// Without a fallback there is nothing to tell an untrusted agent by, so its hooks prove nothing.
    @Test func agentsWithoutAFallbackGetNoVerdict() {
        var intake = HookIntake(registry: Self.registry)
        let effects = intake.receive(hook("plugin", finished), session: facts(Self.plugin, launchedAt: at(0)), now: at(1))
        let live = intake.receive(hook("live", finished), session: facts(Self.live, launchedAt: at(0)), now: at(1))
        for effect in effects + live {
            if case .hookTrust = effect { Issue.record("unexpected verdict \(effect)") }
        }
    }

    // MARK: What a message changes

    @Test func everythingAMessageCarriesInOrder() {
        var intake = HookIntake(registry: Self.registry)
        let context = SessionContext(usedTokens: 10, windowSize: 100, usedPercent: 10, transcriptPath: "/t.jsonl", model: nil)
        let decoded = DecodedHook(
            event: finished, agentSessionID: "conversation", usage: reading, context: context, transcriptPath: "/t.jsonl",
            model: "m", clearsContext: true, conversationMayHaveChanged: true
        )
        let effects = intake.receive(message("gated-hooks", decoded), session: facts(Self.gated, launchedAt: at(0)), now: at(1))
        #expect(effects == [
            .recordUsage(reading),
            .hookTrust(.trusted, agent: Self.gated),
            .model("m"),
            // A reading wins over the cue that the window was cleared.
            .context(context),
            .transcriptPath("/t.jsonl"),
            .checkConversation,
            .saveAgentSessionID("conversation"),
            .conversationEvent,
            .event(finished),
            .usageMayHaveChanged(agent: Self.gated),
        ])
    }

    @Test func aStatusLineWithoutAReadingClearsTheContext() {
        var intake = HookIntake(registry: Self.registry)
        let cleared = DecodedHook(event: nil, agentSessionID: nil, model: "m", clearsContext: true, conversationMayHaveChanged: true)
        let effects = intake.receive(message("live-status", cleared), session: facts(Self.live))
        #expect(effects == [.model("m"), .contextCleared, .checkConversation])
        let plain = DecodedHook(event: nil, agentSessionID: nil, transcriptPath: "/t.jsonl")
        #expect(intake.receive(message("live", plain), session: facts(Self.live)) == [.transcriptPath("/t.jsonl")])
    }

    /// An agent that has only started has no conversation on disk, and resuming its id would fail.
    @Test func theConversationIDIsSavedOnlyOnceThereIsAConversation() {
        var intake = HookIntake(registry: Self.registry)
        let session = facts(Self.live)
        let started = DecodedHook(event: .sessionStarted, agentSessionID: "conversation")
        #expect(intake.receive(message("live", started), session: session) == [.event(.sessionStarted)])
        let silent = DecodedHook(event: nil, agentSessionID: "conversation")
        #expect(intake.receive(message("live", silent), session: session).isEmpty)

        let conversationEvents: [AgentEvent] = [
            .promptSubmitted, .activity, .attentionRequested(.permission, message: nil),
            .attentionReminder(.permission, message: nil), finished,
        ]
        for event in conversationEvents {
            let effects = intake.receive(hook("live", event, id: "conversation"), session: session)
            #expect(effects == [.saveAgentSessionID("conversation"), .conversationEvent, .event(event)])
        }
    }

    @Test func aSubmittedPromptComesAfterItsEventAndOnlyForAnAgentTab() {
        var intake = HookIntake(registry: Self.registry)
        let submitted = DecodedHook(event: .promptSubmitted, agentSessionID: nil, prompt: "Add a cache")
        #expect(intake.receive(message("live", submitted), session: facts(Self.live))
            == [.conversationEvent, .event(.promptSubmitted), .submittedPrompt("Add a cache")])
        #expect(intake.receive(message("live", submitted), session: facts(.shell, isPlainShell: true)).isEmpty)
        #expect(intake.receive(message("live", submitted), session: facts(Self.live, interface: .acp)).isEmpty)
    }

    @Test func theConversationIDIsSavedOnlyWhenNewAndShapedLikeOne() {
        var intake = HookIntake(registry: Self.registry)
        let saved = intake.receive(hook("live", .activity, id: "conversation"), session: facts(Self.live, agentSessionID: "conversation"))
        #expect(saved == [.conversationEvent, .event(.activity)])
        // It becomes a word on the agent's command line at the next resume.
        let flag = intake.receive(hook("live", .activity, id: "--dangerously-skip-permissions"), session: facts(Self.live))
        #expect(flag == [.conversationEvent, .event(.activity)])
    }

    @Test func onlyAFinishedTurnOfAnAgentWithLimitsOnDiskMayChangeThem() {
        var intake = HookIntake(registry: Self.registry)
        let gated = intake.receive(hook("gated-hooks", .activity), session: facts(Self.gated))
        #expect(!gated.contains(.usageMayHaveChanged(agent: Self.gated)))
        let live = intake.receive(hook("live", finished), session: facts(Self.live))
        #expect(live == [.conversationEvent, .event(finished)])
    }
}

private struct FakeAdapter: AgentAdapter {
    let id: String
    var displayName: String { id }
    let symbolName = "circle"
    var executableName: String { id }
    let hookSources: Set<String>
    var fallbackHookSources: Set<String> = []
    let lifecycle: LifecycleSource
    let usage: UsageReporting?

    var capabilities: AgentCapabilities {
        AgentCapabilities(
            sessionID: .reportedByHook,
            lifecycle: lifecycle,
            acceptsPrompts: true,
            answersApprovalsInTerminal: false,
            usage: usage,
            reportsContextInTerminal: false,
            tracksSubagents: false,
            presetPlaceholder: "",
            settingsSections: []
        )
    }

    func launchCommand(for context: LaunchContext) -> LaunchCommand {
        LaunchCommand(executable: executableName, arguments: [], environment: [:])
    }

    func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? { nil }

    func attentionReason(forTerminalNotification body: String) -> AttentionReason? { nil }
}
