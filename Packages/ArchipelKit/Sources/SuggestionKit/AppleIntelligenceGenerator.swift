import Foundation
import FoundationModels

/// The on-device Apple Intelligence model through FoundationModels.
public struct AppleIntelligenceGenerator: TextGenerator {
    public init() {}

    public var availability: GeneratorAvailability {
        get async {
            Self.availability(SystemLanguageModel.default.availability)
        }
    }

    /// The on-device context is 4096 tokens for instructions, prompt and reply together. At roughly three
    /// characters per token 6000 characters is about 2000 tokens, which leaves room for the instructions,
    /// the reply and for code, which tokenizes denser than prose. Going over fails the whole request, so
    /// this errs low.
    public var inputBudget: Int { 6000 }

    public func generate(instructions: String, prompt: String) async throws -> String {
        // A fresh session per request: a session answers one request at a time and keeps every exchange
        // in its context, so reusing one would let one suggestion leak into the next and fill the window.
        let session = LanguageModelSession(instructions: instructions)
        // Low temperature: these are labels for the user's own work, where a stable answer beats variety.
        let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 120)
        let response = try await session.respond(to: prompt, options: options)
        return response.content
    }

    static func availability(_ availability: SystemLanguageModel.Availability) -> GeneratorAvailability {
        switch availability {
        case .available:
            return .available
        case .unavailable(.deviceNotEligible):
            return .unavailable(reason: String(localized: "This Mac does not support Apple Intelligence."))
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable(reason: String(localized: "Apple Intelligence is turned off in System Settings."))
        case .unavailable(.modelNotReady):
            return .unavailable(reason: String(localized: "The Apple Intelligence model is still downloading."))
        case .unavailable:
            return .unavailable(reason: String(localized: "Apple Intelligence is not available right now."))
        }
    }
}
