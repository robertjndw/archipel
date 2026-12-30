import Foundation

public struct BranchNameContext: Sendable, Equatable {
    public var sessionTitles: [String]
    /// Subjects of the commits already made on the branch. An agent that committed its work leaves a
    /// clean tree, so these are then the only description of what the branch holds.
    public var commitSubjects: [String]
    public var changedFiles: [String]
    public var diff: String

    public init(sessionTitles: [String] = [], commitSubjects: [String] = [], changedFiles: [String] = [], diff: String = "") {
        self.sessionTitles = sessionTitles
        self.commitSubjects = commitSubjects
        self.changedFiles = changedFiles
        self.diff = diff
    }
}

public struct CommitMessageContext: Sendable, Equatable {
    public var changedFiles: [String]
    public var diff: String
    /// Subjects of the latest commits, shown to the model as examples of the repository's style.
    public var recentSubjects: [String]
    public var branchName: String

    public init(changedFiles: [String] = [], diff: String = "", recentSubjects: [String] = [], branchName: String = "") {
        self.changedFiles = changedFiles
        self.diff = diff
        self.recentSubjects = recentSubjects
        self.branchName = branchName
    }
}

/// Asks a `TextGenerator` for short pieces of text and keeps only replies that clean up into the expected
/// shape. Every method returns nil instead of throwing, because a suggestion is optional: callers fall back
/// to what they showed before whenever the provider is off, fails, is cancelled or answers with garbage.
public struct Suggester: Sendable {
    public let generator: any TextGenerator

    public init(generator: any TextGenerator) {
        self.generator = generator
    }

    public var availability: GeneratorAvailability {
        get async { await generator.availability }
    }

    public func branchName(_ context: BranchNameContext) async -> String? {
        let prompt = SuggestionPrompts.branchName(context, budget: generator.inputBudget)
        return await suggestion(instructions: SuggestionPrompts.branchNameInstructions, prompt: prompt,
                                sanitize: SuggestionSanitizer.branchName)
    }

    public func commitMessage(_ context: CommitMessageContext) async -> String? {
        let prompt = SuggestionPrompts.commitMessage(context, budget: generator.inputBudget)
        let conventional = SuggestionPrompts.usesConventionalCommits(context.recentSubjects)
        return await suggestion(instructions: SuggestionPrompts.commitMessageInstructions(conventional: conventional), prompt: prompt,
                                sanitize: SuggestionSanitizer.commitMessage)
    }

    public func sessionTitle(firstPrompt: String) async -> String? {
        let prompt = SuggestionPrompts.sessionTitle(firstPrompt: firstPrompt, budget: generator.inputBudget)
        return await suggestion(instructions: SuggestionPrompts.sessionTitleInstructions, prompt: prompt,
                                sanitize: SuggestionSanitizer.sessionTitle)
    }

    public func attentionLine(lastMessage: String) async -> String? {
        let prompt = SuggestionPrompts.attentionLine(lastMessage: lastMessage, budget: generator.inputBudget)
        return await suggestion(instructions: SuggestionPrompts.attentionLineInstructions, prompt: prompt,
                                sanitize: SuggestionSanitizer.attentionLine)
    }

    private func suggestion(
        instructions: String,
        prompt: String?,
        sanitize: (String) -> String?
    ) async -> String? {
        guard let prompt, !Task.isCancelled, await generator.availability.isAvailable else { return nil }
        guard let reply = try? await generator.generate(instructions: instructions, prompt: LikelySecrets.redacted(prompt)) else {
            return nil
        }
        // A reply that arrives after the caller gave up describes a state the caller has moved past.
        guard !Task.isCancelled else { return nil }
        return sanitize(reply)
    }
}
