#if DEBUG
import ACPKit
import Foundation

/// A short, realistic coding conversation for previews and the app's preview model.
public enum ChatPreviewSamples {
    public static let userPrompt = "The login form accepts an empty password. Can you fix that and add a test?"

    public static let thought = """
    The validation lives in LoginViewModel. I should check how it decides the form is valid, \
    then tighten the password check and cover it with a test in LoginViewModelTests.
    """

    public static let readCall = ToolCall(
        toolCallId: "sample-read",
        title: "Read Sources/Login/LoginViewModel.swift",
        kind: .read,
        status: .completed,
        locations: [ToolCallLocation(path: "/Users/me/Projects/Acme/Sources/Login/LoginViewModel.swift", line: 18)]
    )

    public static let searchCall = ToolCall(
        toolCallId: "sample-search",
        title: "Search for \"isFormValid\"",
        kind: .search,
        status: .completed,
        content: [.content(.text("Sources/Login/LoginViewModel.swift:24\nSources/Login/LoginView.swift:61"))]
    )

    public static let editCall = ToolCall(
        toolCallId: "sample-edit",
        title: "Edit Sources/Login/LoginViewModel.swift",
        kind: .edit,
        status: .completed,
        content: [.diff(
            path: "/Users/me/Projects/Acme/Sources/Login/LoginViewModel.swift",
            oldText: """
            var isFormValid: Bool {
                !email.isEmpty
            }
            """,
            newText: """
            var isFormValid: Bool {
                !email.isEmpty && !password.trimmingCharacters(in: .whitespaces).isEmpty
            }
            """
        )],
        locations: [ToolCallLocation(path: "/Users/me/Projects/Acme/Sources/Login/LoginViewModel.swift", line: 24)]
    )

    public static let testCall = ToolCall(
        toolCallId: "sample-test",
        title: "swift test --filter LoginViewModelTests",
        kind: .execute,
        status: .completed,
        rawInput: ["command": "swift test --filter LoginViewModelTests"],
        terminalOutput: """
        Building for debugging...
        Build complete! (4.12s)
        Test Suite 'LoginViewModelTests' started.
        Test Case 'testEmptyPasswordIsInvalid' passed (0.002 seconds).
        Test Case 'testValidCredentials' passed (0.001 seconds).
        Executed 2 tests, with 0 failures in 0.003 seconds
        """,
        terminalExitCode: 0
    )

    public static let reply = """
    Fixed. The form only checked the email, so an empty password slipped through.

    `isFormValid` now also requires a password that is not just spaces:

    ```swift
    var isFormValid: Bool {
        !email.isEmpty && !password.trimmingCharacters(in: .whitespaces).isEmpty
    }
    ```

    I added **`testEmptyPasswordIsInvalid`** to `LoginViewModelTests`, and both tests pass.
    """

    public static let plan: [PlanEntry] = [
        PlanEntry(content: "Find where the login form is validated", priority: .high, status: .completed),
        PlanEntry(content: "Require a non-empty password", priority: .high, status: .completed),
        PlanEntry(content: "Add a test for the empty password", priority: .medium, status: .completed),
        PlanEntry(content: "Run the login tests", priority: .low, status: .inProgress),
    ]

    public static let permissionOptions: [PermissionOption] = [
        PermissionOption(optionId: "allow-once", name: "Allow", kind: .allowOnce),
        PermissionOption(optionId: "allow-always", name: "Always Allow", kind: .allowAlways),
        PermissionOption(optionId: "reject", name: "Reject", kind: .rejectOnce),
    ]

    public static let modes = SessionModeState(
        currentModeId: "default",
        availableModes: [
            SessionMode(id: "default", name: "Default", description: "Asks before editing files"),
            SessionMode(id: "acceptEdits", name: "Accept Edits", description: "Edits files without asking"),
            SessionMode(id: "plan", name: "Plan", description: "Plans without changing anything"),
        ]
    )

    public static let configOptions: [SessionConfigOption] = [
        SessionConfigOption(
            id: "mode", name: "Mode", category: .mode, type: .select, currentValue: "default",
            options: .flat(modes.availableModes.map { ConfigOptionValue(value: $0.id, name: $0.name, description: $0.description) })
        ),
        SessionConfigOption(
            id: "model", name: "Model", category: .model, type: .select, currentValue: "sonnet",
            options: .flat([
                ConfigOptionValue(value: "sonnet", name: "Sonnet", description: "Fast and capable"),
                ConfigOptionValue(value: "opus", name: "Opus", description: "Most capable"),
            ])
        ),
        SessionConfigOption(
            id: "effort", name: "Effort", category: .thoughtLevel, type: .select, currentValue: "medium",
            options: .flat([
                ConfigOptionValue(value: "low", name: "Low"),
                ConfigOptionValue(value: "medium", name: "Medium"),
                ConfigOptionValue(value: "high", name: "High"),
            ])
        ),
    ]

    /// A finished turn: prompt, thought, a read, a search, an edit with a diff, a test run with
    /// output, a Markdown reply with a code block, and a plan.
    public static var finishedConversation: ChatTranscript {
        var transcript = startedConversation
        transcript.apply(.toolCall(editCall))
        transcript.apply(.toolCall(testCall))
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text(reply), messageId: "sample-reply")))
        transcript.apply(.plan(plan))
        transcript.apply(.sessionInfo(SessionInfoUpdate(title: "Reject empty passwords at login")))
        transcript.apply(.usage(UsageUpdate(used: 38_400, size: 200_000)))
        transcript.endTurn(.endTurn)
        return transcript
    }

    /// A turn in progress: the reply is half written and the test run is still going.
    public static var streamingConversation: ChatTranscript {
        var transcript = startedConversation
        transcript.apply(.toolCall(editCall))
        var running = testCall
        running.status = .inProgress
        running.terminalOutput = "Building for debugging...\n"
        running.terminalExitCode = nil
        transcript.apply(.toolCall(running))
        transcript.apply(.agentMessageChunk(ContentChunk(content: .text("Fixed. The form only checked the email, so an empty pass"), messageId: "sample-reply")))
        var plan = plan
        plan[2].status = .inProgress
        plan[3].status = .pending
        transcript.apply(.plan(plan))
        return transcript
    }

    /// What Claude kept when it compacted the sample conversation.
    public static let compactionSummary = """
    The user asked to reject empty passwords at login. `isFormValid` in **LoginViewModel** now \
    also requires a password that is not just spaces, and `testEmptyPasswordIsInvalid` covers it.

    Still to do: run the whole test suite and update the changelog.
    """

    /// The finished conversation compacted, then a new turn that runs into a second compaction.
    public static var compactingConversation: ChatTranscript {
        var transcript = finishedConversation
        transcript.apply(.compaction(CompactionUpdate(compactionId: "sample-compaction-1", status: .inProgress)))
        transcript.apply(.compaction(CompactionUpdate(compactionId: "sample-compaction-1", status: .completed, summary: .set([.text(compactionSummary)]))))
        transcript.appendUserPrompt([.text("Now run the whole test suite and update the changelog.")])
        var suite = testCall
        suite.toolCallId = "sample-suite"
        suite.title = "swift test"
        suite.rawInput = ["command": "swift test"]
        transcript.apply(.toolCall(suite))
        transcript.apply(.compaction(CompactionUpdate(compactionId: "sample-compaction-2", status: .inProgress)))
        return transcript
    }

    /// A turn that ran out of output partway through its reply.
    public static var stoppedConversation: ChatTranscript {
        var transcript = startedConversation
        transcript.apply(.toolCall(editCall))
        transcript.apply(.agentMessageChunk(ContentChunk(
            content: .text("Fixed. The form only checked the email, so an empty password slipped through.\n\nNext I'll add a test that"),
            messageId: "sample-reply"
        )))
        transcript.apply(.usage(UsageUpdate(used: 152_000, size: 200_000, cost: .init(amount: 1.84, currency: "USD"))))
        transcript.endTurn(.maxTokens)
        return transcript
    }

    /// Three plans at once: steps under way, a document, and steps not started.
    public static var severalPlansConversation: ChatTranscript {
        var transcript = streamingConversation
        transcript.apply(.planUpdate(.markdown(planId: "sample-plan-doc", content: """
        # Release checklist

        1. Run the whole test suite.
        2. Update `CHANGELOG.md` with the password fix.
        3. Tag **1.4.2** and push the tag.
        """, path: "/Users/me/Projects/Acme/.plans/release.md")))
        transcript.apply(.planUpdate(.items(planId: "sample-plan-later", entries: [
            PlanEntry(content: "Write the release notes", status: .pending),
            PlanEntry(content: "Tell support about the fix", status: .pending),
        ])))
        return transcript
    }

    /// One notice from the agent of each severity, oldest first.
    public static let agentNotices: [ChatAgentNotice] = [
        ChatAgentNotice(severity: .info, title: "Switched to Sonnet", description: "Opus is busy right now. Sonnet answers until it is back."),
        ChatAgentNotice(severity: .warning, title: "Approaching your usage limit", description: "You have used 90% of this week's limit. It resets on Monday at 9:00."),
        ChatAgentNotice(severity: .error, title: "Couldn't reach the model provider", description: "The request timed out. Your next message tries again."),
    ]

    /// The edit, proposed and waiting for the user's answer.
    public static var pendingEditConversation: ChatTranscript {
        var transcript = startedConversation
        var pending = editCall
        pending.status = .pending
        transcript.apply(.toolCall(pending))
        return transcript
    }

    /// The permission request that goes with `pendingEditConversation`.
    public static var editPermissionRequest: ChatPermissionRequest {
        var pending = editCall
        pending.status = .pending
        return ChatPermissionRequest(
            id: .int(0),
            options: permissionOptions,
            toolCall: pending,
            requestedToolCall: ToolCallUpdate(toolCallId: editCall.toolCallId, title: editCall.title)
        )
    }

    /// A question shaped the way Claude's adapter asks one: a titled single choice, then an
    /// optional field for an answer of the user's own.
    public static var choiceQuestion: ChatElicitation {
        ChatElicitation(
            id: .int(1),
            message: "Should empty passwords show an error right away, or only when the form is sent?",
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "question_0", title: "Validation", kind: .singleChoice(.init(options: [
                    ElicitationOption(value: "Right away", title: "Right away", description: "Show the error as soon as the field loses focus"),
                    ElicitationOption(value: "On submit", title: "On submit", description: "Only check when the user taps Sign In"),
                ]))),
                ElicitationField(
                    name: "question_0_custom", title: "Other",
                    description: "Type your own answer, or add a note to the option you chose above (optional).",
                    kind: .text(.init())
                ),
            ])),
            sessionId: "preview",
            toolCallId: "sample-ask"
        )
    }

    /// A form with one field of each kind.
    public static var formQuestion: ChatElicitation {
        ChatElicitation(
            id: .int(2),
            message: "A few details for the release notes.",
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "title", title: "Title", isRequired: true, kind: .text(.init(minLength: 3, maxLength: 60))),
                ElicitationField(name: "email", title: "Contact", kind: .text(.init(format: .email))),
                ElicitationField(name: "build", title: "Build number", kind: .integer(.init(minimum: 1, defaultValue: 42))),
                ElicitationField(name: "public", title: "Publish", kind: .boolean(default: false)),
                ElicitationField(name: "platforms", title: "Platforms", kind: .multipleChoice(.init(options: [
                    ElicitationOption(value: "mac", title: "macOS"),
                    ElicitationOption(value: "ios", title: "iOS"),
                ], minItems: 1))),
            ])),
            sessionId: "preview"
        )
    }

    /// Claude asking several things at once: a generic message, and each question on its own page
    /// with a short header, the second one a multiple choice.
    public static var severalQuestions: ChatElicitation {
        func other(_ name: String) -> ElicitationField {
            ElicitationField(
                name: "\(name)_custom", title: "Other",
                description: "Type your own answer, or add a note to the option you chose above (optional).",
                kind: .text(.init())
            )
        }
        return ChatElicitation(
            id: .int(4),
            message: "Claude Code has a few questions before it sets up the database.",
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "question_0", title: "Database", description: "Which database should the app use?", kind: .singleChoice(.init(options: [
                    ElicitationOption(value: "PostgreSQL", title: "PostgreSQL", description: "Relational, runs as a server; the team already hosts one"),
                    ElicitationOption(value: "SQLite", title: "SQLite", description: "A single file next to the app, nothing to run"),
                    ElicitationOption(value: "MongoDB", title: "MongoDB", description: "Documents instead of tables"),
                ]))),
                other("question_0"),
                ElicitationField(name: "question_1", title: "Migrations", description: "What should the first migration set up?", kind: .multipleChoice(.init(options: [
                    ElicitationOption(value: "Schema", title: "Schema", description: "Tables for users, sessions and posts"),
                    ElicitationOption(value: "Seed data", title: "Seed data", description: "A few sample users for local development"),
                    ElicitationOption(value: "Indexes", title: "Indexes"),
                ]))),
                other("question_1"),
                ElicitationField(name: "question_2", title: "Tests", description: "Where should database tests run?", kind: .singleChoice(.init(options: [
                    ElicitationOption(value: "In memory", title: "In memory", description: "Fast, but not the real engine"),
                    ElicitationOption(value: "In a container", title: "In a container", description: "The real engine, started for each run"),
                ]))),
                other("question_2"),
            ])),
            sessionId: "preview",
            toolCallId: "sample-ask"
        )
    }

    /// Claude asking one thing that takes several answers.
    public static var multipleChoiceQuestion: ChatElicitation {
        ChatElicitation(
            id: .int(6),
            message: "Which checks should run before every push?",
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "question_0", title: "Checks", kind: .multipleChoice(.init(options: [
                    ElicitationOption(value: "Lint", title: "Lint", description: "SwiftLint with the project's rules"),
                    ElicitationOption(value: "Unit tests", title: "Unit tests", description: "The package tests, about a minute"),
                    ElicitationOption(value: "UI tests", title: "UI tests", description: "Slow; better left to CI"),
                ]))),
                ElicitationField(
                    name: "question_0_custom", title: "Other",
                    description: "Type your own answer, or add a note to the option you chose above (optional).",
                    kind: .text(.init())
                ),
            ])),
            sessionId: "preview",
            toolCallId: "sample-ask"
        )
    }

    /// A question and options long enough to wrap and be cut short.
    public static var longQuestion: ChatElicitation {
        ChatElicitation(
            id: .int(7),
            message: """
            The login screen currently validates the password field only when the form is submitted, but the design \
            document says errors should appear inline. Which behavior should the new LoginViewModel implement, and \
            should the same rule apply to the email field as well?
            """,
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "question_0", title: "Validation", kind: .singleChoice(.init(options: [
                    ElicitationOption(
                        value: "Inline", title: "Validate inline as the user types in either field, debounced by a quarter of a second",
                        description: "Matches the design document and gives the quickest feedback, at the cost of showing errors early"
                    ),
                    ElicitationOption(value: "Submit", title: "On submit", description: "Keeps today's behavior"),
                ]))),
                ElicitationField(name: "question_0_custom", title: "Other", kind: .text(.init())),
            ])),
            sessionId: "preview"
        )
    }

    /// A question whose one required field is of a kind no client knows.
    public static var unanswerableQuestion: ChatElicitation {
        ChatElicitation(
            id: .int(5),
            message: "Pick a color for the new label.",
            content: .form(ElicitationSchema(fields: [
                ElicitationField(name: "color", title: "Color", isRequired: true, kind: .unknown(type: "color")),
            ])),
            sessionId: "preview"
        )
    }

    /// Claude asking as many things as it can at once: `severalQuestions` and one more.
    public static var fourQuestions: ChatElicitation {
        let three = severalQuestions
        guard case let .form(schema) = three.content else { return three }
        return ChatElicitation(id: .int(8), message: three.message, content: .form(ElicitationSchema(fields: schema.fields + [
            ElicitationField(name: "question_3", title: "Hosting", description: "Where should the database run in production?", kind: .singleChoice(.init(options: [
                ElicitationOption(value: "Managed", title: "A managed service", description: "Backups and upgrades are someone else's job"),
                ElicitationOption(value: "Own server", title: "Our own server", description: "Next to the app, on the machine we already pay for"),
            ]))),
            ElicitationField(name: "question_3_custom", title: "Other", kind: .text(.init())),
        ])), sessionId: three.sessionId, toolCallId: three.toolCallId)
    }

    /// Four questions whose headers are longer than the short ones Claude is asked for, so the
    /// steps do not all fit in a narrow pane.
    public static var longHeaderQuestions: ChatElicitation {
        func question(_ index: Int, _ title: String, _ description: String, _ options: [String]) -> [ElicitationField] {
            [
                ElicitationField(name: "question_\(index)", title: title, description: description, kind: .singleChoice(.init(
                    options: options.map { ElicitationOption(value: $0, title: $0) }
                ))),
                ElicitationField(name: "question_\(index)_custom", title: "Other", kind: .text(.init())),
            ]
        }
        return ChatElicitation(
            id: .int(9),
            message: "Claude Code has a few questions about the sync rewrite.",
            content: .form(ElicitationSchema(fields:
                question(0, "Conflict resolution", "What should happen when two devices edit the same note?", ["Last write wins", "Keep both copies"])
                    + question(1, "Offline behavior", "How long may a device stay offline before it has to sync in full?", ["A day", "A week", "No limit"])
                    + question(2, "Migration of existing data", "When should old notes move to the new format?", ["On first launch", "In the background"])
                    + question(3, "Error reporting", "Where should sync errors be shown?", ["In the sidebar", "As a notification"])
            )),
            sessionId: "preview",
            toolCallId: "sample-ask"
        )
    }

    /// `pendingEditConversation` before the edit, with `question` asked and still open.
    public static func askingConversation(_ question: ChatElicitation) -> ChatTranscript {
        var transcript = startedConversation
        _ = transcript.appendQuestion(message: question.message, toolCallId: question.toolCallId)
        return transcript
    }

    /// A page to open, as an agent asks for an MCP server's sign-in.
    public static var linkQuestion: ChatElicitation {
        ChatElicitation(
            id: .int(3),
            message: "Authenticate with MCP server linear",
            content: .url(URL(string: "https://mcp.linear.app/authorize?client=archipel")!, elicitationId: "mcp-oauth-1"),
            sessionId: "preview"
        )
    }

    private static var startedConversation: ChatTranscript {
        var transcript = ChatTranscript()
        transcript.apply(SessionSetup(modes: modes, configOptions: configOptions))
        transcript.apply(.availableCommands([
            AvailableCommand(name: "compact", description: "Summarize the conversation to free up context"),
            AvailableCommand(name: "review", description: "Review the current changes", inputHint: "branch or path"),
        ]))
        transcript.appendUserPrompt([.text(userPrompt)])
        transcript.apply(.agentThoughtChunk(ContentChunk(content: .text(thought), messageId: "sample-thought")))
        transcript.apply(.toolCall(readCall))
        transcript.apply(.toolCall(searchCall))
        return transcript
    }
}
#endif
