import Darwin
import Foundation

/// Lists the names a user gave their machines in an ssh config, to suggest them.
public enum SSHConfigHosts {
    /// The plain `Host` names in the config at `url` and the files it includes, in the order they
    /// appear. Patterns are left out, since they name no machine. Never fails: what cannot be read
    /// is left out. Reads files, so call it away from the main thread.
    public static func aliases(in url: URL) -> [String] {
        aliases(in: url, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func aliases(in url: URL, home: URL) -> [String] {
        var reader = Reader(folder: url.deletingLastPathComponent(), home: home)
        reader.read(url, depth: 0)
        return reader.found
    }

    private struct Reader {
        let folder: URL
        let home: URL
        var found: [String] = []
        var seen: Set<String> = []
        /// A file including itself through a pattern multiplies on every level, so depth alone
        /// would not end it.
        var filesLeft = 200

        /// ssh's own limit for nested includes.
        static let maxDepth = 16
        static let maxFileSize = 1 << 20

        mutating func read(_ url: URL, depth: Int) {
            guard depth <= Self.maxDepth, filesLeft > 0 else { return }
            filesLeft -= 1
            // Only regular files: reading a pipe someone put there would never return.
            guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) <= Self.maxFileSize,
                  let data = try? Data(contentsOf: url)
            else { return }
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                var words = SSHConfigHosts.words(in: line)
                guard !words.isEmpty else { continue }
                switch words.removeFirst().lowercased() {
                case "host":
                    for name in words where !name.contains(where: { "*?!".contains($0) }) && SSHDestination(name) != nil {
                        if seen.insert(name).inserted { found.append(name) }
                    }
                case "include":
                    for pattern in words { matches(of: pattern).forEach { read($0, depth: depth + 1) } }
                default:
                    break
                }
            }
        }

        private func matches(of pattern: String) -> [URL] {
            let path: String
            if pattern.hasPrefix("~/") {
                path = home.path(percentEncoded: false).appendingSlash + pattern.dropFirst(2)
            } else if pattern.hasPrefix("/") {
                path = pattern
            } else {
                path = folder.path(percentEncoded: false).appendingSlash + pattern
            }
            var result = glob_t()
            defer { globfree(&result) }
            guard glob(path, 0, nil, &result) == 0, let paths = result.gl_pathv else { return [] }
            return (0..<Int(result.gl_matchc)).compactMap { index in
                paths[index].map { URL(filePath: String(cString: $0)) }
            }
        }
    }

    /// Splits `Key value "quoted value"` and `Key=value`. Empty for a comment.
    static func words(in line: some StringProtocol) -> [String] {
        var words: [String] = []
        var word = ""
        var isQuoted = false
        var hasWord = false
        for character in line {
            if character == "\"" {
                isQuoted.toggle()
                hasWord = true
            } else if !isQuoted, character.isWhitespace || (character == "=" && words.count + (hasWord ? 1 : 0) <= 1) {
                if hasWord { words.append(word) }
                word = ""
                hasWord = false
            } else if !isQuoted, !hasWord, character == "#" {
                break
            } else {
                word.append(character)
                hasWord = true
            }
        }
        if hasWord { words.append(word) }
        return words
    }
}

private extension String {
    var appendingSlash: String { hasSuffix("/") ? self : self + "/" }
}
