import Foundation

/// What is accepted from the registry and from a package, wherever it is going to be installed.
enum ACPInstallRules {
    static func isSafeComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.hasPrefix(".")
            && !value.contains("/") && !value.contains("\0")
    }

    /// Rejects absolute paths and any `..` segment up front; the symlink-resolved check after
    /// unpacking covers what a lexical test cannot.
    static func validate(cmd: String) throws {
        let parts = cmd.split(separator: "/", omittingEmptySubsequences: false)
        if cmd.isEmpty || cmd.hasPrefix("/") || cmd.hasPrefix("~") || cmd.contains("\0") || parts.contains("..") {
            throw ACPInstallError.invalidCommand(cmd)
        }
    }

    /// The package name of an exact, registry-hosted npm spec such as `@scope/name@1.2.3`, or nil
    /// for anything else. Deliberately narrow: the spec is handed to npm, and a tampered registry
    /// must not be able to smuggle in a URL, a path, a git source, a version range or a flag.
    static func packageName(ofSpec spec: String) -> String? {
        let name = "[A-Za-z0-9][A-Za-z0-9._~-]*"
        let pattern = "^((?:@\(name)/)?\(name))@[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?$"
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: spec, range: NSRange(spec.startIndex..., in: spec)),
              let range = Range(match.range(at: 1), in: spec)
        else { return nil }
        return String(spec[range])
    }

    /// The program that the `package.json` of `name` declares, relative to the package.
    static func bin(in manifest: [String: Any], package name: String) throws -> String {
        let relative: String
        switch manifest["bin"] {
        case let single as String:
            relative = single
        case let table as [String: String]:
            let unscoped = String(name.split(separator: "/").last ?? Substring(name))
            if let match = table[unscoped] {
                relative = match
            } else if table.count == 1, let only = table.values.first {
                relative = only
            } else if table.isEmpty {
                throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "it declares no bin"))
            } else {
                let keys = table.keys.sorted().joined(separator: ", ")
                throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "it declares several bins (\(keys)) and none is named \"\(unscoped)\""))
            }
        default:
            throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "it declares no bin"))
        }
        guard !relative.isEmpty, !relative.contains("\0") else {
            throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "its bin path is empty"))
        }
        return relative
    }
}
