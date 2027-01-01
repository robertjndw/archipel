import AppKit
import ArchipelCore
import Observation
import os
#if canImport(ActivityKit)
import ActivityKit
#endif

/// The workspace's one Live Activity in the menu bar. One for all of Archipel, never one per
/// session: the menu bar has room for few, and drops activities when it is full.
///
/// AppModel says what it would show (`desiredState`) and this keeps the system in step: at most one
/// update a second, nothing when nothing changed, and an end the moment there is nothing to show.
/// The decisions are `WorkspaceActivityLifecycle`'s; this only talks to ActivityKit.
@MainActor
final class LiveActivityController {
    /// Whether the feature is on. Read under observation, so turning it off ends the activity.
    var isEnabled: () -> Bool = { false }
    /// What the activity should show, nil for nothing. Read under
    /// observation: whatever it reads, the activity follows.
    var desiredState: () -> WorkspaceActivityState? = { nil }
    /// Whether to hide the text while the screen is shared. If so, sharing is checked before each update
    /// and every few seconds while the activity shows, since it can begin without any session changing.
    var watchesScreenSharing: () -> Bool = { false }
    /// `desiredState` reads this under observation, so a changed answer brings an update no matter who
    /// called `refresh()`.
    var screenSharing: ScreenSharingState?

    /// The session of the latest alert, for as long as its banner may be up.
    private(set) var alertedID: UUID?
    private var alertExpiry: Task<Void, Never>?
    /// Set only during the evaluation that sends the alert.
    private var pendingAlert: UUID?

    private var lifecycle = WorkspaceActivityLifecycle()
    private var answers = WorkspaceActivityAnswers()
    /// The state last sent to the system. An unchanged one is not sent again.
    private(set) var shown: WorkspaceActivityState?
    private var pendingEvaluation: Task<Void, Never>?
    private var lastEvaluation: ContinuousClock.Instant?
    private var sharingWatch: Task<Void, Never>?
    private var isActive = false
    /// Leftovers are looked for the first time the feature is on, not at every launch: with it off,
    /// Archipel must not talk to ActivityKit at all.
    private var hasCleanedUp = false
    private var wasEnabled = false
    /// Updates and ends, one after the other. Sent side by side, an older update could land last
    /// and leave the activity showing it, or land after the end.
    private var systemCalls: Task<Void, Never>?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Archipel", category: "LiveActivity")
    #if canImport(ActivityKit)
    /// `Activity` is only available from macOS 27.3, and a stored property cannot say so.
    private var system: AnyObject?
    #endif

    /// Hook events come in bursts, and each one rewrites a session's activity. The system shows a
    /// change within moments anyway, so a second of delay costs nothing and saves the daemon the
    /// burst.
    static let minimumInterval = Duration.seconds(1)
    /// The system takes the banner down after about seven seconds.
    static let alertDuration = Duration.seconds(10)

    /// Inert until then, so previews, preview models and the UI tests never touch the system.
    func activate() {
        guard !isActive else { return }
        #if canImport(ActivityKit) && !UITESTS
        guard #available(macOS 27.3, *) else { return }
        isActive = true
        evaluateSoon()
        #endif
    }

    // MARK: Answering

    /// The token for the request on top, minted anew whenever that request changes. Called while
    /// AppModel builds the desired state.
    func answerToken(for subject: WorkspaceActivityAnswers.Subject?) -> String? {
        answers.token(for: subject)
    }

    /// What a button press with `token` is allowed to answer, nil when the token is outdated. The
    /// token is spent either way, so a second press cannot answer what comes next.
    func takeSubject(answeredBy sessionID: Session.ID, token: String) -> WorkspaceActivityAnswers.Subject? {
        let subject = answers.subject(answeredBy: sessionID, token: token)
        answers.spend(token)
        return subject
    }

    // MARK: Alerting

    /// Shows the activity as a banner, led by the session. False when it cannot stand in for a
    /// notification: it is not running, or has nothing to say about this session. Refresh
    /// `screenSharing` first, since this shows the text at once.
    func alert(about id: UUID, playsSound: Bool) -> Bool {
        guard isActive, isEnabled(), lifecycle.isRunning else { return false }
        alertedID = id
        pendingAlert = id
        // At once, so the caller knows whether to post a notification instead.
        pendingEvaluation?.cancel()
        pendingEvaluation = nil
        evaluate()
        let wasSent = pendingAlert == nil
        pendingAlert = nil
        alertExpiry?.cancel()
        guard wasSent else {
            alertedID = nil
            setNeedsEvaluation()
            return false
        }
        // macOS 27.3 plays none of its own, whatever the alert asks for.
        if playsSound { NSSound.beep() }
        alertExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.alertDuration)
            guard let self, !Task.isCancelled else { return }
            self.alertedID = nil
            self.setNeedsEvaluation()
        }
        return true
    }

    // MARK: Following the model

    func appDidBecomeActive() {
        guard isActive else { return }
        lifecycle.appBecameActive()
        // Not throttled: the system only lets the frontmost app start an activity, and the user may
        // switch away again in a second.
        evaluateSoon()
    }

    /// Trailing edge: the last change of a burst always gets through, at most a second late. No
    /// delay while others can see the text.
    private func setNeedsEvaluation() {
        guard isActive else { return }
        if showsTextToOthers { return evaluateSoon() }
        guard pendingEvaluation == nil else { return }
        evaluateSoon(after: lastEvaluation.map { max(.zero, Self.minimumInterval - $0.duration(to: .now)) } ?? .zero)
    }

    private var showsTextToOthers: Bool {
        watchesScreenSharing() && screenSharing?.isShared == true && shown?.entries.isEmpty == false
    }

    /// Checks for screen sharing right before, so an old answer never lets text through.
    private func evaluateSoon(after delay: Duration = .zero) {
        pendingEvaluation?.cancel()
        pendingEvaluation = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            if self.isEnabled(), self.watchesScreenSharing() { await self.screenSharing?.refresh() }
            guard !Task.isCancelled else { return }
            self.pendingEvaluation = nil
            self.evaluate()
        }
    }

    private func evaluate() {
        guard isActive else { return }
        lastEvaluation = .now
        var desired: WorkspaceActivityState?
        // Tracks exactly what the state is made of, so a changed title or detail gets through as
        // surely as a changed count. With the feature off only the setting itself is tracked.
        var enabled = false
        withObservationTracking {
            enabled = isEnabled()
            desired = enabled ? desiredState() : nil
        } onChange: { [weak self] in
            Task { @MainActor in self?.setNeedsEvaluation() }
        }
        #if canImport(ActivityKit)
        guard #available(macOS 27.3, *) else { return }
        if enabled, !hasCleanedUp {
            hasCleanedUp = true
            cleanUpLeftovers()
        }
        if enabled, !wasEnabled { lifecycle.turnedOn() }
        wasEnabled = enabled
        apply(desired)
        #endif
    }

    #if canImport(ActivityKit)
    @available(macOS 27.3, *)
    private func apply(_ desired: WorkspaceActivityState?) {
        switch lifecycle.desire(desired != nil, canStart: NSApp.isActive) {
        case .none:
            break
        case .start:
            if let desired { start(desired) }
        case .update:
            if let desired, let top = desired.entries.first, top.id == pendingAlert, top.phase != .working {
                pendingAlert = nil
                update(to: desired, alert: AlertConfiguration(
                    // Only a watch shows these.
                    title: "Archipel",
                    body: "\(desired.accessibilityLabel)",
                    sound: .default
                ))
            } else if let desired, desired != shown {
                update(to: desired)
            }
        case .end:
            end()
        }
        syncSharingWatch()
    }
    #endif

    private func syncSharingWatch() {
        let wanted = lifecycle.isRunning && watchesScreenSharing()
        guard wanted != (sharingWatch != nil) else { return }
        sharingWatch?.cancel()
        sharingWatch = nil
        guard wanted else { return }
        sharingWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: AppModel.sharingPollInterval)
                guard let self, !Task.isCancelled else { return }
                // A changed answer brings an update by itself, but if one is already scheduled it can be
                // most of a second away.
                await self.screenSharing?.refresh()
                if self.showsTextToOthers { self.evaluateSoon() }
            }
        }
    }

    // MARK: Quitting

    /// For `applicationWillTerminate`, after which the process exits: the end has to have reached
    /// the daemon before this returns, or the activity outlives the app.
    /// Bounded, since the next launch ends leftovers anyway, and waiting off the main actor, so an
    /// end that needs the main thread cannot deadlock the quit.
    func endBeforeQuitting() {
        pendingEvaluation?.cancel()
        sharingWatch?.cancel()
        isActive = false
        #if canImport(ActivityKit)
        guard #available(macOS 27.3, *), let activity = current else { return }
        system = nil
        let done = DispatchSemaphore(value: 0)
        let handle = ActivityHandle(activity: activity)
        Task.detached {
            await handle.activity.end(nil, dismissalPolicy: .immediate)
            done.signal()
        }
        if done.wait(timeout: .now() + .milliseconds(500)) == .timedOut {
            logger.error("Quit before the Live Activity had ended; the next launch ends it")
        }
        #endif
    }

    // MARK: ActivityKit

    #if canImport(ActivityKit)
    @available(macOS 27.3, *)
    private var current: Activity<WorkspaceActivityAttributes>? {
        system as? Activity<WorkspaceActivityAttributes>
    }

    /// A run that died leaves its activity on screen.
    @available(macOS 27.3, *)
    private func cleanUpLeftovers() {
        let leftovers = Activity<WorkspaceActivityAttributes>.activities.map(ActivityHandle.init)
        guard !leftovers.isEmpty else { return }
        lifecycle.beginCleanup()
        Task { [weak self] in
            for leftover in leftovers {
                await leftover.activity.end(nil, dismissalPolicy: .immediate)
            }
            guard let self else { return }
            self.lifecycle.finishCleanup()
            self.evaluateSoon()
        }
    }

    @available(macOS 27.3, *)
    private func start(_ state: WorkspaceActivityState) {
        // No stale date, which showed nothing on macOS.
        let content = ActivityContent(state: state, staleDate: nil)
        do {
            let activity = try Activity.request(attributes: WorkspaceActivityAttributes(), content: content, pushType: nil)
            lifecycle.started()
            system = activity
            shown = state
            observe(activity)
        } catch {
            lifecycle.startFailed()
            // The frontmost check above makes this rare. Anything else (activities turned off in
            // System Settings, a build run from a temporary folder) will fail the same way again.
            if (error as? ActivityAuthorizationError) != .visibility {
                logger.error("Couldn't start the Live Activity: \(String(describing: error), privacy: .public)")
            }
        }
    }

    @available(macOS 27.3, *)
    private func update(to state: WorkspaceActivityState, alert: AlertConfiguration? = nil) {
        guard let activity = current else { return }
        shown = state
        let handle = ActivityHandle(activity: activity)
        let content = ActivityContent(state: state, staleDate: nil)
        enqueue { await handle.activity.update(content, alertConfiguration: alert) }
    }

    @available(macOS 27.3, *)
    private func end() {
        guard let activity = current else { return }
        // Forgotten before the system confirms, so its end is not taken for a dismissal.
        system = nil
        shown = nil
        let handle = ActivityHandle(activity: activity)
        // `.default` leaves it in the daemon for hours after it is gone from the menu bar.
        enqueue { await handle.activity.end(nil, dismissalPolicy: .immediate) }
    }

    private func enqueue(_ call: @escaping @Sendable () async -> Void) {
        let previous = systemCalls
        systemCalls = Task {
            await previous?.value
            await call()
        }
    }

    @available(macOS 27.3, *)
    private func observe(_ activity: Activity<WorkspaceActivityAttributes>) {
        let updates = activity.activityStateUpdates
        let id = activity.id
        Task { [weak self] in
            for await state in updates {
                guard let self, self.current?.id == id else { return }
                guard state == .ended || state == .dismissed else { continue }
                self.system = nil
                self.shown = nil
                self.lifecycle.endedBySystem()
                self.syncSharingWatch()
                return
            }
        }
    }
    #endif
}

#if canImport(ActivityKit)
/// ActivityKit's handle to an activity is not marked Sendable, though all it holds is the id the
/// daemon knows the activity by. Its updates and ends run off the main actor, and the end at quit
/// has to, so it travels in this.
@available(macOS 27.3, *)
nonisolated private struct ActivityHandle: @unchecked Sendable {
    let activity: Activity<WorkspaceActivityAttributes>
}
#endif
