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
    /// The last request was refused, for want of a sign-in for example, and only another one can
    /// tell whether that still holds. Still asked, while the settings footnote shows `reason`.
    case refused(reason: String)
    /// `reason` is a short sentence for the settings footnote.
    case unavailable(reason: String)

    /// Whether a request is worth making.
    public var isAvailable: Bool {
        if case .unavailable = self { false } else { true }
    }

    /// What keeps suggestions from coming, as far as is known.
    public var reason: String? {
        switch self {
        case .available: nil
        case .refused(let reason), .unavailable(let reason): reason
        }
    }
}
