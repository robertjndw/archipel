import Foundation

/// A permission request from an agent, reduced to what the policy and the UI need.
public struct PermissionAsk: Sendable, Equatable, Identifiable {
    /// Unique per request within a session.
    public var id: String
    /// The run's agent session that asked.
    public var sessionID: UUID
    public var toolKind: PermissionToolKind
    /// What the agent says it wants to do, for the UI.
    public var title: String
    /// Absolute paths the call touches, as the agent reported them. Empty when it reported none.
    public var paths: [String]
    public var options: [PermissionAskOption]

    public init(
        id: String,
        sessionID: UUID,
        toolKind: PermissionToolKind,
        title: String,
        paths: [String],
        options: [PermissionAskOption]
    ) {
        self.id = id
        self.sessionID = sessionID
        self.toolKind = toolKind
        self.title = title
        self.paths = paths
        self.options = options
    }
}

public enum PermissionToolKind: String, Sendable, Equatable, CaseIterable {
    case read, edit, delete, move, search, execute, think, fetch, switchMode, other
}

public struct PermissionAskOption: Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: PermissionOptionKind
    public var name: String

    public init(id: String, kind: PermissionOptionKind, name: String) {
        self.id = id
        self.kind = kind
        self.name = name
    }
}

public enum PermissionOptionKind: String, Sendable, Equatable, CaseIterable {
    case allowOnce, allowAlways, rejectOnce, rejectAlways, other
}

public enum PermissionDecision: Sendable, Equatable {
    /// Answer with this option, without asking the user.
    case answer(optionID: String)
    /// Queue it for the user.
    case askUser
}

/// Decides which permission requests the app may answer by itself during an unattended run.
///
/// Conservative and pure: any doubt means `.askUser`, because a wrong "allow" lets an unattended
/// agent do something the user never agreed to. The policy only ever picks one-shot options
/// (`allowOnce`, `rejectOnce`). A standing grant ("always allow") would widen what the agent may do
/// for the rest of the session without anyone seeing it, so those are never chosen automatically.
public enum PermissionPolicy {
    public static func decide(
        _ ask: PermissionAsk,
        role: RunRole,
        taskKind: TaskKind?,
        autonomy: RunAutonomy,
        worktree: URL
    ) -> PermissionDecision {
        decide(ask, role: role, taskKind: taskKind, autonomy: autonomy) { path, allowingGitDirectory, allowingRoot in
            isInside(path, worktree: worktree, allowingGitDirectory: allowingGitDirectory, allowingRoot: allowingRoot)
        }
    }

    /// Whether the answer depends on where `ask.paths` lead.
    static func dependsOnPlaces(_ ask: PermissionAsk, autonomy: RunAutonomy) -> Bool {
        guard autonomy != .askEverything, !ask.paths.isEmpty else { return false }
        return switch ask.toolKind {
        case .read, .search, .edit, .delete, .move: true
        case .execute, .think, .fetch, .switchMode, .other: false
        }
    }

    /// For a worktree on another machine. Only that machine can say where a path leads, so `places` has
    /// what it said about the root and then each of `ask.paths`, nil for one it couldn't follow. Empty
    /// when it wasn't asked.
    public static func decide(
        _ ask: PermissionAsk,
        role: RunRole,
        taskKind: TaskKind?,
        autonomy: RunAutonomy,
        places: [[String]?]
    ) -> PermissionDecision {
        let known = places.count == ask.paths.count + 1 ? Dictionary(zip(ask.paths, places.dropFirst())) { first, _ in first } : [:]
        return decide(ask, role: role, taskKind: taskKind, autonomy: autonomy) { path, allowingGitDirectory, allowingRoot in
            guard let root = places.first ?? nil, let target = known[path] ?? nil else { return false }
            return isInside(target, root: root, allowingGitDirectory: allowingGitDirectory, allowingRoot: allowingRoot)
        }
    }

    private static func decide(
        _ ask: PermissionAsk,
        role: RunRole,
        taskKind: TaskKind?,
        autonomy: RunAutonomy,
        isInside: (_ path: String, _ allowingGitDirectory: Bool, _ allowingRoot: Bool) -> Bool
    ) -> PermissionDecision {
        // The user asked to see everything, so nothing is answered on their behalf.
        guard autonomy != .askEverything else { return .askUser }

        switch ask.toolKind {
        case .switchMode, .execute, .fetch, .other:
            // switchMode: accepting can move the agent into a more permissive mode.
            // execute/fetch: the agent's own mode already runs the commands it considers safe, so
            //   one it still asks about deserves a look; this is what catches push, merge and
            //   pull-request commands.
            // other: too little is known to judge it.
            return .askUser

        case .think:
            // Reasoning touches nothing.
            return answer(ask, with: .allowOnce)

        case .read, .search:
            // An agent's own mode reads freely, so a read it asks about is unusual. Inside the
            // worktree (its `.git` included) that is harmless; anything else on the disk, such as
            // keys and tokens, is the user's call. So is a read that does not say what it reads:
            // with no path there is nothing to have checked.
            guard !ask.paths.isEmpty,
                  ask.paths.allSatisfy({ isInside($0, true, true) })
            else { return .askUser }
            return answer(ask, with: .allowOnce)

        case .edit, .delete, .move:
            guard role == .worker, taskKind == .write else {
                // Planner, reviewer and read-only workers must not change anything.
                return answer(ask, with: .rejectOnce)
            }
            // Empty paths mean the agent did not say what it touches, so there is nothing to verify.
            guard !ask.paths.isEmpty, ask.paths.allSatisfy({ isInside($0, false, false) }) else {
                return .askUser
            }
            // A move has two ends. With one reported, the other could be anywhere.
            if ask.toolKind == .move, ask.paths.count < 2 { return .askUser }
            return answer(ask, with: .allowOnce)
        }
    }

    private static func answer(_ ask: PermissionAsk, with kind: PermissionOptionKind) -> PermissionDecision {
        guard let option = ask.options.first(where: { $0.kind == kind }) else { return .askUser }
        return .answer(optionID: option.id)
    }

    /// Whether `path` is a place a worker may edit unprompted: inside `worktree`, excluding its `.git`.
    ///
    /// This is the one check between an unattended agent and the rest of the disk, so every doubt
    /// resolves to false. Paths are resolved physically (symlinks and `..` applied in order, so
    /// `link/../x` follows the link first, as the kernel would) and compared component-wise.
    public static func isInside(_ path: String, worktree: URL) -> Bool {
        isInside(path, worktree: worktree, allowingGitDirectory: false, allowingRoot: false)
    }

    /// `allowingRoot` is for reads. A change has to name something below the root: deleting or
    /// moving the root itself would take the whole worktree, uncommitted work and all.
    static func isInside(_ path: String, worktree: URL, allowingGitDirectory: Bool, allowingRoot: Bool) -> Bool {
        // A relative path depends on a working directory we do not know.
        guard path.hasPrefix("/"), worktree.isFileURL,
              let root = resolve(worktree.path),
              let target = resolve(path)
        else { return false }
        return isInside(target, root: root, allowingGitDirectory: allowingGitDirectory, allowingRoot: allowingRoot)
    }

    private static func isInside(_ target: [String], root: [String], allowingGitDirectory: Bool, allowingRoot: Bool) -> Bool {
        guard target.count >= root.count, Array(target.prefix(root.count)) == root else { return false }
        let rest = target.dropFirst(root.count)
        if rest.isEmpty, !allowingRoot { return false }
        // The default macOS volume is case-insensitive, so ".GIT" is the same directory as ".git".
        if !allowingGitDirectory, let first = rest.first, first.lowercased() == ".git" { return false }
        return true
    }

    /// The canonical components of an absolute path, or nil when it cannot be resolved safely.
    ///
    /// Existing parts go through `realpath`; the first missing component and everything after it are
    /// appended as written (a missing directory cannot be a symlink), with `..` applied to the
    /// already-resolved prefix.
    private static func resolve(_ path: String) -> [String]? {
        guard path.hasPrefix("/") else { return nil }
        var resolved: [String] = []
        var missing = false
        for component in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if component == "." { continue }
            if component == ".." {
                // Past a missing component nothing has been checked against the disk, so stepping
                // back up from there could land on a symlink that was never followed. The kernel
                // would refuse such a path anyway; a tool that tidies it first would not.
                if missing { return nil }
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            resolved.append(component)
            if missing { continue }

            let candidate = "/" + resolved.joined(separator: "/")
            var info = stat()
            if lstat(candidate, &info) != 0 {
                guard errno == ENOENT else { return nil }
                missing = true
                continue
            }
            // A symlink whose target is gone fails here; writing through it would create the file
            // wherever it points, so it is not trusted.
            guard let real = realpath(candidate, nil) else { return nil }
            defer { free(real) }
            resolved = String(cString: real).split(separator: "/").map(String.init)
        }
        return resolved
    }
}
