import Foundation

/// What npm prints when it fails: up to a dozen lines, of which one says why.
enum NpmOutput {
    private static let networkCodes: Set<String> = [
        "ENOTFOUND", "EAI_AGAIN", "ETIMEDOUT", "ECONNREFUSED", "ECONNRESET", "ENETUNREACH", "ENETDOWN", "EHOSTUNREACH", "ERR_SOCKET_TIMEOUT",
    ]

    /// For npm on this Mac. A machine that can't reach the registry says nothing about the internet
    /// connection here.
    static func failure(_ stderr: String) -> ACPInstallError {
        let code = lines(of: stderr).lazy.compactMap { $0.hasPrefix("code ") ? String($0.dropFirst(5)) : nil }.first
        if let code, networkCodes.contains(code) { return .noNetwork }
        if code == "ENOSPC" || stderr.localizedCaseInsensitiveContains("no space left on device") { return .diskFull }
        return .npmFailed(stderr: stderr)
    }

    /// The line that says what went wrong. npm puts codes and paths before it, and general advice
    /// after it. When a package's install script failed, this is the first line the script printed.
    static func reason(in stderr: String) -> String? {
        let lines = lines(of: stderr)
        let preamble = ["code ", "errno ", "syscall ", "path ", "dest ", "command "]
        return lines.first { line in !preamble.contains(where: line.hasPrefix) } ?? lines.first
    }

    private static func lines(of stderr: String) -> [String] {
        stderr.split(whereSeparator: \.isNewline).compactMap { line in
            var text = line[...]
            for prefix in ["npm error", "npm ERR!"] where text.hasPrefix(prefix) { text = text.dropFirst(prefix.count) }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}
