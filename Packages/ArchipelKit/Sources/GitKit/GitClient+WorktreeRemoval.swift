import Foundation
import RemoteFolderKit

/// What deleting a worktree's folder runs into or takes along, apart from the uncommitted changes
/// its status already counts.
public struct GitRemovalSurvey: Equatable, Sendable {
    /// Locked with `git worktree lock`. Git then refuses to delete it, and so does the app.
    public var isLocked: Bool
    public var lockReason: String?
    /// A submodule is checked out in it. Its repository goes with the folder, commits that were
    /// never pushed included.
    public var hasSubmodules: Bool
    /// Ignored files that nothing brings back, `.env.local` or a local database, by their path in
    /// the worktree.
    public var ignoredFiles: [String]

    public init(isLocked: Bool = false, lockReason: String? = nil, hasSubmodules: Bool = false, ignoredFiles: [String] = []) {
        self.isLocked = isLocked
        self.lockReason = lockReason
        self.hasSubmodules = hasSubmodules
        self.ignoredFiles = ignoredFiles
    }
}

extension GitClient {
    /// `repository` is the project's folder. What git can't answer is left out, since this only
    /// informs; `removeWorktree` checks again.
    public func removalSurvey(of worktree: URL, in repository: URL) async -> GitRemovalSurvey {
        async let entry = worktreeEntry(at: worktree, in: repository)
        async let hasSubmodules = hasSubmodules(in: worktree)
        async let ignored = ignoredFilesWorthNaming(in: worktree, comparedWith: repository)
        let found = (try? await entry) ?? nil
        return GitRemovalSurvey(
            isLocked: found?.isLocked ?? false, lockReason: found?.lockReason, hasSubmodules: await hasSubmodules, ignoredFiles: await ignored
        )
    }

    public func unlockWorktree(repository: URL, path: URL) async throws {
        guard RemotePath.areOnSameMachine(path, repository) else { throw RemoteFolderError() }
        try await run(["worktree", "unlock", "--", path.path], in: repository, readOnly: false, reach: .anyMachine)
    }

    /// Deletes a worktree that is open in the app. Whatever can be known to stand in the way is
    /// asked before `endSessions` runs, which stops everything at work in the folder: a file
    /// written while git empties it makes git give up halfway. `putBack` runs when git refuses
    /// after all.
    ///
    /// `includingSubmodules` allows for checked out submodules, but not for uncommitted changes,
    /// which take `force`.
    @MainActor
    public func removeWorktree(
        repository: URL, path: URL, force: Bool, includingSubmodules: Bool,
        endSessions: () async -> Void, putBack: () -> Void
    ) async throws {
        if let obstacle = await removalObstacle(of: path, in: repository, force: force, includingSubmodules: includingSubmodules) {
            throw GitError(message: obstacle)
        }
        await endSessions()
        do {
            try await deleteWorktree(repository: repository, path: path, force: force, includingSubmodules: includingSubmodules)
        } catch {
            putBack()
            throw error
        }
    }

    func removalObstacle(of path: URL, in repository: URL, force: Bool, includingSubmodules: Bool) async -> String? {
        // One that git doesn't list may be the rest of an earlier removal, which has no state to ask about.
        guard let entry = try? await worktreeEntry(at: path, in: repository) else { return nil }
        if entry.isLocked { return Self.lockedMessage(reason: entry.lockReason) }
        if force { return nil }
        if let changes = try? await summary(in: path).changedFiles, changes > 0 { return Self.changedMessage }
        if !includingSubmodules, await hasSubmodules(in: path) {
            return String(localized: "The worktree has a submodule checked out, and git only deletes it by force.")
        }
        return nil
    }

    private func deleteWorktree(repository: URL, path: URL, force: Bool, includingSubmodules: Bool) async throws {
        var force = force
        if includingSubmodules, !force {
            // The only thing git takes for a submodule is --force, which skips its check for changes.
            guard try await summary(in: path).changedFiles == 0 else { throw GitError(message: Self.changedMessage) }
            force = true
        }
        do {
            try await removeWorktree(repository: repository, path: path, force: force)
        } catch {
            guard await isLeftover(path, of: repository) else { throw error }
            try moveToTrash(path)
        }
    }

    /// Git forgets a worktree even when it couldn't empty the folder, and from then on refuses it
    /// as "not a working tree". True for such a folder, but not for one that belongs to another
    /// repository or is one.
    private func isLeftover(_ path: URL, of repository: URL) async -> Bool {
        // There is no Trash on another machine.
        guard !path.isRemote, Self.itemExists(at: path),
              let entries = try? await worktrees(of: repository)
        else { return false }
        let target = Self.resolvedPath(path)
        guard !entries.contains(where: { Self.resolvedPath($0.path) == target }) else { return false }
        let link = path.appending(path: ".git")
        guard Self.itemExists(at: link) else { return true }
        // Its link leads nowhere now. Git would not look any further up for a repository.
        guard (try? FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType) == .typeRegular else { return false }
        return await !isRepository(path)
    }

    static func lockedMessage(reason: String?) -> String {
        if let reason {
            String(localized: "The worktree is locked (\(reason)). Run git worktree unlock to unlock it.")
        } else {
            String(localized: "The worktree is locked. Run git worktree unlock to unlock it.")
        }
    }

    private static var changedMessage: String {
        String(localized: "The worktree has uncommitted changes by now. Look at them before you delete it.")
    }

    private func worktreeEntry(at path: URL, in repository: URL) async throws -> GitWorktreeEntry? {
        let entries = try await worktrees(of: repository)
        guard !path.isRemote else {
            let place = RemotePath(path)?.absolutePath
            return entries.first { RemotePath($0.path)?.absolutePath == place }
        }
        let target = Self.resolvedPath(path)
        return entries.first { Self.resolvedPath($0.path) == target }
    }

    // MARK: Submodules

    /// Submodules and nested repositories the index records, checked out or not.
    func submodulePaths(in top: URL) async throws -> [String] {
        try await run(["ls-files", "--stage", "-z"], in: top, reach: .anyMachine).split(separator: "\0").compactMap { entry in
            guard entry.hasPrefix("160000 "), let tab = entry.firstIndex(of: "\t") else { return nil }
            return String(entry[entry.index(after: tab)...])
        }
    }

    /// Whether git would refuse to delete the worktree because of a submodule.
    private func hasSubmodules(in worktree: URL) async -> Bool {
        // Where the submodules' repositories are. They stay when a submodule is deinitialized.
        if let output = try? await run(["rev-parse", "--path-format=absolute", "--git-path", "modules"], in: worktree, reach: .anyMachine),
           let modules = RemotePath.folder(at: output.trimmingCharacters(in: .newlines), sameMachineAs: worktree),
           await itemExists(anyOf: [modules]) {
            return true
        }
        guard let paths = try? await submodulePaths(in: worktree), !paths.isEmpty else { return false }
        return await itemExists(anyOf: paths.map { worktree.appending(path: $0).appending(path: ".git") })
    }

    private func itemExists(anyOf items: [URL]) async -> Bool {
        guard items.contains(where: \.isRemote) else { return items.contains(where: Self.itemExists) }
        return await (try? RemoteFolderListing.existing(items))?.isEmpty == false
    }

    // MARK: Ignored files

    /// Git deletes ignored files without a word, and most of them are build output nobody misses.
    /// These are the ones somebody may have written: files that don't look generated, and what is in
    /// small ignored folders. A file the project's own checkout has the same copy of is not lost, which
    /// is where a setup script usually takes `.env` from.
    func ignoredFilesWorthNaming(in worktree: URL, comparedWith checkout: URL) async -> [String] {
        // --directory names a folder that is ignored as a whole and doesn't look inside.
        guard let output = try? await run(
            ["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"], in: worktree, reach: .anyMachine
        ) else { return [] }
        let listed = GitParser.paths(output).filter { !IgnoredItem.isGenerated($0) }
        guard !worktree.isRemote else { return listed.filter { !$0.hasSuffix("/") } }
        return listed
            .flatMap { $0.hasSuffix("/") ? Self.filesInSmallFolder($0, of: worktree) : [$0] }
            .filter { path in
                let file = worktree.appending(path: path)
                guard (try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular else { return false }
                return !FileManager.default.contentsEqual(atPath: file.path, andPath: checkout.appending(path: path).path)
            }
    }

    /// Nothing for a folder with more files than a person would keep there.
    private static func filesInSmallFolder(_ folder: String, of worktree: URL) -> [String] {
        var files: [String] = []
        guard let items = FileManager.default.enumerator(atPath: worktree.appending(path: folder).path) else { return [] }
        for case let name as String in items {
            if IgnoredItem.isGenerated(name) {
                items.skipDescendants()
            } else if items.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                files.append(folder + name)
                if files.count > IgnoredItem.smallFolderLimit { return [] }
            }
        }
        return files.sorted()
    }
}

/// Tells what tools leave behind from what people put into a worktree, by name alone.
enum IgnoredItem {
    static let smallFolderLimit = 20

    static func isGenerated(_ path: String) -> Bool {
        let names = path.split(separator: "/").map { $0.lowercased() }
        guard let last = names.last else { return true }
        // Git lists a file of its own when its folder is tracked, and a tracked `bin` is not build output.
        if last.hasPrefix(".env"), !path.hasSuffix("/") { return false }
        return names.contains(where: folders.contains) || files.contains(last)
            || names.contains { $0.hasSuffix(".egg-info") || $0.hasSuffix(".xcuserdatad") }
            || last.split(separator: ".").last.map { last.contains(".") && extensions.contains(String($0)) } == true
    }

    private static let folders: Set<String> = [
        "node_modules", "bower_components", "vendor", "pods", "carthage", ".venv", "venv", "__pycache__", "site-packages",
        ".build", "build", "dist", "out", "target", "bin", "obj", "deriveddata", ".swiftpm", "xcuserdata",
        ".next", ".nuxt", ".output", ".svelte-kit", ".astro", ".angular", ".turbo", ".parcel-cache", ".vite", ".vercel", ".expo",
        ".gradle", ".cxx", ".dart_tool", ".terraform", "_build", "deps", ".zig-cache", "zig-out",
        ".cache", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".nox", ".eggs", ".yarn", ".pnpm-store",
        "coverage", ".nyc_output", "htmlcov", "test-results", "playwright-report", "log", "logs", "tmp", "temp",
    ]
    private static let files: Set<String> = [".ds_store", "thumbs.db", "desktop.ini", ".eslintcache", ".stylelintcache", ".coverage", "next-env.d.ts"]
    private static let extensions: Set<String> = [
        "log", "tmp", "temp", "pid", "swp", "swo", "cache", "tsbuildinfo", "map",
        "o", "a", "so", "dylib", "dll", "exe", "obj", "class", "jar", "pyc", "pyo", "pyd", "xcuserstate",
    ]
}
