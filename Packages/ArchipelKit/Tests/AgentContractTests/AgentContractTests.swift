import ACPKit
import AgentKit
import ArchipelCore
import Foundation
import Testing

/// What Archipel needs from each agent, checked with the real program: its launch options, its hooks, the
/// prompt the app reads from its screen and the key that answers it. Any update of an agent can change these.
///
/// The home folder is made up and a stand-in takes the place of the API, so no login is needed and no real
/// model is asked. agent-tests.yml runs them once a week. To run them here:
/// `ARCHIPEL_EXPECTS_AGENTS=1 swift test --filter AgentContractTests`
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ARCHIPEL_EXPECTS_AGENTS"] != nil, "only with ARCHIPEL_EXPECTS_AGENTS set"), .serialized, .timeLimit(.minutes(5)))
struct AgentContractTests {
    @Test(arguments: Contract.all)
    func aRequestIsAnsweredFromOutsideAndTheConversationGoesOn(_ contract: Contract) async throws {
        let session = try await AgentSession(contract)
        defer { session.end() }

        try await session.start()
        if let option = contract.startOption { try await session.choose(option.label, number: option.number) }

        try await session.wait("asking for permission") { $0.activity.status == .needsAttention(.permission) }
        let request = try #require(session.activity.pendingRequest)
        #expect(request.summary?.contains(AgentSession.command) == true, session.report)
        if contract.hasHooks { #expect(session.activity.canAnswerUnseen, session.report) }

        if let key = contract.allowKey {
            // Its request is reported before it is drawn.
            try await session.wait("showing the request") { $0.screen.contains("Allow once") }
            session.type(key)
        } else {
            // As a press on Allow in a notification does it.
            let subject = try #require(RequestSubject(request.summary), session.report)
            try await session.wait("showing a prompt the app can read") { ApprovalPrompt.parse(screen: $0.screen)?.isAbout(subject) == true }
            switch try #require(ApprovalPrompt.parse(screen: session.screen)).allow {
            case .character(let character): session.type(String(character))
            case .enter: session.type("\r")
            case .escape: Issue.record("Escape would turn the request down")
            }
        }

        try await session.wait("running the command") { _ in FileManager.default.fileExists(atPath: session.project.appending(path: "made.txt").path) }
        try await session.wait("finished") { $0.activity.status == .finished }
        // OpenCode doesn't say what it answered.
        if contract.agent != .opencode { #expect(session.activity.lastMessage == ModelAPI.lastWords, session.report) }

        // Without hooks the app never learns the conversation's id.
        guard contract.hasHooks else { return }
        #expect(session.agentSessionID != nil, session.report)
        try await session.start(resuming: true)
        try await session.wait("showing the conversation again") { $0.screen.contains(AgentSession.prompt) && $0.screen.contains(ModelAPI.lastWords) }
    }

    /// Claude draws a prompt of its own for each of these.
    private nonisolated static let otherCalls: [ModelAPI.Call] = [
        .init(tool: "WebFetch", input: ["url": "https://example.invalid/docs", "prompt": "Summarize"]),
        .init(tool: "WebSearch", input: ["query": "swift concurrency"]),
        .init(tool: "Write", input: ["file_path": "~/new.txt", "content": "new"]),
        .init(tool: "Read", input: ["file_path": "/private/etc/hosts"]),
    ]

    @Test(arguments: otherCalls)
    func aPromptThatIsNotForACommandIsRecognizedAndTurnedDown(_ call: ModelAPI.Call) async throws {
        let session = try await AgentSession(.claude, call: call)
        defer { session.end() }
        try await session.start()
        try await session.wait("asking for permission") { $0.activity.status == .needsAttention(.permission) }
        let subject = try #require(RequestSubject(session.activity.pendingRequest?.summary), session.report)
        try await session.wait("showing a prompt the app can read") { ApprovalPrompt.parse(screen: $0.screen)?.isAbout(subject) == true }
        // Deny. The agent then waits for the user.
        session.type("\u{1B}")
        try await session.wait("back at its prompt") { ApprovalPrompt.trailingMenu(in: $0.screen) == nil }
    }
}
