import Foundation
import Testing
import TestSupport
@testable import RemoteFolderKit

struct RemoteLoginShellTests {
    /// Those a container has are not known here. The ones it lacks fall back to sh, which is worth a test too.
    static let shells = ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh", "/bin/ksh", "/bin/tcsh", "/usr/bin/fish", "/opt/homebrew/bin/fish", "/bin/ash", "/bin/nothing"]
        .filter { PretendMachine.container != nil || $0 == "/bin/nothing" || FileManager.default.isExecutableFile(atPath: $0) }

    static let nasty = [
        "it's", #"back\slash \\ \' \""#, "$HOME `id` $(id) !! ! * ? ~ # ; & | < >", "line\nbreak\ttab", "", "ü 你好 \u{301}'", "-n", "--", "-c", "%s\\n",
        String(repeating: "long ", count: 20_000),
    ]

    /// A home where only the startup files know of `tool`, and where they do what startup files do.
    private func machine(_ shell: String) async throws -> PretendMachine {
        let machine = try await PretendMachine(shell: shell)
        try await machine.sh(#"""
            mkdir -p tools .config/fish .local/bin
            printf '#!/bin/sh\nfor a; do printf "%%s\\037" "$a"; done; exit 7\n' > tools/tool
            cp tools/tool .local/bin/other
            chmod +x tools/tool .local/bin/other
            echo 'echo noise; [ $# = 0 ] || echo "saw $*"; set -- x y; i=1; unset i; PATH="$HOME/tools:$PATH"; export PATH' > .profile
            cp .profile .zshrc
            { echo 'case $- in *i*) ;; *) return ;; esac'; cat .profile; } > .bashrc
            echo '. "$HOME/.bashrc"' > .bash_profile
            echo 'echo noise; set -x PATH $HOME/tools $PATH' > .config/fish/config.fish
            echo 'echo noise; set path = ($HOME/tools $path)' > .tcshrc
            """#)
        return machine
    }

    private func run(_ argv: [String], on machine: PretendMachine) async throws -> RemoteCommandOutput {
        try await RemoteCommandRunners.run(RemoteCommand(RemoteLoginShell.argv(argv), environment: ["TERM": "dumb"], timeout: nil), on: machine.id)
    }

    @Test(arguments: shells) func everyLoginShellFindsTheProgramAndKeepsItsArguments(_ shell: String) async throws {
        let machine = try await machine(shell)
        let output = try await run(["tool"] + Self.nasty, on: machine)
        #expect(output.status == 7, "\(String(decoding: output.stderr, as: UTF8.self))")
        // What the startup files print comes first.
        let words = String(decoding: output.stdout, as: UTF8.self).replacing("noise\n", with: "").split(separator: "\u{1F}", omittingEmptySubsequences: false).dropLast()
        #expect(words.map(String.init) == Self.nasty)
        // Where agents are installed without anyone telling the shell.
        #expect(try await run(["other"], on: machine).status == 7)
        #expect(try await run(["nothing-of-that-name", "x"], on: machine).status == 127)
        #expect(try await run(["/nowhere/tool"], on: machine).status == 127)
    }

    @Test(arguments: shells) func locatesPrograms(_ shell: String) async throws {
        let machine = try await machine(shell)
        // Not a program, though found on the PATH.
        try await machine.sh("mkdir tools/folder; echo x > tools/plain")
        let found = try await RemoteLoginShell.locate(["tool", "other", "folder", "plain", "cd", "nothing", "-v", "sh"], on: machine.id)
        #expect(found.programs["tool"] == machine.home + "/tools/tool")
        #expect(found.programs["other"] == machine.home + "/.local/bin/other")
        #expect(found.programs["sh"]?.hasSuffix("/sh") == true)
        #expect(found.programs.count == 3, "\(found.programs)")
        #expect(found.searchPATH.split(separator: ":").contains { $0 == machine.home + "/tools" })
    }

    @Test func aProfileThatHangsWithoutATerminalIsReadTheOtherWay() async throws {
        let machine = ScriptedMachine.register { command in
            if command.argv[2].contains("-l -i") { throw RemoteCommandError.timedOut }
            return .printed("hello\u{1}archipel\u{1}/bin\0/bin/git\0\u{1}end\u{1}")
        }
        let found = try await RemoteLoginShell.locate(["git"], on: machine)
        #expect(found.searchPATH == "/bin" && found.programs == ["git": "/bin/git"])
    }

    @Test(arguments: [
        "", "noise", "\u{1}archipel\u{1}", "\u{1}archipel\u{1}/bin\0", "\u{1}archipel\u{1}/bin\0\u{1}end\u{1}", "\u{1}archipel\u{1}\0a\0\u{1}end\u{1}",
        "\u{1}archipel\u{1}/bin\0/a\0/b\0\u{1}end\u{1}", "\u{1}end\u{1}\u{1}archipel\u{1}",
    ])
    func anAnswerThatIsNoneIsRefused(_ answer: String) async {
        let machine = ScriptedMachine.register { _ in .printed(answer) }
        await #expect(throws: RemoteCommandError.unexpectedAnswer) { try await RemoteLoginShell.locate(["git"], on: machine) }
    }
}
