import Foundation
import RemoteFolderKit
import Synchronization
import TestSupport
@testable import GitKit

/// A machine with a repository, a server this Mac reaches over ssh, and a relay between them.
///
/// The server is a folder. A script in place of ssh runs git there, so everything up to and including
/// the choice of address and protocol is the real thing. What this Mac has to hide is planted in its
/// environment and config.
final class RelayWorld: Sendable {
    static let secret = "s3cret-of-this-mac"

    let machine: PretendMachine
    /// What the relay knows the machine as. Commands go through `front`.
    let id = UUID()
    let front: Front
    let base: URL
    let relay: GitRelay
    let root: URL
    let environment: [String: String]
    let repository: URL
    let address = "git@github.com:o/r.git"

    /// With `sets up` false the machine has an empty folder named `repo`. With `tidies` false the relay
    /// never packs up in the background, for tests that have a second one on the same folder.
    init(limits: GitRelay.Limits = .init(), format: String = "sha1", setsUp: Bool = true, tidies: Bool = true) async throws {
        machine = try await PretendMachine()
        front = Front(machine: machine.id)
        RemoteCommandRunners.register(front, for: id)
        repository = RemotePath(machine: id, absolutePath: machine.home + "/repo")!.url(isDirectory: true)
        let temporary = realpath(FileManager.default.temporaryDirectory.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? NSTemporaryDirectory()
        base = URL(filePath: temporary, directoryHint: .isDirectory).appending(path: "relay-\(UUID().uuidString)", directoryHint: .isDirectory)
        root = base.appending(path: "relays", directoryHint: .isDirectory)
        for name in ["home", "server/o"] { try FileManager.default.createDirectory(at: base.appending(path: name), withIntermediateDirectories: true) }
        // `busy` tells when two connections overlap, `hang` holds one up.
        try Data(#"""
            #!/bin/sh
            here=$(dirname "$0")
            echo "$*" >>"$here/ssh.log"
            env >>"$here/ssh.env"
            for last; do :; done
            mkdir "$here/busy" 2>/dev/null || echo overlap >>"$here/overlaps"
            trap 'rmdir "$here/busy" 2>/dev/null' EXIT
            if [ -e "$here/hang" ]; then echo x >"$here/hanging"; exec sleep 600; fi
            # The server doesn't have the owner's config.
            export GIT_CONFIG_GLOBAL=/dev/null
            cd "$here/server" || exit 1
            eval "git ${last#git-}"
            """#.utf8).write(to: base.appending(path: "ssh"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.appending(path: "ssh").path)
        let config = "[user]\n\tname = Tests\n\temail = tests@example.invalid\n[archipel]\n\tsecret = \(Self.secret)\n[init]\n\tdefaultBranch = main\n"
        try Data(config.utf8).write(to: base.appending(path: "home/.gitconfig"))
        environment = [
            "HOME": base.appending(path: "home").path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": base.appending(path: "home/.gitconfig").path,
            "GIT_SSH_COMMAND": base.appending(path: "ssh").path, "GIT_SSH_VARIANT": "ssh", "GH_TOKEN": Self.secret, "GITHUB_TOKEN": Self.secret,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        relay = GitRelay(root: root, limits: limits, environment: environment) { if tidies { try await $0.tidy() } }
        try await machine.sh(#"printf '[user]\n\tname = Machine\n\temail = machine@example.invalid\n' > .gitconfig; mkdir repo"#)
        try await mac("git init -q --bare --object-format=\(format) server/o/r.git; git init -q --object-format=\(format) work; cd work; git remote add origin ../server/o/r.git")
        if setsUp {
            try await commitOnServer("one")
            try await setUpMachine(format: format)
        }
    }

    deinit {
        RemoteCommandRunners.register(nil, for: id)
        try? FileManager.default.removeItem(at: base)
    }

    /// An empty repository on the machine that gets everything through the relay.
    func setUpMachine(format: String = "sha1") async throws {
        let option = format == "sha1" ? "" : "--object-format=\(format)"
        try await machine.sh("cd repo; git init -q \(option); git symbolic-ref HEAD refs/heads/main; git remote add origin \(address)")
        try approve(address)
        try await relay.fetch(in: repository, userInitiated: true)
        try await machine.sh("cd repo; git checkout -q -B main --track origin/main")
    }

    func approval(_ address: String, of remote: String = "origin", isForPushOnly: Bool = false) throws -> GitRelayApproval {
        GitRelayApproval(machine: id, repository: machine.home + "/repo", remote: remote, isForPushOnly: isForPushOnly, address: try GitRelayAddress(address))
    }

    func approve(_ address: String, of remote: String = "origin") throws { relay.approve(try approval(address, of: remote)) }

    /// A script on this Mac, in the folder that holds `server` and `work`.
    @discardableResult
    func mac(_ script: String) async throws -> String {
        let output = try await runProcess(URL(filePath: "/bin/sh"), ["-ec", script], in: base, environment: environment.filter { !$0.key.hasPrefix("GIT_SSH") })
        guard output.status == 0 else {
            throw NSError(domain: "RelayWorld", code: Int(output.status), userInfo: [NSLocalizedDescriptionKey: String(decoding: output.stderr, as: UTF8.self)])
        }
        return output.text
    }

    /// Someone else's commit, pushed.
    func commitOnServer(_ name: String, branch: String = "main") async throws {
        try await mac("""
            cd work; git checkout -q '\(branch)' 2>/dev/null || git checkout -q -b '\(branch)'
            echo '\(name)' > '\(name)'; git add .; git commit -q -m '\(name)'; git push -q origin 'refs/heads/\(branch)'
            """)
    }

    func server(_ arguments: String) async throws -> String { try await mac("git -C server/o/r.git \(arguments)") }

    /// In the machine's repository.
    @discardableResult
    func there(_ script: String) async throws -> String {
        try await machine.sh("cd repo; \(script)").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func counts() async throws -> [String] {
        try await there("git rev-list --left-right --count HEAD...@{upstream}").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var connections: Int { (try? String(contentsOf: base.appending(path: "ssh.log"), encoding: .utf8))?.split(separator: "\n").count ?? 0 }

    /// Files an operation leaves while it runs, on both sides. The tidying after it has some of its own
    /// for a moment, so this gives them time to go.
    func leftovers() async throws -> String {
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            do {
                let found = try await machine.sh("find repo -name 'archipel-incoming-*'; git -C repo for-each-ref refs/archipel")
                    + mac("find relays -path '*/archipel/*' -o -name 'tmp_*' -o -name 'new-*'")
                if found.isEmpty || ContinuousClock.now >= deadline { return found }
            } catch where ContinuousClock.now < deadline {
                // `find` fails when a file goes away while it looks.
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// From now on `answer` stands between the relay and the machine. It gets the number of the command,
    /// from 1, and can have it run.
    func intercept(_ answer: @escaping Front.Answer) {
        front.state.withLock { $0 = (0, answer) }
    }

    func stopIntercepting() { front.state.withLock { $0 = (0, nil) } }

    final class Front: RemoteCommandRunner {
        typealias Answer = @Sendable (RemoteCommand, Int, @Sendable () async throws -> RemoteCommandOutput) async throws -> RemoteCommandOutput

        let machine: UUID
        let state = Mutex<(count: Int, answer: Answer?)>((0, nil))

        init(machine: UUID) { self.machine = machine }

        func run(_ command: RemoteCommand, onStdout: (@Sendable (Data) async throws -> Void)?) async throws -> RemoteCommandOutput {
            let (index, answer) = state.withLock { state in
                state.count += 1
                return (state.count, state.answer)
            }
            guard let answer else { return try await RemoteCommandRunners.run(command, on: machine, onStdout: onStdout) }
            var output = try await answer(command, index) { [machine] in try await RemoteCommandRunners.run(command, on: machine) }
            guard output.stdout.count + output.stderr.count <= command.outputLimit else { throw RemoteCommandError.outputTooLarge }
            guard let onStdout else { return output }
            try await onStdout(output.stdout)
            output.stdout = Data()
            return output
        }
    }
}

extension GitRelay {
    /// Pushes what the machine has out right now, for tests that are about something else.
    func push(in folder: URL, progress: (@Sendable (GitRelayProgress) -> Void)? = nil) async throws {
        let status = (try? await GitClient().status(in: folder)) ?? .empty
        try await push(in: folder, expecting: GitPushExpectation(status), progress: progress)
    }
}

/// Gives up after a minute, for a runner that is slow.
func waitForRelay(isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(60)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

extension RemoteCommand {
    enum RelayStep { case survey, take, deliver, piece, record, other }

    var relayStep: RelayStep {
        guard argv.count > 2 else { return .other }
        if argv[2].contains("--show-object-format") { return .survey }
        if argv[2].contains("bundle create") { return .take }
        if argv[2].contains("bundle unbundle") { return .deliver }
        if argv[2].contains("cat >>") { return .piece }
        if argv[2].contains("--replace-all") { return .record }
        return .other
    }
}
