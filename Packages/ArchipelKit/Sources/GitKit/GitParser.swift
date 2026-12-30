import Foundation
import RemoteFolderKit

/// Works on unicode scalars rather than Characters: a path that starts with a combining mark
/// would otherwise fuse with the preceding NUL or space into one grapheme and break the split.
enum GitParser {
    typealias Scalars = Substring.UnicodeScalarView

    /// Parses `git status --porcelain=v2 -z --branch`.
    static func status(_ output: String) -> GitStatus {
        var result = GitStatus.empty
        var fields = output.unicodeScalars.split(separator: "\0").makeIterator()
        var hasCounts = false
        var isUnborn = false

        while let field = fields.next() {
            guard let type = field.first else { continue }
            switch type {
            case "#":
                if let commit = field.dropPrefix("# branch.oid ") {
                    isUnborn = commit == "(initial)"
                } else if let head = field.dropPrefix("# branch.head ") {
                    result.branch = head == "(detached)" ? nil : head
                } else if let upstream = field.dropPrefix("# branch.upstream ") {
                    result.upstream = upstream
                } else if let counts = field.dropPrefix("# branch.ab ") {
                    hasCounts = true
                    let parts = counts.split(separator: " ")
                    if parts.count == 2, parts[0].hasPrefix("+"), parts[1].hasPrefix("-"),
                       let ahead = Int(parts[0].dropFirst()), let behind = Int(parts[1].dropFirst()) {
                        result.ahead = ahead
                        result.behind = behind
                    }
                }
            case "1", "2":
                // The path is everything after the fixed columns, so it may contain spaces.
                guard let (columns, path) = split(field, fixedFields: type == "1" ? 8 : 9),
                      columns[1].count == 2 else { continue }
                let original = type == "2" ? fields.next().map(string) : nil
                for (code, isStaged) in zip(columns[1], [true, false]) where code != "." {
                    guard let kind = kind(for: code) else { continue }
                    let carriesOrigin = kind == .renamed || kind == .copied
                    let change = GitFileChange(
                        path: path, originalPath: carriesOrigin ? original : nil, kind: kind,
                        submodule: submodule(columns[2], kind: kind, isStaged: isStaged)
                    )
                    if isStaged { result.staged.append(change) } else { result.unstaged.append(change) }
                }
            case "u":
                if let (_, path) = split(field, fixedFields: 10) {
                    result.unstaged.append(GitFileChange(path: path, kind: .conflicted))
                }
            case "?":
                result.unstaged.append(GitFileChange(path: string(field.dropFirst(2)), kind: .untracked))
            default:
                break
            }
        }
        // git still names a configured upstream whose branch does not exist, but has nothing to
        // count against and leaves `branch.ab` out. Read as a plain upstream, that is "0 ahead,
        // 0 behind": up to date with a branch that is not there.
        if !hasCounts, let upstream = result.upstream {
            // A branch without a commit cannot have been pushed and then deleted: this is the
            // clone of an empty repository. With commits, status alone cannot tell the two apart,
            // and `GitClient` looks at the remote before it settles on "gone".
            if isUnborn { result.pendingUpstream = upstream } else { result.goneUpstream = upstream }
            result.upstream = nil
        }
        return result
    }

    static func summary(_ output: String) -> GitSummary {
        GitSummary(status(output))
    }

    /// Parses NUL-separated `ls-files -z` output.
    static func paths(_ output: String) -> [String] {
        output.unicodeScalars.split(separator: "\0").map { string($0) }
    }

    /// Parses `git worktree list --porcelain -z`: NUL-terminated lines, records separated by an empty line.
    /// The worktrees are on the machine `repository` is on.
    static func worktrees(_ output: String, of repository: URL, separator: Unicode.Scalar = "\0") -> [GitWorktreeEntry] {
        var entries: [GitWorktreeEntry] = []
        // git lists the main one first, whether or not its path can be used here.
        var isFirst = true
        var path: String?
        var branch: String?
        var isLocked = false
        var lockReason: String?
        var isPrunable = false
        var isBare = false

        func flush() {
            if let path, let url = RemotePath.folder(at: path, sameMachineAs: repository) {
                entries.append(GitWorktreeEntry(
                    path: url,
                    branch: branch,
                    isMain: isFirst,
                    isLocked: isLocked,
                    lockReason: lockReason,
                    isPrunable: isPrunable,
                    isBare: isBare
                ))
            }
            if path != nil { isFirst = false }
            path = nil
            branch = nil
            isLocked = false
            lockReason = nil
            isPrunable = false
            isBare = false
        }

        for line in output.unicodeScalars.split(separator: separator, omittingEmptySubsequences: false) {
            if line.isEmpty {
                flush()
            } else if let value = line.dropPrefix("worktree ") {
                flush()
                path = value
            } else if let ref = line.dropPrefix("branch ") {
                branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            } else if line.elementsEqual("locked".unicodeScalars) {
                isLocked = true
            } else if let reason = line.dropPrefix("locked ") {
                isLocked = true
                lockReason = reason
            } else if line.elementsEqual("prunable".unicodeScalars) || line.dropPrefix("prunable ") != nil {
                isPrunable = true
            } else if line.elementsEqual("bare".unicodeScalars) {
                isBare = true
            }
        }
        flush()
        return entries
    }

    /// Parses `N...`, or `S` and what is new in the submodule's folder: `C` its commit, `M` and `U`
    /// files. The index only ever holds a commit.
    private static func submodule(_ column: Scalars, kind: GitChangeKind, isStaged: Bool) -> GitSubmoduleChange? {
        guard column.first == "S", kind == .modified || kind == .deleted else { return nil }
        return isStaged || kind == .deleted || column.contains("C") ? .commit : .content
    }

    private static func kind(for code: Unicode.Scalar) -> GitChangeKind? {
        switch code {
        case "M": .modified
        case "A": .added
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "T": .typeChanged
        case "U": .conflicted
        default: nil
        }
    }

    private static func split(_ field: Scalars, fixedFields: Int) -> ([Scalars], String)? {
        let parts = field.split(separator: " ", maxSplits: fixedFields, omittingEmptySubsequences: false)
        guard parts.count == fixedFields + 1 else { return nil }
        return (Array(parts.prefix(fixedFields)), string(parts[fixedFields]))
    }

    static func string(_ scalars: Scalars) -> String {
        String(String.UnicodeScalarView(scalars))
    }
}

extension Substring.UnicodeScalarView {
    func dropPrefix(_ prefix: String) -> String? {
        guard starts(with: prefix.unicodeScalars) else { return nil }
        return String(String.UnicodeScalarView(dropFirst(prefix.unicodeScalars.count)))
    }
}
