import Foundation
import SandboxKit

/// Where package managers keep their downloads when a process may only write to its worktree. Their
/// usual places are in the home folder, and without one they can write to, installing dependencies
/// fails with errors about broken permissions that are not the reason.
///
/// Most can be sent elsewhere, and get folders in the user's cache folder that only bounded
/// processes share. The user's own caches stay out of reach: some hold code that later runs with
/// full access, such as what npx fetched, and pnpm can hard link its store into other projects.
public enum PackageCaches {
    /// For the environment of every bounded process, laid over what the user set: a cache of theirs
    /// is just as unwritable.
    public static var environment: [String: String] {
        SandboxProfile.userCacheDirectory.map { environment(in: $0) } ?? [:]
    }

    static func environment(in cacheDirectory: URL) -> [String: String] {
        let root = SandboxPath.resolvedPath(cacheDirectory) + "/archipel-packages/"
        return [
            "npm_config_cache": root + "npm",
            // pnpm before 11 only takes its store from its home folder.
            "PNPM_HOME": root + "pnpm",
            "pnpm_config_store_dir": root + "pnpm/store",
            "pnpm_config_cache_dir": root + "pnpm/cache",
            // Not YARN_CACHE_FOLDER, which would also move a cache a project keeps in its repository.
            "YARN_GLOBAL_FOLDER": root + "yarn",
            "BUN_INSTALL_CACHE_DIR": root + "bun",
            "COREPACK_HOME": root + "corepack",
            "UV_CACHE_DIR": root + "uv",
            "PIP_CACHE_DIR": root + "pip",
            "GOCACHE": root + "go-build",
            "GOMODCACHE": root + "go-mod",
        ]
    }

    /// What no variable moves on its own. Cargo's downloads share a folder with its settings, its
    /// sign-ins and the programs it installed, so only the downloads and their locks are listed.
    static func rules(for context: SandboxContext) -> SandboxRules {
        let cargo = SandboxPath.resolvedPath(context.directory("CARGO_HOME", orHome: ".cargo"))
        let goPath = context.environment["GOPATH"]?.split(separator: ":").first.map(String.init) ?? ""
        let go = goPath.hasPrefix("/")
            ? URL(filePath: goPath, directoryHint: .isDirectory)
            : context.homeDirectory.appending(path: "go", directoryHint: .isDirectory)
        return SandboxRules(writable: [
            .subpath(cargo + "/registry"),
            .subpath(cargo + "/git"),
            .regex("^" + SandboxPath.regexEscaped(cargo) + "/\\.(package|global)-cache[^/]*$"),
            // Checksums of modules, which go checks each download against.
            .subpath(resolving: go.appending(path: "pkg/sumdb", directoryHint: .isDirectory)),
            // pnpm's locks, in /tmp whatever TMPDIR says.
            .subpath("/private/tmp/pnpm-store-operation-locks-\(context.userID)"),
        ])
    }
}
