import Foundation

/// A push, pull, fetch or commit that takes a moment, for showing how far it is. Between machines the first
/// one brings over a whole history, and on this Mac a hook can run a whole test suite.
public struct GitTransfer: Equatable, Sendable {
    public var operation: GitOperation
    /// Nil until something is under way.
    public var progress: GitRelayProgress?

    public init(_ operation: GitOperation, progress: GitRelayProgress? = nil) {
        self.operation = operation
        self.progress = progress
    }

    /// Of the step in `title`, not of all of it.
    public var percentage: String? {
        switch progress {
        case .fromServer(let fraction?), .toMachine(let fraction?), .toServer(let fraction?): fraction.formatted(.percent.precision(.fractionLength(0)))
        default: nil
        }
    }

    /// The last line a hook printed.
    public var output: String? {
        if case .output(let line) = progress { line } else { nil }
    }

    public var title: String {
        let step = switch progress {
        case nil, .output:
            switch operation {
            case .push: String(localized: "Pushing")
            case .pull: String(localized: "Pulling")
            case .fetch: String(localized: "Fetching")
            case .commit: String(localized: "Committing")
            }
        case .fromServer: String(localized: "Downloading history")
        case .toMachine: String(localized: "Sending to the machine")
        // The repository's pre-push hook runs before the first byte.
        case .fromMachine(0): String(localized: "Waiting for the machine")
        case .fromMachine(let bytes): String(localized: "Getting commits, \(Int64(bytes).formatted(.byteCount(style: .file)))")
        case .toServer: String(localized: "Uploading")
        }
        return percentage.map { "\(step), \($0)" } ?? step
    }

    public var stopTitle: String {
        switch operation {
        case .push: String(localized: "Stop Push")
        case .pull: String(localized: "Stop Pull")
        case .fetch: String(localized: "Stop Fetch")
        case .commit: String(localized: "Stop Commit")
        }
    }
}
