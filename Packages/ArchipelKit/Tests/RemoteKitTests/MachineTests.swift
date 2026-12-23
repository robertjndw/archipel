import Foundation
import TestSupport
import Testing
@testable import RemoteKit

@Suite struct MachineTests {
    @Test(arguments: ["devbox", "me@host", "ssh://me@host:2222", "SSH://host", "10.0.0.1", "ssh://me@[::1]:22", "a@b@host", "büro"])
    func acceptsDestinations(_ text: String) {
        #expect(SSHDestination(text)?.text == text)
    }

    @Test(arguments: [
        "", "-oProxyCommand=touch /tmp/x", "-v", "host name", "host\n", "host\t", "\u{0}", "me@", "@host", "me@-oProxyCommand=x",
        "ssh://-oProxyCommand=x", "ssh://me@-x", "http://host", "a\u{202E}b", "a\u{200B}b", "a\u{A0}b", String(repeating: "a", count: 600),
    ])
    func refusesDestinations(_ text: String) {
        #expect(SSHDestination(text) == nil)
    }

    @Test func survivesEncoding() throws {
        let machine = Machine(name: "Büro", destination: try #require(SSHDestination("me@host")), claudeRunsOn: .thisMac)
        #expect(try JSONDecoder().decode(Machine.self, from: JSONEncoder().encode(machine)) == machine)
    }

    @Test func decodesLenientlyButNeverAnUnsafeDestination() throws {
        func decode(_ rest: String) throws -> Machine {
            try JSONDecoder().decode(Machine.self, from: Data(#"{"id":"8D6A2A9E-6C3B-4D9C-8F63-1C9E2A6B7F10","name":"x",\#(rest)}"#.utf8))
        }
        #expect(try decode(#""destination":"h","claudeRunsOn":"onTheMoon""#).claudeRunsOn == .machine)
        #expect(try decode(#""destination":"h""#).claudeRunsOn == .machine)
        #expect(throws: DecodingError.self) { try decode(#""destination":"-oProxyCommand=x""#) }
    }

    @Test func listsPlainAliases() throws {
        let folder = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appending(path: "ssh")
        let found = SSHConfigHosts.aliases(in: folder.appending(path: "config"), home: folder)
        #expect(found == ["build", "staging", "prod", "lower", "tabbed", "from-include", "second", "nested", "from-home"])
        #expect(SSHConfigHosts.aliases(in: folder.appending(path: "nothing"), home: folder).isEmpty)
        #expect(SSHConfigHosts.aliases(in: folder, home: folder).isEmpty)
    }

    /// The real ssh, reading a config that wants the opposite of everything. `-G` only prints what
    /// would apply and connects to nothing.
    @Test func ourOptionsBeatTheConfig() async throws {
        let folder = try ShortFolder()
        let config = try folder.write("""
        Host x
          HostName 127.0.0.1
          Port 2222
          RemoteCommand tmux
          RequestTTY force
          SessionType none
          StdinNull yes
          ForkAfterAuthentication yes
          ForwardAgent yes
          ForwardX11 yes
          LocalForward 9999 localhost:80
          RemoteForward 9998 localhost:80
          DynamicForward 9997
          Tunnel yes
          PermitLocalCommand yes
          LocalCommand touch /tmp/never
          ControlMaster auto
          ControlPath \(folder.path)/ctl
          StrictHostKeyChecking no
          BatchMode yes
          LogLevel QUIET
          SendEnv *
          GSSAPIDelegateCredentials yes
          Compression no
        """, to: "config")
        let ssh = SSH(extraArguments: ["-G", "-F", config.path])
        let launch = ssh.launch(try #require(SSHDestination("x")), command: "true", environment: ProcessInfo.processInfo.environment, askpass: [:])
        #expect(launch.arguments.suffix(3) == ["--", "x", "true"])
        let result = try await runProcess(URL(filePath: launch.executable), launch.arguments, environment: launch.environment)
        #expect(result.status == 0, "\(result.stderr.text)")
        let lines = Set(result.text.split(separator: "\n").map { $0.lowercased() })
        for line in [
            "port 2222", "requesttty false", "sessiontype default", "stdinnull no", "forkafterauthentication no", "forwardagent no", "forwardx11 no",
            "clearallforwardings yes", "tunnel false", "permitlocalcommand no", "controlmaster false", "stricthostkeychecking ask", "batchmode no",
            "loglevel error", "gssapidelegatecredentials no", "serveraliveinterval 15", "connecttimeout 15",
            "compression yes",
        ] { #expect(lines.contains(line), "\(line)") }
        #expect(!lines.contains { $0.hasPrefix("controlpath /") || $0.hasPrefix("remotecommand tmux") || $0.contains("forward 999") }, "\(lines)")
    }

    @Test func sshSeesOnlyAFewVariables() {
        let environment = SSH.environment(from: ["HOME": "/h", "USER": "u", "LOGNAME": "u", "SSH_AUTH_SOCK": "/a", "SSH_SK_PROVIDER": "/p", "ANTHROPIC_API_KEY": "secret", "LANG": "C"])
        #expect(environment == ["HOME": "/h", "USER": "u", "LOGNAME": "u", "SSH_AUTH_SOCK": "/a", "SSH_SK_PROVIDER": "/p", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
    }

    @Test func readsWhatSSHSays() {
        func failure(_ text: String, _ status: Int32? = 255) -> RemoteError { SSH.failure(WireEnd(status: status, stderr: text)) }
        #expect(failure("@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@\nHost key verification failed.\n") == .hostKeyChanged(nil))
        #expect(failure("Host key verification failed.\n") == .hostKeyNotAccepted)
        #expect(failure("me@h: Permission denied (publickey).\n") == .authenticationFailed("me@h: Permission denied (publickey)."))
        #expect(failure("ssh: Could not resolve hostname x\r\n") == .unreachable("ssh: Could not resolve hostname x"))
        #expect(failure("/c: line 1: Bad configuration option: x\n/c: terminating, 1 bad configuration options\n").isWorthRetrying == false)
        #expect(failure("This account is not available", 1) == .helperFailed("This account is not available"))
        #expect(failure("a\u{1B}[31mb\u{202E}c") == .unreachable("a [31mb c"))
    }
}

@Suite struct ChangedHostKeyTests {
    /// What ssh 10 prints at LogLevel=ERROR when a jump host has another key.
    private func words(host: String, entry: String) -> String {
        """
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\r
        @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\r
        The fingerprint for the ED25519 key sent by the remote host is\nSHA256:abc.\r
        Add correct host key in \(entry) to get rid of this message.\r
        Offending ED25519 key in \(entry)\r
        Host key for \(host) has changed and you have requested strict checking.\r
        Host key verification failed.\r
        Connection closed by UNKNOWN port 65535\r

        """
    }

    private func read(host: String, entry: String) -> RemoteError { SSH.failure(WireEnd(status: 255, stderr: words(host: host, entry: entry))) }

    @Test func namesTheMachineAndTheEntry() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let error = read(host: "[jump.example.com]:2222", entry: home + "/.ssh/known_hosts:12")
        #expect(error == .hostKeyChanged(ChangedHostKey(host: "[jump.example.com]:2222", file: home + "/.ssh/known_hosts", line: 12)))
        let text = try #require(error.errorDescription)
        #expect(text.contains("The key of [jump.example.com]:2222 has changed.") && text.contains("~/.ssh/known_hosts, line 12."))
        #expect(text.hasSuffix(" with: ssh-keygen -R '[jump.example.com]:2222'"))
        #expect(!error.isWorthRetrying)
    }

    @Test func anotherFileIsPartOfTheCommand() {
        let error = read(host: "h", entry: "/my keys/it's:3:7")
        #expect(error.errorDescription?.hasSuffix(#" ssh-keygen -f '/my keys/it'\''s:3' -R 'h'"#) == true)
    }

    /// The last lines can come from the machine, and what they say must not become a command.
    @Test(arguments: [
        ("a b", "/k:1"), ("$(touch /x)", "/k:1"), ("h'; touch /x; '", "/k:1"), ("-f", "/k:1"), ("h\u{202E}", "/k:1"),
        (String(repeating: "h", count: 300), "/k:1"), ("h", "k:1"), ("h", "/k"), ("h", "/k\u{1B}[31m:1"), ("h", "/k:99999999999999999999"),
    ])
    func anythingOddGivesNoCommand(_ host: String, _ entry: String) {
        #expect(read(host: host, entry: entry) == .hostKeyChanged(nil))
    }

    @Test func aRevokedKeyIsNotToBeForgotten() {
        let text = words(host: "h", entry: "/k:1") + "@       WARNING: REVOKED HOST KEY DETECTED!               @\r\n"
        #expect(SSH.failure(WireEnd(status: 255, stderr: text)) == .hostKeyChanged(nil))
    }
}

/// With a stand-in for ssh that writes down what it got to see.
@Suite(.timeLimit(.minutes(1))) struct ConnectorTests {
    @Test func sshGetsTheShellsEnvironmentAndNothingElseOfIt() async throws {
        let folder = try ShortFolder()
        let program = try folder.write("#!/bin/sh\n/usr/bin/env > '\(folder.path)/seen'\nexit 255\n", to: "ssh", executable: true)
        var connector = Connector(
            destination: try #require(SSHDestination("x")), setup: HelperSetup(helpers: folder.url), askpass: URL(filePath: "/askpass"),
            environment: { ["PATH": "/opt/homebrew/bin:/usr/bin", "SSH_AUTH_SOCK": "/agent", "SSH_SK_PROVIDER": "/provider", "GITHUB_TOKEN": "secret"] }
        )
        connector.ssh.executable = program.path
        await #expect(throws: RemoteError.self) { try await connector.connect(asking: nil) {} }
        let seen = try String(contentsOf: folder.url.appending(path: "seen"), encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(seen.contains("PATH=/opt/homebrew/bin:/usr/bin") && seen.contains("SSH_AUTH_SOCK=/agent") && seen.contains("SSH_SK_PROVIDER=/provider"))
        #expect(!seen.contains { $0.contains("secret") || $0.hasPrefix("HOME=") }, "\(seen)")
    }

    @Test func aTryCalledOffWhileTheShellStartsRunsNothing() async throws {
        let folder = try ShortFolder()
        let program = try folder.write("#!/bin/sh\ntouch '\(folder.path)/ran'\n", to: "ssh", executable: true)
        let shell = Promise<Void>()
        let asked = Promise<Void>()
        var connector = Connector(
            destination: try #require(SSHDestination("x")), setup: HelperSetup(helpers: folder.url), askpass: URL(filePath: "/askpass"),
            environment: {
                asked.settle()
                // Like the real one, which doesn't notice being cancelled.
                await Task.detached { try? await shell.value() }.value
                return [:]
            }
        )
        connector.ssh.executable = program.path
        let connecting = Task { [connector] in try await connector.connect(asking: nil) {} }
        try await asked.value()
        connecting.cancel()
        shell.settle()
        await #expect(throws: CancellationError.self) { try await connecting.value }
        #expect(!FileManager.default.fileExists(atPath: folder.path + "/ran"))
    }
}

@Suite struct ShellTests {
    static let nasty = [
        "plain", "", "it's", #"back\slash"#, #"\\ \' \"#, "$HOME `id` $(id) !! * ? ~ # ; & | < >", "line\nbreak\ttab", "ü 你好 \u{301}'\u{301}", #"'\''"#, #"a\'b\\'c"#, "-n", "%s\\n",
    ]

    @Test(arguments: Shells.all) func everyShellReadsItBackUnchanged(_ shell: String) async throws {
        let home = try ShortFolder()
        // One start of the shell for all of them, since fish takes a while. Ends in 0x1F each.
        let line = Shell.command("for word in \(Self.nasty.map(Shell.quoted).joined(separator: " ")); do printf '%s\\037' \"$word\"; done")
        let result = try await runProcess(URL(filePath: shell), ["-c", line], environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
        #expect(result.stdout.text.split(separator: "\u{1F}", omittingEmptySubsequences: false).dropLast().map(String.init) == Self.nasty, "\(result.stderr.text)")
    }
}
