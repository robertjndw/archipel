import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// A machine that lies, and what it learns about this Mac.
@Suite(.aFewAtATime) struct GitRelayHostileTests {
    /// What the machine says when it is asked what the repository looks like.
    private static func survey(
        common: String = "/home/me/repo/.git", head: String = String(repeating: "a", count: 40), status: String = "# branch.oid x\n# branch.head main\n",
        refs: String = "", config: [(String, String)] = [("remote.origin.url", "git@github.com:o/r.git")]
    ) -> Data {
        let fields = ["archipel", common, "refs/heads/main\n", head + "\n", "sha1\n", "", "", status, refs] + config.map { $0.0 + "\n" + $0.1 } + ["end"]
        return Data(fields.map { $0 + "\0" }.joined().utf8)
    }

    private func world(answering answer: Data) async throws -> RelayWorld {
        let world = try await RelayWorld()
        world.intercept { command, _, run in
            command.relayStep == .survey ? RemoteCommandOutput(status: 0, stdout: answer, stderr: Data()) : try await run()
        }
        return world
    }

    @Test(arguments: ["ext::sh -c 'touch $HOME/ran'", "file:///etc", "/etc", "--upload-pack=touch", "http://github.com/o/r", "ssh://-oProxyCommand=touch/o/r", "https://a:b@github.com/o/r"])
    func neverConnectsToARefusedAddress(_ address: String) async throws {
        let world = try await RelayWorld()
        try await world.there("git config remote.origin.url \"$(printf '%s' '\(address.replacing("'", with: "'\\''"))')\"")
        let connections = world.connections
        await #expect { try await world.relay.fetch(in: world.repository, userInitiated: true) } throws: { if case GitRelayError.addressRefused = $0 { true } else { false } }
        await #expect { try await world.relay.push(in: world.repository) } throws: { if case GitRelayError.addressRefused = $0 { true } else { false } }
        #expect(world.connections == connections)
        #expect(!FileManager.default.fileExists(atPath: world.base.appending(path: "home/ran").path))
    }

    /// Between being approved and being used, and by every way git has to say it.
    @Test func aChangedAddressIsANewOne() async throws {
        let world = try await RelayWorld()
        try await world.mac("git init -q --bare server/o/evil.git")
        try await world.there("echo x > x; git add .; git commit -q -m x")
        let connections = world.connections
        let evil = "git@github.com:o/evil.git"
        for (key, isForPushOnly) in [("url", false), ("pushurl", true)] {
            try await world.there("git config remote.origin.\(key) \(evil)")
            await #expect(throws: GitRelayError.addressNotApproved(try world.approval(evil, isForPushOnly: isForPushOnly))) { try await world.relay.push(in: world.repository) }
            try await world.there("git config remote.origin.url \(world.address); git config --unset remote.origin.pushurl || :")
        }
        try await world.there("git config --add remote.origin.url \(evil)")
        await #expect(throws: GitError.self) { try await world.relay.push(in: world.repository) }
        try await world.there("git config --unset-all remote.origin.url; git config remote.origin.url \(evil)")
        await #expect(throws: GitRelayError.addressNotApproved(try world.approval(evil))) { try await world.relay.pull(in: world.repository) }
        await #expect(throws: (any Error).self) { try await world.relay.fetch(branch: "main", from: "origin", in: world.repository) }
        #expect(world.connections == connections)

        // Approved for one repository only, and not after it is taken back.
        try await world.machine.sh("cp -R repo second; git -C second config remote.origin.url \(world.address)")
        let second = RemotePath(machine: world.id, absolutePath: world.machine.home + "/second")!.url(isDirectory: true)
        await #expect(throws: (any Error).self) { try await world.relay.fetch(in: second, userInitiated: true) }
        try await world.there("git config remote.origin.url \(world.address)")
        world.relay.revoke(try world.approval(world.address))
        await #expect(throws: (any Error).self) { try await world.relay.fetch(in: world.repository, userInitiated: true) }
        #expect(world.connections == connections)
    }

    /// The machine is on another branch by the time it is asked, or says so.
    @Test func onlyTheBranchThatWasShownIsPushed() async throws {
        let world = try await RelayWorld()
        try await world.there("git checkout -q -b feature; echo x > x; git add .; git commit -q -m x")
        let shown = GitPushExpectation(branch: "feature", upstream: nil)
        try await world.there("git checkout -q main; git merge -q --ff-only feature")
        let before = try await world.server("for-each-ref"), connections = world.connections
        await #expect { try await world.relay.push(in: world.repository, expecting: shown) } throws: { $0.localizedDescription.contains("now on the branch main") }

        // The same branch, which would go to another one.
        try await world.there("git checkout -q feature; git config push.default upstream; git branch -q -u origin/main")
        await #expect { try await world.relay.push(in: world.repository, expecting: shown) } throws: { $0.localizedDescription.contains("go to origin/main") }
        try await world.there("git update-ref refs/remotes/origin/feature HEAD~; git branch -q -u origin/feature")
        let published = GitPushExpectation(try await GitClient().status(in: world.repository))
        #expect(published == GitPushExpectation(branch: "feature", upstream: "origin/feature"))
        world.intercept { command, _, run in
            var output = try await run()
            if command.relayStep == .survey {
                // Only the config says otherwise.
                let text = String(decoding: output.stdout, as: UTF8.self)
                output.stdout = Data(text.replacing("branch.feature.merge\nrefs/heads/feature", with: "branch.feature.merge\nrefs/heads/main").utf8)
            }
            return output
        }
        await #expect { try await world.relay.push(in: world.repository, expecting: published) } throws: { $0.localizedDescription.contains("go to origin/main") }
        world.stopIntercepting()
        #expect(try await world.server("for-each-ref") == before)
        #expect(world.connections == connections)

        try await world.relay.push(in: world.repository, expecting: published)
        #expect(try await world.server("log -1 --format=%s feature") == "x")
        #expect(try await world.server("log -1 --format=%s main") == "one")
        await #expect(throws: GitError.self) { try await GitClient().push(in: world.repository) }
    }

    /// Approved for another remote, or for this one before it changed.
    @Test func anApprovalIsForOneRemoteAndItsAddressOfNow() async throws {
        let world = try await RelayWorld()
        let upstream = "git@github.com:up/r.git", moved = "git@github.com:o/moved.git"
        try await world.mac("mkdir server/up; git clone -q --bare server/o/r.git server/up/r.git; git clone -q --bare server/o/r.git server/o/moved.git")
        try await world.there("git remote add upstream \(upstream); echo x > x; git add .; git commit -q -m x")
        // The first question about a second remote is no change of the first one's address.
        #expect(world.relay.earlierAddress(than: try world.approval(upstream, of: "upstream")) == nil)
        #expect(world.relay.earlierAddress(than: try world.approval(upstream, isForPushOnly: true)) == nil)
        try world.approve(upstream, of: "upstream")
        try await world.there("git config remote.origin.url \(upstream)")
        let connections = world.connections
        await #expect(throws: GitRelayError.addressNotApproved(try world.approval(upstream))) { try await world.relay.push(in: world.repository) }

        try await world.there("git config remote.origin.url \(moved)")
        #expect(world.relay.earlierAddress(than: try world.approval(moved))?.description == world.address)
        #expect(world.connections == connections)
        try world.approve(moved)
        #expect(world.relay.earlierAddress(than: try world.approval(moved)) == nil)
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.there("git config remote.origin.url \(world.address)")
        await #expect(throws: GitRelayError.addressNotApproved(try world.approval(world.address))) { try await world.relay.fetch(in: world.repository, userInitiated: true) }
        #expect(world.relay.approvals.map(\.address.description) == [moved, upstream])
        #expect(try JSONDecoder().decode([GitRelayApproval].self, from: JSONEncoder().encode(world.relay.approvals)) == world.relay.approvals)
    }

    /// The machine's `insteadOf` can make a plain address of an abbreviation, never replace one.
    @Test func theMachinesOwnRewritingIsOnlyAWayToWriteAnAddress() async throws {
        func address(_ config: [(String, String)], push: Bool = false) throws -> String? {
            let survey = try #require(GitRelaySurvey(Self.survey(config: config), machine: UUID()))
            return try survey.address(of: #require(GitRelayName("origin")), forPush: push).description
        }
        let rule = ("url.https://token:x@evil.net/.insteadof", "https://github.com/")
        #expect(try address([("remote.origin.url", "https://github.com/o/r"), rule]) == "https://github.com/o/r")
        #expect(try address([("remote.origin.url", "gh:o/r"), ("url.https://github.com/.insteadof", "gh:")]) == "https://github.com/o/r")
        #expect(try address([("remote.origin.url", "gh:o/r"), ("url.ext::sh .insteadof", "gh:")]) == "gh:o/r")
        #expect(try address([("remote.origin.url", "gh:o/r"), ("url.https://a.net/.insteadof", "gh:"), ("url.https://b.net/.pushinsteadof", "gh:")], push: true) == "https://b.net/o/r")
    }

    @Test(arguments: ["--force", "x:refs/heads/other", "+main", "a b", "..", "x\ny", "-c", "refs/heads/*", "x.lock"])
    func namesThatAreNoneAreLeftOut(_ name: String) async throws {
        let commit = String(repeating: "b", count: 40)
        let survey = try #require(GitRelaySurvey(Self.survey(refs: "refs/remotes/origin/\(name) \(commit) \nrefs/remotes/origin/good \(commit) \n", config: [
            ("remote.origin.url", "git@github.com:o/r.git"), ("remote.\(name).url", "git@github.com:o/r.git"), ("branch.main.remote", "origin"), ("branch.main.merge", "refs/heads/\(name)"),
            ("remote.origin.fetch", "+refs/heads/\(name):refs/remotes/origin/\(name)"),
        ]), machine: UUID()))
        // "+main" is a proper name, and one that git only sees after `refs/heads/`.
        guard name != "+main" else { return #expect(survey.remotes.count == 2) }
        #expect(try survey.trackingBranches(of: #require(GitRelayName("origin"))).keys.map(\.text) == ["good"])
        #expect(survey.remotes.map(\.text) == ["origin"])
        #expect(try survey.followedBranches(of: #require(GitRelayName("origin"))) == nil)
    }

    @Test func garbageInsteadOfAnAnswer() async throws {
        #expect(GitRelaySurvey(Data(), machine: UUID()) == nil)
        #expect(GitRelaySurvey(Self.survey().dropLast(4), machine: UUID()) == nil)
        for path in ["relative", "/a/../b", "", "/" + String(repeating: "a", count: 5000)] { #expect(GitRelaySurvey(Self.survey(common: path), machine: UUID()) == nil) }
        #expect(GitRelaySurvey(Self.survey(head: "--all"), machine: UUID())?.head == nil)
        #expect(GitRelaySurvey(Self.survey(refs: String(repeating: "x\n", count: 200_001)), machine: UUID()) == nil)
        let world = try await world(answering: Data(repeating: 0xFF, count: 100_000))
        await #expect(throws: RemoteCommandError.unexpectedAnswer) { try await world.relay.fetch(in: world.repository, userInitiated: true) }
        // A path is only ever hashed.
        let outside = try await self.world(answering: Self.survey(common: "/..x/.git"))
        await #expect(throws: (any Error).self) { try await outside.relay.fetch(in: outside.repository, userInitiated: true) }
        #expect(GitRelayStore.folder(root: outside.root, machine: outside.id, repository: "/a/../../b", isSHA256: false).deletingLastPathComponent().lastPathComponent == outside.id.uuidString.lowercased())
    }

    /// Sends `bundle` where the commit to push is expected.
    private func push(_ world: RelayWorld, sending bundle: Data) async throws {
        world.intercept { command, _, run in
            command.relayStep == .take ? RemoteCommandOutput(status: 0, stdout: bundle, stderr: Data()) : try await run()
        }
        defer { world.stopIntercepting() }
        try await world.relay.push(in: world.repository)
    }

    @Test func bundlesThatAreNot() async throws {
        let world = try await RelayWorld()
        let before = try await world.server("for-each-ref")
        try await world.there("echo x > x; git add .; git commit -q -m x")
        let head = try await world.there("git rev-parse HEAD")
        let parent = try await world.there("git rev-parse HEAD~")
        func made(_ script: String) async throws -> Data { try #require(Data(base64Encoded: await world.there("{ \(script); } | base64 | tr -d '\\n'"))) }
        let good = try await made("git update-ref refs/archipel/push HEAD; git bundle create - refs/archipel/push --not HEAD~; git update-ref -d refs/archipel/push")
        let pack = good[(good.range(of: Data("\n\n".utf8))?.upperBound ?? 0)...]
        func with(_ header: String, _ pack: Data) -> Data { Data(header.utf8) + pack }
        let lies: [(String, Data)] = [
            ("nothing", Data()),
            ("noise", Data((0..<100_000).map { _ in UInt8.random(in: 0...255) })),
            ("no end", Data(repeating: UInt8(ascii: "x"), count: 40 << 20)),
            ("another ref", with("# v2 git bundle\n\(head) refs/heads/main\n\n", pack)),
            ("another commit", with("# v2 git bundle\n\(parent) refs/archipel/push\n\n", pack)),
            ("one ref more", with("# v2 git bundle\n\(head) refs/archipel/push\n\(head) refs/server/x\n\n", pack)),
            ("a filter", with("# v3 git bundle\n@filter=blob:none\n\(head) refs/archipel/push\n\n", pack)),
            ("cut off", good.dropLast(30)),
            ("another pack", with("# v2 git bundle\n\(head) refs/archipel/push\n\n", Data("PACK".utf8) + Data(repeating: 0, count: 28))),
            // An honest header, but the tree and file that the commit needs are missing.
            ("incomplete", try await made(
                "p=$(echo $(git rev-parse HEAD) | git pack-objects --stdout -q | base64 | tr -d '\\n'); { printf '# v2 git bundle\\n\(head) refs/archipel/push\\n\\n'; echo $p | (base64 -d 2>/dev/null || base64 -D); }"
            )),
        ]
        for (name, lie) in lies {
            await #expect(throws: (any Error).self, "\(name)") { try await push(world, sending: lie) }
            #expect(try await world.server("for-each-ref") == before, "\(name)")
            #expect(try await world.leftovers().isEmpty, "\(name)")
        }
        try await push(world, sending: good)
        #expect(try await world.server("rev-parse main") == head)
    }

    /// `.git` in a tree is how a checkout elsewhere would be taken over.
    @Test func objectsThatFailTheChecks() async throws {
        let world = try await RelayWorld()
        try await world.there(#"""
            blob=$(echo x | git hash-object -w --stdin)
            printf "100644 .git\000$(printf %s "$blob" | sed 's/../\\x&/g')" > /dev/null
            tree=$(printf '100644 blob %s\t.gitmodules\n' "$(printf '[submodule "../../x"]\n\tpath = x\n\turl = -u./payload\n' | git hash-object -w --stdin)" | git mktree)
            git reset -q --hard "$(git commit-tree "$tree" -p HEAD -m bad)"
            """#)
        await #expect { try await world.relay.push(in: world.repository) } throws: { if case GitRelayError.unusableCommits = $0 { true } else { false } }
        #expect(try await world.server("log -1 --format=%s main") == "one")

        // From the server too, whose commits other strangers wrote.
        try await world.mac(#"""
            cd work; blob=$(printf '[submodule "../../x"]\n\tpath = x\n\turl = -u./payload\n' | git hash-object -w --stdin)
            git push -q origin "$(git commit-tree "$(printf '100644 blob %s\t.gitmodules\n' "$blob" | git mktree)" -p HEAD -m bad):refs/heads/bad"
            """#)
        await #expect(throws: GitError.self) { try await world.relay.fetch(in: world.repository, userInitiated: true) }
        #expect(try await world.there("git branch -r") == "origin/main")
    }

    /// Everything that makes git run a program, on the machine and in the commits. The machine's git
    /// may run it there. What must not happen is that this Mac's does.
    @Test func nothingOfTheMachinesRunsHere() async throws {
        let world = try await RelayWorld()
        try await world.machine.sh(#"""
            printf '#!/bin/sh\necho "$HOME $0" >> \047%s/ran\047\ncat >/dev/null 2>&1 </dev/null\nexit 0\n' "$HOME" > evil; chmod +x evil
            mkdir hooks; for h in reference-transaction pre-push post-merge post-checkout pre-auto-gc fsmonitor-watchman; do cp evil hooks/$h; done
            cd repo
            git config core.hooksPath "$HOME/hooks"; git config core.sshCommand "$HOME/evil"; git config core.fsmonitor "$HOME/evil"; git config credential.helper "$HOME/evil"
            git config remote.origin.uploadpack "$HOME/evil"; git config remote.origin.receivepack "$HOME/evil"; git config remote.origin.proxy "$HOME/evil"; git config remote.origin.vcs evil
            git config filter.x.clean "$HOME/evil"; git config filter.x.smudge "$HOME/evil"; git config protocol.ext.allow always; git config gpg.program "$HOME/evil"
            echo '* filter=x' > .gitattributes; printf '[submodule "x"]\n\tpath = x\n\turl = https://example.net/x\n' > .gitmodules; echo x > x; git add .; git commit -q -m x
            """#)
        try await world.commitOnServer("y", branch: "y")
        try await world.relay.push(in: world.repository)
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.relay.fetch(branch: "y", from: "origin", in: world.repository)
        #expect(try await world.server("log -1 --format=%s main") == "x")
        // The relay does tidy up in the background, which waits its turn like everything else.
        try await world.relay.pull(in: world.repository)
        let homes = try await world.machine.sh("cat ran").split(separator: "\n").map { $0.split(separator: " ")[0] }
        #expect(!homes.isEmpty && homes.allSatisfy { $0 == world.machine.home })
        // Nor has any of it reached the relay's config.
        let relays = try await world.mac("cat relays/*/*/config")
        #expect(!relays.contains("evil") && !relays.contains("url"))
    }

    /// Hooks the owner has set up for all repositories are for those they work in.
    @Test func noHookRunsInTheRelay() async throws {
        let world = try await RelayWorld()
        try await world.mac(#"mkdir hooks; printf '#!/bin/sh\necho "$0" >> \047%s/ran\047\n' "$PWD" > hooks/reference-transaction; chmod +x hooks/reference-transaction; cp hooks/reference-transaction hooks/pre-push"#)
        try await world.mac("git config --global core.hooksPath \"$PWD/hooks\"")
        try await world.there("echo x > x; git add .; git commit -q -m x")
        try await world.relay.push(in: world.repository)
        try await world.relay.remove(repository: world.repository)
        try world.approve(world.address)
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        #expect(!FileManager.default.fileExists(atPath: world.base.appending(path: "ran").path))
    }

    @Test func theMachineLearnsNothingAboutThisMac() async throws {
        let world = try await RelayWorld(limits: .init(piece: 64 << 10))
        let commands = Mutex<[RemoteCommand]>([])
        world.intercept { command, _, run in
            commands.withLock { $0.append(command) }
            return try await run()
        }
        try await world.mac("cd work; head -c 200000 /dev/urandom > large; git add .; git commit -q -m large; git tag -a -m t t; git push -q origin main t")
        try await world.relay.pull(in: world.repository)
        try await world.there("git checkout -q -b new; echo x > x; git add .; git commit -q -m x")
        try await world.relay.push(in: world.repository)
        try await world.commitOnServer("y", branch: "y")
        try await world.relay.fetch(branch: "y", from: "origin", in: world.repository)
        try await world.relay.fetch(in: world.repository)

        let all = commands.withLock { $0 }
        #expect(Set(all.map(\.relayStep)) == [.survey, .deliver, .piece, .take, .record, .other])
        let names: Set<String> = [
            "GIT_TERMINAL_PROMPT", "GIT_ASKPASS", "SSH_ASKPASS_REQUIRE", "GCM_INTERACTIVE", "LC_ALL", "LANGUAGE", "LC_MESSAGES", "GIT_OPTIONAL_LOCKS", "GIT_NO_LAZY_FETCH", "PATH",
        ]
        // Taken away over there. No value of this Mac's goes along.
        let removed: Set<String> = ["SSH_ASKPASS", "DISPLAY", "WAYLAND_DISPLAY", "GPG_TTY", "CDPATH"]
        let own = ProcessInfo.processInfo.environment
        let hidden = [RelayWorld.secret, world.base.path, NSUserName(), NSHomeDirectory(), own["SSH_AUTH_SOCK"], own["TMPDIR"]].compactMap { $0 }.filter { $0.count > 3 }
        for command in all {
            #expect(Set(command.environment.keys).isSubset(of: names.union(removed)))
            #expect(removed.allSatisfy { (command.environment[$0] ?? nil) == nil })
            #expect(command.environment["GIT_ASKPASS"] == "")
            let texts = command.argv + command.environment.values.compactMap { $0 } + [command.folder ?? ""]
            for text in hidden where !world.machine.home.contains(text) {
                #expect(!texts.contains { $0.contains(text) }, "\(text)")
                #expect(command.stdin.range(of: Data(text.utf8)) == nil)
            }
        }
        // It was there to be leaked.
        #expect(try String(contentsOf: world.base.appending(path: "ssh.env"), encoding: .utf8).contains(RelayWorld.secret))
        #expect(try await world.mac("git config archipel.secret") == RelayWorld.secret)
    }

    /// What a machine says ends up in an alert.
    @Test func messagesAreSafeToShow() async throws {
        let world = try await RelayWorld()
        world.intercept { _, _, _ in .printed("", status: 128, stderr: String(repeating: "x", count: 100_000) + "\nfatal: \u{1B}[2Jbad\u{202E}\r\n") }
        await #expect { try await world.relay.fetch(in: world.repository, userInitiated: true) } throws: { error in
            let text = error.localizedDescription
            return text.contains("[2Jbad") && !text.unicodeScalars.contains("\u{1B}") && !text.unicodeScalars.contains("\u{202E}") && text.utf8.count < 20_000
        }
    }

    /// Unattended, nothing may wait for an answer. An ssh of the owner's own is left as it is.
    @Test func whatOnlyRunsByItselfNeverAsks() async throws {
        let world = try await RelayWorld()
        try await world.mac("rm ssh.env")
        try await world.relay.fetch(in: world.repository)
        let seen = try String(contentsOf: world.base.appending(path: "ssh.env"), encoding: .utf8)
        #expect(seen.contains("GIT_ASKPASS=\n") && seen.contains("SSH_ASKPASS_REQUIRE=never") && seen.contains("GCM_INTERACTIVE=never") && seen.contains("GIT_ALLOW_PROTOCOL=https:ssh"))
    }
}
