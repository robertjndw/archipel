import ACPKit
import AgentKit
import Foundation

extension ChatSession {
    /// The subagents the agent exposes as sessions of their own, at any depth, in the order they
    /// were announced. Read through `transcript`, which also holds what each did
    /// (`transcript(ofSubagent:)`) and where each shows (`presentation(of:)`).
    public var subagents: [ChatSubagent] {
        transcript.subagents
    }

    /// The subagents with a permission request or a question open, by session id.
    var subagentsAwaitingUser: Set<String> {
        guard !transcript.subagents.isEmpty else { return [] }
        return Set(permissionRequests.compactMap(\.subagentID) + elicitations.compactMap(\.subagentID))
    }

    /// Stops what one subagent is doing, when the agent lets the client do that: sends
    /// `session/cancel` for it and answers its open requests as cancelled. The subagent stays,
    /// and its parent can give it more work. Its state says when it has stopped.
    public func cancelSubagent(_ id: String) async {
        guard let client, let subagent = transcript.subagent(id: id), subagent.canCancel else { return }
        if !dropRequests(ofSubagent: id, transcript: &transcript).isEmpty { announceNextRequest() }
        await client.cancel(sessionId: id, answeringRequestsOf: [id])
    }

    /// A subagent reported cancelled work: its requests are handled as if the user had cancelled
    /// it, which the protocol asks for. Other states leave them; a subagent whose work only
    /// paused can still want its answers.
    func subagentChanged(_ update: SubagentUpdate, transcript: inout ChatTranscript) {
        guard case .set(.idle(.cancelled?, _)) = update.state else { return }
        let unanswered = dropRequests(ofSubagent: update.sessionId, transcript: &transcript)
        if let client, !unanswered.isEmpty {
            Task {
                for id in unanswered { await client.answerAsCancelled(id) }
            }
        }
    }

    /// Takes away the subagent's permission requests and questions, recording the questions as
    /// cancelled. Returns their ids, for the caller to answer or leave to the connection.
    @discardableResult
    func dropRequests(ofSubagent id: String, transcript: inout ChatTranscript) -> [JSONRPCID] {
        let permissions = permissionRequests.filter { $0.subagentID == id }.map(\.id)
        if !permissions.isEmpty { permissionRequests.removeAll { $0.subagentID == id } }
        return permissions + dropElicitations(where: { $0.subagentID == id }, transcript: &transcript)
    }
}

extension ClientFeatures {
    /// What the app's chats with this agent handle: `.chat`, and `.subagents` for an agent whose
    /// adapter is known to expose them the way the protocol describes.
    public static func chat(for support: ACPSupport) -> ClientFeatures {
        support.exposesSubagents ? chat.union(.subagents) : chat
    }
}
