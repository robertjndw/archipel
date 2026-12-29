import ACPKit
import AgentKit
import ArchipelCore
import ChatUI
import Foundation

extension AppModel {
    /// Asks for a title written from `prompt` when the session has no name of its own yet, so it
    /// stops showing "Codex 2". `prompt` is the text the user just submitted: it goes to this one
    /// request and is dropped with it, never saved or logged.
    func suggestTitle(for id: Session.ID, fromPrompt prompt: String) {
        guard sessionStates[id]?.titleRequest == nil,
              let session = workspace.session(id: id), !session.hasOwnTitle,
              session.agent != .shell, session.script == nil,
              !session.agent.adapter.namesConversations,
              TitlePrompt.canTitle(prompt),
              let suggester = suggester(for: .sessionTitles)
        else { return }
        // Kept after the answer, not only while in flight: a failed request is not retried on a
        // later prompt, which would title the session after the middle of its conversation. Closing the
        // session forgets it, so one that is reopened without a title may ask once more.
        let request = UUID()
        sessionStates[id, default: SessionState()].titleRequest = request
        Task { [weak self] in
            guard let title = await suggester.sessionTitle(firstPrompt: prompt) else { return }
            // A different request means the session has started another conversation meanwhile.
            // Stored even when the agent has named the conversation: its title outranks this one,
            // and this one shows again should the agent's go away.
            guard let self, sessionStates[id]?.titleRequest == request,
                  let session = workspace.session(id: id), !session.hasCustomTitle, session.suggestedTitle == nil
            else { return }
            mutate { $0.updateSession(id: id) { $0.suggestedTitle = title } }
        }
    }

    /// The chat's side of `suggestTitle(for:fromPrompt:)`, read when it reports a submitted prompt.
    func suggestTitle(for id: Session.ID, from chat: ChatSession) {
        guard sessionStates[id]?.titleRequest == nil,
              let text = chat.transcript.items.reversed().lazy.compactMap({ item -> String? in
                  if case .userMessage(let message) = item { return message.text }
                  return nil
              }).first,
              let prompt = TitlePrompt.excerpt(text)
        else { return }
        suggestTitle(for: id, fromPrompt: prompt)
    }

    /// For a session that starts a new conversation: it can be titled again, and an answer still
    /// on its way about the old one is dropped. The caller clears `suggestedTitle` itself, in the
    /// same change as the agent's title.
    func forgetTitleSuggestion(of id: Session.ID) {
        sessionStates[id]?.titleRequest = nil
    }
}
