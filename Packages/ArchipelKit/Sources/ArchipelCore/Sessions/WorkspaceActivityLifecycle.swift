import Foundation

/// When to start, update and end the workspace's one Live Activity. The app's controller only
/// talks to ActivityKit; every decision is made here so it can be tested without the system.
public struct WorkspaceActivityLifecycle: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        case none
        case start
        case update
        case end
    }

    /// We hold an activity the system has not ended.
    public private(set) var isRunning = false
    /// Activities left over from a run that died are being ended. Starting meanwhile would race
    /// the cleanup and could put two of ours in the menu bar.
    public private(set) var isCleaningUp = false
    /// A start failed or was not tried, and comes again when the app is next made active. The
    /// system only lets the frontmost app start one, and any other failure is not worth retrying
    /// on every update.
    public private(set) var waitsForActivation = false
    /// The system or the user ended the activity while there was still something to show. It
    /// stays away until the workspace has had nothing to show once, or a dismissed activity would
    /// be back with the next hook event.
    public private(set) var isDismissed = false

    public init() {}

    /// `wanted` is whether there is anything to show; turning the feature off counts as nothing.
    /// `canStart` is whether the app is frontmost.
    public mutating func desire(_ wanted: Bool, canStart: Bool) -> Step {
        guard wanted else {
            isDismissed = false
            guard isRunning else { return .none }
            isRunning = false
            return .end
        }
        if isRunning { return .update }
        if isCleaningUp || isDismissed || waitsForActivation { return .none }
        guard canStart else {
            waitsForActivation = true
            return .none
        }
        return .start
    }

    public mutating func started() {
        isRunning = true
    }

    public mutating func startFailed() {
        waitsForActivation = true
    }

    /// Only for the activity we hold: one we ended ourselves is already forgotten.
    public mutating func endedBySystem() {
        guard isRunning else { return }
        isRunning = false
        isDismissed = true
    }

    /// The caller asks for the desired state again afterwards.
    public mutating func appBecameActive() {
        waitsForActivation = false
    }

    /// Turning the feature on is asking for the activity, so whatever held it back before goes.
    public mutating func turnedOn() {
        waitsForActivation = false
        isDismissed = false
    }

    public mutating func beginCleanup() {
        isCleaningUp = true
    }

    /// The caller asks for the desired state again afterwards.
    public mutating func finishCleanup() {
        isCleaningUp = false
    }
}
