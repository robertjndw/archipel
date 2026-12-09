import Foundation

/// A deterministic generator for tests, previews and UI tests.
public struct FakeGenerator: TextGenerator {
    public let availability: GeneratorAvailability
    public let inputBudget: Int
    private let reply: @Sendable (_ instructions: String, _ prompt: String) throws -> String

    /// Answers every request with `reply`.
    public init(reply: String, availability: GeneratorAvailability = .available, inputBudget: Int = 6000) {
        self.init(availability: availability, inputBudget: inputBudget) { _, _ in reply }
    }

    /// Fails every request with `error`.
    public init(error: any Error & Sendable, availability: GeneratorAvailability = .available, inputBudget: Int = 6000) {
        self.init(availability: availability, inputBudget: inputBudget) { _, _ in throw error }
    }

    public init(
        availability: GeneratorAvailability = .available,
        inputBudget: Int = 6000,
        reply: @escaping @Sendable (_ instructions: String, _ prompt: String) throws -> String
    ) {
        self.availability = availability
        self.inputBudget = inputBudget
        self.reply = reply
    }

    public func generate(instructions: String, prompt: String) async throws -> String {
        try reply(instructions, prompt)
    }
}
