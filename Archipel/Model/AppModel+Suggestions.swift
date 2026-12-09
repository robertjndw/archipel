import SuggestionKit

/// Smart Suggestions: short text a model writes for branches, commits, session titles and
/// notifications. Every call site falls back to what it showed before when these return nil.
extension AppModel {
    /// The provider chosen in Settings, whether or not the feature is on. Settings uses it to say why
    /// suggestions would not come.
    var suggestionGenerator: any TextGenerator {
        makeSuggestionGenerator(self)
    }

    /// Nil while Smart Suggestions is off. Ask again for each suggestion instead of keeping one, since
    /// the provider can change in Settings at any time.
    var suggester: Suggester? {
        settings.suggestionsEnabled ? Suggester(generator: suggestionGenerator) : nil
    }

    /// Why the chosen provider cannot write suggestions right now. Nil when it can, or when the
    /// feature is off and the question does not arise.
    func suggestionsUnavailableReason() async -> String? {
        guard settings.suggestionsEnabled else { return nil }
        if case .unavailable(let reason) = await suggestionGenerator.availability { return reason }
        return nil
    }

    /// Nil unless the feature, the switch of `kind` and the chosen provider all allow it.
    func suggester(for kind: AppSettings.SuggestionKind) -> Suggester? {
        settings.suggests(kind) ? Suggester(generator: suggestionGenerator) : nil
    }
}
