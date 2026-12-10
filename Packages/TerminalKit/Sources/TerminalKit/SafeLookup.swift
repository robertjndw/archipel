import Darwin
import Foundation

/// Checks paths from terminal output without letting the check reach an automount. `stat` on
/// `/net/host/x`, or on a link that leads there, makes the Mac contact that host, so links are
/// followed by hand with `lstat` and `readlink`, each step checked before it is touched.
///
/// A smaller copy of `SafeFileLookup` in ArchipelKit's EditorUI, which this package cannot
/// import. Keep the two in step.
enum SafeLookup {
    /// Automount points: looking anything up below them can mount a share. The same list as
    /// `SafeFileLookup.automountPrefixes`, which link clicks in the chat refuse as well.
    static let refusedPrefixes = ["/net", "/Network", "/home", "/automount"]

    /// Symlink hops before giving up, like the kernel's MAXSYMLINKS.
    static let maximumHops = 32

    /// Whether `path` exists, without passing through a refused prefix on the way. A step inside
    /// `allowing`, or on the way to it, is always fine, so a session whose directory is on a
    /// share can still open its own files.
    static func exists(_ path: String, refusing: [String] = refusedPrefixes, allowing: [String] = []) -> Bool {
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return false }
        let isAllowed = { (candidate: String) in
            allowing.contains { isPath(candidate, inside: $0) || isPath($0, inside: candidate) }
                || !refusing.contains { isPath(candidate, inside: $0) }
        }
        var pending = path.split(separator: "/")
        var resolved: [Substring] = []
        var hops = 0
        while !pending.isEmpty {
            let name = pending.removeFirst()
            if name == "." { continue }
            if name == ".." {
                _ = resolved.popLast()
                continue
            }
            let next = "/" + (resolved + [name]).joined(separator: "/")
            guard isAllowed(next) else { return false }
            var info = stat()
            guard lstat(next, &info) == 0 else { return false }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                hops += 1
                guard hops <= maximumHops, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else { return false }
                if target.hasPrefix("/") { resolved = [] }
                pending = target.split(separator: "/") + pending
            case S_IFDIR:
                resolved.append(name)
            default:
                // Anything but a folder ends the path.
                return pending.allSatisfy { $0 == "." }
            }
        }
        return true
    }

    /// `.`, `..` and empty components folded away by the text alone. Foundation's
    /// `standardizingPath` and `standardizedFileURL` look the result up to drop a leading
    /// `/private`, so for `/private/net/host` they would ask the automounter about `/net/host`.
    static func standardized(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        var result: [Substring] = []
        for name in path.split(separator: "/") {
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

    static func isPath(_ path: String, inside directory: String) -> Bool {
        let directory = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        return path == directory || path.hasPrefix(directory + "/")
    }
}
