import SwiftUI

/// Under the terminal a chat's sign-in runs in: what is going on, and the way back to the chat.
/// Below the terminal rather than over it, so a failed sign-in's output stays readable.
struct SignInTerminalBar: View {
    let agentName: String
    /// Nil while the command runs.
    let exitCode: Int32?
    /// What the sign-in adds to the agent's launch; nil when it adds nothing.
    let command: String?
    let cancel: () -> Void
    let retry: () -> Void

    var body: some View {
        Group {
            if let exitCode {
                BottomActionBar(
                    String(localized: "Sign-in ended with code \(exitCode)."),
                    systemImage: "exclamationmark.triangle",
                    detail: command,
                    detailHelp: commandHelp
                ) {
                    Button("Close", systemImage: "xmark", action: cancel)
                        .buttonStyle(.glass)
                        .untinted()
                        .accessibilityIdentifier("chat.signInTerminal.close")
                    Button("Try Again", systemImage: "arrow.clockwise", action: retry)
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("chat.signInTerminal.retry")
                }
            } else {
                BottomActionBar(
                    String(localized: "Signing in to \(agentName). The chat continues when you are done."),
                    systemImage: "person.crop.circle",
                    detail: command,
                    detailHelp: commandHelp
                ) {
                    Button("Cancel", systemImage: "xmark", action: cancel)
                        .buttonStyle(.glass)
                        .untinted()
                        .accessibilityIdentifier("chat.signInTerminal.cancel")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.signInTerminal.bar")
    }

    private var commandHelp: String {
        String(localized: "\(agentName) runs with these arguments added and these variables set, as it asked for this sign-in. The values of variables aren't shown.")
    }
}

#if DEBUG
#Preview("Running and Failed") {
    VStack(spacing: 0) {
        SignInTerminalBar(agentName: "Claude Code", exitCode: nil, command: "Adds --cli auth login", cancel: {}, retry: {})
        SignInTerminalBar(agentName: "Claude Code", exitCode: 1, command: "Adds --cli auth login and sets CLAUDE_LOGIN_MODE", cancel: {}, retry: {})
        SignInTerminalBar(agentName: "Codex", exitCode: nil, command: nil, cancel: {}, retry: {})
    }
    .frame(width: 700)
}

#Preview("Running and Failed, Dark") {
    VStack(spacing: 0) {
        SignInTerminalBar(agentName: "Claude Code", exitCode: nil, command: "Adds --cli auth login", cancel: {}, retry: {})
        SignInTerminalBar(agentName: "Claude Code", exitCode: 1, command: "Adds --cli auth login and sets CLAUDE_LOGIN_MODE", cancel: {}, retry: {})
    }
    .frame(width: 700)
    .preferredColorScheme(.dark)
}
#endif
