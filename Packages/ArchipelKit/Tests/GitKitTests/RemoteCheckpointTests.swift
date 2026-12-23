import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import GitKit

/// `GitCheckpointTests` for a repository on another machine, against a real git there.
struct RemoteCheckpointTests {
    let machine: PretendMachine
    let git = GitClient()
    let repository: URL
    let runID = UUID()

    init() async throws {
        machine = try await PretendMachine()
        repository = try machine.url("repo")
        try await machine.sh(#"""
            printf '[init]\n\tdefaultBranch = main\n' > .gitconfig
            mkdir repo; cd repo
            git init -q
            git symbolic-ref HEAD refs/heads/main
            git config user.name There; git config user.email there@example.invalid
            echo one > tracked.txt; echo keep > kept.txt; echo ignored.log > .gitignore
            git add -A; git commit -q -m first
            """#)
        // Keeps the index's copy where this test alone sees it. Writes get the login shell's PATH.
        try await machine.sh(#"""
            mkdir bin scratch
            printf '#!/bin/sh\necho used >> "$HOME/used"\nPATH=/usr/bin:/bin exec mktemp -d "$HOME/scratch/XXXXXX"\n' > bin/mktemp
            chmod +x bin/mktemp
            echo 'PATH="$HOME/bin:$PATH"; export PATH' > .profile
            """#)
    }

    @discardableResult
    private func sh(_ script: String) async throws -> String {
        var output = try await machine.sh("cd repo\n" + script)
        if output.hasSuffix("\n") { output.removeLast() }
        return output
    }

    private func ref(_ index: Int) -> String { GitClient.checkpointRef(runID: runID, index: index) }

    private func snapshot(_ index: Int = 1) async throws -> String {
        try await git.snapshotCheckpoint(ref: ref(index), message: "after T\(index)", in: repository)
    }

    private func roundTrips(isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> Void) async rethrows -> Int {
        _ = await RemoteCommandRunners.searchPATH(on: machine.id, waiting: true)
        let before = machine.commands.count
        try await work()
        return machine.commands.count - before
    }

    // MARK: Snapshots

    @Test func aSnapshotHoldsTheWholeWorkingTreeAndChangesNothingTheUserSees() async throws {
        try await sh("echo two > tracked.txt; echo new > untracked.txt; echo noise > ignored.log; echo staged > staged.txt; git add staged.txt; echo later >> staged.txt; rm kept.txt; ln -s /nowhere link; echo '#!/bin/sh' > run; chmod +x run")
        let look = "git status --porcelain=v1; git ls-files -s; git rev-parse HEAD; git for-each-ref refs/heads refs/tags; git symbolic-ref HEAD; ls -a; cat ignored.log"
        let before = try await sh(look)
        var made = ""
        #expect(try await roundTrips { made = try await snapshot() } == 1)

        #expect(try await sh(look) == before)
        #expect(try await sh("git rev-parse \(ref(1))") == made)
        #expect(try await sh("git show \(made):tracked.txt \(made):untracked.txt \(made):staged.txt") == "two\nnew\nstaged\nlater")
        #expect(try await sh("git ls-tree -r --name-only \(made)") == ".gitignore\nlink\nrun\nstaged.txt\ntracked.txt\nuntracked.txt")
        #expect(try await sh("git ls-tree \(made) link run | cut -d' ' -f1") == "120000\n100755")
        #expect(try await sh("git rev-parse \(made)^") == sh("git rev-parse HEAD"))
        #expect(try await sh("git log -1 --format='%an %ae %s' \(made)") == "Archipel archipel@localhost after T1")
        #expect(try await machine.sh("ls -A scratch; cat used") == "used\n")
    }

    /// The accents are decomposed for `Process`; see `RemoteGitChangesTests`.
    @Test func aSnapshotTakesAnyName() async throws {
        let names = ["-n", "a b", "*", "it's \"q\" $HOME `id`", "back\\slash", "line\nbreak", "gro\u{308}ße 日本語", ":(top)x", " space "]
        for name in names { try await sh("printf x > './\(name.replacingOccurrences(of: "'", with: "'\\''"))'") }
        let made = try await snapshot()
        let listed = try await sh("git ls-tree -r -z --name-only \(made)").split(separator: "\0").map(String.init)
        #expect(Set(listed) == Set(names + [".gitignore", "kept.txt", "tracked.txt"]))
    }

    @Test func aSnapshotOfALinkedWorktreeAndASubmodule() async throws {
        try await machine.sh(#"""
            git init -q lib; cd lib; git config user.name x; git config user.email x@example.invalid; echo a > a; git add .; git commit -q -m one; cd ..
            cd repo; git -c protocol.file.allow=always submodule --quiet add ../lib lib; git commit -q -m sub; git worktree add ../linked -b other >/dev/null 2>&1
            cd lib; git config user.name x; git config user.email x@example.invalid; echo b > a; git commit -q -am two; echo dirty > a
            cd ../../linked; echo changed > tracked.txt
            """#)
        // The commit the submodule is at counts, and not what is uncommitted inside it.
        let made = try await snapshot()
        #expect(try await sh("git rev-parse \(made):lib") == sh("git -C lib rev-parse HEAD"))
        #expect(try await sh("cat lib/a; git diff --cached --name-only") == "dirty")

        let linked = try await git.snapshotCheckpoint(ref: ref(2), message: "x", in: machine.url("linked"))
        #expect(try await sh("git show \(linked):tracked.txt; cat tracked.txt; git -C ../linked diff --cached --name-only") == "changed\none")
    }

    /// Same size and same second. Only the index's own time says that the file has to be read again.
    @Test func aChangeRightAfterStagingIsSeen() async throws {
        for round in 0..<5 {
            try await sh("printf 'aaa\(round)' > racy; git add racy; printf 'bbb\(round)' > racy")
            let made = try await snapshot(round)
            #expect(try await sh("git show \(made):racy") == "bbb\(round)")
        }
    }

    @Test func aSnapshotNeedsNoIdentityAndNoCommitYet() async throws {
        try await machine.sh("mkdir empty; cd empty; git init -q; echo hello > a.txt")
        let empty = try machine.url("empty")
        let made = try await git.snapshotCheckpoint(ref: ref(0), message: "base", in: empty)
        #expect(try await machine.sh("cd empty; git show \(made):a.txt; git rev-list --count \(made); git status --porcelain") == "hello\n1\n?? a.txt\n")
        #expect(await git.headCommit(in: empty) == nil)
    }

    @Test func aFailedSnapshotLeavesNothing() async throws {
        try await sh("git config filter.broken.required true; git config filter.broken.clean false; echo '* filter=broken' > .gitattributes; echo x > new")
        await #expect(throws: GitError.self) { _ = try await snapshot() }
        #expect(try await sh("git for-each-ref refs/archipel; git diff --cached --name-only") == "")
        #expect(try await machine.sh("ls -A scratch; cat used") == "used\n")
    }

    @Test func onlyAnIDIsTakenForOne() async throws {
        let id = String(repeating: "a", count: 40)
        for (answer, isFine) in [(id + "\n", true), (id + "; rm -rf /\n", false), ("HEAD\n", false), ("", false), (id.uppercased() + "\n", false)] {
            let folder = try #require(RemotePath(machine: ScriptedMachine.register { _ in .printed(answer) }, absolutePath: "/repo")).url(isDirectory: true)
            for take in [{ try await git.snapshotCheckpoint(ref: "refs/x", message: "x", in: folder) }, { try await git.commitCheckpoint(message: "x", in: folder) }] {
                let made = try? await take()
                #expect(made == (isFine ? id : nil))
            }
        }
    }

    // MARK: Commits

    @Test func aCommitCheckpointCommitsEverythingOnTheBranch() async throws {
        try await sh("echo two > tracked.txt; echo new > untracked.txt")
        var made = ""
        #expect(try await roundTrips { made = try await git.commitCheckpoint(message: "orchestrator: T1 add 'things'\n\nbody", in: repository) } == 1)
        #expect(try await sh("git rev-parse main; git status --porcelain; git log -1 --format=%s") == "\(made)\norchestrator: T1 add 'things'")
        // As when the answer was lost and it is asked again.
        #expect(try await git.commitCheckpoint(message: "again", in: repository) == made)
        #expect(try await sh("git rev-list --count HEAD") == "2")
    }

    @Test func aRejectingHookFailsTheCommitCheckpointWithItsMessage() async throws {
        try await sh("mkdir -p .git/hooks; printf '#!/bin/sh\\necho lint failed\\nexit 1\\n' > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit; echo two > tracked.txt")
        let error = await #expect(throws: GitError.self) { _ = try await git.commitCheckpoint(message: "blocked", in: repository) }
        #expect(error?.message.contains("lint failed") == true)
    }

    @Test func whatKeepsARunFromCommitting() async throws {
        #expect(try await git.obstacleToCommitting(in: repository) == nil)
        try await sh("echo mine > notes.txt")
        #expect(try await git.obstacleToCommitting(in: repository)?.contains("aren't committed") == true)
        try await sh("git rev-parse HEAD > .git/MERGE_HEAD")
        #expect(try await git.obstacleToCommitting(in: repository)?.contains("a merge") == true)
        #expect(try await git.obstacleToCommitting(in: machine.url())?.contains("couldn't be read") == true)
        machine.disconnect()
        await #expect(throws: RemoteCommandError.notConnected) { _ = try await git.obstacleToCommitting(in: repository) }
    }

    @Test func aDetachedHeadIsNoFailure() async throws {
        #expect(try await git.checkedOutBranch(in: repository) == "main")
        try await sh("git checkout -q --detach")
        #expect(try await git.checkedOutBranch(in: repository) == nil)
        machine.disconnect()
        await #expect(throws: RemoteCommandError.notConnected) { _ = try await git.checkedOutBranch(in: repository) }
    }

    // MARK: Leaving

    @Test func deletingARunsRefsLeavesOtherRunsAlone() async throws {
        let other = GitClient.checkpointRef(runID: UUID(), index: 0)
        for index in 0..<3 { _ = try await snapshot(index) }
        _ = try await git.snapshotCheckpoint(ref: other, message: "c", in: repository)
        #expect(try await roundTrips { try await git.deleteRefs(under: GitClient.checkpointRefPrefix(runID: runID), in: repository) } == 1)
        #expect(try await sh("git for-each-ref --format='%(refname)' refs/archipel") == other)
        try await git.deleteRefs(under: GitClient.checkpointRefPrefix(runID: runID), in: repository)
    }

    /// The same repository exists here, at the path the machine has it at.
    @Test func nothingIsAskedOnThisMac() async throws {
        let decoy = try RemoteDecoy()
        let before = try decoy.snapshot()
        await #expect(throws: (any Error).self) { _ = try await git.snapshotCheckpoint(ref: "refs/x", message: "x", in: decoy.remote) }
        await #expect(throws: (any Error).self) { _ = try await git.commitCheckpoint(message: "x", in: decoy.remote) }
        await #expect(throws: (any Error).self) { try await git.deleteRefs(under: "refs/", in: decoy.remote) }
        await #expect(throws: (any Error).self) { _ = try await git.obstacleToCommitting(in: decoy.remote) }
        #expect(await git.headCommit(in: decoy.remote) == nil)
        #expect(try decoy.snapshot() == before)
    }
}
