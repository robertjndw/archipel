import Foundation

/// The settings that decide where a plain `git push` sends a branch.
struct GitPushConfiguration {
    /// For `git config --get-regexp`. Section and variable names come back in lowercase.
    static let pattern = #"^(push\.default|remote\.pushdefault|remote\..*\.push|branch\..*\.(remote|merge|pushremote))$"#

    private var values: [String: String] = [:]

    /// `entries` are what `git config -z` prints: the key, a line break and the value. The last one counts.
    init(entries: some Sequence<some StringProtocol>) {
        for entry in entries {
            guard let end = entry.firstIndex(of: "\n") else { continue }
            values[String(entry[..<end])] = String(entry[entry.index(after: end)...])
        }
    }

    /// Whether the upstream of `branch` is only what it was started from, such as `origin/main` after
    /// `git checkout -b feature origin/main`: a branch of another name, which a plain push refuses.
    ///
    /// Not when the user set git up to push such a branch all the same, by `push.default` or with a
    /// remote of its own for pushing. What a plain push does then is what they asked for.
    func upstreamIsOnlyTheBase(of branch: String) -> Bool {
        guard let remote = values["branch.\(branch).remote"], let merge = values["branch.\(branch).merge"] else { return false }
        let pushRemote = values["branch.\(branch).pushremote"] ?? values["remote.pushdefault"] ?? remote
        // A branch of this same repository. Pushing to it publishes nothing, whatever the settings.
        if pushRemote == "." { return true }
        guard merge != "refs/heads/\(branch)", pushRemote == remote, values["remote.\(remote).push"] == nil else { return false }
        return ["simple", nil].contains(values["push.default"])
    }

    /// Spares the usual poll the question: an upstream that is the branch of the same name needs none.
    static func matters(upstream: String, branch: String) -> Bool {
        guard let slash = upstream.firstIndex(of: "/") else { return true }
        return upstream[upstream.index(after: slash)...] != branch
    }
}
