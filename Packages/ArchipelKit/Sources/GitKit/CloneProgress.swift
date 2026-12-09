import Foundation

/// Where a clone is, as one bar.
public struct CloneProgress: Equatable, Sendable {
    public var phase: Phase
    /// Overall, 0 to 1. Never goes back within a clone.
    public var fraction: Double

    public enum Phase: Sendable {
        case connecting, counting, receiving, resolving, checkingOut
    }

    public init(phase: Phase, fraction: Double) {
        self.phase = phase
        self.fraction = fraction
    }
}

/// Turns what `git clone --progress` writes to stderr into `CloneProgress`.
///
/// git redraws a progress line by ending each update with `\r`, and only ends it with `\n` once
/// that step is done. Reads from the pipe cut through both at random, so the unfinished tail of
/// one chunk is kept for the next, as bytes, since a cut can also split a character.
struct CloneProgressParser {
    private var pending = Data()
    private var last = CloneProgress(phase: .connecting, fraction: 0)

    /// The progress after `chunk`, nil when it moved nothing forward.
    mutating func feed(_ chunk: Data) -> CloneProgress? {
        pending.append(chunk)
        var segments = pending.split(omittingEmptySubsequences: false) { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }
        pending = Data(segments.removeLast())

        let before = last
        for segment in segments {
            guard let update = Self.progress(in: String(decoding: segment, as: UTF8.self)) else { continue }
            // A late line from an earlier step, such as the remote still counting, must not move
            // the bar back.
            if update.fraction >= last.fraction, Self.rank(update.phase) >= Self.rank(last.phase) {
                last = update
            }
        }
        return last == before ? nil : last
    }

    /// Nil for anything that is not a progress update, such as an error or the remote's own text.
    static func progress(in line: some StringProtocol) -> CloneProgress? {
        var text = Substring(line)
        let isRemote = text.hasPrefix("remote: ")
        if isRemote { text = text.dropFirst("remote: ".count) }
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let label = text[..<colon]
        let rest = text[text.index(after: colon)...].drop { $0 == " " }

        switch label {
        case "Enumerating objects", "Counting objects", "Compressing objects":
            return CloneProgress(phase: .counting, fraction: 0)
        case _ where isRemote:
            return nil
        default:
            break
        }
        let weights: (phase: CloneProgress.Phase, start: Double, end: Double)
        switch label {
        case "Receiving objects": weights = (.receiving, 0, 0.8)
        case "Resolving deltas": weights = (.resolving, 0.8, 0.95)
        case "Updating files", "Checking out files": weights = (.checkingOut, 0.95, 1)
        default: return nil
        }
        guard let percent = rest.split(separator: "%", maxSplits: 1).first.flatMap({ Double($0) }), (0...100).contains(percent) else { return nil }
        // Exact at 100%, so the end of the last step is a full bar rather than a rounding short of it.
        let fraction = percent == 100 ? weights.end : weights.start + (weights.end - weights.start) * percent / 100
        return CloneProgress(phase: weights.phase, fraction: fraction)
    }

    /// Lines git writes on its way that say nothing about why it failed.
    static func isNoise(_ line: some StringProtocol) -> Bool {
        if progress(in: line) != nil { return true }
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || text.hasPrefix("Cloning into ") || text.hasPrefix("remote: Total ")
    }

    private static func rank(_ phase: CloneProgress.Phase) -> Int {
        switch phase {
        case .connecting: 0
        case .counting: 1
        case .receiving: 2
        case .resolving: 3
        case .checkingOut: 4
        }
    }
}
