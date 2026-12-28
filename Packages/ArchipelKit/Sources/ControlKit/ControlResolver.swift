import ArchipelCore
import Foundation
import RemoteFolderKit

/// Finds the project or worktree a command means, from what the user typed and where the command
/// ran. Nothing here guesses: a name that fits several things is an error that lists them.
public struct ControlResolver: Sendable {
    public var workspace: Workspace
    public var workingDirectory: String

    public init(workspace: Workspace, workingDirectory: String) {
        self.workspace = workspace
        self.workingDirectory = workingDirectory
    }

    private struct Entry {
        var project: Project
        var worktree: Worktree
    }

    /// The tracked worktree that holds the working directory, the deepest one when worktrees sit
    /// inside each other, as they do when a project keeps its worktrees folder in the repository.
    public var currentWorktree: Worktree? {
        deepest(of: entries(), containing: Self.key(forPath: workingDirectory))?.worktree
    }

    public var currentProject: Project? {
        if let entry = deepest(of: entries(), containing: Self.key(forPath: workingDirectory)) { return entry.project }
        // A project's folder can sit outside its worktrees, for a repository that is only tracked.
        let key = Self.key(forPath: workingDirectory)
        return workspace.islands.flatMap(\.projects)
            .filter { Self.contains(Self.key(forPath: $0.folderURL.path(percentEncoded: false)), key) }
            .max { Self.key(forPath: $0.folderURL.path(percentEncoded: false)).count < Self.key(forPath: $1.folderURL.path(percentEncoded: false)).count }
    }

    /// Why a session that is bounded to its worktree can't have the app run `command`. Nil when it can,
    /// and for a target that can't be found, which running the command reports.
    ///
    /// The sandbox only exists on this Mac: whatever starts on another machine, a git hook or a setup
    /// script of a new worktree included, has all the access the user has there.
    public func refusal(ofBounded command: ControlCommand) -> ControlError? {
        switch command {
        case .removeWorktree:
            ControlError("This session can only write to its worktree, so it can't have Archipel remove worktrees or delete branches. Ask the user to do it in Archipel.")
        case .startSession(let start) where (try? worktree(start.worktree))?.path.isRemote == true:
            ControlError("This session can only write to its worktree, and sessions on another machine have no such limit, so it can't have Archipel start one there. Ask the user to do it in Archipel.")
        case .createWorktree(let create) where (try? project(create.project))?.folderURL.isRemote == true:
            ControlError("This session can only write to its worktree, and nothing on another machine has such a limit, so it can't have Archipel create worktrees there. Ask the user to do it in Archipel.")
        case .status, .listWorktrees, .createWorktree, .listSessions, .startSession, .open:
            nil
        }
    }

    /// Whether removing `worktree` would take the caller's own folder with it. That includes a
    /// worktree that holds the caller's deeper one, since deleting it deletes the nested folder too.
    public func isCurrent(_ worktree: Worktree) -> Bool {
        Self.contains(Self.key(for: worktree), Self.key(forPath: workingDirectory))
    }

    public func project(_ selector: String?) throws(ControlError) -> Project {
        guard let selector = Self.trimmed(selector) else {
            guard let project = currentProject else {
                throw ControlError("The current directory is not inside a project Archipel tracks. Run the command inside one, or pass --project.")
            }
            return project
        }
        let projects = workspace.islands.flatMap(\.projects)

        if let id = UUID(uuidString: selector), let project = projects.first(where: { $0.id == id }) { return project }

        if selector.hasPrefix("/") {
            let key = Self.key(forPath: selector)
            let folders = projects.map { (project: $0, key: Self.key(forPath: $0.folderURL.path(percentEncoded: false))) }
            // A worktree's folder counts for its project, so a path inside a linked worktree finds it.
            let worktrees = entries().map { (project: $0.project, key: Self.key(for: $0.worktree)) }
            let matches = (folders + worktrees).filter { Self.contains($0.key, key) }
            if let best = matches.map(\.key.count).max() {
                let owners = distinct(matches.filter { $0.key.count == best }.map(\.project))
                if owners.count == 1 { return owners[0] }
                throw ambiguous(selector, kind: "project", candidates: owners.map(selectorText))
            }
        }

        let exact = projects.filter { $0.name == selector }
        let folded = projects.filter { $0.name.caseInsensitiveCompare(selector) == .orderedSame }
        for matches in [exact, folded] where !matches.isEmpty {
            if matches.count == 1 { return matches[0] }
            throw ambiguous(selector, kind: "project", candidates: matches.map(selectorText))
        }
        throw noMatch(selector, kind: "project", close: projects.filter { Self.isClose($0.name, to: selector) }.map(selectorText))
    }

    public func worktree(_ selector: String?) throws(ControlError) -> Worktree {
        guard let selector = Self.trimmed(selector) else {
            guard let worktree = currentWorktree else {
                throw ControlError("The current directory is not inside a worktree Archipel tracks. Run the command inside one, or pass --worktree.")
            }
            return worktree
        }
        let all = entries()

        if let id = UUID(uuidString: selector), let entry = all.first(where: { $0.worktree.id == id }) { return entry.worktree }

        if selector.hasPrefix("/") {
            let key = Self.key(forPath: selector)
            let inside = all.filter { Self.contains(Self.key(for: $0.worktree), key) }
            if let best = inside.map({ Self.key(for: $0.worktree).count }).max() {
                let deepest = inside.filter { Self.key(for: $0.worktree).count == best }
                if deepest.count == 1 { return deepest[0].worktree }
                throw ambiguous(selector, kind: "worktree", candidates: deepest.map(selectorText))
            }
            // A project folder that is not itself a worktree stands for the project's main checkout.
            let owners = workspace.islands.flatMap(\.projects).filter { Self.key(forPath: $0.folderURL.path(percentEncoded: false)) == key }
            if owners.count == 1, let main = owners[0].worktrees.first(where: \.isMain) ?? owners[0].worktrees.first { return main }
        }

        let current = currentProject?.id
        for matches in [all.filter { Self.names($0.worktree).contains(selector) },
                        all.filter { Self.names($0.worktree).contains { $0.caseInsensitiveCompare(selector) == .orderedSame } }]
        where !matches.isEmpty {
            // Someone in a project means that project's worktree, whatever other projects call theirs.
            let near = matches.filter { $0.project.id == current }
            let winners = near.isEmpty ? matches : near
            if winners.count == 1 { return winners[0].worktree }
            throw ambiguous(selector, kind: "worktree", candidates: winners.map(selectorText))
        }
        let close = all.filter { entry in Self.names(entry.worktree).contains { Self.isClose($0, to: selector) } }
        throw noMatch(selector, kind: "worktree", close: close.map(selectorText))
    }

    // MARK: Private

    private func entries() -> [Entry] {
        workspace.islands.flatMap(\.projects).flatMap { project in
            project.worktrees.map { Entry(project: project, worktree: $0) }
        }
    }

    private func deepest(of entries: [Entry], containing key: String) -> Entry? {
        entries.filter { Self.contains(Self.key(for: $0.worktree), key) }
            .max { Self.key(for: $0.worktree).count < Self.key(for: $1.worktree).count }
    }

    private func distinct(_ projects: [Project]) -> [Project] {
        var seen = Set<UUID>()
        return projects.filter { seen.insert($0.id).inserted }
    }

    /// The path, which is what a person can pass back. Two worktrees can share a path only when one
    /// folder is tracked by two projects, and then only the id tells them apart.
    /// The path of one on another machine means nothing here, so that takes the id as well.
    private func selectorText(_ entry: Entry) -> String {
        if entry.worktree.path.isRemote { return entry.worktree.id.uuidString }
        let path = entry.worktree.path.path(percentEncoded: false)
        let shared = entries().filter { Self.key(for: $0.worktree) == Self.key(for: entry.worktree) }.count > 1
        return shared ? entry.worktree.id.uuidString : path
    }

    private func selectorText(_ project: Project) -> String {
        project.folderURL.isRemote ? project.id.uuidString : project.folderURL.path(percentEncoded: false)
    }

    private func ambiguous(_ selector: String, kind: String, candidates: [String]) -> ControlError {
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0).inserted }.sorted()
        return ControlError("\"\(selector)\" matches more than one \(kind). Pass one of these instead:", candidates: unique)
    }

    private func noMatch(_ selector: String, kind: String, close: [String]) -> ControlError {
        var seen = Set<String>()
        let few = Array(close.filter { seen.insert($0).inserted }.sorted().prefix(5))
        guard !few.isEmpty else { return ControlError("No \(kind) matches \"\(selector)\".") }
        return ControlError("No \(kind) matches \"\(selector)\". Similar ones:", candidates: few)
    }

    private static func trimmed(_ selector: String?) -> String? {
        guard let selector = selector?.trimmingCharacters(in: .whitespacesAndNewlines), !selector.isEmpty else { return nil }
        return selector
    }

    private static func names(_ worktree: Worktree) -> [String] {
        [worktree.branch, worktree.path.lastPathComponent].compactMap { $0 }.filter { !$0.isEmpty }
    }

    private static func isClose(_ name: String, to selector: String) -> Bool {
        let name = name.lowercased(), selector = selector.lowercased()
        guard selector.count >= 2 else { return false }
        return name.contains(selector) || selector.contains(name)
    }

    private static func key(for worktree: Worktree) -> String {
        key(forPath: worktree.path.path(percentEncoded: false))
    }

    /// Symlinks are resolved first, since the app records `/tmp/x` while a shell reports its
    /// working directory as `/private/tmp/x`, and the app's own key then trims the slashes. A
    /// folder that is gone cannot be resolved, so its nearest existing parent is, and the rest is
    /// kept as written: a tracked worktree whose folder was deleted still matches itself.
    static func key(forPath path: String) -> String {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var rest: [String] = []
        while url.path != "/" {
            if let real = realPath(url.path) {
                return Project.worktreeKey(URL(fileURLWithPath: real).appending(path: rest.reversed().joined(separator: "/")))
            }
            rest.append(url.lastPathComponent)
            url = url.deletingLastPathComponent()
        }
        return Project.worktreeKey(URL(fileURLWithPath: "/").appending(path: rest.reversed().joined(separator: "/")))
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whole components only: `/a/b` holds `/a/b/c` but not `/a/bc`.
    private static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? root : root + "/")
    }
}
