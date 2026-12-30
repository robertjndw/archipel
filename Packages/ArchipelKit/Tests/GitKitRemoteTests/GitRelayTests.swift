import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// Fetch, pull and push through this Mac, with a real git on both sides and on the server.
@Suite(.aFewAtATime) struct GitRelayTests {
    @Test func bringsOverWhatTheServerHasAndNothingElse() async throws {
        let world = try await RelayWorld()
        #expect(try await world.there("git for-each-ref --format='%(refname)' refs/remotes") == "refs/remotes/origin/main")
        try await world.commitOnServer("two")
        try await world.commitOnServer("x", branch: "feature/x")
        try await world.mac("cd work; git tag light; git tag -a -m 'a note' noted; git push -q origin light noted")
        try await world.there("git update-ref refs/remotes/origin/gone HEAD; git update-ref refs/remotes/other/kept HEAD")

        try await world.relay.fetch(in: world.repository, userInitiated: true)
        let refs = try await world.there("git for-each-ref --format='%(refname)' refs/remotes refs/tags").split(separator: "\n")
        #expect(refs == ["refs/remotes/origin/feature/x", "refs/remotes/origin/main", "refs/remotes/other/kept", "refs/tags/light", "refs/tags/noted"])
        #expect(try await world.there("git rev-parse origin/main origin/feature/x") == world.server("rev-parse main feature/x"))
        #expect(try await world.there("git tag -l --format='%(contents)' noted") == "a note")
        #expect(try await world.counts() == ["0", "1"])

        // `a` has to go before `a/b` can come.
        try await world.commitOnServer("a", branch: "a")
        try await world.relay.fetch(in: world.repository)
        try await world.mac("cd work; git push -q origin :a; git branch -m a a/b; git push -q origin a/b; git push -q origin :feature/x")
        try await world.relay.fetch(in: world.repository)
        #expect(try await world.there("git for-each-ref --format='%(refname:lstrip=2)' refs/remotes/origin") == "origin/a/b\norigin/main")

        // The user deleted one and moved the other.
        try await world.there("git tag -d light; git tag -f noted HEAD")
        try await world.commitOnServer("three")
        try await world.relay.fetch(in: world.repository)
        #expect(try await world.there("git tag; git rev-parse noted^{commit} HEAD | uniq | wc -l").split(whereSeparator: \.isWhitespace) == ["noted", "1"])
        #expect(try await world.leftovers().isEmpty)
        #expect(try await world.there("git fsck --no-dangling 2>&1").isEmpty)
    }

    /// Runs every few minutes for every project.
    @Test func aFetchWithNothingNewIsOneCommandAndOneConnection() async throws {
        let world = try await RelayWorld()
        let steps = Mutex<[RemoteCommand.RelayStep]>([])
        world.intercept { command, _, run in
            steps.withLock { $0.append(command.relayStep) }
            return try await run()
        }
        let connections = world.connections
        try await world.relay.fetch(in: world.repository)
        // The script for ssh is the owner's choice of ssh and has no options of ours. See `sshEnvironment`.
        #expect(steps.withLock { $0 } == [.survey] && world.connections == connections + 1)
        try await world.commitOnServer("two")
        try await world.relay.fetch(in: world.repository)
        #expect(steps.withLock { $0 } == [.survey, .survey, .deliver] && world.connections == connections + 2)
    }

    @Test func aFetchNobodyAskedForLeavesTheFirstOneToTheUser() async throws {
        let world = try await RelayWorld(setsUp: false)
        try await world.commitOnServer("one")
        try await world.machine.sh("cd repo; git init -q; git symbolic-ref HEAD refs/heads/main; git remote add origin \(world.address)")
        await #expect(throws: GitRelayError.addressNotApproved(try world.approval(world.address))) { try await world.relay.fetch(in: world.repository) }
        try world.approve(world.address)
        await #expect(throws: GitRelayError.neverFetched) { try await world.relay.fetch(in: world.repository) }
        #expect(world.connections == 0)
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.relay.fetch(in: world.repository)
        #expect(world.connections == 2)
    }

    @Test func pullsByFastForwardOnly() async throws {
        let world = try await RelayWorld()
        try await world.relay.pull(in: world.repository)
        try await world.commitOnServer("two")
        try await world.relay.pull(in: world.repository)
        #expect(try await world.there("cat two; git status --porcelain") == "two")
        #expect(try await world.counts() == ["0", "0"])

        try await world.commitOnServer("three")
        try await world.there("echo mine > mine; git add .; git commit -q -m mine")
        await #expect { try await world.relay.pull(in: world.repository) } throws: { $0.localizedDescription.contains("diverged (1 ahead, 1 behind)") }
        #expect(try await world.there("git log -1 --format=%s") == "mine")

        // Fetched, but the working tree is in the way.
        try await world.there("git reset -q --hard HEAD~; echo other > three")
        await #expect { try await world.relay.pull(in: world.repository) } throws: { $0.localizedDescription.contains("three") }
        try await world.there("rm three; git checkout -q --detach")
        await #expect { try await world.relay.pull(in: world.repository) } throws: { $0.localizedDescription.contains("detached") }
        try await world.there("git checkout -q -b own")
        await #expect { try await world.relay.pull(in: world.repository) } throws: { $0.localizedDescription.contains("no upstream") }

        try await world.commitOnServer("f", branch: "feature")
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.there("git checkout -q --track origin/feature")
        try await world.mac("cd work; git push -q origin :feature")
        await #expect { try await world.relay.pull(in: world.repository) } throws: { $0.localizedDescription.contains("origin/feature no longer exists") }
    }

    @Test func publishesThenPushesAgain() async throws {
        let world = try await RelayWorld()
        try await world.there("git checkout -q -b feat/new; echo x > x; git add .; git commit -q -m x")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("rev-parse feat/new") == world.there("git rev-parse HEAD"))
        #expect(try await world.there("git rev-parse --abbrev-ref @{upstream}") == "origin/feat/new")
        #expect(try await world.counts() == ["0", "0"])

        try await world.there("echo y > x; git commit -q -a -m y")
        #expect(try await world.counts() == ["1", "0"])
        try await world.relay.push(in: world.repository)
        #expect(try await world.counts() == ["0", "0"])
        #expect(try await world.server("log -1 --format=%s feat/new") == "y")
        // Nothing left to do is no error.
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("for-each-ref --format='%(refname)'") == "refs/heads/feat/new\nrefs/heads/main")
        #expect(try await world.leftovers().isEmpty)

        try await world.there("git checkout -q --detach")
        await #expect { try await world.relay.push(in: world.repository) } throws: { $0.localizedDescription.contains("detached") }
        try await world.there("git checkout -q --orphan empty")
        await #expect { try await world.relay.push(in: world.repository) } throws: { $0.localizedDescription.contains("no commits") }
    }

    @Test func neverForces() async throws {
        let world = try await RelayWorld()
        try await world.commitOnServer("theirs")
        let before = try await world.server("rev-parse main")
        try await world.there("echo mine > mine; git add .; git commit -q -m mine")
        await #expect { try await world.relay.push(in: world.repository) } throws: { $0.localizedDescription.contains("[rejected]") }
        #expect(try await world.server("rev-parse main") == before)

        // Also not with everything of theirs known, nor when the machine's config asks for it.
        try await world.there("git config remote.origin.push +refs/heads/*:refs/heads/*")
        try await world.relay.fetch(in: world.repository)
        await #expect(throws: GitError.self) { try await world.relay.push(in: world.repository) }
        try await world.there("git config --unset remote.origin.push")
        await #expect { try await world.relay.push(in: world.repository) } throws: { $0.localizedDescription.contains("non-fast-forward") }
        #expect(try await world.server("rev-parse main") == before)

        // What a server says when it refuses is for the user.
        try await world.there("git rebase -q origin/main")
        try await world.mac(#"printf '#!/bin/sh\necho "no pushes on fridays" >&2\nexit 1\n' > server/o/r.git/hooks/pre-receive; chmod +x server/o/r.git/hooks/pre-receive"#)
        await #expect { try await world.relay.push(in: world.repository) } throws: { $0.localizedDescription.contains("remote: no pushes on fridays") }
    }

    @Test func pushesWhereGitWould() async throws {
        let world = try await RelayWorld()
        try await world.there("git checkout -q -b task --track origin/main; echo x > x; git add .; git commit -q -m x")
        // Tracking main is where it started and not where it goes.
        #expect(try await GitClient().status(in: world.repository).upstreamIsBase)
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("for-each-ref --format='%(refname) %(subject)'") == "refs/heads/main one\nrefs/heads/task x")
        #expect(try await world.there("git rev-parse --abbrev-ref @{upstream}") == "origin/task")
        #expect(try await !GitClient().status(in: world.repository).upstreamIsBase)
        try await world.mac("git -C server/o/r.git branch -q -D task")

        try await world.there("git branch -q -u origin/main; git config push.default nothing")
        await #expect(throws: GitError.self) { try await world.relay.push(in: world.repository) }
        try await world.there("git config push.default upstream")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("for-each-ref --format='%(refname) %(subject)'") == "refs/heads/main x")

        // A fork to push to, which is another address.
        try await world.mac("git clone -q --bare server/o/r.git server/o/fork.git")
        try await world.there("git config push.default simple; git remote add fork git@github.com:o/fork.git; git config remote.pushDefault fork; echo y > x; git commit -q -a -m y")
        await #expect(throws: GitRelayError.addressNotApproved(try world.approval("git@github.com:o/fork.git", of: "fork"))) { try await world.relay.push(in: world.repository) }
        try world.approve("git@github.com:o/fork.git", of: "fork")
        try await world.relay.push(in: world.repository)
        #expect(try await world.mac("git -C server/o/fork.git log -1 --format=%s task") == "y")
        #expect(try await world.server("for-each-ref --format='%(refname) %(subject)'") == "refs/heads/main x")
        #expect(try await world.there("git rev-parse fork/task") == world.there("git rev-parse HEAD"))
    }

    @Test func thePrePushHookRunsOnTheMachineOnly() async throws {
        let world = try await RelayWorld()
        try await world.there(#"""
            printf '#!/bin/sh\necho "$HOME $1 $2" > "$HOME/hook"; cat >> "$HOME/hook"; pwd >> "$HOME/hook"; echo noise; if [ -e "$HOME/stop" ]; then echo "tests failed" >&2; exit 1; fi\n' > .git/hooks/pre-push
            chmod +x .git/hooks/pre-push; echo x > x; git add .; git commit -q -m x; touch "$HOME/stop"
            """#)
        await #expect { try await world.relay.push(in: world.repository) } throws: { $0.localizedDescription.contains("tests failed") }
        #expect(try await world.server("log -1 --format=%s main") == "one")
        try await world.machine.sh("rm stop")
        let commits = try await world.there("git rev-parse HEAD HEAD~").split(separator: "\n")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("log -1 --format=%s main") == "x")
        let home = world.machine.home
        #expect(try await world.machine.sh("cat hook") == "\(home) origin \(world.address)\nrefs/heads/main \(commits[0]) refs/heads/main \(commits[1])\n\(home)/repo\n")
    }

    @Test func fetchesOneBranchForAWorktree() async throws {
        let world = try await RelayWorld()
        try await world.commitOnServer("two")
        try await world.commitOnServer("x", branch: "x")
        try await world.relay.fetch(branch: "main", from: "origin", in: world.repository, timeout: .seconds(600))
        #expect(try await world.there("git for-each-ref --format='%(refname) %(subject)' refs/remotes") == "refs/remotes/origin/main two")
        await #expect(throws: GitError.self) { try await world.relay.fetch(branch: "nope", from: "origin", in: world.repository, timeout: .seconds(600)) }
        for name in ["-x", "x:refs/heads/y", "+x", "*"] {
            await #expect(throws: (any Error).self) { try await world.relay.fetch(branch: name, from: "origin", in: world.repository) }
        }

        try Data().write(to: world.base.appending(path: "hang"))
        await #expect { try await world.relay.fetch(branch: "main", from: "origin", in: world.repository, timeout: .seconds(1)) } throws: { $0.localizedDescription.contains("took too long") }
        try FileManager.default.removeItem(at: world.base.appending(path: "hang"))
        // The one that was given up holds nothing up.
        try await world.relay.fetch(branch: "main", from: "origin", in: world.repository, timeout: .seconds(600))
    }

    @Test func cancellingStopsTheNetwork() async throws {
        let world = try await RelayWorld()
        try Data().write(to: world.base.appending(path: "hang"))
        let task = Task { try await world.relay.fetch(in: world.repository, userInitiated: true) }
        try await waitForRelay { FileManager.default.fileExists(atPath: world.base.appending(path: "hanging").path) }
        let waiting = Task { try await world.relay.push(in: world.repository) }
        waiting.cancel()
        await #expect(throws: (any Error).self) { try await waiting.value }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try FileManager.default.removeItem(at: world.base.appending(path: "hang"))
        try await world.relay.fetch(in: world.repository, userInitiated: true)
    }

    @Test func oneOperationAtATimeForAProject() async throws {
        let world = try await RelayWorld()
        try await world.there("git worktree add -q ../tree -b tree; cd ../tree; echo t > t; git add .; git commit -q -m t; cd ../repo; echo x > x; git add .; git commit -q -m x")
        try await world.commitOnServer("y", branch: "y")
        let tree = RemotePath(machine: world.id, absolutePath: world.machine.home + "/tree")!.url(isDirectory: true)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await world.relay.push(in: world.repository) }
            group.addTask { try await world.relay.push(in: tree) }
            for _ in 0..<3 { group.addTask { try await world.relay.fetch(in: world.repository) } }
            try await group.waitForAll()
        }
        #expect(!FileManager.default.fileExists(atPath: world.base.appending(path: "overlaps").path))
        #expect(try await world.server("for-each-ref --format='%(refname:short) %(subject)'") == "main x\ntree t\ny y")
        #expect(try FileManager.default.contentsOfDirectory(atPath: GitRelayStore.folder(root: world.root, machine: world.id).path).count == 1)
    }

    @Test func whoeverHadToWaitLooksAgain() async throws {
        let world = try await RelayWorld()
        let surveys = Mutex(0)
        world.intercept { command, _, run in
            if command.relayStep == .survey { surveys.withLock { $0 += 1 } }
            return try await run()
        }
        try Data().write(to: world.base.appending(path: "hang"))
        let first = Task { try await world.relay.fetch(in: world.repository) }
        try await waitForRelay { FileManager.default.fileExists(atPath: world.base.appending(path: "hanging").path) }
        try FileManager.default.removeItem(at: world.base.appending(path: "hang"))
        let second = Task { try await world.relay.fetch(in: world.repository) }
        try await waitForRelay { surveys.withLock { $0 } == 2 }
        try await waitForRelay { world.relay.isBusy(world.repository, waiting: 1) }
        first.cancel()
        try await second.value
        #expect(surveys.withLock { $0 } == 3)
        _ = await first.result
    }

    /// The other operation can also end just before the line is reached.
    @Test func whatIsOldByThenIsAskedAgain() async throws {
        let world = try await RelayWorld()
        try await world.commitOnServer("two")
        let surveys = Mutex(0)
        world.intercept { [relay = world.relay, repository = world.repository] command, _, run in
            let output = try await run()
            guard command.relayStep == .survey else { return output }
            let count = surveys.withLock { count in
                count += 1
                return count
            }
            if count == 1 { try await relay.fetch(in: repository) }
            return output
        }
        try await world.relay.pull(in: world.repository)
        #expect(surveys.withLock { $0 } == 3)
        #expect(try await world.counts() == ["0", "0"])
        #expect(try await world.there("cat two") == "two")
    }

    /// Cut off at each command in turn.
    @Test func aLostConnectionLeavesNothingHalfDone() async throws {
        let world = try await RelayWorld(limits: .init(piece: 100))
        try await world.there("echo x > x; git add .; git commit -q -m x")
        try await world.commitOnServer("other", branch: "other")
        let failures = Mutex(0)
        for operation in ["fetch", "push"] {
            for cut in 1...40 {
                let refs = try await world.there("git for-each-ref")
                let isCut = Mutex(false)
                // Before the command got there, or after it ran but before the answer came back.
                world.intercept { _, index, run in
                    guard index >= cut else { return try await run() }
                    isCut.withLock { $0 = true }
                    if cut.isMultiple(of: 2), index == cut { _ = try await run() }
                    throw RemoteCommandError.notConnected
                }
                do {
                    if operation == "fetch" { try await world.relay.fetch(in: world.repository) } else { try await world.relay.push(in: world.repository) }
                } catch {
                    failures.withLock { $0 += 1 }
                    if !cut.isMultiple(of: 2) { #expect(try await world.there("git for-each-ref") == refs) }
                }
                world.stopIntercepting()
                #expect(try await world.there("git fsck --no-dangling --connectivity-only 2>&1").isEmpty)
                if !isCut.withLock({ $0 }) { break }
            }
            if operation == "fetch" { try await world.relay.fetch(in: world.repository) } else { try await world.relay.push(in: world.repository) }
        }
        #expect(failures.withLock { $0 } >= 6)
        #expect(try await world.counts() == ["0", "0"])
        #expect(try await world.there("git rev-parse HEAD origin/other") == world.server("rev-parse main other"))
    }

    @Test func sendsWhatIsLargeInPieces() async throws {
        let world = try await RelayWorld(limits: .init(piece: 64 << 10))
        try await world.mac("cd work; head -c 300000 /dev/urandom > large; git add .; git commit -q -m large; git push -q origin main")
        let progress = Mutex<[GitRelayProgress]>([])
        try await world.relay.pull(in: world.repository) { step in progress.withLock { $0.append(step) } }
        #expect(try await world.there("git hash-object large") == world.mac("git -C work hash-object large"))
        let seen = progress.withLock { $0 }
        #expect(seen.first == .fromServer(nil) && seen.contains(.fromServer(1)) && seen.last == .toMachine(1))
        #expect(seen.count { if case .toMachine = $0 { true } else { false } } > 4)
        #expect(try await world.leftovers().isEmpty)

        try await world.there("head -c 300000 /dev/urandom > large; git commit -q -a -m larger")
        progress.withLock { $0 = [] }
        try await world.relay.push(in: world.repository) { step in progress.withLock { $0.append(step) } }
        let bytes = progress.withLock { $0 }.compactMap { if case let .fromMachine(bytes) = $0 { bytes } else { nil } }
        #expect(bytes.last ?? 0 > 300_000 && progress.withLock { $0.last } == .toServer(1))
    }

    @Test func takesNoMoreThanTheLimit() async throws {
        let world = try await RelayWorld(limits: .init(incoming: 100_000))
        try await world.there("head -c 300000 /dev/urandom > large; git add .; git commit -q -m large")
        await #expect(throws: GitRelayError.tooLarge(limit: 100_000)) { try await world.relay.push(in: world.repository) }
        #expect(try await world.server("log -1 --format=%s main") == "one")
        #expect(try await world.leftovers().isEmpty)
    }

    @Test func aRelayThatGrewTooLargeIsMadeAnew() async throws {
        let world = try await RelayWorld(tidies: false)
        let small = GitRelay(root: world.root, approvals: world.relay.approvals, limits: .init(relay: 1), environment: world.environment)
        await #expect(throws: GitRelayError.tooLarge(limit: 1)) { try await small.fetch(in: world.repository) }
        try await world.commitOnServer("two")
        try await small.fetch(in: world.repository, userInitiated: true)
        #expect(try await world.counts() == ["0", "1"])
    }

    @Test func smallPacksArePutTogetherAndLargeOnesLeftAlone() async throws {
        let world = try await RelayWorld(tidies: false)
        try await world.mac("cd work; for i in $(seq 200); do echo $i > f$i; done; git add .; git commit -q -m many; git push -q origin main")
        // Its own tidying would be in the way.
        let relay = GitRelay(root: world.root, approvals: world.relay.approvals, limits: .init(), environment: world.environment) { _ in }
        try await relay.fetch(in: world.repository)
        let store = GitRelayStore(root: world.root, machine: world.id, repository: world.machine.home + "/repo", isSHA256: false, environment: world.environment)
        func packs() throws -> [String: Int] {
            let folder = store.folder.appending(path: "objects/pack")
            return Dictionary(uniqueKeysWithValues: try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
                .filter { $0.pathExtension == "pack" }.map { ($0.lastPathComponent, try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) })
        }
        let large = try #require(try packs().max { $0.value < $1.value }).key
        for i in 0..<6 {
            try await world.commitOnServer("small \(i)")
            try await relay.fetch(in: world.repository)
        }
        #expect(try packs().count >= 7)
        try await store.tidy()
        #expect(try packs().count <= 4 && packs()[large] != nil)
        #expect(try await store.hasAll(of: world.server("rev-parse main")))

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -31 * 24 * 3600)], ofItemAtPath: store.folder.appending(path: "archipel-packed").path)
        try await store.tidy()
        #expect(try packs().count == 1 && packs()[large] == nil)
    }

    @Test func nobodyWaitsForTheTidying() async throws {
        let world = try await RelayWorld(tidies: false)
        let started = Mutex(0), stopped = Mutex(0)
        let relay = GitRelay(root: world.root, approvals: world.relay.approvals, limits: .init(), environment: world.environment) { _ in
            started.withLock { $0 += 1 }
            do { try await Task.sleep(for: .seconds(600)) } catch { stopped.withLock { $0 += 1 } }
        }
        try await world.commitOnServer("two")
        try await relay.fetch(in: world.repository)
        try await waitForRelay { started.withLock { $0 } == 1 }
        try await relay.pull(in: world.repository)
        #expect(stopped.withLock { $0 } == 1)
        #expect(try await world.counts() == ["0", "0"])
        try await relay.remove(repository: world.repository)
    }

    // MARK: Kinds of repositories

    @Test func branchesThatDifferInCaseOrAccentOnly() async throws {
        // A Mac's disk can't hold these as files, so not even the server here can.
        let world = try await RelayWorld(setsUp: false)
        try await world.mac("rm -rf server/o/r.git; git init -q --bare --ref-format=reftable server/o/r.git")
        try await world.commitOnServer("one")
        try await world.mac("git -C server/o/r.git branch Fix main; git -C server/o/r.git branch fix main; git -C server/o/r.git branch FIX/two main 2>/dev/null || true")
        try await world.machine.sh("cd repo; git init -q; git symbolic-ref HEAD refs/heads/main; git remote add origin \(world.address)")
        try world.approve(world.address)
        guard PretendMachine.container != nil else {
            // The machine is this Mac, where git can't make both.
            _ = try? await world.relay.fetch(in: world.repository, userInitiated: true)
            let folder = GitRelayStore.folder(root: world.root, machine: world.id, repository: world.machine.home + "/repo", isSHA256: false)
            let store = GitRelayStore(root: world.root, machine: world.id, repository: world.machine.home + "/repo", isSHA256: false, environment: world.environment)
            #expect(store.folder == folder)
            let names = try await store.branches(at: GitRelayStore.serverBranches(GitRelayAddress(world.address))).keys.map(\.text)
            #expect(Set(names).isSuperset(of: ["Fix", "fix", "main"]))
            return
        }
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        #expect(try await world.there("git branch -r").contains("origin/Fix"))
        #expect(try await world.there("git branch -r").contains("origin/fix"))
    }

    @Test func anEmptyServerTakesTheFirstBranch() async throws {
        let world = try await RelayWorld(setsUp: false)
        try await world.machine.sh("cd repo; git init -q; git symbolic-ref HEAD refs/heads/main; git remote add origin \(world.address); echo x > x; git add .; git commit -q -m x")
        try world.approve(world.address)
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("log --format=%s main") == "x")
        #expect(try await world.counts() == ["0", "0"])
    }

    @Test func aRelayMadeAnewGetsTheHistoryFromTheServer() async throws {
        let world = try await RelayWorld()
        try await world.mac("cd work; head -c 200000 /dev/urandom > large; git add .; git commit -q -m large; git push -q origin main")
        try await world.relay.pull(in: world.repository)
        try await world.there("echo x > x; git add .; git commit -q -m x")
        try await world.relay.remove(repository: world.repository)
        #expect(world.relay.approvals.isEmpty)
        try world.approve(world.address)
        let sent = Mutex(0)
        try await world.relay.push(in: world.repository) { if case let .fromMachine(bytes) = $0 { sent.withLock { $0 = bytes } } }
        #expect(try await world.server("log -1 --format=%s main") == "x")
        #expect(sent.withLock { $0 } < 5000)
    }

    /// Made with git itself, from a copy of the server on the machine.
    private func clone(_ world: RelayWorld, _ options: String) async throws {
        let copy = try await world.mac("git -C server/o/r.git config uploadpack.allowFilter true; tar --no-xattrs --no-mac-metadata -C server/o -cf - r.git | base64").filter { !$0.isWhitespace }
        try await world.machine.sh("mkdir copy")
        // Linux takes no argument over 128 KB.
        for start in stride(from: 0, to: copy.count, by: 76 * 1000) {
            let lines = copy.dropFirst(start).prefix(76 * 1000)
            try await world.machine.sh("echo '\(lines)' | fold -w 76 >> copy/data")
        }
        try await world.machine.sh("""
            cd copy; (base64 -d < data || base64 -D < data) 2>/dev/null | tar -xof -; git -C r.git config uploadpack.allowFilter true; cd ..
            rm -rf repo; git clone -q \(options) "file://$PWD/copy/r.git" repo; cd repo; git remote set-url origin \(world.address); rm -rf ../copy
            """)
    }

    @Test func aShallowClone() async throws {
        let world = try await RelayWorld(setsUp: false)
        for name in ["one", "two", "three"] { try await world.commitOnServer(name) }
        // Starts before what the machine's history does.
        try await world.mac("cd work; git checkout -q -b old main~2; echo old > old; git add .; git commit -q -m old; git push -q origin old; git checkout -q main")
        try await clone(world, "--depth 1 --no-single-branch")
        try world.approve(world.address)
        #expect(try await world.there("git rev-list --count HEAD") == "1")
        try await world.commitOnServer("four")
        try await world.mac("cd work; git checkout -q -b older main~3; echo older > older; git add .; git commit -q -m older; git push -q origin older; git checkout -q main")
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.relay.pull(in: world.repository)
        #expect(try await world.there("cat four; git log --format=%s origin/older") == "four\nolder\none")
        try await world.there("echo x > x; git add .; git commit -q -m x")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("rev-list --count main") == "5")
        #expect(try await world.server("fsck 2>&1").contains("missing") == false)
    }

    @Test func aPartialClone() async throws {
        let world = try await RelayWorld(setsUp: false)
        try await world.mac("cd work; for i in $(seq 2000); do echo \"line $i\"; done > file; git checkout -q -b main; git add .; git commit -q -m one; for i in $(seq 1000); do echo \"line $i\"; done > file; git commit -q -a -m two; git push -q origin main")
        try await clone(world, "--filter=blob:none --no-checkout")
        try world.approve(world.address)
        // The new version is stored as a difference to one that is missing over there.
        try await world.mac("cd work; for i in $(seq 1001); do echo \"line $i\"; done > file; git commit -q -a -m three; git push -q origin main")
        try await world.relay.fetch(in: world.repository, userInitiated: true)
        try await world.there("git reset -q --hard origin/main; echo more >> file; git commit -q -a -m four")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("log --format=%s main") == "four\nthree\ntwo\none")
    }

    @Test func aCloneOfASingleBranch() async throws {
        let world = try await RelayWorld()
        try await world.there("git config remote.origin.fetch +refs/heads/main:refs/remotes/origin/main")
        try await world.commitOnServer("two")
        try await world.commitOnServer("x", branch: "x")
        try await world.relay.pull(in: world.repository)
        #expect(try await world.there("git branch -r; cat two") == "origin/main\ntwo")
        try await world.there("git checkout -q -b own; git commit -q --allow-empty -m own")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("log -1 --format=%s own") == "own")
        #expect(try await world.there("git branch -r") == "origin/main")
    }

    @Test func aSHA256Repository() async throws {
        // Ubuntu 20.04 has a git without it.
        let probe = try await PretendMachine()
        guard (try? await probe.sh("git init -q --object-format=sha256 x")) != nil else { return }
        let world = try await RelayWorld(format: "sha256")
        try await world.commitOnServer("two")
        try await world.relay.pull(in: world.repository)
        try await world.there("echo x > x; git add .; git commit -q -m x")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("log -1 --format='%s %H' main") == "x " + world.there("git rev-parse HEAD"))
        #expect(try await world.there("git rev-parse HEAD").count == 64)
    }

    @Test func removingAMachine() async throws {
        let world = try await RelayWorld()
        try await world.relay.remove(machine: world.id)
        #expect(world.relay.approvals.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.root.path).isEmpty)
        try await world.relay.remove(machine: UUID())
    }

    @Test func removingAMachineWaitsForTheTidying() async throws {
        let world = try await RelayWorld(tidies: false)
        let started = Mutex(false), stopped = Mutex(false)
        let relay = GitRelay(root: world.root, approvals: world.relay.approvals, limits: .init(), environment: world.environment) { store in
            started.withLock { $0 = true }
            try? await Task.sleep(for: .seconds(600))
            // Git still writes a little before it stops.
            try Data("x".utf8).write(to: store.folder.appending(path: "late"))
            stopped.withLock { $0 = true }
        }
        try await world.commitOnServer("two")
        try await relay.fetch(in: world.repository)
        try await waitForRelay { started.withLock { $0 } }
        try await relay.remove(machine: world.id)
        #expect(stopped.withLock { $0 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.root.path).isEmpty)
    }

    @Test func refusesAFolderOfThisMac() async throws {
        let relay = GitRelay(root: FileManager.default.temporaryDirectory.appending(path: "never-made"))
        let decoy = try RemoteDecoy()
        for folder in [decoy.local, URL(filePath: decoy.remote.path)] {
            await #expect(throws: RemoteFolderError()) { try await relay.fetch(in: folder) }
            await #expect(throws: RemoteFolderError()) { try await relay.push(in: folder) }
            await #expect(throws: RemoteFolderError()) { try await relay.pull(in: folder) }
            await #expect(throws: RemoteFolderError()) { try await relay.remove(repository: folder) }
        }
        await #expect(throws: RemoteCommandError.notConnected) { try await relay.fetch(in: decoy.remote) }
    }

    @Test func theLockLetsWaitersGiveUp() async throws {
        let lock = KeyedLock<Int>()
        try await lock.acquire(1)
        try await lock.acquire(2)
        let first = Task { try await lock.acquire(1) }
        try await waitForRelay { lock.waiting(for: 1) == 1 }
        let second = Task { try await lock.acquire(1) }
        try await waitForRelay { lock.waiting(for: 1) == 2 }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(lock.waiting(for: 1) == 1)
        lock.release(1)
        try await second.value
        #expect(lock.waiting(for: 1) == 0)
        lock.release(1)
        #expect(lock.waiting(for: 1) == nil)
    }
}
