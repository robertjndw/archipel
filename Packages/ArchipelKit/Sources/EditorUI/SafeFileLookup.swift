import Darwin
import Foundation
import RemoteFolderKit

/// Looks up a path named by untrusted text without letting it reach places where a lookup alone
/// has side effects.
///
/// `stat` and `realpath` follow symlinks on their own, so a link planted in a worktree
/// (`notes -> /net/evil/share`) would take them into an automount and connect to whatever server
/// it names. Here every component is visited with `lstat`, every link read with `readlink`, and
/// each step checked against `refusing` before anything touches it.
public enum SafeFileLookup {
    public enum Kind: Sendable { case file, folder }

    /// Automount points: looking anything up below them can mount a share.
    public static let automountPrefixes = ["/net", "/Network", "/home", "/automount"]

    /// Symlink hops before giving up, like the kernel's MAXSYMLINKS.
    static let maximumHops = 32

    /// The real path of `path` and what it is, or nil when it does not exist, is not a regular
    /// file or folder, or would pass through a prefix in `refusing`. A step inside `allowing`
    /// is always fine, so a project that lives on a network volume still works.
    public static func lookUp(_ path: String, refusing: [String], allowing: [String] = []) -> (path: String, kind: Kind)? {
        guard case .found(let found, let kind?) = walk(path, refusing: refusing, allowing: allowing) else { return nil }
        return (found, kind)
    }

    enum Walk: Equatable {
        /// Every component exists. `kind` is nil for a device, socket or FIFO, and for `/`.
        case found(String, kind: Kind?)
        /// Followed up to a component that is missing or cannot be looked up; the rest is
        /// appended as written, with `.` and `..` folded.
        case missing(String)
        /// The next step would have entered a refused place. The path is where it was going,
        /// worked out from the text and the links read so far, without looking there.
        case refused(String)
    }

    /// Where `path` leads, followed as far as it safely can be. `lookUp` is this walk for
    /// callers that only want existing files and folders.
    static func walk(_ path: String, refusing: [String], allowing: [String] = []) -> Walk {
        guard path.hasPrefix("/"), !containsControlCharacters(path), !RemotePath.isRemote(path: path) else { return .refused(path) }
        // The folders above an allowed one are on the way to it, so `/Volumes` itself has to
        // pass for a project in `/Volumes/Work` to be reached.
        let isAllowed = { (candidate: String) in
            allowing.contains { isPath(candidate, inside: $0) || isPath($0, inside: candidate) }
                || !refusing.contains { isPath(candidate, inside: $0) }
        }
        var pending = components(of: path)
        var resolved: [Substring] = []
        var hops = 0
        func rest(from name: Substring) -> String {
            lexicallyStandardized("/" + (resolved + [name] + pending).joined(separator: "/"))
        }
        while !pending.isEmpty {
            let name = pending.removeFirst()
            if name == "." { continue }
            if name == ".." {
                _ = resolved.popLast()
                continue
            }
            let next = "/" + (resolved + [name]).joined(separator: "/")
            guard isAllowed(next) else { return .refused(rest(from: name)) }
            var info = stat()
            guard lstat(next, &info) == 0 else { return .missing(rest(from: name)) }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                hops += 1
                guard hops <= maximumHops, let target = readLink(next) else { return .missing(rest(from: name)) }
                guard !containsControlCharacters(target) else { return .refused(next) }
                if target.hasPrefix("/") { resolved = [] }
                pending = components(of: target) + pending
            case S_IFDIR:
                resolved.append(name)
            default:
                // Only the last component can be something other than a folder.
                guard pending.allSatisfy({ $0 == "." }) else { return .missing(rest(from: name)) }
                resolved.append(name)
                let kind: Kind? = info.st_mode & S_IFMT == S_IFREG ? .file : nil
                return .found("/" + resolved.joined(separator: "/"), kind: kind)
            }
        }
        guard !resolved.isEmpty else { return .found("/", kind: nil) }
        return .found("/" + resolved.joined(separator: "/"), kind: .folder)
    }

    /// `path` with `.`, `..` and empty components folded away by the text alone. Foundation's
    /// `standardizingPath` and `standardizedFileURL` look the result up to drop a leading
    /// `/private`, so for `/private/net/host` they ask the automounter about `/net/host`.
    public static func lexicallyStandardized(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        var result: [Substring] = []
        for name in components(of: path) {
            switch name {
            case ".":
                continue
            case "..":
                if let last = result.last, last != ".." {
                    result.removeLast()
                } else if !isAbsolute {
                    result.append(name)
                }
            default:
                result.append(name)
            }
        }
        let joined = result.joined(separator: "/")
        if isAbsolute { return "/" + joined }
        return joined.isEmpty ? "." : joined
    }

    /// `path` and the real path it leads to, for checking that one folder holds another however
    /// either is spelled. Only for paths the user chose, since it follows links freely.
    public static func spellings(of path: String) -> [String] {
        if RemotePath.isRemote(path: path) { return [path] }
        var spellings = [NSString(string: path).standardizingPath]
        if let real = realpath(path, nil) {
            spellings.append(String(cString: real))
            free(real)
        }
        return spellings
    }

    static func isPath(_ path: String, inside directory: String) -> Bool {
        let directory = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        return path == directory || path.hasPrefix(directory + "/")
    }

    static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func components(of path: String) -> [Substring] {
        path.split(separator: "/", omittingEmptySubsequences: true)
    }

    private static func readLink(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(path, &buffer, Int(PATH_MAX))
        guard count > 0 else { return nil }
        return String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
