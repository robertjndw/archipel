import ArchipelCore
import Foundation
import SandboxKit

public struct ClaudeAdapter: AgentAdapter {
    /// Not a hook: Claude's status line, which runs on every redraw and carries no event, only the
    /// limits and the context window.
    public static let statusLineSource = "claude-statusline"
    /// The subscription Claude's status line reports limits for.
    public static let usageProvider = UsageProvider(rawValue: "claude")

    public init() {}

    public let id = "claude"
    public let displayName = "Claude Code"
    public let symbolName = "claude.logo"
    public let executableName = "claude"
    public let hookSources: Set<String> = ["claude", Self.statusLineSource]
    /// The native install runs as `claude` (its kernel name is the version number, so only argv
    /// says what it is). The npm package runs as `node .../@anthropic-ai/claude-code/cli.js`,
    /// which `ProcessLabel` names after the package.
    public let processLabels: Set<String> = ["claude", "claude-code"]

    public var acp: ACPSupport? {
        ACPSupport(
            registryID: "claude-acp",
            launch: .registry(cliExecutableVariable: "CLAUDE_CODE_EXECUTABLE"),
            sharesConversationIDs: true,
            environment: Self.launchedByArchipelEnvironment,
            rendersTerminalOutput: true,
            // claude-agent-acp 0.113 announces each subagent with `subagent_update`, sends its
            // calls and permission requests under the subagent's session, and lets it be cancelled.
            exposesSubagents: true,
            // Auto mode decides by itself which commands are safe to run and asks about the rest,
            // which is what lets a run go on without the user.
            //
            // Plan mode is left out on purpose. It ends with a request to leave the mode, which a
            // run would have to refuse, and a planner or reviewer in the manual mode cannot edit
            // anything without asking either.
            accessModes: [
                .explore: ["default"],
                .readOnly: ["default"],
                .edit: ["auto", "acceptEdits"],
                .ask: ["default"],
            ],
            boundedEnvironment: Self.boundedEnvironment(temporaryDirectory: BoundedLaunch.userTemporaryPath),
            // claude-agent-acp starts Claude with the settings in `extraArgs` as its `--settings`,
            // for this session alone.
            boundedSessionMeta: Self.json(["claudeCode": ["options": ["extraArgs": ["settings": Self.json(Self.sandboxOff)]]]])
        )
    }

    public var installURL: URL? { URL(string: "https://docs.anthropic.com/en/docs/claude-code")! }

    public let namesConversations = true

    public var effortTiers: [RunEffort: RunEffortProfile.Tier] {
        [
            .economy: .init(model: "sonnet", thoughtLevel: "low"),
            .balanced: .init(model: "opus", thoughtLevel: "medium"),
            .thorough: .init(model: "fable", thoughtLevel: "high"),
        ]
    }

    /// The ids are fixed because these aren't written to disk until the user edits them, and new ids
    /// on every launch would churn the palette.
    public var defaultPresets: [LaunchPreset] {
        [
            ("Fable", "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A01"),
            ("Opus", "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A02"),
            ("Sonnet", "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A03"),
            ("Haiku", "5A0F1C2E-3B4D-4E5F-8A6B-7C8D9E0F1A04"),
        ].map { name, presetID in
            LaunchPreset(id: UUID(uuidString: presetID)!, agentID: id, name: name, arguments: "--model \(name.lowercased())")
        }
    }

    public var capabilities: AgentCapabilities {
        AgentCapabilities(
            sessionID: .presetByApp,
            lifecycle: .hooks,
            acceptsPrompts: true,
            answersApprovalsInTerminal: true,
            // The status line sends the limits live while a session runs, and nothing on disk
            // keeps them for reading again.
            usage: UsageReporting(provider: Self.usageProvider, name: "Claude", firstReading: "once a session has answered", refresh: nil),
            reportsContextInTerminal: true,
            tracksSubagents: true,
            canWorkFromThisMac: true,
            presetPlaceholder: "--model opus",
            settingsSections: [
                AgentSettingsSection(
                    rows: [
                        .userSettingsHooks(
                            title: "Full status in shell tabs",
                            accessibilityLabel: "Full status for Claude started in a shell tab",
                            accessibilityIdentifier: "settings.claudeUserHooks"
                        ),
                    ],
                    footer: "Gives a Claude you start in a shell tab the same status as one Archipel starts. Adds hooks to your Claude settings.json that only run inside Archipel and leaves your other settings alone. The file as it was before you first turned this on is kept next to it as settings.json.archipel-backup. Applies to Claude started after you turn this on."
                ),
            ]
        )
    }

    public var userSettingsHooks: UserSettingsHooks? {
        UserSettingsHooks(
            settingsFileVariables: [ClaudeUserHooks.configDirectoryVariable],
            settingsFile: { environment, home in
                ClaudeUserHooks.settingsFile(configDirectory: environment[ClaudeUserHooks.configDirectoryVariable], home: home)
            },
            status: { try ClaudeUserHooks.status(file: $0, link: $1, socket: $2) },
            install: { try ClaudeUserHooks.install(file: $0, link: $1, socket: $2) },
            uninstall: { try ClaudeUserHooks.uninstall(file: $0, link: $1) }
        )
    }

    public var transcriptReader: (any TranscriptReader)? { ClaudeTranscript() }

    public var localConversations: LocalConversations? { ClaudeConversations.reader }

    public func launchCommand(for context: LaunchContext) -> LaunchCommand {
        // Without a preset id Claude picks its own; the SessionStart hook reports it. The id is
        // attached to its option here and for a resume, so it can never be read as one itself.
        let idArguments = context.agentSessionID.flatMap { acceptsSessionID($0) ? ["--session-id=\($0)"] : nil } ?? []
        return LaunchCommand(
            executable: executableName,
            arguments: idArguments + ["--settings", Self.hookSettings(hook: context.hookExecutableURL, version: context.agentVersion)],
            environment: Self.environment(context)
        )
    }

    /// `--` ends the options, so one that takes several values (`--allowedTools` in a preset) cannot
    /// swallow the prompt, and a prompt that starts with a dash is not read as an option.
    public func initialPromptArguments(_ prompt: String) -> [String] { ["--", prompt] }

    public func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? {
        guard acceptsSessionID(agentSessionID) else { return nil }
        return LaunchCommand(
            executable: executableName,
            arguments: [
                "--resume=\(agentSessionID)",
                "--settings", Self.hookSettings(hook: context.hookExecutableURL, version: context.agentVersion),
            ],
            environment: Self.environment(context)
        )
    }

    /// Claude keeps its settings, conversations and credentials in its config folder, and its
    /// global state in `~/.claude.json` unless `CLAUDE_CONFIG_DIR` moves that into the folder too.
    /// Its logs go to a cache folder of its own, which is not the user cache folder every bounded
    /// process gets.
    public func sandboxRules(for context: SandboxContext) -> SandboxRules {
        var paths: [SandboxPath]
        if let configured = context.directory(ClaudeUserHooks.configDirectoryVariable) {
            paths = [.subpath(resolving: configured)]
        } else {
            let home = SandboxPath.resolvedPath(context.homeDirectory)
            paths = [
                .subpath(resolving: context.homeDirectory.appending(path: ".claude", directoryHint: .isDirectory)),
                // The file, its `.lock` and the `.tmp.<pid>.<hex>` copies Claude renames over it.
                .regex("^" + SandboxPath.regexEscaped(home + "/.claude.json")),
            ]
        }
        paths.append(.subpath(resolving: context.homeDirectory.appending(path: "Library/Caches/claude-cli-nodejs", directoryHint: .isDirectory)))
        return SandboxRules(writable: paths)
    }

    public func boundedLaunch(_ command: LaunchCommand) -> LaunchCommand {
        Self.bounded(command, temporaryDirectory: BoundedLaunch.userTemporaryPath)
    }

    static func bounded(_ command: LaunchCommand, temporaryDirectory: String?) -> LaunchCommand {
        var command = command
        command.arguments = withoutOwnSandbox(command.arguments)
        command.environment.merge(boundedEnvironment(temporaryDirectory: temporaryDirectory)) { $1 }
        return command
    }

    /// Claude keeps its scratch files and sockets under /tmp, which `TMPDIR` does not move and no
    /// bounded profile allows. Set over the user's own value, since one pointing anywhere but the
    /// temp folder would be just as unwritable.
    static func boundedEnvironment(temporaryDirectory: String?) -> [String: String] {
        temporaryDirectory.map { ["CLAUDE_CODE_TMPDIR": $0] } ?? [:]
    }

    /// Settings that turn Claude's own sandbox off, which a project's settings can turn on. Inside
    /// the app's sandbox it cannot apply one, and every command it runs would fail.
    static var sandboxOff: [String: Any] { ["sandbox": ["enabled": false]] }

    /// `arguments` with the sandbox turned off in the hook settings the app passes. Merged into
    /// that one `--settings` rather than given a second one, because which of two Claude reads is
    /// not something to rely on. Only options are searched: everything after `--` is the prompt.
    static func withoutOwnSandbox(_ arguments: [String]) -> [String] {
        var arguments = arguments
        let options = arguments.prefix { $0 != "--" }.indices
        for index in options {
            if arguments[index] == "--settings", options.contains(index + 1), let merged = settingsWithoutSandbox(arguments[index + 1]) {
                arguments[index + 1] = merged
                return arguments
            }
            if arguments[index].hasPrefix("--settings="), let merged = settingsWithoutSandbox(String(arguments[index].dropFirst("--settings=".count))) {
                arguments[index] = "--settings=" + merged
                return arguments
            }
        }
        return ["--settings", json(sandboxOff)] + arguments
    }

    /// The settings object `text` with `sandbox.enabled` false, or nil when `text` is not a JSON
    /// object, as for a settings file's path.
    static func settingsWithoutSandbox(_ text: String) -> String? {
        guard var settings = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return nil }
        var sandbox = settings["sandbox"] as? [String: Any] ?? [:]
        sandbox["enabled"] = false
        settings["sandbox"] = sandbox
        return json(settings)
    }

    /// Sorted, so the same settings always give the same text and applying twice changes nothing.
    static func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// Claude's conversation ids are UUIDs, and `--session-id` takes nothing else.
    public func acceptsSessionID(_ id: String) -> Bool { AgentSessionID.isUUID(id) }

    public func attentionReason(forTerminalNotification body: String) -> AttentionReason? {
        // A launched Claude reports through hooks and never gets here. A hand-started one without
        // them prints "waiting for input" after every turn, which must not count as a question.
        ClaudeTerminalNotification.reason(forBody: body)
    }

    public func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook? {
        if source == Self.statusLineSource {
            // API key accounts get no limits but still get the context.
            let usage = UsageDecoder.claudeStatusLine(payload, at: date)
            let context = UsageDecoder.claudeContext(payload)
            // Before the first reply there is neither, but the status line already says where
            // the conversation will be written and which model it runs on.
            let transcriptPath = UsageDecoder.claudeTranscriptPath(payload)
            let model = UsageDecoder.claudeModel(payload)
            guard usage != nil || context != nil || transcriptPath != nil || model != nil else { return nil }
            return DecodedHook(
                event: nil, agentSessionID: nil, usage: usage, context: context, transcriptPath: transcriptPath, model: model,
                // A status line without a context is one drawn before the first reply, as after /clear.
                clearsContext: context == nil,
                // Claude redraws its status line when the conversation changes, an interruption
                // included, and only newer versions have a hook for that.
                conversationMayHaveChanged: true
            )
        }
        let event = Self.event(payload)
        return DecodedHook(
            event: event,
            agentSessionID: sessionID(payload["session_id"]),
            lifecycle: Self.lifecycle(payload),
            // Only the main agent's word is taken for it: a subagent has a transcript of its own.
            transcriptPath: HookDecoder.nonEmptyString(payload["agent_id"]) == nil ? UsageDecoder.claudeTranscriptPath(payload) : nil,
            prompt: event == .promptSubmitted ? TitlePrompt.excerpt(payload["prompt"]) : nil
        )
    }

    /// SessionStart and SessionEnd, with what started or ended the conversation. Only a hand-started
    /// Claude needs these. For one the app launched, the terminal reports the exit.
    static func lifecycle(_ payload: [String: Any]) -> HookLifecycle? {
        guard HookDecoder.nonEmptyString(payload["agent_id"]) == nil else { return nil }
        switch payload["hook_event_name"] as? String {
        case "SessionStart": return .started(source: HookDecoder.nonEmptyString(payload["source"]))
        case "SessionEnd": return .ended(reason: HookDecoder.nonEmptyString(payload["reason"]))
        default: return nil
        }
    }

    /// Field names follow the Claude Code hooks reference; anything unrecognised maps to nil.
    static func event(_ payload: [String: Any]) -> AgentEvent? {
        // Hooks fired inside a subagent carry its id. They must not be read as the main agent's:
        // a subagent's StopFailure would otherwise end the parent's turn.
        let agentID = HookDecoder.nonEmptyString(payload["agent_id"])
        if let agentID {
            switch payload["hook_event_name"] as? String {
            case "SubagentStart": return .subagentStarted(id: agentID)
            case "SubagentStop", "StopFailure", "Stop":
                let running = runningTasks(payload)
                return .subagentFinished(
                    id: agentID,
                    runningTasks: running?.tasks.map(\.id),
                    // Only a background subagent is still listed at its own stop. Claude starts a
                    // turn with its result right after.
                    reportsBack: running?.subagents.contains(agentID) == true
                )
            case "PreToolUse":
                return .subagentActivity(id: agentID, startedCall: toolRequest(payload).message)
            case "PostToolUse":
                // Set for a command that was sent to the background, or moved there when it ran
                // into its timeout.
                let response = payload["tool_response"] as? [String: Any]
                return .subagentActivity(
                    id: agentID,
                    startedTask: HookDecoder.nonEmptyString(response?["backgroundTaskId"]),
                    finishedCall: toolRequest(payload).message
                )
            case "PostToolUseFailure":
                return failureOfAStoppedCall(payload) ? nil : .subagentActivity(id: agentID, finishedCall: toolRequest(payload).message)
            default: break
            }
        }
        switch payload["hook_event_name"] as? String {
        case "SessionStart":
            // Compacting starts no new conversation: the turn and its subagents carry on.
            return payload["source"] as? String == "compact" ? nil : .sessionStarted
        case "UserPromptSubmit":
            return .promptSubmitted
        case "PostToolUse":
            let call = toolRequest(payload).message
            if let task = startedTask(payload) { return .backgroundTaskStarted(task, call: call) }
            return call.map { .toolFinished(call: $0) } ?? .activity
        case "PostToolUseFailure":
            if failureOfAStoppedCall(payload) { return nil }
            return toolRequest(payload).message.map { .toolFinished(call: $0) } ?? .activity
        case "PreToolUse":
            return toolRequest(payload).message.map { .toolStarted(call: $0) } ?? .activity
        case "PermissionRequest":
            let request = toolRequest(payload)
            return .attentionRequested(request.reason, message: request.message, subagent: agentID, isPartial: request.isPartial)
        case "Notification":
            let message = HookDecoder.nonEmptyString(payload["message"])
            switch payload["notification_type"] as? String {
            case "permission_prompt":
                // Comes after the PermissionRequest hook for the same prompt, and only says that
                // some permission is needed.
                return .attentionReminder(.permission, message: message)
            case "idle_prompt":
                // Claude sends this about a minute after any turn ends, when nobody has typed. It
                // carries nothing new: the turn is already finished, and real questions arrive as a
                // permission request or an elicitation. Treating it as attention turned every
                // finished turn into "waiting for you".
                return nil
            case "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input":
                return .attentionRequested(.question, message: message, subagent: agentID, namesCall: false)
            default:
                return nil
            }
        case "Interrupt":
            return .turnInterrupted
        case "StopFailure":
            // Sent instead of Stop when an API error ends the turn. The message is the error text.
            return .turnFailed(message: HookDecoder.nonEmptyString(payload["last_assistant_message"]))
        case "Stop":
            // Older versions of Claude send no list. Both values are nil then, and the known tasks
            // are kept.
            let running = runningTasks(payload)
            return .turnFinished(
                message: HookDecoder.nonEmptyString(payload["last_assistant_message"]),
                subagents: running?.subagents,
                tasks: running?.tasks
            )
        default:
            // SessionEnd included: the terminal reports the process exit with its real code.
            return nil
        }
    }

    /// What a tool call asks the user when it needs them. Claude puts its own questions and plans
    /// through the permission hook as well. Neither can be answered by the Yes and No of a
    /// notification, which doesn't show the choices or the plan.
    private static func toolRequest(_ payload: [String: Any]) -> (reason: AttentionReason, message: String?, isPartial: Bool) {
        switch payload["tool_name"] as? String {
        case "AskUserQuestion":
            let questions = (payload["tool_input"] as? [String: Any])?["questions"] as? [[String: Any]]
            return (.question, HookDecoder.nonEmptyString(questions?.first?["question"]), true)
        case "ExitPlanMode":
            return (.permission, String(localized: "Plan ready to review"), true)
        default:
            let summary = ToolRequestSummary(toolName: shownName(ofTool: payload["tool_name"]), toolInput: payload["tool_input"])
            return (.permission, summary?.text, summary?.isComplete != true)
        }
    }

    /// A call that failed because the turn was stopped. The turn's own end is reported apart, and
    /// this must not set the session to work again after it.
    private static func failureOfAStoppedCall(_ payload: [String: Any]) -> Bool {
        payload["is_interrupt"] as? Bool == true
    }

    /// Subagents are kept apart from shells and monitors in `background_tasks`. Their `id` is the
    /// `agent_id` SubagentStart and SubagentStop report, and unlike a dev server they do end.
    /// Claude on this Mac has its tools for another machine from a server of ours, under a name the
    /// user never chose. They are shown like Claude's own, which they stand in for. Keep in step with
    /// `RemoteTool` in RemoteClaudeKit. Any other tool of a server keeps its full name.
    private static let remoteTools = Set(
        ["Bash", "Read", "Edit", "Write", "Glob", "Grep", "LS", "TaskOutput", "TaskStop"].map { remotePrefix + $0 }
    )
    private static let remotePrefix = "mcp__remote__"

    private static func shownName(ofTool name: Any?) -> Any? {
        guard let name = name as? String, remoteTools.contains(name) else { return name }
        return String(name.dropFirst(remotePrefix.count))
    }

    private static func isSubagent(_ task: [String: Any]) -> Bool {
        task["type"] as? String == "subagent"
    }

    /// The background task a tool call of the main agent started, if any.
    private static func startedTask(_ payload: [String: Any]) -> BackgroundTask? {
        guard let response = payload["tool_response"] as? [String: Any] else { return nil }
        let command = HookDecoder.nonEmptyString((payload["tool_input"] as? [String: Any])?["command"])
        if let id = HookDecoder.nonEmptyString(response["backgroundTaskId"]) { return BackgroundTask(id: id, command: command) }
        guard let id = HookDecoder.nonEmptyString(response["taskId"]) else { return nil }
        // The to-do tools also return a `taskId`.
        switch payload["tool_name"] as? String {
        case "Monitor": return BackgroundTask(id: id, command: command)
        case "Workflow": return BackgroundTask(id: id, kind: .job)
        default: return nil
        }
    }

    private static func kind(_ task: [String: Any]) -> BackgroundTask.Kind {
        switch task["type"] as? String {
        case "shell", "monitor": .command
        // Listed as long as the team exists, even when idle. A working teammate is tracked as a
        // subagent through its hooks.
        case "teammate": .standing
        default: .job
        }
    }

    /// What `background_tasks` lists, which Claude sends with Stop and SubagentStop alike and
    /// which covers the whole session either way. Nil when the payload has no list.
    private static func runningTasks(_ payload: [String: Any]) -> (subagents: [String], tasks: [BackgroundTask])? {
        guard let listed = payload["background_tasks"] as? [[String: Any]] else { return nil }
        // A task without an id still counts as one left running.
        return (
            listed.filter(isSubagent).compactMap { HookDecoder.nonEmptyString($0["id"]) },
            listed.filter { !isSubagent($0) }.map {
                BackgroundTask(id: HookDecoder.nonEmptyString($0["id"]) ?? "", kind: kind($0), command: HookDecoder.nonEmptyString($0["command"]))
            }
        )
    }

    /// Claude hook events we subscribe to. PostToolUse and PostToolUseFailure, which Claude sends
    /// for a call that failed, are there so a session leaves the attention state once a permission is
    /// granted. StopFailure is there so it leaves the working state when a turn dies on an API error
    /// (Stop does not fire then).
    static let hookEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
        "Notification", "Stop", "StopFailure", "SessionEnd", "SubagentStart", "SubagentStop",
    ]

    /// Interrupt only goes to a Claude known to have it. One that doesn't opens with a warning about
    /// the settings, and before 2.1.101 it ignored all of them. On this Mac the transcript says the
    /// same, so there the version is not looked up, and the user's own settings never name it.
    public static func hookEvents(version: String?) -> [String] {
        guard let version, version.compare("2.1.335", options: .numeric) != .orderedAscending else { return hookEvents }
        return hookEvents + ["Interrupt"]
    }

    static func hookHandler(command: String) -> [String: Any] {
        ["type": "command", "command": command, "timeout": 5]
    }

    static func hookSettings(hook: URL, version: String? = nil) -> String {
        // Claude runs hook commands through a shell, so the path must be quoted.
        let handler = hookHandler(command: ShellQuoting.quote(LaunchContext.path(hook)))
        var hooks: [String: Any] = [:]
        for event in hookEvents(version: version) {
            hooks[event] = [["hooks": [handler]]]
        }
        // Claude hands the status line its rate limits, which nothing else exposes. archipel-hook passes
        // them on and then runs the user's own status line, so the terminal looks the same as it does
        // outside Archipel.
        let statusLine: [String: Any] = [
            "type": "command",
            "command": ShellQuoting.quote(LaunchContext.path(hook)) + " statusline",
        ]
        return json(["hooks": hooks, "statusLine": statusLine])
    }

    /// The flag that makes Archipel's entries in the user's settings skip this Claude. A terminal
    /// Claude already reports through `--settings`, and a chat one through the protocol. A Claude it
    /// starts inherits the flag.
    static let launchedByArchipelEnvironment = [
        ClaudeUserHooks.launchedByArchipelVariable: ClaudeUserHooks.launchedByArchipelValue,
    ]

    static func environment(_ context: LaunchContext) -> [String: String] {
        hookEnvironment(context).merging(launchedByArchipelEnvironment) { $1 }
    }
}

/// Claude's own OSC 9 desktop notifications, the only requests a Claude without hooks reports.
enum ClaudeTerminalNotification {
    /// Nil for the idle reminder Claude posts a minute after a turn ends. It asks for nothing.
    static func reason(forBody body: String) -> AttentionReason? {
        let text = body.lowercased()
        if text.contains("waiting for your input") { return nil }
        if text.contains("permission") { return .permission }
        return .question
    }
}
