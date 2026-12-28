import ArchipelCore
import Foundation
import SandboxKit

public struct ShellAdapter: AgentAdapter {
    /// The user's login shell, falling back to the macOS default when `SHELL` is unset or empty.
    public static let loginShellPath = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"

    public init() {}

    public let id = "shell"
    public let displayName = "Shell"
    public let symbolName = "terminal"
    public var executableName: String { (Self.loginShellPath as NSString).lastPathComponent }
    // The shell is launched by its full path, which need not be in a folder on the PATH.
    public var executableToLocate: String { Self.loginShellPath }
    public let hookSources: Set<String> = []

    public var capabilities: AgentCapabilities {
        AgentCapabilities(
            sessionID: .none,
            lifecycle: .terminal,
            acceptsPrompts: false,
            answersApprovalsInTerminal: false,
            usage: nil,
            reportsContextInTerminal: false,
            tracksSubagents: false,
            presetPlaceholder: "",
            settingsSections: []
        )
    }

    public func launchCommand(for context: LaunchContext) -> LaunchCommand {
        if context.isOnMachine { return LaunchCommand(executable: LaunchCommand.loginShell, arguments: [], environment: hookEnvironment(context)) }
        return LaunchCommand(executable: Self.loginShellPath, arguments: ["-l"], environment: hookEnvironment(context))
    }

    public func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? { nil }

    /// The shell's history, which it otherwise can't read back or save. Nothing else of what shells
    /// keep: the rest are files they run at the next start, outside of any worktree too.
    ///
    /// Always the user's own history, since macOS's /etc/zshrc sets `HISTFILE` over any value the
    /// environment brings. Shells write a copy or a lock beside the file, hence the open end.
    public func sandboxRules(for context: SandboxContext) -> SandboxRules {
        let home = SandboxPath.resolvedPath(context.homeDirectory)
        let zsh = SandboxPath.resolvedPath(context.directory("ZDOTDIR") ?? context.homeDirectory)
        let data = SandboxPath.resolvedPath(context.directory("XDG_DATA_HOME", orHome: ".local/share"))
        return SandboxRules(writable: [zsh + "/.zsh_history", home + "/.bash_history", data + "/fish/fish_history"].map {
            .regex("^" + SandboxPath.regexEscaped($0) + "[^/]*$")
        })
    }

    /// Whatever runs in the shell and posts a notification is most likely asking something.
    public func attentionReason(forTerminalNotification body: String) -> AttentionReason? {
        .question
    }
}
