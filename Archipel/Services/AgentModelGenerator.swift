import AgentKit
import ChatUI
import Foundation
import SuggestionKit

/// Writes suggestions with a model of one of the user's agents, through a hidden chat session
/// that is started for each suggestion and shut down after it (`ChatOneShots`), with the agent's
/// own sign-in.
///
/// Built per request by `SuggestionGeneratorFactory`, so the agent and model are the ones chosen
/// in Settings when the suggestion was asked for. It holds the app model weakly: a suggestion
/// still being written must not keep a closed model alive, and one that went away just yields
/// no suggestion.
nonisolated struct AgentModelGenerator: TextGenerator {
    struct Unavailable: Error {}

    /// The agent that answers; nil when no enabled agent can chat.
    let agentID: String?
    /// Nil keeps the agent's own default.
    let model: String?
    private weak var app: AppModel?

    @MainActor init(app: AppModel) {
        let agent = app.suggestionAgent
        agentID = agent?.id
        // A model is named the way its agent names it. One picked for an agent that has since
        // been disabled means nothing to the agent standing in for it.
        model = agent?.id == (app.settings.suggestionsAgentID ?? app.defaultAgent.id) ? app.settings.suggestionsModel : nil
        self.app = app
    }

    /// A cloud model would take far more than the on-device 6000 characters, but a branch name or
    /// commit title gets no better from pages more of diff, every character is sent to the
    /// agent's provider, and a longer prompt makes each suggestion slower and costlier.
    var inputBudget: Int { 24_000 }

    var availability: GeneratorAvailability {
        get async { await Self.availability(of: agentID, in: app) }
    }

    func generate(instructions: String, prompt: String) async throws -> String {
        try await Self.answer(ChatOneShots.message(instructions: instructions, prompt: prompt), agentID: agentID, model: model, in: app)
    }

    /// Never starts the agent: Settings asks this whenever it appears. A sign-in the agent wants
    /// is only known from an earlier suggestion.
    @MainActor private static func availability(of agentID: String?, in app: AppModel?) async -> GeneratorAvailability {
        guard let app, app.persistsRuns else {
            return .unavailable(reason: String(localized: "Suggestions from an agent model aren't available here."))
        }
        guard let agentID, let adapter = app.agentRegistry.adapter(id: agentID) else {
            return .unavailable(reason: String(localized: "An agent model needs an agent that can chat. Enable one under Agents."))
        }
        guard let launcher = await app.chatLauncher(for: adapter) else {
            return .unavailable(reason: String(localized: "\(adapter.displayName) can't run as a chat here."))
        }
        switch await ChatOpener.missingPart(of: launcher) {
        case .adapterNotInstalled?:
            return .unavailable(reason: String(localized: "The chat adapter for \(adapter.displayName) isn't installed yet. Open a chat with \(adapter.displayName) once to install it."))
        case let missing?:
            return .unavailable(reason: missing.localizedDescription)
        case nil:
            break
        }
        if app.agentSuggestions.needSignIn.contains(agentID) {
            return .refused(reason: String(localized: "Sign in to \(adapter.displayName) to use its model for suggestions."))
        }
        return .available
    }

    @MainActor private static func answer(_ message: String, agentID: String?, model: String?, in app: AppModel?) async throws -> String {
        guard let app, app.persistsRuns, let agentID, let adapter = app.agentRegistry.adapter(id: agentID), let support = adapter.acp else {
            throw Unavailable()
        }
        let question = ChatOneShots.Question(message: message, model: model, readOnlyModes: ChatOneShots.readOnlyModes(of: support))
        do {
            let reply = try await app.agentSuggestions.oneShots.answer(question, from: agentID) {
                guard let launcher = await app.chatLauncher(for: adapter),
                      let configuration = await app.chatOpener.suggestion(launcher: launcher)
                else { return nil }
                return ChatSession(configuration: configuration)
            }
            app.agentSuggestions.needSignIn.remove(agentID)
            return reply
        } catch ChatOneShotError.signInRequired(let message) {
            app.agentSuggestions.needSignIn.insert(agentID)
            throw ChatOneShotError.signInRequired(message)
        }
    }
}

/// What agent model suggestions keep between requests, for the app's lifetime.
@MainActor
final class AgentSuggestionSessions {
    let oneShots = ChatOneShots()
    /// Agents whose last suggestion was refused for want of a sign-in, until one gets through or a
    /// chat of theirs is answered. Only a note for Settings: the user can sign in from a terminal at
    /// any time, and nothing tells the app, so the next suggestion simply tries again.
    var needSignIn: Set<String> = []
}

extension AppModel {
    /// The agent whose model writes suggestions: the one chosen in Settings, else the default
    /// agent, else the first that can chat. Only agents that can chat qualify, since the answer
    /// comes from a chat session.
    var suggestionAgent: (any AgentAdapter)? {
        let agents = enabledAgents.filter { $0.acp != nil }
        let defaultID = defaultAgent.id
        let chosen = settings.suggestionsAgentID ?? defaultID
        return agents.first { $0.id == chosen } ?? agents.first { $0.id == defaultID } ?? agents.first
    }
}
