import Foundation

/// What is known about the servers one session named in its output. Takes the text, says which
/// ports to look at, and takes what was found there. Where the ports are, on this Mac or on
/// another machine, makes no difference to it.
///
/// The caller searches the text, so that it can do so off the main actor: `isNew` says whether that
/// is needed, and `read` takes the result.
public struct DevServerScan: Sendable {
    /// Confirmed servers, oldest first.
    public private(set) var links: [DevServerLink] = []
    /// Seen in the output but not yet accepting connections, with the probes left before giving up.
    public private(set) var candidates: [DevServerLink] = []
    private var probesLeft: [Int: Int] = [:]
    /// When each candidate port was first found open, to know when its owner should be known.
    private var openSince: [Int: ContinuousClock.Instant] = [:]
    /// Consecutive failed probes per confirmed port; one alone is not trusted.
    private var misses: [Int: Int] = [:]
    private var textHash: Int?

    /// Servers often print their URL a moment before they bind, or the first
    /// probe lands while they restart.
    private static let candidateProbes = 5
    private static let missesBeforeRemoval = 2

    public init() {}

    /// Whether `text` differs from the one last asked about.
    public mutating func isNew(_ text: String) -> Bool {
        let hash = text.hashValue
        defer { textHash = hash }
        return hash != textHash
    }

    /// `detected` are the servers named in the newest text.
    public mutating func read(_ detected: [DevServerLink]) {
        let known = Set(links.map(\.port))
        let fresh = detected.filter { !known.contains($0.port) }
        for link in fresh where probesLeft[link.port] == nil { probesLeft[link.port] = Self.candidateProbes }
        candidates = DevServerDetector.merge(known: candidates, detected: fresh)
    }

    /// `probed` are the links that were looked at, and `open` the ports of those that something
    /// listens on. `verdict` gets a candidate's port and when it was first found open.
    public mutating func update(
        probed: [DevServerLink], open: Set<Int>, now: ContinuousClock.Instant = .now,
        verdict: (_ port: Int, _ openSince: ContinuousClock.Instant) -> DevServerAttribution.Verdict
    ) {
        for link in probed where links.contains(where: { $0.port == link.port }) {
            if open.contains(link.port) {
                misses[link.port] = nil
            } else {
                misses[link.port, default: 0] += 1
                guard misses[link.port, default: 0] >= Self.missesBeforeRemoval else { continue }
                links.removeAll { $0.port == link.port }
                misses[link.port] = nil
            }
        }
        for link in candidates {
            guard open.contains(link.port) else {
                openSince[link.port] = nil
                probesLeft[link.port, default: 1] -= 1
                continue
            }
            let since = openSince[link.port] ?? now
            openSince[link.port] = since
            switch verdict(link.port, since) {
            case .accept:
                links = DevServerDetector.merge(known: links, detected: [link])
                probesLeft[link.port] = nil
            case .veto:
                // Spent rather than dropped at once: the owner's server may be the one that
                // just stopped, with this session's taking the port before the next process scan.
                probesLeft[link.port, default: 1] -= 1
            case .wait:
                // Waiting on the process scan is not the server failing to answer, so a slow
                // scan cannot run out a real server's probes.
                break
            }
        }
        // Drop the counter along with the candidate: a leftover zero would stop the same
        // port from ever being re-armed when a slow server finally binds and is seen again.
        probesLeft = probesLeft.filter { $0.value > 0 }
        candidates.removeAll { probesLeft[$0.port] == nil }
        openSince = openSince.filter { port, _ in candidates.contains { $0.port == port } }
    }
}
