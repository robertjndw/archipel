import Foundation

/// A connection a closed process may make.
///
/// Seatbelt knows only two hosts, `localhost` and `*`, so a rule can name a port but never a server.
public enum SandboxConnection: Hashable, Sendable {
    /// A TCP port on any other machine.
    case remote(port: UInt16)
    /// A TCP port on this Mac.
    case local(port: UInt16)
    case unixSocket(SandboxPath)

    func filter() throws(SandboxProfileError) -> String {
        switch self {
        case let .remote(port): "(remote tcp \"*:\(port)\")"
        case let .local(port): "(remote tcp \"localhost:\(port)\")"
        case let .unixSocket(path): try path.requiredFilter()
        }
    }
}

/// Everything a process in a ``ClosedSandboxProfile`` can do.
public struct SandboxAllowances: Equatable, Sendable {
    public var readable: [SandboxPath]
    /// Also readable.
    public var writable: [SandboxPath]
    /// Programs it may start, which run under the same profile. Also readable, since the program is
    /// loaded with the rights of the process it runs in.
    public var executable: [SandboxPath]
    /// Whose existence, size and dates it may see, but nothing that is in them.
    public var visible: [SandboxPath]
    public var connections: [SandboxConnection]
    /// System services it may talk to, by their global Mach name. Many of them do things on behalf
    /// of whoever asks, outside of these rules.
    public var services: [String]
    /// The terminal it is started in, readable and writable. Which one that is only shows then, so
    /// sandbox-exec has to be given its path as ``ClosedSandboxProfile/terminalParameter``.
    public var ownTerminal: Bool

    public init(
        readable: [SandboxPath] = [], writable: [SandboxPath] = [], executable: [SandboxPath] = [], visible: [SandboxPath] = [],
        connections: [SandboxConnection] = [], services: [String] = [], ownTerminal: Bool = false
    ) {
        self.readable = readable
        self.writable = writable
        self.executable = executable
        self.visible = visible
        self.connections = connections
        self.services = services
        self.ownTerminal = ownTerminal
    }
}

/// The counterpart of ``SandboxProfile``: nothing is allowed that is not listed.
public struct ClosedSandboxProfile: Equatable, Sendable {
    public static let terminalParameter = "TTY"

    public var allowances: SandboxAllowances

    public init(allowances: SandboxAllowances) {
        self.allowances = allowances
    }

    /// The Seatbelt profile source. A path or name that cannot be written safely throws: dropping
    /// it would fail closed as well, but later and without a reason anyone could find.
    public func text() throws(SandboxProfileError) -> String {
        var lines = [
            "(version 1)",
            "(deny default)",
            "(allow process-fork)",
            "(allow process-info* (target self))",
            "(allow signal (target self) (target children))",
            "(allow sysctl-read)",
        ]
        func allow(_ operation: String, _ filters: [String]) {
            // Without a filter the clause would allow the operation for everything.
            guard !filters.isEmpty else { return }
            var seen = Set<String>()
            lines.append("(allow \(operation)")
            lines += filters.filter { seen.insert($0).inserted }.map { "    " + $0 }
            lines[lines.count - 1] += ")"
        }
        let terminal = allowances.ownTerminal ? ["(literal (param \"\(Self.terminalParameter)\"))"] : []
        let writable = try Self.filters(allowances.writable) + terminal
        let executable = try Self.filters(allowances.executable)
        allow("file-read-metadata", try Self.filters(allowances.visible))
        allow("file-read*", try Self.filters(allowances.readable) + writable + executable)
        allow("file-write*", writable)
        // The rules of the next start go by where links lead, so one left behind in a place it can
        // write to would open whatever it points at.
        if !writable.isEmpty { lines.append("(deny file-write-create (vnode-type SYMLINK))") }
        // Raw mode and the window size of a terminal.
        allow("file-ioctl", writable.filter { $0.contains("/dev/") } + terminal)
        allow("process-exec", executable)
        var remote: [String] = []
        var local: [String] = []
        for connection in allowances.connections {
            if case .remote = connection { remote.append(try connection.filter()) } else { local.append(try connection.filter()) }
        }
        allow("network-outbound", remote)
        // `*` includes this Mac, under each of its addresses, and the later rule wins. A `require-not`
        // inside of the rule above looks the same and has no effect.
        if !remote.isEmpty { lines.append("(deny network-outbound (remote ip \"localhost:*\"))") }
        allow("network-outbound", local)
        var services: [String] = []
        for name in allowances.services {
            guard !name.isEmpty, let quoted = SandboxPath.quoted(name) else { throw .unwritableRule(name) }
            services.append("(global-name \(quoted))")
        }
        allow("mach-lookup", services)
        return lines.joined(separator: "\n") + "\n"
    }

    /// As ``SandboxProfile/write(to:name:)``.
    public func write(to directory: URL, name: String) throws -> URL {
        try writeProfile(text(), to: directory, name: name)
    }

    private static func filters(_ paths: [SandboxPath]) throws(SandboxProfileError) -> [String] {
        var result: [String] = []
        for path in paths { result.append(try path.requiredFilter()) }
        return result
    }
}

extension SandboxPath {
    func requiredFilter() throws(SandboxProfileError) -> String {
        guard let filter else { throw .unwritableRule(text) }
        return filter
    }

    private var text: String {
        switch self {
        case let .subpath(text), let .literal(text), let .regex(text): text
        }
    }

    /// Every link on the way to where `path` leads. A program that opens it has to be able to see
    /// each of them, although rules for what it opens name the real path.
    public static func links(in path: String) -> [String] {
        var found: [String] = []
        var folder = ""
        var rest = path.split(separator: "/").map(String.init)[...]
        while let part = rest.popFirst() {
            if part == "." { continue }
            if part == ".." {
                folder = String(folder[..<(folder.lastIndex(of: "/") ?? folder.startIndex)])
                continue
            }
            let place = folder + "/" + part
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: place) else {
                folder = place
                continue
            }
            // As many as the kernel follows.
            guard found.count < 32 else { break }
            found.append(place)
            if target.hasPrefix("/") { folder = "" }
            rest = target.split(separator: "/").map(String.init) + rest
        }
        return found
    }

    /// Every folder above the given paths. A program that resolves a path looks at each of them.
    public static func ancestors(of paths: [String]) -> [SandboxPath] {
        var found = Set<String>()
        for path in paths {
            var folder = path as NSString
            while folder.length > 1 {
                folder = folder.deletingLastPathComponent as NSString
                guard found.insert(folder as String).inserted else { break }
            }
        }
        return found.sorted().map { .literal($0) }
    }
}
