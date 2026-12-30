import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// Staging, discarding, diffs and commits in a repository on another machine, against a real git there.
struct RemoteGitChangesTests {
    let machine: PretendMachine
    let git = GitClient(moveToTrash: { _ in Issue.record("Nothing of this Mac may be trashed") })
    let repository: URL

    init() async throws {
        machine = try await PretendMachine()
        repository = try machine.url("repo")
        try await machine.sh(#"""
            printf '[user]\n\tname = Over There\n\temail = there@example.invalid\n[init]\n\tdefaultBranch = main\n' > .gitconfig
            mkdir repo; cd repo
            git init -q
            git symbolic-ref HEAD refs/heads/main
            printf 'one\ntwo\n' > file; echo x > other; mkdir sub; echo y > sub/deep
            git add .; git commit -q -m first
            """#)
    }

    /// In the repository, without the line break at the end.
    @discardableResult
    private func sh(_ script: String) async throws -> String {
        var output = try await machine.sh("cd repo\n" + script)
        if output.hasSuffix("\n") { output.removeLast() }
        return output
    }

    private func roundTrips(isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> Void) async rethrows -> Int {
        // Only the first command on a machine has the PATH looked up.
        _ = await RemoteCommandRunners.searchPATH(on: machine.id, waiting: true)
        let before = machine.commands.count
        try await work()
        return machine.commands.count - before
    }

    /// Names in the trash, on either kind of system.
    private func trashed() async throws -> [String] {
        try await machine.sh("ls -A .Trash .local/share/Trash/files 2>/dev/null || :").split(separator: "\n").map(String.init).filter { !$0.hasSuffix(":") }
    }

    /// The accents are decomposed because `Process`, which `PretendMachine` runs on, does that to every
    /// argument, and not to stdin. Linux takes the two for different names.
    private static let awkward = ["-n", "a b", "*", "[x]", "it's \"q\" $HOME `id`", "back\\slash", "line\nbreak", "gro\u{308}ße 日本語", ":(top)x", "\u{301}mark"]

    // MARK: Index

    @Test func listsFiles() async throws {
        try await sh("echo ignored > .gitignore; echo x > ignored; echo x > 'new ü'; rm other")
        #expect(try await git.listFiles(in: repository).sorted() == [".gitignore", "file", "new ü", "sub/deep"])
    }

    @Test func stagesAndUnstagesAnyName() async throws {
        for name in Self.awkward { try await sh("printf x > ./" + Self.quoted(name)) }
        try await sh("rm other; echo x > untouched")
        try await git.stage(Self.awkward + ["other"], in: repository)
        var status = try await git.status(in: repository)
        #expect(Set(status.staged.map(\.path)) == Set(Self.awkward + ["other"]))
        #expect(status.unstaged.map(\.path) == ["untouched"])
        try await git.unstage(Self.awkward, in: repository)
        status = try await git.status(in: repository)
        #expect(status.staged.map(\.path) == ["other"])
        try await git.stageAll(in: repository)
        #expect(try await git.status(in: repository).unstaged.isEmpty)
        try await git.unstageAll(in: repository)
        #expect(try await git.status(in: repository).staged.isEmpty)
        await #expect(throws: GitError.self) { try await git.stage(["nowhere"], in: repository) }
    }

    @Test func aStageWaitsForAnotherGitToFinish() async throws {
        try await sh("echo new > file; : > .git/index.lock")
        let stage = Task { try await GitProcess.$indexLockPatience.withValue(.seconds(120)) { try await git.stage(["file"], in: repository) } }
        try await Task.sleep(for: .milliseconds(300))
        try await sh("rm .git/index.lock")
        try await stage.value
        #expect(try await git.status(in: repository).staged.map(\.path) == ["file"])

        try await sh("echo newer > file; : > .git/index.lock")
        await #expect { try await git.stage(["file"], in: repository) } throws: {
            $0.localizedDescription.hasPrefix("Another git command is using this worktree.")
        }
    }

    /// Several times what one command may take.
    @Test func thousandsOfPathsTakeOneRoundTrip() async throws {
        let folder = String(repeating: "long", count: 40)
        try await sh("mkdir \(folder); cd \(folder); i=0; while [ $i -lt 3000 ]; do : > file$i; i=$((i + 1)); done")
        let paths = (0..<3000).map { "\(folder)/file\($0)" }
        #expect(try await roundTrips { try await git.stage(paths, in: repository) } == 1)
        #expect(try await git.status(in: repository).staged.count == 3000)
        #expect(machine.commands.allSatisfy { $0.argv.reduce(0) { $0 + $1.utf8.count } < 128 << 10 })
    }

    // MARK: Discarding

    @Test func discardsChangesAndTrashesWhatGitDoesNotHave() async throws {
        try await sh("echo changed > file; rm other; echo new > 'new file'; echo keep > untouched; git init -q nested; ln -s /nowhere link; echo x > intended; git add -N intended")
        let changes = try await git.status(in: repository).unstaged.filter { $0.path != "untouched" }
        #expect(changes.map(\.path).contains("nested/"))
        try await git.discardUnstaged(changes, in: repository)
        #expect(try await sh("cat file other") == "one\ntwo\nx")
        #expect(try await sh("ls") == "file\nnested\nother\nsub\nuntouched")
        #expect(try await Set(trashed()) == ["new file", "link", "intended"])
        #expect(try await git.status(in: repository).unstaged.map(\.path).sorted() == ["nested/", "untouched"])
    }

    @Test func discardingRefusesToOverwriteWhatGitDoesNotHave() async throws {
        try await sh("git mv other moved; echo precious > other")
        let renamed = try await git.status(in: repository).staged
        #expect(renamed.map(\.kind) == [.renamed])
        let error = await #expect(throws: GitError.self) { try await git.discardStaged(renamed, in: repository) }
        #expect(error?.message == "Nothing was discarded: other is in the way and would be overwritten. Move it away first.")
        #expect(try await sh("cat other moved") == "precious\nx")
        #expect(try await git.status(in: repository).staged == renamed)

        try await sh("git reset -q --hard; rm file; mkdir file; echo precious > 'file/a b'; rm -r sub; echo precious > sub")
        let deleted = try await git.status(in: repository).unstaged.filter { $0.kind == .deleted }
        #expect(deleted.map(\.path) == ["file", "sub/deep"])
        for change in deleted {
            await #expect(throws: GitError.self) { try await git.discardUnstaged([change], in: repository) }
        }
        #expect(try await sh("cat 'file/a b' sub") == "precious\nprecious")
        // Together with the files in the way there is nothing left to lose.
        try await git.discardUnstaged(git.status(in: repository).unstaged, in: repository)
        #expect(try await sh("cat file sub/deep") == "one\ntwo\ny")
        #expect(try await Set(trashed()) == ["a b", "sub"])
    }

    @Test func nothingIsDiscardedWhenAFolderInTheWayCannotBeListed() async throws {
        try await machine.sh(#"mkdir bin; printf '#!/bin/sh\nexit 1\n' > bin/find; chmod +x bin/find; echo 'PATH="$HOME/bin:$PATH"; export PATH' > .profile"#)
        _ = await RemoteCommandRunners.searchPATH(on: machine.id, waiting: true)
        try await sh("rm file; mkdir file; echo precious > file/new")
        let deletion = try #require(try await git.status(in: repository).unstaged.first { $0.kind == .deleted })
        await #expect(throws: GitError.self) { try await git.discardUnstaged([deletion], in: repository) }
        #expect(try await sh("cat file/new") == "precious")
    }

    @Test func aMergeIsReportedAndSurvivesUnstagingAll() async throws {
        try await sh("""
            git switch -q -c side; echo theirs > file; echo new > added; git add .; git commit -q -m theirs
            git switch -q main; echo ours > file; git commit -q -am ours; git merge -q side || :
            """)
        var status = try await git.status(in: repository)
        #expect(status.unfinishedOperation == .merge && status.mergeMessage == "Merge branch 'side'")
        #expect(status.staged.map(\.path) == ["added"])
        try await git.unstageAll(in: repository)
        status = try await git.status(in: repository)
        #expect(status.unfinishedOperation == .merge && status.staged.isEmpty)
        #expect(status.unstaged.contains(GitFileChange(path: "file", kind: .conflicted)))
        // Resolved to what was there.
        try await sh("rm added; git checkout -q --ours file; git add file")
        #expect(try await git.status(in: repository).changedFiles == 0)
        try await git.commit(message: "merged", in: repository)
        #expect(try await sh("git log -1 --format=%P | wc -w").trimmingCharacters(in: .whitespaces) == "2")
        #expect(try await git.status(in: repository).unfinishedOperation == nil)
    }

    @Test func discardingADeletedIntentToAddDoesNotBringBackAnEmptyFile() async throws {
        try await sh("echo x > 'inten ded'; git add -N 'inten ded'; rm 'inten ded' other")
        let changes = try await git.status(in: repository).unstaged
        #expect(changes.map(\.kind) == [.deleted, .deleted])
        #expect(try await roundTrips { try await git.discardUnstaged(changes, in: repository) } == 4)
        #expect(try await sh("ls") == "file\nother\nsub")
        #expect(try await git.status(in: repository).changedFiles == 0)
    }

    @Test func discardsStagedChanges() async throws {
        try await sh("echo changed > file; git mv other renamed; echo new > added; git add .; git init -q nested; cd nested; git commit -q --allow-empty -m x; cd ..; git add nested 2>/dev/null")
        try await git.discardStaged(git.status(in: repository).staged, in: repository)
        #expect(try await sh("cat file other") == "one\ntwo\nx")
        // The nested repository only left the index.
        #expect(try await sh("ls") == "file\nnested\nother\nsub")
        #expect(try await Set(trashed()) == ["renamed", "added"])
        #expect(try await git.status(in: repository).staged.isEmpty)
    }

    @Test func discardingCostsFewRoundTrips() async throws {
        try await sh("echo changed > file; echo new > new")
        #expect(try await roundTrips { try await git.discardUnstaged([GitFileChange(path: "file", kind: .modified)], in: repository) } == 1)
        #expect(try await roundTrips { try await git.discardUnstaged([GitFileChange(path: "new", kind: .untracked)], in: repository) } == 2)
    }

    @Test func whatCannotBeTrashedStaysAndIsNamed() async throws {
        // Files where the folders of the trash would have to go.
        try await machine.sh("echo x > .Trash; echo x > .local")
        try await sh("echo changed > file; echo new > new")
        let error = await #expect(throws: GitError.self) { try await git.discardUnstaged(git.status(in: repository).unstaged, in: repository) }
        #expect(error?.message == "new was left in place because the machine couldn't move it to its trash.")
        #expect(try await sh("cat new file") == "new\none\ntwo")
    }

    // MARK: Diffs

    @Test func showsDiffs() async throws {
        try await sh("printf 'one\n2\n' > file; echo staged > other; git add other; ln -s 'to nowhere' link; ln -s sub tosub; echo new > 'new ü'")
        let unstaged = try #require(try await git.fileDiff(path: "file", staged: false, in: repository))
        #expect(unstaged.hunks.flatMap(\.lines) == [GitDiffLine(.context, "one"), GitDiffLine(.removed, "two"), GitDiffLine(.added, "2")])
        let staged = try #require(try await git.fileDiff(path: "other", staged: true, in: repository))
        #expect(staged.hunks.flatMap(\.lines) == [GitDiffLine(.removed, "x"), GitDiffLine(.added, "staged")])
        let untracked = try #require(try await git.fileDiff(path: "new ü", staged: false, in: repository))
        #expect(untracked.status == .added && untracked.newPath == "new ü" && untracked.hunks.flatMap(\.lines) == [GitDiffLine(.added, "new")])
        for (link, target) in [("link", "to nowhere"), ("tosub", "sub")] {
            let diff = try #require(try await git.fileDiff(path: link, staged: false, in: repository))
            #expect(diff.newPath == link && diff.hunks.flatMap(\.lines) == [GitDiffLine(.added, target, hasNewline: false)])
        }
        #expect(try await git.fileDiff(path: "sub/deep", staged: false, in: repository) == nil)
        #expect(try await git.fileDiff(path: "nowhere", staged: false, in: repository) == nil)
        #expect(try await git.diff(path: "file", staged: false, in: repository).contains("-two\n+2\n"))
        #expect(try await git.diff(path: "other", staged: true, in: repository).contains("+staged\n"))
        #expect(try await git.diff(path: "new ü", staged: false, in: repository).contains("+new\n"))
        await #expect(throws: GitError.self) { try await git.diff(path: "nowhere", staged: false, in: repository) }
    }

    /// Paths are from the top of the repository, wherever in it the folder is.
    @Test func untrackedFilesHaveADiffWhateverTheirName() async throws {
        for name in Self.awkward {
            try await sh("printf 'x\\n' > ./" + Self.quoted(name))
            for folder in [repository, try machine.url("repo/sub")] {
                let diff = try await git.fileDiff(path: name, staged: false, in: folder)
                #expect(diff?.hunks.flatMap(\.lines) == [GitDiffLine(.added, "x")], "\(name)")
                #expect(diff?.newPath == name)
                #expect(try await git.fileDiffSize(path: name, staged: false, in: folder) == 2)
            }
        }
    }

    @Test func aNestedRepositoryAndAFolderHaveNoDiff() async throws {
        try await sh("git init -q nested; mkdir empty")
        let nested = await #expect(throws: GitError.self) { try await git.fileDiff(path: "nested/", staged: false, in: repository) }
        #expect(nested?.message.contains("nested is a nested Git repository") == true)
        let empty = await #expect(throws: GitError.self) { try await git.fileDiff(path: "empty", staged: false, in: repository) }
        #expect(empty?.message == "empty is a folder, not a file.")
    }

    @Test func aStagedRenameIsFoundOrGiven() async throws {
        try await sh("seq 1 50 > long; git add long; git commit -q -m long; git mv long 'new name'; echo more >> 'new name'; git add .")
        let change = try #require(try await git.status(in: repository).staged.first)
        for diff in [
            try await git.fileDiff(path: "new name", staged: true, in: repository),
            try await git.fileDiff(for: change, staged: true, in: repository),
        ] {
            #expect(diff?.status == .renamed && diff?.oldPath == "long" && diff?.newPath == "new name")
            #expect(diff?.hunks.flatMap(\.lines).filter { $0.kind != .context } == [GitDiffLine(.added, "more")])
        }
    }

    @Test func openingADiffTakesTwoRoundTrips() async throws {
        try await sh("echo x > new; echo x > file; echo staged > other; git add other")
        for (path, staged) in [("new", false), ("file", false), ("other", true)] {
            let count = try await roundTrips {
                _ = try await git.fileDiffSize(path: path, staged: staged, in: repository)
                _ = try #require(try await git.fileDiff(path: path, staged: staged, in: repository))
            }
            #expect(count == 2)
        }
    }

    @Test func sizesAreThoseOfTheLargerVersion() async throws {
        try await sh("printf 123456789012 > file; printf 1 > other; git add other; ln -s 1234 link; printf 12345 > new")
        #expect(try await git.fileDiffSize(path: "file", staged: false, in: repository) == 12)
        #expect(try await git.fileDiffSize(path: "file", staged: true, in: repository) == 8)
        #expect(try await git.fileDiffSize(path: "other", staged: true, in: repository) == 2)
        #expect(try await git.fileDiffSize(path: "link", staged: false, in: repository) == 4)
        #expect(try await git.fileDiffSize(path: "new", staged: false, in: repository) == 5)
        #expect(try await git.fileDiffSize(path: "nowhere", staged: false, in: repository) == 0)
    }

    @Test func aHugeDiffIsCutOffOverThere() async throws {
        try await sh("head -c 3000000 /dev/zero | tr '\\0' x | fold -w 99 > file")
        let received = Mutex(0)
        let id = machine.id
        // The same machine, with what it sends counted.
        let folder = try folder { command in
            let output = try await RemoteCommandRunners.run(command, on: id)
            if command.argv[2].contains("head -c") { received.withLock { $0 += output.stdout.count } }
            return output
        }
        for staged in [false, true] {
            if staged { try await sh("git add .") }
            let text = try await git.diffText(staged: staged, maxBytes: 5000, in: folder)
            #expect(text.utf8.count <= 5000 && text.utf8.count > 4800 && text.hasSuffix("x\n") && text.contains("-one\n"))
        }
        #expect(received.withLock { $0 } == 2 * 5001)
        try await sh("git reset -q --hard; echo short > file")
        #expect(try await git.diffText(staged: false, maxBytes: 5000, in: folder).hasSuffix("-one\n-two\n+short\n"))
        // An error is not taken for an empty diff.
        try await sh("echo garbage > .git/index")
        await #expect(throws: GitError.self) { try await git.diffText(staged: false, maxBytes: 5000, in: folder) }
    }

    private func folder(_ answer: @escaping @Sendable (RemoteCommand) async throws -> RemoteCommandOutput) throws -> URL {
        try #require(RemotePath(machine: ScriptedMachine.register(answer), absolutePath: machine.home + "/repo")).url(isDirectory: true)
    }

    @Test func contentThatIsNotTextBreaksNothing() async throws {
        try await sh(#"printf 'caf\351\n' > file; printf 'caf\351\n' > latin; printf 'a\000b' > binary"#)
        #expect(try await git.fileDiff(path: "file", staged: false, in: repository)?.hunks.flatMap(\.lines).last == GitDiffLine(.added, "caf\u{FFFD}"))
        #expect(try await git.fileDiff(path: "latin", staged: false, in: repository)?.hunks.flatMap(\.lines) == [GitDiffLine(.added, "caf\u{FFFD}")])
        #expect(try await git.fileDiff(path: "binary", staged: false, in: repository)?.isBinary == true)
        #expect(try await git.diffText(staged: false, maxBytes: 5000, in: repository).contains("+caf\u{FFFD}\n"))
        try await git.stageAll(in: repository)
        try await git.commit(message: "bytes", in: repository)
        #expect(try await sh("git cat-file -s HEAD:latin") == "5")
    }

    @Test func readsSubjects() async throws {
        try await sh("git branch base; git commit -q --allow-empty -m 'second ü'; git commit -q --allow-empty -m third")
        #expect(try await git.recentSubjects(count: 2, in: repository) == ["third", "second ü"])
        #expect(try await git.subjectsAhead(of: "base", count: 8, in: repository) == ["third", "second ü"])
        await #expect(throws: GitError.self) { try await git.subjectsAhead(of: "nowhere", count: 8, in: repository) }
        try await sh("echo more >> file")
        #expect(try await git.diffStat(in: repository) == GitDiffStat(insertions: 1, deletions: 0))
    }

    @Test func aBranchWithoutCommits() async throws {
        try await machine.sh("mkdir empty; cd empty; git init -q; echo x > staged; git add staged; echo y > gone; git add gone; rm gone")
        let empty = try machine.url("empty")
        #expect(try await git.recentSubjects(count: 3, in: empty) == [])
        #expect(try await git.diffText(staged: false, maxBytes: 5000, in: empty) == "")
        #expect(try await git.diffText(staged: true, maxBytes: 5000, in: empty).contains("+x\n"))
        #expect(try await git.fileDiffSize(path: "staged", staged: true, in: empty) == 2)
        #expect(try await git.machineSnapshot(in: empty, countsLines: true).diffStat == nil)
        try await git.discardUnstaged([GitFileChange(path: "gone", kind: .deleted)], in: empty)
        #expect(try await machine.sh("cat empty/gone") == "y\n")
        try await git.discardStaged(git.status(in: empty).staged, in: empty)
        #expect(try await machine.sh("ls empty") == "")
    }

    // MARK: Conflicts

    @Test func conflictsAreThoseWithTheBaseAsLastSeen() async throws {
        try await sh("git remote add origin /nowhere; git checkout -q -b theirs; echo theirs > file; git commit -q -am theirs; git update-ref refs/remotes/origin/main HEAD; git checkout -q main; echo ours > file; git commit -q -am ours")
        let version = try await sh("git version").split(separator: " ")[2].split(separator: ".").compactMap { Int($0) }
        if version[0] == 2, version[1] < 38 {
            let error = await #expect(throws: GitError.self) { try await git.conflicts(withBase: "main", in: repository) }
            #expect(error?.message.contains("2.38") == true)
        } else {
            #expect(try await git.conflicts(withBase: "main", in: repository) == BranchConflicts(remote: "origin", branch: "main", files: ["file"], isCurrent: false))
        }
    }

    // MARK: Commits

    @Test(arguments: ["simple", "-F x", "größe\n\n# not a comment\n* \"it's\" $(id) \\n", String(repeating: "long line\n", count: 30_000)])
    func commits(_ message: String) async throws {
        try await sh("echo x > new; git add new")
        #expect(try await roundTrips { try await git.commit(message: message, in: repository) } == 1)
        #expect(try await sh("git log -1 --format='%an <%ae>|%cn <%ce>'") == "Over There <there@example.invalid>|Over There <there@example.invalid>")
        let read = try await sh("git log -1 --format=%B").trimmingCharacters(in: .newlines)
        #expect(read == message.trimmingCharacters(in: .newlines))
        let command = try #require(machine.commands.last)
        #expect(command.timeout == nil)
        // Nothing to ask with, whatever the machine's own environment has.
        for name in ["DISPLAY", "WAYLAND_DISPLAY", "SSH_ASKPASS", "GPG_TTY"] { #expect(command.environment[name] == .some(nil)) }
        #expect(command.environment.keys.allSatisfy { !$0.hasPrefix("GIT_AUTHOR") && !$0.hasPrefix("GIT_COMMITTER") && $0 != "EMAIL" })
    }

    @Test func withoutAnIdentityItSaysWhatToSet() async throws {
        try await machine.sh("printf '[user]\n\tuseConfigOnly = true\n' > .gitconfig")
        try await sh("git add .; echo x > new; git add new")
        let error = await #expect(throws: GitError.self) { try await git.commit(message: "x", in: repository) }
        #expect(error?.message == """
            Git on the machine doesn't know who you are. Set your name and email there, then commit again:
            git config --global user.name "Your Name"
            git config --global user.email "you@example.com"
            """)
        #expect(try await sh("git log --format=%s") == "first")
    }

    @Test func aKeyThatCannotSignIsExplained() async throws {
        // Loud before it, as a hook can be.
        try await machine.sh(#"""
            printf '#!/bin/sh\necho "gpg: signing failed: No pinentry" >&2\nexit 2\n' > fakegpg; chmod +x fakegpg
            printf '#!/bin/sh\ni=0; while [ $i -lt 2000 ]; do echo "checking file $i" >&2; i=$((i + 1)); done\n' > repo/.git/hooks/pre-commit; chmod +x repo/.git/hooks/pre-commit
            git config --global commit.gpgsign true; git config --global gpg.program "$HOME/fakegpg"
            """#)
        let error = await #expect(throws: GitError.self) { try await commitSomething() }
        #expect(error?.message.hasPrefix("The machine couldn't sign the commit.") == true)
        try await machine.sh("rm repo/.git/hooks/pre-commit")
        let quiet = await #expect(throws: GitError.self) { try await commitSomething() }
        // Older git keeps what gpg said to itself.
        #expect(quiet?.message.contains("No pinentry") == true || quiet?.message.contains("failed to sign the data") == true)
    }

    private func commitSomething() async throws {
        try await sh("echo x > new; git add new")
        try await git.commit(message: "x", in: repository)
    }

    @Test func aHooksObjectionIsShown() async throws {
        try await machine.sh(#"printf '#!/bin/sh\ncat\necho "gpg says: failed to sign the data, no" >&2\nexit 1\n' > repo/.git/hooks/pre-commit; chmod +x repo/.git/hooks/pre-commit"#)
        let error = await #expect(throws: GitError.self) { try await commitSomething() }
        #expect(error?.message == "gpg says: failed to sign the data, no")
        #expect(try await sh("git log --format=%s") == "first")
    }

    /// The commit is there, and the message must not claim otherwise.
    @MainActor @Test func aConnectionLostWhileCommittingLeavesItOpen() async throws {
        let id = machine.id
        let folder = try folder { command in
            let output = try await RemoteCommandRunners.run(command, on: id)
            if command.argv.contains("commit") { throw RemoteCommandError.notConnected }
            return output
        }
        try await sh("echo x > new; git add new")
        let error = await #expect(throws: GitCommitOutcomeUnknownError.self) { try await git.commit(message: "made", in: folder) }
        #expect(error?.localizedDescription.contains("may have been made") == true)
        let state = GitWorktreeState(root: folder)
        await state.refresh()
        #expect(state.status?.changedFiles == 0)
        #expect(try await git.recentSubjects(count: 1, in: folder) == ["made"])
    }

    // MARK: Polling

    @MainActor @Test func aRefreshIsOneRoundTrip() async throws {
        try await sh("git init -q --bare ../origin; git remote add origin ../origin; echo more >> file; echo x > new")
        let state = GitWorktreeState(root: repository, environment: GitStateEnvironment(countsLines: { true }))
        #expect(await roundTrips { await state.refresh(GitRefreshRequest(readsRemotes: true)) } == 1)
        #expect(try await state.status == git.status(in: repository))
        #expect(state.remotes == ["origin"] && state.diffStat == GitDiffStat(insertions: 1, deletions: 0))
        #expect(await roundTrips { await state.refresh() } == 1)
        #expect(machine.commands.last?.argv.last == "0")
        #expect(state.diffStat == GitDiffStat(insertions: 1, deletions: 0))
        try await sh("rm new; printf 'one\n' > file")
        #expect(await roundTrips { await state.refresh() } == 2)
        #expect(state.diffStat == GitDiffStat(insertions: 0, deletions: 1))
        try await sh("git checkout -q .")
        await state.refresh()
        #expect(state.diffStat == nil && state.status?.changedFiles == 0)
        #expect(await roundTrips { await state.refresh() } == 1)
    }

    @MainActor @Test func aRefreshKnowsAGoneUpstreamFromOneThatNeverWas() async throws {
        try await sh("git init -q --bare ../origin; git remote add origin ../origin; git config branch.main.remote origin; git config branch.main.merge refs/heads/main")
        let state = GitWorktreeState(root: repository)
        await state.refresh()
        #expect(state.status?.pendingUpstream == "origin/main" && state.status?.goneUpstream == nil)
        #expect(try await state.status == git.status(in: repository))
        try await sh("git update-ref refs/remotes/origin/else HEAD")
        #expect(await roundTrips { await state.refresh() } == 1)
        #expect(state.status?.goneUpstream == "origin/main" && state.status?.pendingUpstream == nil)
        #expect(try await state.status == git.status(in: repository))
    }

    /// A count that takes for ever must not keep the status away with it.
    @MainActor @Test func aCountThatHangsIsLeftOutNextTime() async throws {
        let asked = Mutex<[String]>([])
        let folder = try folder { command in
            guard command.argv.count > 4, command.argv[2].contains("shortstat") else { throw RemoteCommandError.timedOut }
            asked.withLock { $0.append(command.argv[4]) }
            if command.argv[4] == "1" { throw RemoteCommandError.timedOut }
            return .printed("# branch.head main\0? new\0\0origin\n\0\0\0\0\0\0")
        }
        let state = GitWorktreeState(root: folder, environment: GitStateEnvironment(countsLines: { true }))
        await state.refresh()
        #expect(state.status == nil && state.refreshError != nil && state.isRepository != false)
        await state.refresh()
        #expect(state.status?.changedFiles == 1 && state.remotes == ["origin"])
        #expect(asked.withLock { $0 } == ["1", "0"])
    }

    // MARK: Nothing of this Mac

    /// The same path exists here as a repository with other contents, and is never looked at.
    @Test func theSamePathOnThisMacIsNeverUsed() async throws {
        let decoy = try RemoteDecoy()
        for arguments in [["init", "-q"], ["add", "-N", RemoteDecoy.fileName]] {
            #expect(try await runProcess(URL(filePath: "/usr/bin/git"), arguments, in: decoy.local).status == 0)
        }
        let path = try #require(RemotePath(decoy.remote)).absolutePath
        let trashed = Mutex<[String]>([])
        let id = ScriptedMachine.register { command in
            let script = command.argv.count > 2 ? command.argv[2] : ""
            if command.argv.contains("--show-toplevel") { return .printed(path + "\n") }
            if script.contains("trashinfo") {
                trashed.withLock { $0.append(command.argv[7]) }
                return .printed("m")
            }
            if script.contains("cat-file") { return .printed("5\n7\n") }
            if script.contains("--no-index") { return .printed("link\0over there\n") }
            if script.contains("xargs") { return .printed("") }
            throw RemoteCommandError.timedOut
        }
        let folder = try #require(RemotePath(machine: id, absolutePath: path)).url(isDirectory: true)
        let before = try decoy.snapshot()
        #expect(try await git.fileDiffSize(path: RemoteDecoy.fileName, staged: false, in: folder) == 7)
        let diff = try await git.fileDiff(path: RemoteDecoy.fileName, staged: false, in: folder)
        #expect(diff?.hunks.flatMap(\.lines).map(\.text) == ["over there"])
        for kind in [GitChangeKind.untracked, .added] {
            try await git.discardUnstaged([GitFileChange(path: RemoteDecoy.fileName, kind: kind)], in: folder)
        }
        try await git.discardStaged([GitFileChange(path: RemoteDecoy.fileName, kind: .added)], in: folder)
        #expect(trashed.withLock { $0 } == Array(repeating: path + "/" + RemoteDecoy.fileName, count: 3))
        #expect(try decoy.snapshot() == before)
    }

    /// Whatever the machine lists, only what is in the worktree goes to the trash.
    @Test func aPathOutOfTheWorktreeIsNotTrashed() async throws {
        try await machine.sh("echo keep > precious; ln -s .. repo/up")
        for path in ["../precious", "up/precious", "/etc/hosts"] {
            await #expect(throws: GitError.self) { try await git.discardUnstaged([GitFileChange(path: path, kind: .untracked)], in: repository) }
        }
        #expect(try await machine.sh("cat precious") == "keep\n")
        #expect(try await trashed().isEmpty)
    }

    @Test func aMachineWithoutGitSaysSo() async throws {
        let folder = try folder { command in
            // What sh prints over there.
            command.argv[2].contains("no git") ? .printed("", status: 127, stderr: "archipel: no git\n") : .printed("")
        }
        await #expect(throws: RemoteCommandError.programNotFound("git")) { try await git.fileDiffSize(path: "x", staged: false, in: folder) }
        await #expect(throws: RemoteCommandError.programNotFound("git")) { try await git.stage(["x"], in: folder) }
    }

    @Test func readsShortstat() {
        #expect(GitParser.shortstat(" 2 files changed, 10 insertions(+), 1 deletion(-)\n") == GitDiffStat(insertions: 10, deletions: 1))
        #expect(GitParser.shortstat(" 1 file changed, 1 deletion(-)\ncounted") == GitDiffStat(insertions: 0, deletions: 1))
        #expect(GitParser.shortstat("counted") == .zero)
    }

    private static func quoted(_ name: String) -> String {
        "'" + String(name.unicodeScalars.flatMap { $0 == "'" ? Array("'\\''".unicodeScalars) : [$0] }.reduce(into: String.UnicodeScalarView()) { $0.append($1) }) + "'"
    }
}
