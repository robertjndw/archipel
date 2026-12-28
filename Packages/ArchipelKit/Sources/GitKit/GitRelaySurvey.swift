import Foundation
import RemoteFolderKit

/// A branch or remote by its bytes. Two spellings of an accent are equal strings in Swift and
/// different branches in git.
struct GitRelayName: Hashable, Sendable {
    let text: String

    /// Nil for what git would not accept as part of a ref, and for names that begin like an option.
    init?(_ text: some StringProtocol) {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 1000, bytes.first != UInt8(ascii: "-"), bytes.last != UInt8(ascii: "."),
              !bytes.contains(where: { $0 <= 0x20 || $0 == 0x7F || "~^:?*[\\".utf8.contains($0) }),
              // A byte that was no text has become this one.
              !text.unicodeScalars.contains("\u{FFFD}")
        else { return nil }
        let parts = bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0.first != UInt8(ascii: ".") && !$0.reversed().starts(with: ".lock".utf8.reversed()) }) else { return nil }
        for (first, second) in zip(bytes, bytes.dropFirst()) {
            if first == UInt8(ascii: "."), second == UInt8(ascii: ".") { return nil }
            if first == UInt8(ascii: "@"), second == UInt8(ascii: "{") { return nil }
        }
        guard text != "@", text != "HEAD" else { return nil }
        self.text = String(text)
    }

    static func == (first: Self, second: Self) -> Bool { first.text.utf8.elementsEqual(second.text.utf8) }
    func hash(into hasher: inout Hasher) {
        for byte in text.utf8 { hasher.combine(byte) }
    }

    /// What follows `prefix`, compared by bytes.
    static func after(_ prefix: String, in ref: some StringProtocol) -> GitRelayName? {
        guard ref.utf8.starts(with: prefix.utf8) else { return nil }
        return GitRelayName(String(decoding: ref.utf8.dropFirst(prefix.utf8.count), as: UTF8.self))
    }
}

/// An object id. Nothing else ever stands in for one among the arguments of git.
func isGitObjectID(_ text: some StringProtocol) -> Bool {
    (text.utf8.count == 40 || text.utf8.count == 64)
        && text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) }
}

/// What a repository on a machine looks like, asked for in one round trip. All of it is the
/// machine's word.
struct GitRelaySurvey: Sendable {
    /// See `GitRelayApproval.repository`.
    var repository: String
    var isSHA256: Bool
    /// Nil when HEAD is detached.
    var branch: GitRelayName?
    /// Nil before the first commit.
    var head: String?
    /// The commits a shallow clone ends at.
    var shallow: [String]
    /// A clone that leaves out files until they are needed.
    var isPartial: Bool { config.contains { $0.key.hasPrefix("remote.") && $0.key.hasSuffix(".promisor") } }
    var hasPushHook: Bool
    /// Branch and upstream, without any file.
    var status: GitStatus
    /// The remote-tracking branches of all remotes, by what follows `refs/remotes/`.
    var tracking: [GitRelayName: String]
    /// The branch `refs/remotes/<remote>/HEAD` stands for, by remote.
    var defaultBranches: [GitRelayName: GitRelayName]
    private var config: [(key: String, value: String)]

    /// Room for some hundred thousand branches.
    private static let answerLimit = 32 << 20
    private static let refLimit = 200_000
    /// As long as a status may take on this Mac.
    static let timeout = GitProcess.localReadTimeout

    /// Fields end in a zero. The config comes last because its values end in one as well.
    private static let script = #"""
        command -v git >/dev/null 2>&1 || exit 127
        unset CDPATH
        common=$(git rev-parse --git-common-dir) || exit 1
        common=$(cd -- "$common" && pwd -P) || exit 1
        z() { printf '\000'; }
        printf 'archipel\000%s\000' "$common"
        git symbolic-ref -q HEAD; z
        git rev-parse -q --verify 'HEAD^{commit}'; z
        git rev-parse --show-object-format 2>/dev/null; z
        if [ "$(git rev-parse --is-shallow-repository)" = true ]; then cat "$common/shallow"; fi; z
        if [ -x "$(git rev-parse --git-path hooks/pre-push)" ]; then printf hook; fi; z
        if [ "$1" = status ]; then git status --porcelain=v2 --branch --untracked-files=no | grep '^# '; fi; z
        git for-each-ref --format='%(refname) %(objectname) %(symref)' "$2"; z
        git config -z --get-regexp '^remote\..*\.(url|pushurl|fetch|push|promisor)$|^remote\.pushdefault$|^push\.default$|^branch\..*\.(remote|pushremote|merge)$|^url\..*\.(insteadof|pushinsteadof)$'
        printf 'end\000'
        """#

    /// Without `withBranches` only `defaultBranches` is known of the remotes' branches. A repository can have
    /// tens of thousands, and looking for pull requests asks every minute.
    static func take(in place: RemotePath, withStatus: Bool, withBranches: Bool = true) async throws -> GitRelaySurvey {
        let output = try await GitRelayMachine.run(
            script, [withStatus ? "status" : "", withBranches ? "refs/remotes" : "refs/remotes/**/HEAD"], in: place, waitsForPATH: false, timeout: timeout, outputLimit: answerLimit
        )
        guard output.status == 0 else { throw GitError(command: "git", output: GitRelayMachine.readable(output)) }
        guard let survey = GitRelaySurvey(output.stdout, machine: place.machine) else { throw RemoteCommandError.unexpectedAnswer }
        return survey
    }

    init?(_ answer: Data, machine: UUID) {
        let fields = answer.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        // The last field is what follows the last zero, which is nothing.
        guard fields.count >= 11, fields[0] == "archipel", fields[fields.count - 2] == "end", fields[fields.count - 1].isEmpty else { return nil }
        guard fields[1].utf8.count <= 4096, let common = RemotePath(machine: machine, absolutePath: fields[1]) else { return nil }
        repository = common.absolutePath.hasSuffix("/.git") ? String(common.absolutePath.dropLast(5)) : common.absolutePath
        if repository.isEmpty { repository = "/" }

        func line(_ index: Int) -> String { fields[index].trimmingCharacters(in: .newlines) }
        branch = GitRelayName.after("refs/heads/", in: line(2))
        head = isGitObjectID(line(3)) ? line(3) : nil
        // An older git doesn't know the question and repeats it.
        isSHA256 = line(4) == "sha256" || head?.utf8.count == 64
        shallow = fields[5].split(separator: "\n").map(String.init).filter(isGitObjectID)
        hasPushHook = !fields[6].isEmpty
        status = GitParser.status(fields[7].split(separator: "\n").joined(separator: "\0"))

        let refs = fields[8].split(separator: "\n")
        guard refs.count <= Self.refLimit else { return nil }
        tracking = [:]
        defaultBranches = [:]
        for ref in refs {
            let columns = ref.split(separator: " ", omittingEmptySubsequences: false)
            guard columns.count == 3, isGitObjectID(columns[1]) else { continue }
            if columns[2].isEmpty {
                if let name = GitRelayName.after("refs/remotes/", in: columns[0]) { tracking[name] = String(columns[1]) }
            } else if columns[0].hasPrefix("refs/remotes/"), columns[0].hasSuffix("/HEAD"),
                      let remote = GitRelayName(columns[0].dropFirst("refs/remotes/".count).dropLast("/HEAD".count)) {
                defaultBranches[remote] = GitRelayName.after("refs/remotes/\(remote.text)/", in: columns[2])
            }
        }
        config = fields[9..<(fields.count - 2)].compactMap { entry in
            // A key without a value is one that counts as true, which means nothing for these.
            guard let end = entry.firstIndex(of: "\n") else { return nil }
            return (String(entry[..<end]), String(entry[entry.index(after: end)...]))
        }

        if let missing = status.goneUpstream, let branch, let remote = values("branch.\(branch.text).remote").last.flatMap({ GitRelayName($0) }),
           !tracking.keys.contains(where: { GitRelayName.after(remote.text + "/", in: $0.text) != nil }) {
            // As `GitClient.status` tells them apart.
            status.goneUpstream = nil
            status.pendingUpstream = missing
        }
    }

    private func values(_ key: String) -> [String] {
        config.filter { $0.key.utf8.elementsEqual(key.utf8) }.map(\.value)
    }

    // MARK: Remotes

    /// The configured remotes with an address, in the order of the config.
    var remotes: [GitRelayName] {
        var seen = Set<GitRelayName>()
        return config.compactMap { key, _ in
            guard key.hasPrefix("remote."), key.hasSuffix(".url") else { return nil }
            return GitRelayName(key.dropFirst("remote.".count).dropLast(".url".count))
        }.filter { seen.insert($0).inserted }
    }

    enum FetchSource: Equatable {
        case remote(GitRelayName)
        /// The upstream is a branch of the same repository.
        case itself
    }

    /// Which remote a plain `git fetch` asks.
    func fetchSource() throws -> FetchSource {
        if let branch, let configured = values("branch.\(branch.text).remote").last {
            if configured == "." { return .itself }
            guard let remote = GitRelayName(configured), remotes.contains(remote) else { throw Self.unknownRemote }
            return .remote(remote)
        }
        guard let remote = remotes.first(where: { $0.text == "origin" }) ?? (remotes.count == 1 ? remotes[0] : nil) else {
            throw GitError(message: remotes.isEmpty
                ? String(localized: "The repository has no remote to fetch from.")
                : String(localized: "This branch has no upstream, and none of the repository's remotes is named origin."))
        }
        return .remote(remote)
    }

    private static var unknownRemote: GitError {
        GitError(message: String(localized: "This branch's upstream isn't on one of the repository's remotes."))
    }

    /// The addresses as the config has them come first. The machine's `insteadOf` often puts a token
    /// in or names a mirror of its own, but it can also be what makes sense of an abbreviation.
    func address(of remote: GitRelayName, forPush: Bool) throws -> GitRelayAddress {
        let urls = values("remote.\(remote.text).url")
        let pushURLs = forPush ? values("remote.\(remote.text).pushurl") : []
        if forPush, max(pushURLs.count, pushURLs.isEmpty ? urls.count : 0) > 1 {
            throw GitError(message: String(localized: "\(remote.text) has several addresses to push to. Archipel can only push to one."))
        }
        guard let raw = pushURLs.first ?? urls.first else { throw Self.unknownRemote }
        let written = Result { () throws(GitRelayAddress.Refusal) in try GitRelayAddress(raw) }
        if case let .success(address) = written, address.host.contains(".") { return address }
        let rewritten = (forPush && pushURLs.isEmpty ? rewrite(raw, with: ".pushinsteadof") : nil) ?? rewrite(raw, with: ".insteadof")
        if let rewritten, let address = try? GitRelayAddress(rewritten) { return address }
        switch written {
        case let .success(address): return address
        case let .failure(refusal): throw GitRelayError.addressRefused(remote: remote.text, refusal)
        }
    }

    private func rewrite(_ url: String, with suffix: String) -> String? {
        let rules = config.filter { $0.key.hasPrefix("url.") && $0.key.hasSuffix(suffix) && !$0.value.isEmpty && url.utf8.starts(with: $0.value.utf8) }
        guard let rule = rules.max(by: { $0.value.utf8.count < $1.value.utf8.count }) else { return nil }
        return rule.key.dropFirst("url.".count).dropLast(suffix.count) + String(decoding: url.utf8.dropFirst(rule.value.utf8.count), as: UTF8.self)
    }

    /// The branches of `remote` that `git fetch` would follow there. Nil is all of them. A clone of
    /// a single branch names just that one. Refspecs that put something elsewhere are left to a terminal.
    func followedBranches(of remote: GitRelayName) -> Set<GitRelayName>? {
        var names = Set<GitRelayName>()
        for refspec in values("remote.\(remote.text).fetch") {
            let sides = refspec.drop { $0 == "+" }.split(separator: ":", omittingEmptySubsequences: false)
            guard sides.count == 2 else { continue }
            if sides[0] == "refs/heads/*", sides[1] == "refs/remotes/\(remote.text)/*" { return nil }
            if let source = GitRelayName.after("refs/heads/", in: sides[0]), GitRelayName.after("refs/remotes/\(remote.text)/", in: sides[1]) == source {
                names.insert(source)
            }
        }
        return names.isEmpty ? nil : names
    }

    /// The remote-tracking branches of `remote`. Another remote's name can begin with this one's.
    func trackingBranches(of remote: GitRelayName) -> [GitRelayName: String] {
        let nested = remotes.map(\.text).filter { $0.utf8.starts(with: (remote.text + "/").utf8) }
        var result: [GitRelayName: String] = [:]
        for (name, commit) in tracking where !nested.contains(where: { name.text.utf8.starts(with: ($0 + "/").utf8) }) {
            if let branch = GitRelayName.after(remote.text + "/", in: name.text) { result[branch] = commit }
        }
        return result
    }

    // MARK: Pushing

    struct PushPlan: Equatable {
        var remote: GitRelayName
        var destination: GitRelayName
        var setsUpstream: Bool
    }

    /// Where `GitClient.push` would push `branch` to. That runs a plain `git push` for a branch with an
    /// upstream, so `push.default` and the remotes set for pushing count.
    func pushPlan(for branch: GitRelayName) throws -> PushPlan {
        let plan: PushPlan
        if status.upstream != nil {
            let upstream = values("branch.\(branch.text).remote").last
            let target = values("branch.\(branch.text).pushremote").last ?? values("remote.pushdefault").last ?? upstream
            guard let target, let remote = GitRelayName(target), remotes.contains(remote) else { throw Self.unknownRemote }
            let merge = values("branch.\(branch.text).merge").last.flatMap { GitRelayName.after("refs/heads/", in: $0) }
            let isTriangular = target != upstream
            let destination: GitRelayName
            switch values("push.default").last {
            case "nothing":
                throw GitError(message: String(localized: "Git is set up on the machine to push nothing by default (push.default is nothing)."))
            case "upstream", "tracking":
                guard !isTriangular, let merge else { throw Self.unknownRemote }
                destination = merge
            case "current", "matching": destination = branch
            default:
                guard isTriangular || merge == branch else {
                    throw GitError(message: String(localized: "This branch is named \(branch.text), but its upstream is \(status.upstream ?? ""). Git doesn't push to a branch of another name by default. Rename the branch or change its upstream in a terminal."))
                }
                destination = branch
            }
            plan = PushPlan(remote: remote, destination: destination, setsUpstream: false)
        } else {
            let names = remotes.map(\.text)
            guard let name = GitClient.publishRemote(among: names, goneUpstream: status.goneUpstream ?? status.pendingUpstream),
                  let remote = GitRelayName(name)
            else {
                throw GitError(message: names.isEmpty
                    ? String(localized: "This branch has no upstream and the repository has no remote.")
                    : String(localized: "This branch has no upstream, and none of the repository's remotes is named origin. Push from a terminal to choose one."))
            }
            plan = PushPlan(remote: remote, destination: branch, setsUpstream: true)
        }
        // Gerrit, for one, wants refs/for/main, and refs/heads/main is where it must not go.
        guard values("remote.\(plan.remote.text).push").isEmpty else {
            throw GitError(message: String(localized: "\(plan.remote.text) has its own rules for what is pushed where, which Archipel can't follow for a repository on another machine."))
        }
        return plan
    }
}
