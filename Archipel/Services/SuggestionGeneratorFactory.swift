import Foundation
import SuggestionKit

enum SuggestionGeneratorFactory {
    /// What every suggestion says in the UI test build and in previews. It passes each sanitizer and
    /// stays recognizable: `fix-login-crash` as a branch, `fix login crash` as anything else.
    static let fakeReply = "fix login crash"

    /// The generator for the provider chosen in `model.settings` right now. Built per request rather
    /// than kept, so a provider switched in Settings applies to the next suggestion. The UI test build
    /// never reaches a real model: its answers have to be the same on every machine.
    static func live(for model: AppModel) -> any TextGenerator {
        #if UITESTS
        FakeGenerator(reply: fakeReply)
        #else
        switch model.settings.suggestionsProvider {
        case .appleIntelligence: AppleIntelligenceGenerator()
        case .agentModel: AgentModelGenerator(app: model)
        }
        #endif
    }
}
