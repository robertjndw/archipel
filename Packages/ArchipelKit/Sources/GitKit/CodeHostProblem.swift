import Foundation

/// Why a pull request could not be looked up.
public enum CodeHostProblem: Error, Equatable, Sendable, LocalizedError {
    case signedOut
    /// `gh` can't tell which of several remotes the pull requests are on, and asks nobody.
    case noDefaultRepository
    /// The repository isn't on a host this one knows, so it has no pull requests to miss.
    case notOnHost
    case failed(String)

    init(_ output: GitProcess.Output) {
        switch GitHubFailure(output) {
        case .signedOut: self = .signedOut
        case .noDefaultRepository: self = .noDefaultRepository
        case .unknownHost, .noRemote, .notRepository: self = .notOnHost
        case .other: self = .failed(GitError(command: "gh", output: output).message)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .signedOut: String(localized: "Sign in to GitHub to see pull requests by running “gh auth login” in Terminal.")
        case .noDefaultRepository: String(localized: "To see pull requests, choose this repository's home on GitHub by running “gh repo set-default” in Terminal.")
        case .notOnHost: String(localized: "This repository isn't on GitHub.")
        case .failed(let message): message
        }
    }

    /// Whether the user can put it right, and would otherwise never learn why no pull request shows.
    public var needsUser: Bool {
        switch self {
        case .signedOut, .noDefaultRepository: true
        case .notOnHost, .failed: false
        }
    }
}

/// What a failed gh run is about. gh has no exit codes for these cases apart from 4 for missing
/// authentication, so its messages, checked against gh 2.107, are the signal.
enum GitHubFailure: Equatable {
    case unknownHost, noRemote, notRepository, noDefaultRepository, signedOut, other

    init(_ output: GitProcess.Output) {
        func says(_ text: String) -> Bool { output.stderr.localizedCaseInsensitiveContains(text) }

        // Before the sign-in check: this message also suggests `gh auth login`.
        if says("none of the git remotes configured for this repository point to a known GitHub host") {
            self = .unknownHost
        } else if says("no git remotes found") {
            self = .noRemote
        } else if says("not a git repository") {
            self = .notRepository
        } else if says("gh repo set-default") {
            self = .noDefaultRepository
        } else if output.status == 4 || says("To get started with GitHub CLI") || (says("HTTP 401") && says("gh auth login")) {
            // Exit code 4 and "To get started with GitHub CLI" mean no account at all; a 401 means
            // the stored token was revoked or expired.
            self = .signedOut
        } else {
            self = .other
        }
    }
}
