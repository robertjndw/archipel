import Darwin
import Foundation

public struct SandboxRules: Equatable, Sendable {
    /// Where a bounded process may write, in profile order. Everything else is read only.
    public var writable: [SandboxPath]
    /// Unix domain sockets a bounded process may not connect to, such as a listener that would act
    /// for it outside the boundary. Matched against the real path of the socket the kernel
    /// connects to, so a symlink to one leads to the same refusal, while a rule that names a
    /// symlinked path never matches; build them with ``SandboxPath/literal(resolving:)``.
    public var deniedSockets: [SandboxPath]

    public init(writable: [SandboxPath] = [], deniedSockets: [SandboxPath] = []) {
        self.writable = writable
        self.deniedSockets = deniedSockets
    }

    /// These rules followed by `other`'s, order kept, duplicates dropped.
    public func merging(_ other: SandboxRules) -> SandboxRules {
        SandboxRules(
            writable: Self.unique(writable + other.writable),
            deniedSockets: Self.unique(deniedSockets + other.deniedSockets)
        )
    }

    static func unique(_ paths: [SandboxPath]) -> [SandboxPath] {
        var seen = Set<SandboxPath>()
        return paths.filter { seen.insert($0).inserted }
    }
}

public enum SandboxProfileError: Error, Equatable {
    /// The profile name was empty or had a slash or a NUL in it.
    case invalidName(String)
    /// A rule of a closed profile that has no safe spelling: a relative path or a control character.
    case unwritableRule(String)
}

public struct SandboxProfile: Equatable, Sendable {
    public var rules: SandboxRules

    public init(rules: SandboxRules) {
        self.rules = rules
    }

    /// The Seatbelt profile source.
    ///
    /// Reads, process launches and the network stay open; only file writes and connections to the
    /// denied sockets are bounded. The deny comes before the allow because the later matching rule
    /// wins. Duplicates are dropped and so are writable rules that cannot be written safely (see
    /// ``SandboxPath``), so the same rules always give the same text.
    public var text: String {
        var lines = [
            "(version 1)",
            "(allow default)",
            "(deny file-write*)",
        ]
        let filters = SandboxRules.unique(rules.writable).compactMap(\.filter)
        // `(allow file-write*)` with no filter allows every write, so with nothing left to allow
        // the clause must go, not stay empty.
        if !filters.isEmpty {
            lines.append("(allow file-write*")
            lines += filters.map { "    " + $0 }
            lines[lines.count - 1] += ")"
        }
        // A denied socket whose rule cannot be written must not be skipped the way a writable one
        // is, since that would allow the connection. Refusing every Unix socket instead fails
        // closed, at the price of whatever else the process talks to over one.
        for socket in SandboxRules.unique(rules.deniedSockets) {
            if let filter = socket.filter {
                lines.append("(deny network-outbound \(filter))")
            } else {
                lines.append("(deny network-outbound (remote unix-socket))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes the profile as `<name>.sb` into `directory` (created if needed) and returns its URL.
    ///
    /// sandbox-exec reads the file once when it starts, so it may be replaced or removed after the
    /// process is running. Keep `directory` outside every writable rule of a profile written into
    /// it: a bounded process that can rewrite the profile widens the next launch that uses it.
    /// Nothing here checks that.
    public func write(to directory: URL, name: String) throws -> URL {
        try writeProfile(text, to: directory, name: name)
    }

    /// What every bounded process may write: the worktree, the repository's git directory, the
    /// user's temp and cache folders and the devices a terminal program needs.
    ///
    /// `gitDirectory` is the repository's common git directory (`git rev-parse
    /// --git-common-dir`), not the worktree's own `.git` file or `worktrees/<name>` folder: a
    /// commit in a linked worktree writes objects and refs in the main checkout's `.git`.
    public static func worktreeRules(
        worktree: URL,
        gitDirectory: URL?,
        temporaryDirectories: [URL] = SandboxProfile.userTemporaryDirectories
    ) -> SandboxRules {
        var paths: [SandboxPath] = [.subpath(resolving: worktree)]
        if let gitDirectory { paths.append(.subpath(resolving: gitDirectory)) }
        paths += temporaryDirectories.map { .subpath(resolving: $0) }
        paths += terminalDevices
        return SandboxRules(writable: SandboxRules.unique(paths))
    }

    /// Without these a shell cannot even redirect to /dev/null. `/dev/fd/N` (and /dev/stdout,
    /// which links to it) only reopens a descriptor the process already holds, and /dev/ptmx with
    /// the ttys pattern lets it open pseudo terminals of its own, which tools that run commands
    /// in a terminal need.
    static let terminalDevices: [SandboxPath] = [
        .literal("/dev/null"),
        .literal("/dev/zero"),
        .literal("/dev/tty"),
        .literal("/dev/ptmx"),
        .literal("/dev/dtracehelper"),
        .regex("^/dev/ttys[0-9]+$"),
        .regex("^/dev/fd/[0-9]+$"),
    ]

    /// The user's temp and cache folders (`DARWIN_USER_TEMP_DIR`, `DARWIN_USER_CACHE_DIR`), as
    /// real paths. These are per user, unlike /tmp, and are where most tools put scratch files.
    public static var userTemporaryDirectories: [URL] {
        [_CS_DARWIN_USER_TEMP_DIR, _CS_DARWIN_USER_CACHE_DIR].compactMap(userDirectory)
    }

    /// The cache folder of the two, which outlives a restart.
    public static var userCacheDirectory: URL? { userDirectory(_CS_DARWIN_USER_CACHE_DIR) }

    private static func userDirectory(_ name: Int32) -> URL? {
        let length = confstr(name, nil, 0)
        guard length > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: length)
        guard confstr(name, &buffer, length) > 0 else { return nil }
        let path = String(cString: buffer)
        guard !path.isEmpty else { return nil }
        return URL(filePath: SandboxPath.resolvedPath(path), directoryHint: .isDirectory)
    }
}

func writeProfile(_ text: String, to directory: URL, name: String) throws -> URL {
    guard !name.isEmpty, !name.contains("/"), !name.contains("\0") else {
        throw SandboxProfileError.invalidName(name)
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: name + ".sb", directoryHint: .notDirectory)
    try Data(text.utf8).write(to: url, options: .atomic)
    return url
}

public enum SandboxWrap {
    public static let executable = "/usr/bin/sandbox-exec"

    /// The argument list that runs `executable arguments...` under `profile`.
    ///
    /// Pass these to ``SandboxWrap/executable`` directly, never through a shell: they are argv
    /// entries, not quoted for one. `--` keeps an executable whose name starts with a dash from
    /// being read as an option. sandbox-exec finds a bare executable name on the PATH of the
    /// environment it gets.
    public static func arguments(profile: URL, executable: String, arguments: [String]) -> [String] {
        ["-f", profile.path(percentEncoded: false), "--", executable] + arguments
    }
}
