import Darwin
import Foundation

/// One path rule in a profile.
///
/// Seatbelt matches rules against the path the kernel resolved, so a rule written with a symlink
/// in it (`/tmp`, `/var`, a linked home folder) silently never matches. Build rules for real
/// folders with ``subpath(resolving:)`` and ``literal(resolving:)``.
public enum SandboxPath: Hashable, Sendable {
    /// The folder and everything under it.
    case subpath(String)
    /// Exactly this path.
    case literal(String)
    /// A Seatbelt regex, written by us, never from user input. Build the literal parts with
    /// ``regexEscaped(_:)``.
    case regex(String)

    /// A subpath rule for the real path of `url`, which need not exist yet.
    public static func subpath(resolving url: URL) -> SandboxPath {
        .subpath(resolvedPath(url))
    }

    /// A literal rule for the real path of `url`, which need not exist yet.
    public static func literal(resolving url: URL) -> SandboxPath {
        .literal(resolvedPath(url))
    }

    /// The real path of `url`: symlinks resolved, `.` and `..` removed, no trailing slash.
    ///
    /// For a path that does not exist yet, the deepest existing ancestor is resolved and the rest
    /// appended, so a rule written before a folder is created still matches once it is. A part
    /// that is created later as a symlink is not followed; writes through it then fall outside
    /// the rule, which fails closed.
    public static func resolvedPath(_ url: URL) -> String {
        resolvedPath(url.absoluteURL.path(percentEncoded: false))
    }

    static func resolvedPath(_ path: String) -> String {
        var existing = path
        var missing: [String] = []
        var base = "/"
        while !existing.isEmpty, existing != "/" {
            if let resolved = realpath(existing, nil) {
                base = String(cString: resolved)
                free(resolved)
                break
            }
            let ns = existing as NSString
            missing.insert(ns.lastPathComponent, at: 0)
            existing = ns.deletingLastPathComponent
        }

        // What is left never existed, so no symlink can sit in it and `..` only drops the part
        // before it, as the kernel would once those folders are made.
        var components = base.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for part in missing {
            switch part {
            case "", ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(part)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    /// `path` with every regex metacharacter escaped, to build a ``regex(_:)`` rule from a real
    /// path such as the home folder. Seatbelt regexes are POSIX extended regexes.
    public static func regexEscaped(_ path: String) -> String {
        var result = ""
        for character in path {
            if "\\^$.|?*+()[]{}".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// The rule as a Seatbelt filter, or nil when it cannot be written safely.
    ///
    /// A path with a control character (newline, NUL, ...) is dropped instead of escaped: the
    /// profile's string syntax has no escape we trust for them, and a missing writable rule only
    /// denies more, while a mangled one might allow something else. A subpath or literal that is
    /// not absolute is dropped for the same reason.
    var filter: String? {
        switch self {
        case .subpath(let path):
            guard path.hasPrefix("/"), let quoted = Self.quoted(path) else { return nil }
            return "(subpath \(quoted))"
        case .literal(let path):
            guard path.hasPrefix("/"), let quoted = Self.quoted(path) else { return nil }
            return "(literal \(quoted))"
        case .regex(let pattern):
            guard let quoted = Self.quoted(pattern) else { return nil }
            return "(regex \(quoted))"
        }
    }

    static func quoted(_ string: String) -> String? {
        var result = "\""
        for scalar in string.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
            if scalar == "\\" || scalar == "\"" { result.append("\\") }
            result.unicodeScalars.append(scalar)
        }
        return result + "\""
    }
}
