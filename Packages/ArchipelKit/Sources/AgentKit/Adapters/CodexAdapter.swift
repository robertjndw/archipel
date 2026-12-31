import ArchipelCore
import Foundation
import SandboxKit

public struct CodexAdapter: AgentAdapter {
    public init() {}

    public let id = "codex"
    public let displayName = "Codex"
    public let symbolName = "openai.logo"
    public let executableName = "codex"
    /// What `archipel-hook codex-notify` sends.
    public static let notifySource = "codex"
    /// What the hook commands send. Trust must have been given before Codex runs them.
    public static let hooksSource = "codex-hooks"
    /// The subscription whose limits Codex writes to its session logs.
    public static let usageProvider = UsageProvider(rawValue: "codex")

    public let hookSources: Set<String> = [Self.notifySource, Self.hooksSource]
    /// Notify also fires for Codex's internal title thread, which hooks never do, so once hooks
    /// report a session its notify messages are noise.
    public var fallbackHookSources: Set<String> { [Self.notifySource] }

    public var acp: ACPSupport? {
        // codex-acp 2.11 announces each subagent thread with `subagent_update`, sends its items and
        // approvals under the subagent's session, and links the calls that wait on it.
        ACPSupport(
            registryID: "codex-acp",
            launch: .registry(cliExecutableVariable: nil),
            sharesConversationIDs: true,
            exposesSubagents: true,
            // Agent mode decides by itself which commands are safe to run and asks about the rest,
            // which is what lets a run go on without the user. Full access is left out: see
            // `ACPSupport.accessModes`.
            accessModes: [
                .explore: ["read-only"],
                .readOnly: ["read-only"],
                .edit: ["agent", "workspace-write"],
                .ask: ["read-only"],
            ],
            // Every mode above runs commands in Codex's own sandbox, which fails inside the app's
            // (see `boundedEnvironment`), so none of them fits a role there. A role that must stay
            // read only or ask first is then refused, and a worker runs in the full access it was
            // started in, with a note, bounded by the app's sandbox instead.
            boundedAccessModes: [:],
            // Every other mode runs commands in Codex's own sandbox, which cannot be applied inside
            // the app's, so each command fails. Full access means it asks about nothing, which is
            // what `accessModes` steers clear of; here the app's sandbox is the boundary, and the
            // one Codex would add is not available whatever mode is picked.
            boundedEnvironment: ["INITIAL_AGENT_MODE": "agent-full-access"],
            deviceSignInArguments: ["login", "--device-auth"]
        )
    }

    public var installURL: URL? { URL(string: "https://github.com/openai/codex")! }

    public var effortTiers: [RunEffort: RunEffortProfile.Tier] {
        // Codex model ids change often and have no cheap-to-strong order to rely on, so only the
        // thinking level scales.
        [
            .economy: .init(thoughtLevel: "low"),
            .balanced: .init(thoughtLevel: "medium"),
            .thorough: .init(thoughtLevel: "high"),
        ]
    }

    public var capabilities: AgentCapabilities {
        AgentCapabilities(
            sessionID: .reportedByHook,
            // Until the user trusts the hooks, notify only reports finished turns, so start and
            // attention come from the terminal.
            lifecycle: .hooksOnceSeen,
            acceptsPrompts: true,
            answersApprovalsInTerminal: true,
            // The token counts Codex writes to its session logs carry the limits, and the logs
            // can be read again at any time.
            usage: UsageReporting(
                provider: Self.usageProvider,
                name: "Codex",
                firstReading: "after its first turn",
                refresh: UsageRefresh(source: "its latest session logs") { environment in
                    CodexSessionLogs.latestUsage(in: CodexSessionLogs.sessionsDirectory(environment: environment))
                }
            ),
            reportsContextInTerminal: false,
            tracksSubagents: true,
            presetPlaceholder: "--model gpt-5",
            settingsSections: [
                // Codex skips hooks it was not told to trust, so until the user has confirmed them,
                // and again after the trust was taken back in Codex, status comes from notify.
                AgentSettingsSection(rows: [
                    .hookTrustStatus(
                        inactiveExplanation: "Codex only runs hooks you have trusted. When it asks, choose Trust all and continue, or trust them in /hooks. Until then, status comes from Codex's notifications, which report finished turns and approvals but not when a turn starts.",
                        accessibilityIdentifier: "settings.codexHooks.status"
                    ),
                ]),
            ]
        )
    }

    /// Codex binds its trust to the hook command, so that is what has to match.
    public func hookTrustToken(link: URL) -> String? {
        Self.hookCommand(link: link)
    }

    public func launchCommand(for context: LaunchContext) -> LaunchCommand {
        LaunchCommand(
            executable: executableName,
            arguments: Self.overrides(context),
            environment: hookEnvironment(context)
        )
    }

    /// `--` ends the options, so one that takes several values (`--image` in a preset) cannot
    /// swallow the prompt, and a prompt that starts with a dash is not read as an option.
    public func initialPromptArguments(_ prompt: String) -> [String] { ["--", prompt] }

    /// The thread id has to be a word of its own here: `--` in front of it would also turn the
    /// preset's arguments, which follow, into positionals. A UUID cannot be taken for an option.
    public func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? {
        guard acceptsSessionID(agentSessionID) else { return nil }
        return LaunchCommand(
            executable: executableName,
            arguments: ["resume"] + Self.overrides(context) + [agentSessionID],
            environment: hookEnvironment(context)
        )
    }

    public var transcriptReader: (any TranscriptReader)? { CodexTranscript() }

    /// Codex keeps its config, credentials, logs and conversations in one folder.
    public func sandboxRules(for context: SandboxContext) -> SandboxRules {
        SandboxRules(writable: [.subpath(resolving: context.directory("CODEX_HOME", orHome: ".codex"))])
    }

    public func boundedLaunch(_ command: LaunchCommand) -> LaunchCommand {
        var command = command
        command.arguments = CodexBoundedArguments.rewrite(command.arguments)
        return command
    }

    /// Codex also takes the model as a config override, a TOML value: `-c model="gpt-5"`.
    public func launchedModel(in arguments: [String]) -> String? {
        LaunchedModel.name(in: arguments, configOptions: ["-c", "--config"])
    }

    /// Codex names its threads with UUIDs.
    public func acceptsSessionID(_ id: String) -> Bool { AgentSessionID.isUUID(id) }

    /// Codex runs the PermissionRequest hook before it decides who answers, and with automatic
    /// review that is never the user. Only the terminal notification says a prompt came up.
    public var announcesPromptsInTerminal: Bool { true }

    public func attentionReason(forTerminalNotification body: String) -> AttentionReason? {
        // The launch overrides restrict Codex to notifications about prompts, so this only holds
        // for a Codex the app launched. One started by hand notifies under the user's own config,
        // which is why Codex declares no `processLabels` until its notifications are read for real.
        Self.questionNotificationPrefixes.contains(where: body.hasPrefix) ? .question : .permission
    }

    /// How Codex starts the text of its `plan-mode-prompt` and `async-question` notifications.
    /// No hook reports either.
    static let questionNotificationPrefixes = ["Plan mode prompt:", "Question:"]

    public func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook? {
        if source == Self.hooksSource {
            let event = Self.hookEvent(payload)
            return DecodedHook(
                event: event,
                agentSessionID: sessionID(payload["session_id"]),
                transcriptPath: HookDecoder.nonEmptyString(payload["agent_id"]) == nil ? HookDecoder.nonEmptyString(payload["transcript_path"]) : nil,
                prompt: event == .promptSubmitted ? TitlePrompt.excerpt(payload["prompt"]) : nil
            )
        }
        // Field names follow the Codex `notify` documentation.
        let event: AgentEvent? = switch payload["type"] as? String {
        case "agent-turn-complete":
            .turnFinished(message: HookDecoder.nonEmptyString(payload["last-assistant-message"]))
        default:
            nil
        }
        return DecodedHook(event: event, agentSessionID: sessionID(payload["thread-id"]))
    }

    static func hookEvent(_ payload: [String: Any]) -> AgentEvent? {
        let agentID = HookDecoder.nonEmptyString(payload["agent_id"])
        switch payload["hook_event_name"] as? String {
        case "SessionStart":
            return agentID.map { .subagentActivity(id: $0) } ?? .sessionStarted
        case "UserPromptSubmit":
            // What Codex hands a subagent to do goes through this hook too.
            return agentID.map { .subagentActivity(id: $0) } ?? .promptSubmitted
        case "PreToolUse":
            let call = ToolRequestSummary(toolName: payload["tool_name"], toolInput: payload["tool_input"])?.text
            if let agentID { return .subagentActivity(id: agentID, startedCall: call) }
            return call.map { .toolStarted(call: $0) } ?? .activity
        case "PostToolUse":
            let call = ToolRequestSummary(toolName: payload["tool_name"], toolInput: payload["tool_input"])?.text
            if let agentID { return .subagentActivity(id: agentID, finishedCall: call) }
            return call.map { .toolFinished(call: $0) } ?? .activity
        case "PermissionRequest":
            let summary = ToolRequestSummary(toolName: payload["tool_name"], toolInput: payload["tool_input"])
            // Not a request for the user yet: see `announcesPromptsInTerminal`.
            return .attentionPrepared(
                .permission,
                message: summary?.text,
                subagent: agentID,
                isPartial: summary?.isComplete != true
            )
        case "Stop":
            if let agentID { return .subagentFinished(id: agentID) }
            return .turnFinished(message: HookDecoder.nonEmptyString(payload["last_assistant_message"]))
        case "Interrupt":
            return agentID == nil ? .turnInterrupted : nil
        case "SubagentStart":
            return agentID.map { .subagentStarted(id: $0) }
        case "SubagentStop":
            return agentID.map { .subagentFinished(id: $0) }
        default:
            // SessionEnd included: the terminal reports the process exit with its real code.
            return nil
        }
    }

    static func overrides(_ context: LaunchContext) -> [String] {
        notifyOverrides(hook: context.hookExecutableURL)
            + (context.stableHookURL.map { hookOverrides(link: $0, events: context.isOnMachine ? hookEvents + ["Interrupt"] : hookEvents) } ?? [])
    }

    static func notifyOverrides(hook: URL) -> [String] {
        [
            // Codex appends the JSON payload as one extra argv element after these.
            "-c", "notify=[\(tomlString(LaunchContext.path(hook))), \"codex-notify\"]",
            // Turn completion already arrives through notify. Limiting the terminal
            // notifications to prompts lets the app read every one as "needs the user".
            "-c", "tui.notifications=[\"approval-requested\", \"plan-mode-prompt\", \"async-question\"]",
            "-c", "tui.notification_method=\"osc9\"",
            "-c", "tui.notification_condition=\"always\"",
        ]
    }

    /// Codex keys its trust of a hook by event, position and a hash of the handler, command
    /// included. Changing the command makes the user trust them again, and every event added is one
    /// more to trust. So Interrupt is only asked for on another machine: here the session log says the
    /// same, see `CodexTranscript`. A version without that event ignores it.
    static let hookEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse",
        "Stop", "SubagentStart", "SubagentStop", "SessionEnd",
    ]

    /// Codex runs hook commands through a shell, so the path must be quoted.
    public static func hookCommand(link: URL) -> String {
        "\(ShellQuoting.quote(LaunchContext.path(link))) event \(hooksSource)"
    }

    static func hookOverrides(link: URL, events: [String]) -> [String] {
        let command = tomlString(hookCommand(link: link))
        return events.flatMap { event in
            ["-c", "hooks.\(event)=[{hooks=[{type=\"command\",command=\(command)}]}]"]
        }
    }
}
