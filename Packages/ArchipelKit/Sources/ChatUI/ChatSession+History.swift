import ACPKit
import Foundation
import RemoteFolderKit

/// Why a request a chat makes for the app, outside the conversation, was not sent or not
/// answered. Refusals from the agent itself come through as `ACPError`.
public enum ChatSessionRequestError: Error, Sendable, Equatable, LocalizedError {
    /// No initialized agent is connected, or it does not offer the method.
    case unsupported
    /// `deleteSession(id:)` was asked to delete the conversation this chat has open.
    case conversationIsOpen
    /// `terminalSignInLaunch(for:)` was given a method the app does not run in a terminal.
    case notATerminalMethod
    /// The agent did not answer within the chat's request time.
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "The agent doesn't offer this.")
        case .conversationIsOpen: String(localized: "This conversation is open in a chat.")
        case .notATerminalMethod: String(localized: "This sign-in doesn't run in a terminal.")
        case .timedOut: String(localized: "The agent didn't respond.")
        }
    }
}

extension ChatSession {
    // MARK: What the connected agent offers

    /// Whether `listSessions` can be asked. False unless an initialized agent is connected.
    public var canListSessions: Bool {
        client != nil && connectedCapabilities?.sessionCapabilities.list == true
    }

    /// Whether `deleteSession(id:)` can be asked. False unless an initialized agent is connected.
    public var canDeleteSessions: Bool {
        client != nil && connectedCapabilities?.sessionCapabilities.delete == true
    }

    /// Whether `signOut()` would go ahead now: the agent offers `logout`, the chat is ready and no
    /// turn is running.
    public var canSignOut: Bool {
        client != nil && connectedCapabilities?.auth.logout == true && phase.isReady && !isTurnRunning && !isShuttingDown
    }

    // MARK: Conversation history

    /// One page of the agent's conversations, through this chat's connection. Nothing about the
    /// chat changes, whatever the outcome; a sign-in request from the agent (`-32000`, see
    /// `ACPError.isAuthenticationRequired`) is only thrown to the caller.
    ///
    /// Throws `ChatSessionRequestError.unsupported` when `canListSessions` is false,
    /// `.timedOut` after the configuration's request time, `CancellationError` when the calling
    /// task is cancelled (the agent is asked to drop the request), and the agent's `ACPError`.
    ///
    /// `cwd` is a folder as the app knows it. One that is not on the agent's machine is refused with
    /// `RemoteFolderError`: the agent would answer for its own folder at that place.
    public func listSessions(cwd: String? = nil, cursor: String? = nil) async throws -> ListSessionsResponse {
        guard canListSessions, let client else { throw ChatSessionRequestError.unsupported }
        let folder = cwd.map(ChatFolder.init)
        if let folder, configuration?.folder.isOnSameMachine(as: folder) == false { throw RemoteFolderError() }
        return try await requestOutsideConversation { try await client.listSessions(cwd: folder?.agentPath, cursor: cursor) }
    }

    /// Deletes a conversation from the agent's history. Refuses the conversation this chat has
    /// open, or is opening, with `ChatSessionRequestError.conversationIsOpen`; otherwise throws
    /// like `listSessions`. A conversation the agent no longer knows counts as deleted.
    public func deleteSession(id: String) async throws {
        guard canDeleteSessions, let client else { throw ChatSessionRequestError.unsupported }
        guard id != agentSessionID, id != restoringID else { throw ChatSessionRequestError.conversationIsOpen }
        try await requestOutsideConversation { try await client.deleteSession(id: id) }
    }

    /// Signs the agent out. Only while `canSignOut`; returns false without doing anything
    /// otherwise.
    ///
    /// On success the chat goes to the sign-in request a signed-out start shows (`.failed` with
    /// `.signInRequired`, sent as `Event.failed`). Signing in from there carries on with this
    /// conversation: `authenticate(methodId:)` reopens it on the same agent, and a terminal
    /// sign-in followed by `retry(afterSignIn: true)` restores it in a new one. On failure the
    /// chat stays as it was, `notice` says why, and this returns false.
    @discardableResult
    public func signOut() async -> Bool {
        guard canSignOut, let client else { return false }
        notice = nil
        let launchID = generation
        let outcome = await runBounded(configuration?.timing.request ?? .seconds(30)) { try await client.logout() }
        guard isCurrent(launchID), self.client === client else { return false }
        switch outcome {
        case .finished(.success):
            // A prompt that went out meanwhile is refused for want of a sign-in, and that
            // refusal asks for one with the prompt kept for after it.
            guard !isTurnRunning else { return true }
            pendingRetry = isAgentSessionIDConfirmed ? agentSessionID.map { .openSession(restoring: $0) } : nil
            isCheckingSignIn = false
            fail(signInFailure())
            return true
        case let .finished(.failure(error)):
            notice = String(localized: "Couldn't sign out of \(agentName). \(Self.readableMessage(error))")
        case .timedOut:
            notice = String(localized: "Couldn't sign out of \(agentName). It didn't respond.")
        case .cancelled:
            break
        }
        return false
    }

    // MARK: Terminal sign-in

    /// The command to run in a terminal for a terminal-type sign-in method, such as one from
    /// `.signInRequired(_, terminalMethods:)`: the agent as this chat starts it, with the method's
    /// arguments appended and its variables set (see `ChatLaunch.forTerminalAuth(_:)`).
    /// `environment` goes on top of the app's own, as for the chat. Run it in the chat's
    /// working directory; once it exits with status 0, call `retry(afterSignIn: true)`. For an agent on
    /// another machine that is a terminal over there, with `machineTerminalArguments` and
    /// `machineEnvironment`.
    ///
    /// Throws `ChatSessionRequestError.notATerminalMethod` for any other method, and what
    /// resolving the launch throws (`ChatLaunchError`) if this chat never got that far.
    public func terminalSignInLaunch(for method: AuthMethod) async throws -> ChatLaunch {
        guard method.type == .terminal else { throw ChatSessionRequestError.notATerminalMethod }
        guard let configuration else { throw ChatSessionRequestError.unsupported }
        let base: ChatLaunch
        if let resolvedLaunch {
            base = resolvedLaunch
        } else {
            base = try await configuration.resolveLaunch { _ in }
        }
        return base.forTerminalAuth(method)
    }

    /// Runs a request that has nothing to do with the open conversation, bounded by the request
    /// time and given up on when the calling task is cancelled.
    private func requestOutsideConversation<Value: Sendable>(_ request: @escaping @Sendable () async throws -> Value) async throws -> Value {
        switch await runBounded(configuration?.timing.request ?? .seconds(30), request) {
        case let .finished(result): return try result.get()
        case .timedOut: throw ChatSessionRequestError.timedOut
        case .cancelled: throw CancellationError()
        }
    }
}
