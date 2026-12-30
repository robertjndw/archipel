@testable import ACPKit
import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport

@Suite("ACP installer, other machines", .timeLimit(.minutes(10)))
struct ACPRemoteInstallerTests {
    /// A machine, and what this Mac needs to install something there.
    private final class Rig: Sendable {
        let machine: PretendMachine
        let directory: URL
        let installer: ACPRemoteInstaller
        let downloads = Mutex(0)

        init() async throws {
            machine = try await PretendMachine()
            directory = try RegistryTestSupport.makeDirectory()
            installer = ACPRemoteInstaller(downloads: ACPInstaller(root: directory.appending(path: "mac")))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        /// Another Mac that uses the same machine.
        func otherMac() -> ACPRemoteInstaller {
            ACPRemoteInstaller(downloads: ACPInstaller(root: directory.appending(path: "other-mac")))
        }

        func binary(_ output: String = "hello", sha256: String? = nil) async throws -> ACPDistribution {
            let tree = try RegistryTestSupport.makeScriptTree(in: directory, at: "bin/agent", output: output)
            let zip = directory.appending(path: "\(UUID().uuidString).zip")
            try await RegistryTestSupport.makeZip(of: tree, at: zip)
            return .binary(archive: zip, cmd: "./bin/agent", args: ["--acp"], env: ["A": "1"], sha256: try sha256 ?? RegistryTestSupport.sha256(of: zip))
        }

        /// `bin` is what the package's manifest says; `extra` runs in the package's folder.
        func makeNode(bin: String = #"{"tool": "dist/index.js"}"#, extra: String = "", before: String = "") async throws {
            try await machine.sh("""
                mkdir -p .local/bin
                echo 'PATH="$HOME/.local/bin:$PATH"; export PATH' > .profile
                printf '#!/bin/sh\\nexec /bin/sh "$@"\\n' > .local/bin/node
                cat > .local/bin/npm <<'NPM'
                #!/bin/sh
                echo run >> "$HOME/npm.log"
                \(before)
                p=$3/node_modules/@demo/tool
                [ "$1 $2" = "install --prefix" ] || exit 9
                mkdir -p "$p/dist"; cd "$p"
                echo 'echo "agent $*"' > dist/index.js
                printf '%s' '{"name": "@demo/tool", "bin": \(bin)}' > package.json
                \(extra)
                NPM
                chmod +x .local/bin/*
                """)
        }

        func survey(_ programs: [String] = [], isFresh: Bool = false) async throws -> ACPRemoteInstaller.Survey {
            try await installer.survey(of: "demo", programs: programs, on: machine.id, isFresh: isFresh)
        }

        func install(
            _ distribution: ACPDistribution, version: String = "1.0.0", with installer: ACPRemoteInstaller? = nil,
            progress: ACPRemoteInstaller.ProgressHandler? = nil
        ) async throws -> ACPRemoteInstaller.Installed {
            let installer = installer ?? self.installer
            let survey = try await installer.survey(of: "demo", programs: ["node", "npm"], on: machine.id)
            return try await installer.install(
                agentID: "demo", version: version, distribution: distribution, on: machine.id, survey: survey, allowsFileArchives: true, progress: progress
            )
        }

        /// The agent's folder over there, one name to a line.
        func names() async throws -> [String] {
            try await machine.sh("ls -A .archipel-remote/agents/demo 2>/dev/null || true").split(separator: "\n").map(String.init)
        }
    }

    private static let package = ACPDistribution.npx(package: "@demo/tool@1.0.0", args: ["--stdio"], env: ["B": "2"])

    // MARK: Binaries

    @Test func aBinaryIsInstalledOnceAndFoundAgain() async throws {
        let rig = try await Rig()
        #expect(try await rig.survey().installed.isEmpty)
        let seen = Mutex<[Double]>([])
        let installed = try await rig.install(try await rig.binary()) { fraction in seen.withLock { $0.append(fraction) } }
        #expect(installed.version == "1.0.0" && installed.source == .binary && installed.checksumVerified)
        #expect(installed.arguments == ["--acp"] && installed.environment == ["A": "1"])
        #expect(try await rig.machine.sh("'\(installed.programPath)'") == "hello\n")
        #expect(RemotePath(machine: rig.machine.id, absolutePath: installed.programPath) != nil)
        #expect(installed.folder.hasPrefix(rig.machine.home + "/.archipel-remote/agents/demo/1.0.0@"))
        #expect(seen.withLock { $0 == $0.sorted() && $0.last == 1 })
        // Private to the user, like the helper's folder.
        #expect(try await rig.machine.sh("ls -ld .archipel-remote/agents | cut -c1-10") == "drwx------\n")

        let before = rig.machine.commands.count
        #expect(try await rig.survey().installed == [installed])
        #expect(rig.machine.commands.count == before)
        // Another run of the app knows nothing and finds it with one look.
        let other = rig.otherMac()
        #expect(try await other.survey(of: "demo", programs: [], on: rig.machine.id).installed == [installed])
        #expect(rig.machine.commands.count == before + 1)
        #expect(try await rig.names().count == 1)
    }

    /// What the registry has for Linux. It goes on as it came.
    @Test func aTarArchiveIsSentAsItIs() async throws {
        let rig = try await Rig()
        let tree = try RegistryTestSupport.makeScriptTree(in: rig.directory, at: "agent", output: "hello", executable: false)
        let archive = rig.directory.appending(path: "agent.tar.gz")
        try await RegistryTestSupport.makeTarGz(of: tree, at: archive)
        let installed = try await rig.install(.binary(archive: archive, cmd: "./agent", args: [], env: [:], sha256: nil))
        #expect(!installed.checksumVerified)
        #expect(try await rig.machine.sh("'\(installed.programPath)'") == "hello\n")
        #expect(rig.machine.commands.map(\.stdin).contains(try Data(contentsOf: archive)))
        // The download is not kept.
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.directory.appending(path: "mac/demo").path).isEmpty)
    }

    @Test func nothingOfThisMacGoesAlong() async throws {
        let rig = try await Rig()
        try await rig.makeNode()
        _ = try await rig.install(try await rig.binary())
        _ = try await rig.install(Self.package, version: "2.0.0")
        #expect(rig.machine.commands.count > 3)
        for command in rig.machine.commands {
            #expect(Set(command.environment.keys).isSubset(of: ["TERM", "LC_ALL"]))
            #expect(!command.argv.contains { $0.contains(NSHomeDirectory()) || $0.contains(NSUserName() + ":") })
        }
        let archive = try #require(rig.machine.commands.map(\.stdin).first { !$0.isEmpty })
        let file = rig.directory.appending(path: "sent.tar.gz")
        try archive.write(to: file)
        let listing = try await RegistryTestSupport.run("/usr/bin/tar", ["-tvzf", file.path])
        #expect(!listing.contains(NSUserName()) && !listing.contains("._"), "\(listing)")
    }

    @Test func aWrongChecksumNeverReachesTheMachine() async throws {
        let rig = try await Rig()
        let distribution = try await rig.binary(sha256: String(repeating: "0", count: 64))
        _ = try await rig.survey(["node", "npm"])
        let before = rig.machine.commands.count
        await #expect { try await rig.install(distribution) } throws: { if case ACPInstallError.checksumMismatch = $0 { true } else { false } }
        #expect(rig.machine.commands.count == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.directory.appending(path: "mac/demo").path).isEmpty)
    }

    @Test(arguments: ["../agent", "/bin/sh", "~/x", ""]) func aCommandOutsideTheInstallIsRefused(_ cmd: String) async throws {
        let rig = try await Rig()
        guard case .binary(let archive, _, _, _, let sha256) = try await rig.binary() else { return }
        await #expect(throws: ACPInstallError.invalidCommand(cmd)) {
            try await rig.install(.binary(archive: archive, cmd: cmd, args: [], env: [:], sha256: sha256))
        }
        #expect(try await rig.names().isEmpty)
    }

    /// What a connection that breaks looks like to the script: its input ends early.
    @Test func aTransferThatBreaksOffLeavesNothing() async throws {
        let rig = try await Rig()
        let real = rig.machine
        let broken = ScriptedMachine.register { command in
            var command = command
            command.stdin = command.stdin.dropLast(20)
            return try await RemoteCommandRunners.run(command, on: real.id)
        }
        let survey = try await rig.installer.survey(of: "demo", programs: [], on: broken)
        let distribution = try await rig.binary()
        await #expect(throws: ACPInstallError.transferIncomplete) {
            try await rig.installer.install(agentID: "demo", version: "1.0.0", distribution: distribution, on: broken, survey: survey, allowsFileArchives: true)
        }
        #expect(try await rig.names().isEmpty)
        #expect(try await rig.install(distribution).version == "1.0.0")
    }

    @Test func twoChatsShareOneInstallAndTwoMacsDoNotCollide() async throws {
        let rig = try await Rig()
        let distribution = try await rig.binary()
        let other = rig.otherMac()
        async let first = rig.install(distribution)
        async let second = rig.install(distribution)
        async let third = rig.install(distribution, with: other)
        let (a, b, c) = try await (first, second, third)
        #expect(a == b && a != c)
        for installed in [a, c] { #expect(try await rig.machine.sh("'\(installed.programPath)'") == "hello\n") }
        #expect(try await rig.names().count == 2)
        #expect(rig.machine.commands.count { !$0.stdin.isEmpty } == 2)
    }

    // MARK: Packages

    @Test func aPackageIsInstalledInAFolderOfItsOwn() async throws {
        let rig = try await Rig()
        try await rig.makeNode()
        let installed = try await rig.install(Self.package)
        #expect(installed.source == .npmPackage && installed.arguments == ["--stdio"] && installed.environment == ["B": "2"])
        #expect(try await rig.machine.sh("/bin/sh '\(installed.programPath)' x") == "agent x\n")
        #expect(try await rig.survey(isFresh: true).installed == [installed])
        // Nothing next to it, such as with `npm install -g`.
        #expect(try await rig.machine.sh("ls -A").split(separator: "\n").sorted() == [".archipel-remote", ".local", ".profile", "npm.log"])
        #expect(try await rig.names().count == 1)
    }

    @Test(arguments: [
        (#""../../../evil.js""#, ""), (#""escape.js""#, "ln -s /bin/sh escape.js"), (#""out/sh""#, "ln -s /bin out"), (#""dist/none.js""#, ""),
        (#"{"a": "dist/index.js", "b": "dist/index.js"}"#, ""), ("null", ""),
    ])
    func aPackageWithoutAProgramOfItsOwnIsRefusedAndRemoved(_ bin: String, _ extra: String) async throws {
        let rig = try await Rig()
        try await rig.makeNode(bin: bin, extra: extra)
        await #expect(throws: ACPInstallError.self) { try await rig.install(Self.package) }
        #expect(try await rig.names().isEmpty)
    }

    @Test func longNpmOutputIsCutBetweenLines() async throws {
        let rig = try await Rig()
        try await rig.makeNode(before: "i=100; while [ $i -lt 200 ]; do echo \"npm error line $i of the build output\" >&2; i=$((i+1)); done; exit 1")
        let error = await #expect(throws: ACPInstallError.self) { try await rig.install(Self.package) }
        guard case .npmFailed(let output)? = error else { return }
        #expect(output.hasPrefix("npm error line 1") && output.hasSuffix("npm error line 199 of the build output"))
    }

    @Test func npmsOwnWordsAreShown() async throws {
        let rig = try await Rig()
        try await rig.makeNode(before: "echo 'npm error 404 Not Found' >&2; exit 1")
        await #expect(throws: ACPInstallError.npmFailed(stderr: "npm error 404 Not Found")) { try await rig.install(Self.package) }
        #expect(try await rig.names().isEmpty)
    }

    @Test(arguments: ["@demo/tool", "@demo/tool@latest", "../tool@1.0.0", "https://example.com/x.tgz", "--global@1.0.0"])
    func onlyAnExactPackageIsHandedToNpm(_ spec: String) async throws {
        let rig = try await Rig()
        try await rig.makeNode()
        await #expect(throws: ACPInstallError.invalidPackageSpec(spec)) { try await rig.install(.npx(package: spec, args: [], env: [:])) }
        #expect(try await rig.machine.sh("cat npm.log 2>/dev/null || true").isEmpty)
    }

    // MARK: What can be wrong over there

    @Test func aHomeFolderThatCannotBeWrittenToIsNamed() async throws {
        let rig = try await Rig()
        try await rig.machine.sh("mkdir .archipel-remote; chmod 500 .archipel-remote; [ ! -w .archipel-remote ] || touch .root")
        // Root may write anywhere.
        guard try await !rig.machine.sh("ls -A").contains(".root") else { return }
        let distribution = try await rig.binary()
        await #expect { try await rig.install(distribution) } throws: { if case ACPInstallError.machineFolderNotWritable = $0 { true } else { false } }
        try await rig.machine.sh("chmod 700 .archipel-remote")
    }

    /// Only in a container whose /tmp is a small disk of its own, and alone, since it fills it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARCHIPEL_TEST_SMALL_DISK"] != nil && PretendMachine.container != nil)) func aFullDiskIsNamedAndLeavesNothing() async throws {
        let rig = try await Rig()
        let survey = try await rig.survey()
        let distribution = try await rig.binary()
        try await rig.machine.sh("dd if=/dev/zero of=fill bs=1024 count=100000 2>/dev/null || true")
        await #expect(throws: ACPInstallError.machineFull) {
            try await rig.installer.install(agentID: "demo", version: "1.0.0", distribution: distribution, on: rig.machine.id, survey: survey, allowsFileArchives: true)
        }
        try await rig.machine.sh("rm fill")
        #expect(try await rig.names().isEmpty)
        #expect(try await rig.install(distribution).version == "1.0.0")
    }

    /// Only in a container whose /tmp is mounted `noexec`, as Docker mounts a `--tmpfs` by default.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARCHIPEL_TEST_NOEXEC"] != nil && PretendMachine.container != nil)) func aDiskThatRunsNoProgramsIsNamed() async throws {
        let rig = try await Rig()
        let distribution = try await rig.binary()
        await #expect(throws: ACPInstallError.machineForbidsPrograms) { try await rig.install(distribution) }
        #expect(try await rig.names().isEmpty)
    }

    @Test(arguments: [
        ("fail write\0cat: write error: No space left on device\0", ACPInstallError.machineFull),
        ("1024\0fail npm\0npm error ENOSPC: write\0", .machineFull),
        ("fail forbidden\0\0", .machineForbidsPrograms),
        ("fail unpack\0tar: \u{1B}[31mbad\u{7}\0", .unpackFailed(tool: "tar", stderr: "tar: [31mbad")),
        ("fail other\0", .installFailed("")),
    ])
    func failuresAreReadable(_ answer: String, _ expected: ACPInstallError) async throws {
        let rig = try await Rig()
        let survey = try await rig.survey()
        let machine = ScriptedMachine.register { _ in .printed(answer, status: 1) }
        let distribution = try await rig.binary()
        await #expect(throws: expected) {
            try await rig.installer.install(agentID: "demo", version: "1.0.0", distribution: distribution, on: machine, survey: survey, allowsFileArchives: true)
        }
    }

    @Test(arguments: [
        "", "noise", "Linux\0x86_64\0glibc\0", "Linux\0x86_64\0glibc\0relative\0end\0", "Linux\0x86_64\0glibc\0/a\0+1@x\0{}\0",
    ])
    func anAnswerThatIsNoneIsRefused(_ answer: String) async throws {
        let rig = try await Rig()
        let machine = ScriptedMachine.register { _ in .printed(answer) }
        await #expect(throws: RemoteCommandError.unexpectedAnswer) { try await rig.installer.survey(of: "demo", programs: [], on: machine) }
    }

    @Test func recordsThatNameSomethingElseAreIgnored() async throws {
        let rig = try await Rig()
        func record(_ program: String, version: String = "1.0.0") -> String {
            #"{"version":"\#(version)","isPackage":false,"checksumVerified":true,"program":"\#(program)","arguments":[],"environment":{}}"#
        }
        let answer = "Linux\0x86_64\0glibc\0/a\0"
            + "+one\0" + record("../../bin/sh") + "\0+two\0" + record("/bin/sh") + "\0+../three\0" + record("x") + "\0+four\0{\0+five\0" + record("x", version: "..")
            + "\0+good\0" + record("x") + "\0end\0"
        let machine = ScriptedMachine.register { _ in .printed(answer) }
        let survey = try await rig.installer.survey(of: "demo", programs: [], on: machine)
        #expect(survey.installed.map(\.programPath) == ["/a/good/x"])
        #expect(survey.platform?.identifier == "linux-x86_64")
    }

    @Test func aNewConnectionLooksAgain() async throws {
        let rig = try await Rig()
        _ = try await rig.survey()
        rig.machine.disconnect()
        await #expect(throws: RemoteCommandError.notConnected) { try await rig.survey() }
        rig.machine.connect()
        let before = rig.machine.commands.count
        _ = try await rig.survey()
        #expect(rig.machine.commands.count == before + 1)
    }

    @Test func aProfileThatHangsWithoutATerminalIsReadTheOtherWay() async throws {
        let rig = try await Rig()
        let machine = ScriptedMachine.register { command in
            if command.argv.contains(where: { $0.contains("-l -i") }) { throw RemoteCommandError.timedOut }
            return .printed("Linux\0x86_64\0musl\0/a\0end\0")
        }
        let survey = try await rig.installer.survey(of: "demo", programs: [], on: machine)
        #expect(!survey.isInteractive && survey.platform?.identifier == "linux-x86_64-musl")
    }

    // MARK: Cleaning up

    @Test func onlyWhatNobodyNeedsIsRemoved() async throws {
        let rig = try await Rig()
        var installed: [String: ACPRemoteInstaller.Installed] = [:]
        for version in ["1.0.0", "2.0.0", "3.0.0", "4.0.0"] { installed[version] = try await rig.install(try await rig.binary(version), version: version) }
        let running = try #require(installed["2.0.0"]), ended = try #require(installed["1.0.0"]), newest = try #require(installed["4.0.0"])
        let argv = ACPRemoteInstaller.argv(["/bin/sh", "-c", "echo $$ > pid; exec sleep 1000"], usingInstallIn: running.folder)
        async let program = RemoteCommandRunners.run(RemoteCommand(argv, timeout: nil), on: rig.machine.id)
        let finished = try await RemoteCommandRunners.run(RemoteCommand(ACPRemoteInstaller.argv([ended.programPath, "x"], usingInstallIn: ended.folder), timeout: nil), on: rig.machine.id)
        #expect(finished.stdout == Data("1.0.0\n".utf8))
        while try await rig.machine.sh("cat pid 2>/dev/null || true").isEmpty { await Task.yield() }
        // Days later. Only 3.0.0 is still new, and so is one of two half-finished installs.
        try await rig.machine.sh("""
            cd .archipel-remote/agents/demo
            mkdir .staging-old .staging-new
            touch -t 202001010000 .staging-old [124].0.0@*/.running 1.0.0@* 2.0.0@* 4.0.0@* 2>/dev/null || true
            """)
        _ = try await rig.survey(isFresh: true)
        await rig.installer.clean("demo", keeping: newest, on: rig.machine.id)
        let left = try await rig.names()
        #expect(Set(left.map { String($0.prefix(5)) }) == ["2.0.0", "3.0.0", "4.0.0", ".stag"])
        #expect(left.contains(".staging-new") && !left.contains(".staging-old"))
        // Nothing to do, so nothing is asked.
        let before = rig.machine.commands.count
        await rig.installer.clean("demo", keeping: newest, on: rig.machine.id)
        #expect(rig.machine.commands.count == before)
        try await rig.machine.sh("kill $(cat pid)")
        _ = try await program
    }

    @Test func aScratchFolderIsMadeOverThere() async throws {
        let rig = try await Rig()
        let place = try await rig.installer.scratchFolder("history", on: rig.machine.id)
        #expect(place.machine == rig.machine.id)
        #expect(try await rig.machine.sh("cd '\(place.absolutePath)' && pwd -P") == place.absolutePath + "\n")
        #expect(try await rig.survey().installed.isEmpty)
    }
}
