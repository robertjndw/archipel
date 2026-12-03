import AgentKit
import ArchipelCore
import ChatUI
import Foundation

/// Why signing an agent out did not work, in a sentence for Settings.
struct AccountError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

extension AppModel {
    /// Starting an agent, initializing it and waiting for its answer can each take a while; the
    /// whole sign-out gets this long before Settings says the agent did not respond.
    static let signOutPatience: Duration = .seconds(30)

    /// Signs `agent` out of its account. Uses an open chat of the agent when one can ask; otherwise
    /// starts the agent for only this, without installing anything. Other open chats of the agent
    /// are left alone: the agent refuses their next prompt, and that asks for a sign-in.
    ///
    /// Throws `AccountError` with what to tell the user, or `CancellationError`.
    func signOut(of agent: any AgentAdapter) async throws {
        let openChat = chats.first { id, chat in
            workspace.session(id: id)?.agent.rawValue == agent.id && chat.canSignOut
        }?.value
        if let openChat {
            guard await openChat.signOut() else {
                throw AccountError(message: openChat.notice ?? "Couldn't sign out of \(agent.displayName).")
            }
            return
        }
        let result = await signOutWithoutChat(agent)
        switch result {
        case .signedOut: return
        case .cancelled: throw CancellationError()
        case .failed(let message): throw AccountError(message: message)
        }
    }

    private func signOutWithoutChat(_ agent: any AgentAdapter) async -> SignOutResult {
        guard let launcher = await chatLauncher(for: agent) else {
            return ChatAgentServiceError.unsupported.signOutResult(agentName: agent.displayName)
        }
        // A folder of its own, as for the model catalog: an agent reads the instructions and
        // settings of where it starts, and no project of the user's should be opened to sign out.
        let folder = runsDirectory.deletingLastPathComponent().appending(path: "agent-account", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failed("Couldn't sign out. \(error.localizedDescription)")
        }
        let service = ChatAgentService(configuration: ChatSession.Configuration(
            launcher: launcher,
            workingDirectory: folder.path(percentEncoded: false),
            clientInfo: Self.chatClientInfo,
            // Signing out is no reason to download an adapter; one never installed holds no sign-in.
            installsAdapter: false
        ))
        let patience = Self.signOutPatience
        let agentName = agent.displayName
        return await withTaskGroup(of: SignOutResult?.self) { group in
            group.addTask {
                do throws(ChatAgentServiceError) {
                    try await service.signOut()
                    return .signedOut
                } catch {
                    return error.signOutResult(agentName: agentName)
                }
            }
            group.addTask {
                // Nil when cancelled, so the caller's cancellation is not mistaken for a timeout.
                guard (try? await Task.sleep(for: patience)) != nil else { return nil }
                return .timedOut(agentName: agentName)
            }
            // The service stops its agent when cancelled, so the group's end waits for that too.
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .cancelled
        }
    }
}
