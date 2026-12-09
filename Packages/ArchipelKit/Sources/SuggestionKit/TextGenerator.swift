import Foundation

/// A language model that turns one prompt into one reply. The only thing a provider implements;
/// everything that decides what to ask and what to keep lives in `Suggester`.
public protocol TextGenerator: Sendable {
    var availability: GeneratorAvailability { get async }

    /// How many characters of prompt the provider takes, instructions not counted. `Suggester` trims its
    /// input to this, so a provider with a small context window gets a shorter diff instead of an error.
    var inputBudget: Int { get }

    /// `instructions` is trusted text written by the app; `prompt` carries the user's diff, titles and
    /// messages. Providers that distinguish the two must keep them apart, since models give instructions
    /// priority over the prompt and that is what keeps a diff from steering the reply.
    func generate(instructions: String, prompt: String) async throws -> String
}

public enum GeneratorAvailability: Sendable, Equatable {
    case available
    /// `reason` is a short sentence for the settings footnote.
    case unavailable(reason: String)

    public var isAvailable: Bool {
        self == .available
    }
}
