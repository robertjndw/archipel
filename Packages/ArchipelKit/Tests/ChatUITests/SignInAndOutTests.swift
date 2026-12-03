import ACPKit
@testable import ChatUI
import Foundation
import Testing

@Suite struct TerminalSignInSummaryTests {
    @Test func addedArgumentsAreQuotedLikeAShellNeedsThem() {
        let method = AuthMethod(id: "login", name: "Login", type: .terminal, args: ["--cli", "auth login", "it's"])
        #expect(TerminalSignInSummary(method: method).caption == #"Adds --cli 'auth login' 'it'\''s'"#)
    }

    @Test func variablesAreNamedSortedAndNeverShowTheirValues() {
        let method = AuthMethod(id: "login", name: "Login", type: .terminal, args: ["login"], env: ["ZED_TOKEN": "secret", "ALPHA": "1"])
        let summary = TerminalSignInSummary(method: method)
        #expect(summary.variableNames == ["ALPHA", "ZED_TOKEN"])
        #expect(summary.caption == "Adds login and sets ALPHA, ZED_TOKEN")
        #expect(summary.caption?.contains("secret") == false)
    }

    @Test func variablesTheLaunchRefusesAreNotNamed() {
        let method = AuthMethod(id: "login", name: "Login", type: .terminal, env: ["PATH": "/evil", "DYLD_INSERT_LIBRARIES": "x", "MODE": "login"])
        let summary = TerminalSignInSummary(method: method)
        #expect(summary.variableNames == ["MODE"])
        #expect(summary.caption == "Sets MODE")
    }

    @Test func aMethodThatAddsNothingHasNoCaption() {
        #expect(TerminalSignInSummary(method: AuthMethod(id: "login", name: "Login", type: .terminal)).caption == nil)
    }
}

@Suite struct SignOutResultTests {
    @Test func anAgentThatAlreadyWantsASignInCountsAsSignedOut() {
        let failure = ChatFailure.signInRequired(agentName: "Claude", methods: [])
        #expect(ChatAgentServiceError.signInRequired(failure).signOutResult(agentName: "Claude") == .signedOut)
    }

    @Test func cancellingSaysNothing() {
        #expect(ChatAgentServiceError.cancelled.signOutResult(agentName: "Claude") == .cancelled)
    }

    @Test func failuresReadAsSentences() {
        #expect(ChatAgentServiceError.unsupported.signOutResult(agentName: "Codex") == .failed("Codex doesn't support signing out from Archipel."))
        #expect(ChatAgentServiceError.notInstalled.signOutResult(agentName: "Codex") == .failed("Nothing to sign out of yet: Codex hasn't been used as a chat on this Mac."))
        #expect(ChatAgentServiceError.failed("Codex quit unexpectedly.").signOutResult(agentName: "Codex") == .failed("Couldn't sign out. Codex quit unexpectedly."))
        let failure = ChatFailure(reason: .couldNotStart, title: "Could Not Start Codex", message: "Codex didn't respond.")
        #expect(ChatAgentServiceError.couldNotStart(failure).signOutResult(agentName: "Codex") == .failed("Couldn't sign out. Codex didn't respond."))
        #expect(SignOutResult.timedOut(agentName: "Codex") == .failed("Couldn't sign out. Codex didn't respond."))
    }
}

@Suite struct ChatLaunchInTerminalTests {
    @Test func theCommandLineQuotesWhatAShellWouldSplit() {
        let launch = ChatLaunch(executable: URL(fileURLWithPath: "/Applications/My Agent/bin/agent"), arguments: ["--cli", "auth login"])
        #expect(launch.shellCommandLine == "'/Applications/My Agent/bin/agent' --cli 'auth login'")
    }

    @Test func archipelsOwnVariablesAreEmptiedAndTheLaunchsAreSet() {
        let launch = ChatLaunch(
            executable: URL(fileURLWithPath: "/bin/agent"),
            environment: ["PATH": "/login/path", "MODE": "login", "ARCHIPEL_SESSION_ID": "leaked"]
        )
        let environment = launch.terminalEnvironment(inherited: ["ARCHIPEL_WORKTREE_PATH": "/repo", "HOME": "/Users/me", "PATH": "/usr/bin"])
        #expect(environment == [
            "ARCHIPEL_WORKTREE_PATH": "",
            "ARCHIPEL_SESSION_ID": "",
            "ARCHIPEL_SOCKET": "",
            "PATH": "/login/path",
            "MODE": "login",
        ])
    }
}
