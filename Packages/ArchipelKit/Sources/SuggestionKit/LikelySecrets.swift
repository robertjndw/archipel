import Foundation

/// What is kept out of prompts because it is probably a secret, and no suggestion gets better by it.
/// A guess by name and shape: it catches the usual places, not every one.
enum LikelySecrets {
    private static let names: Set<String> = [
        ".env", ".envrc", ".netrc", ".npmrc", ".pypirc", ".pgpass", ".htpasswd", ".git-credentials",
        "credentials", "credentials.json", "credentials.toml",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
    ]
    private static let extensions: Set<String> = [
        "env", "pem", "key", "p8", "p12", "pfx", "jks", "keystore", "kdbx", "tfvars", "tfstate",
    ]
    /// `.env.example` and the like are there to be shared.
    private static let templateSuffixes = [".example", ".sample", ".template", ".dist"]
    private static let dataExtensions: Set<String> = ["json", "yml", "yaml", "toml", "ini", "properties", "txt"]

    static func isSecretFile(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if templateSuffixes.contains(where: name.hasSuffix) { return false }
        if names.contains(name) || name.hasPrefix(".env.") { return true }
        let parts = name.split(separator: ".")
        guard parts.count > 1, let last = parts.last.map(String.init) else { return false }
        return extensions.contains(last) || (["secret", "secrets"].contains(parts[0]) && dataExtensions.contains(last))
    }

    /// `text` without private keys, and without tokens whose issuers gave them a shape of their own.
    static func redacted(_ text: String) -> String {
        text.replacing(/-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|\z)/.dotMatchesNewlines(), with: "[redacted]")
            // No \b in front: it sees no boundary after the colon of "https://user:ghp_..." or an underscore.
            .replacing(
                /(^|[^A-Za-z0-9])(?:sk-[A-Za-z0-9_\-]{20,}|[sr]k_live_[A-Za-z0-9]{16,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|glpat-[A-Za-z0-9_\-]{20,}|npm_[A-Za-z0-9]{36}|xox[abeprs]-[A-Za-z0-9\-]{10,}|A(KIA|SIA)[A-Z0-9]{16}|AIza[A-Za-z0-9_\-]{35}|eyJ[A-Za-z0-9_\-]{10,}\.eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,})/
            ) { "\($0.output.1)[redacted]" }
    }
}
