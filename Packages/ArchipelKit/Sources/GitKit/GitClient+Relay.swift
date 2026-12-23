import Foundation
import RemoteFolderKit
import Synchronization

/// How push, pull and fetch reach a server for a folder on another machine: always from this Mac,
/// through the app's `GitRelay`. The app sets it once, for every client, since views make their own.
extension GitClient {
    /// Asks the user whether this Mac may sign in at an address. Nil when nobody could be asked.
    public typealias AddressQuestion = @Sendable (_ remote: String, _ approval: GitRelayApproval) async -> Bool?

    private static let relaying = Mutex<(relay: GitRelay, ask: AddressQuestion)?>(nil)

    public static func relay(through relay: GitRelay?, asking ask: @escaping AddressQuestion = { _, _ in nil }) {
        relaying.withLock { $0 = relay.map { ($0, ask) } }
    }

    static var relay: GitRelay? { relaying.withLock { $0?.relay } }

    /// With `isAttended` a new address is a question for the user, and a no ends it like a cancel.
    static func relayed(isAttended: Bool, _ work: (GitRelay) async throws -> Void) async throws {
        guard let (relay, ask) = relaying.withLock({ $0 }) else { throw RemoteFolderError() }
        try await relayed(through: relay, asking: ask, isAttended: isAttended, work)
    }

    static func relayed(through relay: GitRelay, asking ask: AddressQuestion, isAttended: Bool, _ work: (GitRelay) async throws -> Void) async throws {
        // Twice at most: a fetch and a push can go to two addresses.
        for _ in 0..<2 {
            do {
                return try await work(relay)
            } catch GitRelayError.addressNotApproved(let remote, let approval) where isAttended {
                guard let isApproved = await ask(remote, approval) else { throw GitRelayError.addressNotApproved(remote: remote, approval) }
                guard isApproved else { throw CancellationError() }
                relay.approve(approval)
            }
        }
        try await work(relay)
    }
}
