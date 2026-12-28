import Foundation
import RemoteFolderKit
import Synchronization

extension GitProcess {
    /// One machine must not use up the slots of another, nor those of this Mac.
    private static let machineLimiters = Mutex<[UUID: ProcessLimiter]>([:])

    /// Git on a machine reads that machine's config and environment, and nothing of this Mac's.
    private static func machineEnvironment(readOnly: Bool, extra: [String: String]) -> [String: String?] {
        var environment: [String: String?] = [
            // Nobody sits there to answer. An empty askpass counts as one and keeps the others out.
            "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "", "SSH_ASKPASS_REQUIRE": "never", "GCM_INTERACTIVE": "never",
            // The same for the passphrase of a key that signs. ssh before 8.4 doesn't know the variable
            // above and goes by whether there is a display.
            "SSH_ASKPASS": nil, "DISPLAY": nil, "WAYLAND_DISPLAY": nil, "GPG_TTY": nil,
            // English messages, which some callers look into, with file names and hooks left in the
            // user's own encoding.
            "LC_ALL": nil, "LANGUAGE": nil, "LC_MESSAGES": "C",
        ]
        if readOnly { environment["GIT_OPTIONAL_LOCKS"] = "0" }
        return environment.merging(extra) { $1 }
    }

    /// What a machine may send for one command.
    struct MachineLimits: Sendable {
        /// More than the status of any repository worth showing, and than both versions of the
        /// largest file a diff is shown for.
        var bytes = 16 << 20
        /// Lines or paths. Past this each would still be small, and showing them would bring this
        /// Mac to a halt.
        var entries = 200_000

        static let list = MachineLimits()
        static let diff = MachineLimits(entries: 2_000_000)
    }

    static func runRemotely(
        _ arguments: [String], in folder: RemotePath, readOnly: Bool, environment extra: [String: String] = [:], stdin: Data = Data(),
        timeout: Duration?, limits: MachineLimits = .list
    ) async throws -> Output {
        let command = RemoteCommand(
            ["git", "-c", "core.quotepath=false"] + (try translated(arguments, for: folder)), in: folder.absolutePath,
            environment: machineEnvironment(readOnly: readOnly, extra: extra), stdin: stdin, timeout: timeout, outputLimit: limits.bytes
        )
        return try await run(command, on: folder.machine, readOnly: readOnly, limits: limits)
    }

    /// Runs `script` with sh in `folder`, for what takes several commands and should be one round trip.
    /// `g` is git there, and `top` goes to the top of the repository.
    static func runScript(
        _ script: String, _ arguments: [String], in folder: URL, readOnly: Bool = true, stdin: Data = Data(), limits: MachineLimits = .list
    ) async throws -> Output {
        guard let folder = RemotePath(folder) else { throw RemoteFolderError() }
        var environment = machineEnvironment(readOnly: readOnly, extra: [:])
        // `cd` would search it.
        environment["CDPATH"] = .some(nil)
        let command = RemoteCommand(
            ["/bin/sh", "-c", scriptStart + script, "archipel"] + (try translated(arguments, for: folder)), in: folder.absolutePath,
            environment: environment, stdin: stdin, timeout: readOnly ? localReadTimeout : nil, outputLimit: limits.bytes
        )
        return try await run(command, on: folder.machine, readOnly: readOnly, limits: limits)
    }

    private static let missingGit = "archipel: no git"

    /// `--show-cdup` and not `--show-toplevel`: `$()` would cut a line break off the end of a name.
    private static let scriptStart = """
        command -v git >/dev/null 2>&1 || { echo '\(missingGit)' >&2; exit 127; }
        g() { git -c core.quotepath=false "$@"; }
        top() { up=$(g rev-parse --show-cdup) && cd -P -- "${up:-.}"; }

        """

    private static func translated(_ arguments: [String], for folder: RemotePath) throws -> [String] {
        try arguments.map { argument throws(RemoteFolderError) in try RemotePath.argument(argument, on: folder.machine) }
    }

    private static func run(_ command: RemoteCommand, on machine: UUID, readOnly: Bool, limits: MachineLimits) async throws -> Output {
        var command = command
        let limiter = machineLimiters.withLock { limiters in
            let limiter = limiters[machine] ?? ProcessLimiter(limit: 8)
            limiters[machine] = limiter
            return limiter
        }
        // A task of its own, because cancelling the caller must not stop git halfway, as with a
        // local command.
        return try await Task {
            await limiter.acquire()
            defer { limiter.release() }
            // As on this Mac: a write can run hooks and filters, which need the user's PATH.
            if let path = await RemoteCommandRunners.searchPATH(on: machine, waiting: !readOnly) { command.environment["PATH"] = path }
            do {
                return try await output(of: command, on: machine, limits: limits)
            } catch RemoteCommandError.programNotFound {
                // It can be one that only the user's PATH leads to.
                guard command.environment["PATH"] == nil, let path = await RemoteCommandRunners.searchPATH(on: machine, waiting: true) else { throw RemoteCommandError.programNotFound("git") }
                command.environment["PATH"] = path
                return try await output(of: command, on: machine, limits: limits)
            }
        }.value
    }

    private static func output(of command: RemoteCommand, on machine: UUID, limits: MachineLimits) async throws -> Output {
        let output = try await RemoteCommandRunners.run(command, on: machine)
        guard output.stdout.lazy.filter({ $0 == 0 || $0 == UInt8(ascii: "\n") }).count <= limits.entries else { throw RemoteCommandError.outputTooLarge }
        let stderr = readable(output.stderr)
        // A Mac without the developer tools has a git that only says so.
        if output.status != 0, stderr.hasPrefix("xcode-select:") || stderr.hasPrefix(missingGit) { throw RemoteCommandError.programNotFound("git") }
        return Output(status: output.status, stdout: String(decoding: output.stdout, as: UTF8.self), stderr: stderr)
    }

    /// Error messages end up in front of the user. Line breaks and tabs stay, which the messages of
    /// `switch` and `worktree add` are taken apart by.
    static func readable(_ stderr: Data) -> String {
        let half = 8 << 10
        // Both ends: a hook can print a lot before git gets to say what went wrong.
        let shown = stderr.count > 2 * half ? stderr.prefix(half) + Data("\n...\n".utf8) + stderr.suffix(half) : stderr
        var result = String.UnicodeScalarView()
        for scalar in String(decoding: shown, as: UTF8.self).unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar == "\n" || scalar == "\t": result.append(scalar)
            case .control, .format, .lineSeparator, .paragraphSeparator: break
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}

// MARK: - Operations that look at the disk or take several commands

extension GitClient {
    /// What a refresh of `GitWorktreeState` wants to know.
    struct MachineSnapshot: Sendable {
        var status: GitStatus
        var remotes: [GitConfiguredRemote]
        /// See `GitClient.originDefaultBranch`.
        var defaultBranch: String?
        /// Nil when it was not asked for, and on a branch without commits.
        var diffStat: GitDiffStat?
    }

    /// Everything a poll needs in one round trip. The commands about the upstream are what
    /// `status(in:)` adds only when the upstream is missing. Here they cost less than asking again.
    func machineSnapshot(in folder: URL, countsLines: Bool) async throws -> MachineSnapshot {
        let markers = GitUnfinishedOperation.allCases.flatMap(\.markers).joined(separator: " ")
        let script = #"""
            g status --porcelain=v2 -z --branch --untracked-files=all || exit
            printf '\000'
            g remote -v
            printf '\000'
            branch=$(g symbolic-ref -q HEAD)
            remote=$(g config --get "branch.${branch#refs/heads/}.remote")
            if [ -n "$remote" ] && [ "$remote" != . ] && [ -z "$(g for-each-ref --count=1 "refs/remotes/$remote/")" ]; then printf none; fi
            printf '\000'
            if [ "$1" = 1 ]; then g diff --shortstat --no-color --no-ext-diff --no-textconv --no-renames HEAD -- 2>/dev/null && printf counted; fi
            printf '\000'
            dir=$(g rev-parse --git-dir) || exit
            for marker in \#(markers); do
              if [ -e "$dir/$marker" ]; then printf %s "$marker"; break; fi
            done
            printf '\000'
            if [ -f "$dir/MERGE_HEAD" ] && [ -f "$dir/MERGE_MSG" ]; then head -c 65536 "$dir/MERGE_MSG" | tr -d '\000'; fi
            printf '\000'
            g symbolic-ref -q refs/remotes/origin/HEAD
            printf '\000'
            g config -z --get-regexp '\#(GitPushConfiguration.pattern)' || :
            """#
        let output = try await self.script(script, [countsLines ? "1" : "0"], in: folder)
        guard let (head, rest) = GitParser.cutAtEmptyField(output) else { throw RemoteCommandError.unexpectedAnswer }
        let fields = Substring(rest).unicodeScalars.split(separator: "\0", omittingEmptySubsequences: false).map { GitParser.string($0) }
        // The config comes last because it ends every value in a zero of its own.
        guard fields.count >= 7 else { throw RemoteCommandError.unexpectedAnswer }
        var status = GitParser.status(head)
        if let missing = status.goneUpstream, fields[1] == "none" {
            status.goneUpstream = nil
            status.pendingUpstream = missing
        }
        if let branch = status.branch, status.upstream != nil {
            status.upstreamIsBase = GitPushConfiguration(entries: fields[6...]).upstreamIsOnlyTheBase(of: branch)
        }
        status.unfinishedOperation = GitUnfinishedOperation(marker: fields[3])
        if status.unfinishedOperation == .merge { status.mergeMessage = GitParser.preparedMessage(fields[4]) }
        return MachineSnapshot(
            status: status, remotes: GitParser.remotes(fields[0]), defaultBranch: GitParser.defaultBranch(fields[5]),
            diffStat: fields[2].hasSuffix("counted") ? GitParser.shortstat(fields[2]) : nil
        )
    }

    /// Runs git with `paths` behind `arguments`, as often as it takes. They go over stdin, and through
    /// `xargs` because `--pathspec-from-file` only came with git 2.25, and to `git rm` with 2.26.
    func runOnMachine(_ arguments: [String], paths: [String], in folder: URL) async throws {
        guard !paths.isEmpty else { return }
        let list = pathspecs(paths).reduce(into: Data()) { $0 += Data($1.utf8) + [0] }
        // xargs on a Mac makes a 1 of whatever git failed with. None of these commands has a hook.
        let result = try await GitProcess.retryingIndexLock(failsWithoutHooks: true) {
            try await GitProcess.runScript(#"xargs -0 git -c core.quotepath=false "$@""#, arguments + ["--"], in: folder, readOnly: false, stdin: list)
        }
        guard result.status == 0 else { throw GitError(command: "git", output: result) }
    }

    /// The working tree against the index, or the whole file when it is untracked. Nil when there is no
    /// such file.
    func machineDiff(ofUnstaged path: String, options: [String], limits: GitProcess.MachineLimits, in folder: URL) async throws -> String? {
        // `diff --no-index` exits with 1 for "the files differ".
        let script = #"""
            path=$1 spec=":(top,literal)$1"
            shift
            tracked=$(g ls-files -- "$spec") || exit
            if [ -n "$tracked" ]; then printf 'diff\000'; g diff "$@" -- "$spec"; exit; fi
            top || exit
            if [ -L "$path" ]; then printf 'link\000'; readlink "./$path"
            elif [ -d "$path" ]; then if [ -e "$path/.git" ]; then printf 'repository\000'; else printf 'folder\000'; fi
            elif [ -f "$path" ]; then
              printf 'diff\000'
              g diff "$@" --no-index -- /dev/null "$path"
              s=$?
              [ "$s" = 1 ] || exit "$s"
            else printf 'missing\000'; fi
            """#
        let scalars = try await self.script(script, [path] + options, in: folder, limits: limits).unicodeScalars
        guard let end = scalars.firstIndex(of: "\0") else { throw RemoteCommandError.unexpectedAnswer }
        let rest = scalars[scalars.index(after: end)...]
        switch String(scalars[..<end]) {
        case "diff": return String(rest)
        // The line break is readlink's.
        case "link": return Self.linkDiff(path, target: String(rest.dropLast()))
        case "repository": throw Self.folderRefusal(path, isRepository: true)
        case "folder": throw Self.folderRefusal(path, isRepository: false)
        case "missing": return nil
        default: throw RemoteCommandError.unexpectedAnswer
        }
    }

    /// `ls` because `stat` takes other options on every system. It gives a symlink's own size.
    func machineFileDiffSize(path: String, staged: Bool, in folder: URL) async throws -> Int64 {
        let script = #"""
            top || exit
            g cat-file -s ":0:$1" 2>/dev/null || echo 0
            if [ "$2" = 1 ]; then g cat-file -s "HEAD:$1" 2>/dev/null || echo 0
            else ls -dn -- "$1" 2>/dev/null | { read -r _ _ _ _ size _; echo "${size:-0}"; }; fi
            """#
        let sizes = try await self.script(script, [path, staged ? "1" : "0"], in: folder).split(separator: "\n").map { Int64($0) }
        guard sizes.count == 2, let index = sizes[0], let other = sizes[1] else { throw RemoteCommandError.unexpectedAnswer }
        return max(index, other)
    }

    /// The staged diff of `path` by itself and, if it was renamed, its old name. The diff then has to
    /// be asked for again with both.
    func machineStagedDiff(of path: String, options: [String], limits: GitProcess.MachineLimits, in folder: URL) async throws -> (origin: String?, diff: String) {
        let script = #"""
            spec=":(top,literal)$1"
            shift
            g diff --cached --name-status -z -M --diff-filter=R || exit
            printf '\000'
            g diff "$@" --cached -M -- "$spec"
            """#
        let output = try await self.script(script, [path] + options, in: folder, limits: limits)
        guard let (renames, diff) = GitParser.cutAtEmptyField(output) else { throw RemoteCommandError.unexpectedAnswer }
        return (GitParser.renameOrigin(of: path, in: renames), diff)
    }

    /// Cut off over there after `maxBytes`, so that a huge diff does not cross the network. Empty when
    /// `needsHead` and the branch has no commits.
    func machineOutput(of arguments: [String], needsHead: Bool, maxBytes: Int, in folder: URL) async throws -> String {
        // Git's own exit code takes the detour over descriptor 3, since a pipe ends with that of
        // `head`. 141 is git having been cut off.
        let script = #"""
            max=$1 needs=$2
            shift 2
            if [ "$needs" = 1 ]; then
              g rev-parse --verify -q HEAD >/dev/null
              case $? in 0) ;; 1) exit 0 ;; *) exit 128 ;; esac
            fi
            exec 4>&1
            s=$({ { g "$@"; echo $? >&3; } | head -c "$max" >&4; } 3>&1)
            [ "$s" = 141 ] || exit "$s"
            """#
        return try await self.script(script, [String(maxBytes), needsHead ? "1" : "0"] + arguments, in: folder, limits: .diff)
    }

    /// Those of `paths` that HEAD has or that are staged as an addition.
    func machineKnownPaths(among paths: [String], in folder: URL) async throws -> [String] {
        // `ls-tree` fails on a branch without commits, where nothing is in HEAD.
        GitParser.paths(try await script(#"""
            top || exit
            g ls-tree -r -z --name-only HEAD -- "$@" 2>/dev/null
            g --literal-pathspecs diff --cached --name-only -z --diff-filter=A -- "$@"
            """#, paths, in: folder))
    }

    // MARK: Checkpoints

    /// `snapshotCheckpoint` in one round trip. Until the ref is set there are only loose objects, so a
    /// connection that breaks leaves a whole snapshot or none, and doing it again is safe.
    func machineSnapshotCheckpoint(ref: String, message: String, in folder: URL) async throws -> String {
        // `cp -p` because git goes by the index's own time to tell which files may have changed right
        // after they were staged. A copy that looks newer would hide such a change.
        let script = #"""
            index=$(g rev-parse --git-path index) || exit
            scratch=$(mktemp -d "${TMPDIR:-/tmp}/archipel-snapshot.XXXXXX") || exit
            trap 'rm -rf "$scratch"' EXIT
            trap 'exit 129' HUP INT TERM
            if [ -f "$index" ]; then cp -p "$index" "$scratch/index" || exit; fi
            GIT_INDEX_FILE=$scratch/index
            export GIT_INDEX_FILE
            g add -A >&2 || exit
            tree=$(g write-tree) || exit
            head=$(g rev-parse --verify -q 'HEAD^{commit}')
            case $? in 0|1) ;; *) exit 128 ;; esac
            GIT_AUTHOR_NAME=$3 GIT_AUTHOR_EMAIL=$4 GIT_COMMITTER_NAME=$3 GIT_COMMITTER_EMAIL=$4
            export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
            commit=$(g commit-tree "$tree" ${head:+-p "$head"} -m "$2") || exit
            g update-ref "$1" "$commit" || exit
            echo "$commit"
            """#
        let identity = Self.snapshotIdentity
        return try Self.commitID(try await self.script(
            script, [ref, message, identity["GIT_AUTHOR_NAME"]!, identity["GIT_AUTHOR_EMAIL"]!], in: folder, readOnly: false
        ))
    }

    /// `commitCheckpoint` in one round trip. Doing it again after a connection broke is safe: with the
    /// commit made there is nothing left to commit, and HEAD is the answer.
    func machineCommitCheckpoint(message: String, in folder: URL) async throws -> String {
        let script = #"""
            g add -A >&2 || exit
            g diff --cached --quiet
            case $? in 0) ;; 1) g commit -F - >&2 || exit ;; *) exit 128 ;; esac
            g rev-parse --verify -q 'HEAD^{commit}' || printf none
            """#
        let result = try await GitProcess.runScript(script, [], in: folder, readOnly: false, stdin: Data(message.utf8))
        guard result.status == 0 else { throw GitError(machineCommitFailure: result) }
        if result.stdout == "none" { throw GitError(message: String(localized: "There is nothing to commit yet.")) }
        return try Self.commitID(result.stdout)
    }

    /// Ends up in the prompts of agents, so it has to be an id and nothing else.
    private static func commitID(_ output: String) throws -> String {
        let id = output.trimmingCharacters(in: .newlines)
        guard [40, 64].contains(id.utf8.count), id.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) })
        else { throw RemoteCommandError.unexpectedAnswer }
        return id
    }

    func machineObstacleToCommitting(in folder: URL) async throws -> String? {
        let script = #"""
            for marker in "$@"; do
              path=$(g rev-parse --git-path "$marker") || exit
              if [ -e "$path" ]; then printf %s "$marker"; exit 0; fi
            done
            status=$(g status --porcelain=v1) || exit
            [ -z "$status" ] || printf changes
            """#
        let operations = Self.operationsBlockingCommits
        let output: String
        do {
            output = try await self.script(script, operations.map(\.marker), in: folder)
        } catch is GitError {
            return String(localized: "The state of the worktree couldn't be read.")
        }
        if let operation = operations.first(where: { $0.marker == output }) { return String(localized: "The worktree is in the middle of \(operation.name).") }
        switch output {
        case "": return nil
        case "changes": return String(localized: "The worktree has changes that aren't committed.")
        default: throw RemoteCommandError.unexpectedAnswer
        }
    }

    /// All or none of them, as one transaction.
    func machineDeleteRefs(under prefix: String, in folder: URL) async throws {
        try await script(#"""
            refs=$(g for-each-ref --format='delete %(refname)' "$1") || exit
            [ -z "$refs" ] || printf '%s\n' "$refs" | g update-ref --stdin
            """#, [prefix], in: folder, readOnly: false)
    }

    /// The message goes over stdin, where it can have any length.
    func commitOnMachine(message: String, in folder: URL) async throws {
        guard let place = RemotePath(folder) else { throw RemoteFolderError() }
        let result: GitProcess.Output
        do {
            result = try await GitProcess.runRemotely(["commit", "-F", "-"], in: place, readOnly: false, stdin: Data(message.utf8), timeout: nil)
        } catch RemoteCommandError.programNotFound(let name) {
            throw RemoteCommandError.programNotFound(name)
        } catch RemoteCommandError.folderNotFound(let path) {
            throw RemoteCommandError.folderNotFound(path)
        } catch {
            throw GitCommitOutcomeUnknownError(reason: error.localizedDescription)
        }
        guard result.status == 0 else { throw GitError(machineCommitFailure: result) }
    }

    @discardableResult
    func script(
        _ script: String, _ arguments: [String], in folder: URL, readOnly: Bool = true, stdin: Data = Data(), limits: GitProcess.MachineLimits = .list
    ) async throws -> String {
        let result = try await GitProcess.runScript(script, arguments, in: folder, readOnly: readOnly, stdin: stdin, limits: limits)
        guard result.status == 0 else { throw GitError(command: "git", output: result) }
        return result.stdout
    }
}

/// The machine stopped answering around the time it was committing. Whoever shows this must not say
/// that the commit failed.
public struct GitCommitOutcomeUnknownError: Error, Equatable, Sendable, LocalizedError {
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public var errorDescription: String? {
        reason + " " + String(localized: "The commit may have been made all the same. The list of changes shows it once the machine answers again.")
    }
}

extension GitError {
    /// Two failures that git explains at length, or not at all, and that have to be put right over there.
    init(machineCommitFailure output: GitProcess.Output) {
        let stderr = output.stderr
        // A hook can print any of the words about signing, but not make git end with this line.
        let isSigning = stderr.contains("fatal: failed to write commit object")
            && ["sign", "Load key", "public key", "private key", "passphrase", "gpg"].contains(where: stderr.contains)
        if stderr.contains("tell me who you are") {
            self.init(message: String(localized: """
                Git on the machine doesn't know who you are. Set your name and email there, then commit again:
                git config --global user.name "Your Name"
                git config --global user.email "you@example.com"
                """))
        } else if isSigning {
            let details = stderr.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("fatal: ") }.prefix(5).joined(separator: "\n")
            self.init(message: String(localized: "The machine couldn't sign the commit. Archipel can't ask for a passphrase there, so a locked key has to be unlocked on the machine first.") + "\n" + details)
        } else {
            var output = output
            output.stdout = GitProcess.readable(Data(output.stdout.utf8))
            self.init(commitFailure: output)
        }
    }
}

extension GitParser {
    /// Splits at the first field with nothing in it, which no list of paths has.
    static func cutAtEmptyField(_ output: String) -> (String, String)? {
        let bytes = output.utf8
        var previous: UInt8 = 0
        var index = bytes.startIndex
        while index != bytes.endIndex {
            let byte = bytes[index]
            let next = bytes.index(after: index)
            if byte == 0, previous == 0 { return (String(output.unicodeScalars[..<index]), String(output.unicodeScalars[next...])) }
            previous = byte
            index = next
        }
        return nil
    }

    /// Parses `git diff --shortstat` in English: ` 2 files changed, 3 insertions(+), 1 deletion(-)`,
    /// where a count of zero is left out.
    static func shortstat(_ output: String) -> GitDiffStat {
        var stat = GitDiffStat.zero
        for part in output.split(separator: ",") {
            let words = part.split(separator: " ")
            guard words.count > 1, let count = Int(words[0]) else { continue }
            if words[1].hasPrefix("insertion") { stat.insertions = count }
            if words[1].hasPrefix("deletion") { stat.deletions = count }
        }
        return stat
    }
}
