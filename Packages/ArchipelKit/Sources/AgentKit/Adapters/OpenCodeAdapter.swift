import ArchipelCore
import Foundation
import SandboxKit

public struct OpenCodeAdapter: AgentAdapter {
    public init() {}

    public let id = "opencode"
    public let displayName = "OpenCode"
    public let symbolName = "chevron.left.forwardslash.chevron.right"
    public let executableName = "opencode"
    public let hookSources: Set<String> = ["opencode"]

    public var acp: ACPSupport? {
        ACPSupport(
            registryID: "opencode",
            launch: .cli(arguments: ["acp"]),
            sharesConversationIDs: true,
            // Build mode asks about nothing, so a run's own permission rules never see what an
            // OpenCode worker does. There is no mode that asks before each change, so there is no
            // entry for `.ask` and OpenCode cannot take a worker's role when the user wants to be
            // asked about everything.
            accessModes: [
                .explore: ["plan"],
                .readOnly: ["plan"],
                .edit: ["build"],
            ],
            // `opencode acp` runs its sessions in its own process, so it needs no `--standalone`.
            boundedEnvironment: Self.boundedEnvironment(temporaryDirectory: BoundedLaunch.userTemporaryPath)
        )
    }

    public var installURL: URL? { URL(string: "https://opencode.ai")! }

    public var effortTiers: [RunEffort: RunEffortProfile.Tier] {
        [
            .economy: .init(thoughtLevel: "low"),
            .balanced: .init(thoughtLevel: "medium"),
            .thorough: .init(thoughtLevel: "high"),
        ]
    }

    /// OpenCode rejects ids that do not start with this.
    static let sessionIDPrefix = "ses_"

    public var capabilities: AgentCapabilities {
        AgentCapabilities(
            sessionID: .presetByApp,
            // The plugin is left out when the user's cli.json cannot be read safely, and that
            // session then has to be followed through its terminal.
            lifecycle: .hooksOnceSeen,
            acceptsPrompts: true,
            // The permission prompt is a row of buttons without a numbered menu to type into.
            answersApprovalsInTerminal: false,
            usage: nil,
            reportsContextInTerminal: false,
            tracksSubagents: false,
            presetPlaceholder: "--standalone",
            settingsSections: [
                AgentSettingsSection(
                    rows: [
                        .folder(
                            label: "Plugin",
                            location: { Self.pluginDirectory(in: $0) },
                            accessibilityIdentifier: "settings.openCode.reveal"
                        ),
                    ],
                    footer: "OpenCode keeps using your background service and your providers. Archipel adds its plugin to each OpenCode it starts, next to the plugins in your own cli.json."
                ),
            ]
        )
    }

    /// OpenCode only loads a TUI plugin from a directory holding `tui.js`, and the bundled copy lives
    /// inside the app, whose path changes with every update. A copy in the support directory also
    /// keeps the path stable for the sessions that are still running.
    static func pluginDirectory(in supportDirectory: URL) -> URL {
        supportDirectory.appending(path: "opencode-plugin", directoryHint: .isDirectory)
    }

    static let pluginFileName = "tui.js"

    /// When the plugin cannot be put in place, OpenCode runs without it.
    public func prepare(_ context: PreparationContext) {
        guard let source = context.bundledResource("archipel-opencode-tui", "js"),
              let contents = try? Data(contentsOf: source)
        else { return }
        let directory = Self.pluginDirectory(in: context.supportDirectory)
        let destination = directory.appending(path: Self.pluginFileName)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A running OpenCode may be reading the file, so only touch it when something changed.
        if (try? Data(contentsOf: destination)) != contents {
            try? contents.write(to: destination, options: .atomic)
        }
    }

    /// `opencode --session` creates the session when the id is new and resumes it when it exists.
    /// The id is attached to the option, so it can never be read as one itself.
    public func launchCommand(for context: LaunchContext) -> LaunchCommand {
        LaunchCommand(
            executable: executableName,
            arguments: context.agentSessionID.flatMap { acceptsSessionID($0) ? ["--session=\($0)"] : nil } ?? [],
            environment: Self.environment(context)
        )
    }

    /// OpenCode follows the XDG folders for its data, state and cache, with the usual defaults.
    public func sandboxRules(for context: SandboxContext) -> SandboxRules {
        SandboxRules(writable: [
            ("XDG_DATA_HOME", ".local/share"),
            ("XDG_STATE_HOME", ".local/state"),
            ("XDG_CACHE_HOME", ".cache"),
        ].map { variable, fallback in
            .subpath(resolving: context.directory(variable, orHome: fallback).appending(path: "opencode", directoryHint: .isDirectory))
        })
    }

    public func boundedLaunch(_ command: LaunchCommand) -> LaunchCommand {
        Self.bounded(command, temporaryDirectory: BoundedLaunch.userTemporaryPath)
    }

    /// `--standalone` must never be left out. Without it the TUI hands its session to OpenCode's
    /// shared background service, which runs outside the sandbox when anything else started it,
    /// and the commands the agent runs there escape the boundary. `--server` would point it at
    /// another server outside, so it goes. First, as a root option, so no `--` or value from a
    /// preset can come before it.
    static func bounded(_ command: LaunchCommand, temporaryDirectory: String?) -> LaunchCommand {
        var command = command
        var arguments: [String] = []
        var index = command.arguments.startIndex
        while index < command.arguments.endIndex {
            let argument = command.arguments[index]
            index += 1
            if argument == "--" {
                arguments += command.arguments[(index - 1)...]
                break
            }
            if argument == "--server" {
                index = min(index + 1, command.arguments.endIndex)
            } else if argument != "--standalone", !argument.hasPrefix("--server=") {
                arguments.append(argument)
            }
        }
        command.arguments = ["--standalone"] + arguments
        command.environment.merge(boundedEnvironment(temporaryDirectory: temporaryDirectory)) { $1 }
        return command
    }

    /// The pty daemon puts its socket in /tmp otherwise, which no bounded profile allows.
    static func boundedEnvironment(temporaryDirectory: String?) -> [String: String] {
        temporaryDirectory.map { ["OPENCODE_PTY_SOCKET_DIR": $0 + "/opencode-pty"] } ?? [:]
    }

    /// Attached to its option, so a prompt that starts with a dash is never read as one.
    public func initialPromptArguments(_ prompt: String) -> [String] { ["--prompt=\(prompt)"] }

    public func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? {
        guard acceptsSessionID(agentSessionID) else { return nil }
        return LaunchCommand(
            executable: executableName,
            arguments: ["--session=\(agentSessionID)"],
            environment: Self.environment(context)
        )
    }

    /// OpenCode wants ids of at most 32 characters starting with `ses`; a bare UUID is refused.
    public func makePresetSessionID() -> String {
        Self.sessionIDPrefix + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(28)
    }

    /// `ses_` and then letters and digits. OpenCode's own are 30 characters long.
    public func acceptsSessionID(_ id: String) -> Bool {
        id.hasPrefix(Self.sessionIDPrefix)
            && id.count > Self.sessionIDPrefix.count
            && id.dropFirst(Self.sessionIDPrefix.count).allSatisfy { $0 != "-" && $0 != "_" }
            && AgentSessionID.isPlainWord(id, maxLength: 64)
    }

    /// OpenCode has a model write each session's title after the first prompt.
    public let namesConversations = true

    /// The terminal title is "OpenCode" until the conversation has a name, then "OC | <name>".
    public func conversationTitle(fromTerminalTitle title: String) -> String? {
        let prefix = "OC | "
        guard title.hasPrefix(prefix) else { return nil }
        let name = title.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    public func attentionReason(forTerminalNotification body: String) -> AttentionReason? { nil }

    public func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook? {
        DecodedHook(
            event: Self.event(payload),
            agentSessionID: sessionID(payload["opencodeSessionID"])
        )
    }

    static func event(_ payload: [String: Any]) -> AgentEvent? {
        // An OpenCode that is still running with an older Archipel's plugin sends no id. Its requests
        // can't be told apart, so any answer settles them all.
        let request = HookDecoder.nonEmptyString(payload["requestID"])
        switch payload["event"] as? String {
        case "started":
            // The background service may still be at the turn of an earlier run of the app.
            return (payload["running"] as? Bool) == true ? .activity : .sessionStarted
        case "switched":
            // The tab now shows another conversation, which may be mid-turn. Nothing more is heard of
            // the one before, so a turn or a request of it is over as far as this tab goes.
            return (payload["running"] as? Bool) == true ? .activity : .turnInterrupted
        case "prompt":
            return .promptSubmitted
        case "busy":
            return .activity
        case "permission-replied", "question-closed":
            return request.map { .requestClosed(id: $0) } ?? .activity
        case "idle":
            return .turnFinished(message: nil)
        case "interrupted":
            return .turnInterrupted
        case "error":
            return .turnFailed(message: HookDecoder.nonEmptyString(payload["message"]))
        case "permission":
            let resources = (payload["resources"] as? [String])?.joined(separator: ", ")
            let message = HookDecoder.nonEmptyString(resources) ?? HookDecoder.nonEmptyString(payload["action"])
            return .attentionRequested(.permission, message: message, request: request, closesByID: request != nil)
        case "question":
            return .attentionRequested(.question, message: HookDecoder.nonEmptyString(payload["message"]), request: request, closesByID: request != nil)
        default:
            return nil
        }
    }

    static func environment(_ context: LaunchContext) -> [String: String] {
        var environment = hookEnvironment(context)
        environment["ARCHIPEL_HOOK_BIN"] = LaunchContext.path(context.hookExecutableURL)
        if let directory = installedPluginDirectory(context),
           // Read for each launch: OpenCode replaces its plugin list with ours, so a stale copy
           // would drop plugins the user added since. Nil when the config cannot be read safely.
           let userPlugins = OpenCodeCLIConfig.userPlugins(environment: context.environment, homeDirectory: context.homeDirectory) {
            environment["OPENCODE_CLI_CONFIG_CONTENT"] = OpenCodeCLIConfig.injectedConfig(
                userPlugins: userPlugins,
                pluginDirectory: directory
            )
        }
        return environment
    }

    /// Nil when `prepare(_:)` could not put the plugin in place. On another machine there is none, and
    /// its user's own plugin list is out of reach, so the session is followed through its terminal.
    static func installedPluginDirectory(_ context: LaunchContext) -> URL? {
        guard !context.isOnMachine, let support = context.supportDirectory else { return nil }
        let directory = pluginDirectory(in: support)
        let installed = FileManager.default.fileExists(atPath: directory.appending(path: pluginFileName).path)
        return installed ? directory : nil
    }
}
