import Foundation
import Synchronization
import Testing
@testable import GitKit

/// The question about an address, as it comes up in the middle of a push.
struct RelayedOperationTests {
    private let relay = GitRelay(root: URL(filePath: "/nowhere"))
    private let approval = GitRelayApproval(machine: UUID(), repository: "/home/me/repo", address: try! GitRelayAddress("git@github.com:me/repo.git"))

    private func run(isAttended: Bool = true, answer: Bool?) async -> (asked: Int, worked: Int, error: (any Error)?) {
        let counts = Mutex((asked: 0, worked: 0))
        var failure: (any Error)?
        do {
            try await GitClient.relayed(through: relay, asking: { _, _ in counts.withLock { $0.asked += 1 }; return answer }, isAttended: isAttended) { relay in
                guard relay.approvals.contains(approval) else { throw GitRelayError.addressNotApproved(remote: "origin", approval) }
                counts.withLock { $0.worked += 1 }
            }
        } catch { failure = error }
        let (asked, worked) = counts.withLock { $0 }
        return (asked, worked, failure)
    }

    @Test func aYesIsKeptAndTheWorkGoesOn() async {
        let first = await run(answer: true)
        #expect(first.asked == 1 && first.worked == 1 && first.error == nil)
        let second = await run(answer: false)
        #expect(second.asked == 0 && second.worked == 1)
    }

    @Test func aNoIsACancelAndApprovesNothing() async {
        let result = await run(answer: false)
        #expect(result.worked == 0 && result.error is CancellationError && relay.approvals.isEmpty)
    }

    @Test func withNobodyToAskTheReasonIsTheError() async {
        for result in [await run(answer: nil), await run(isAttended: false, answer: true)] {
            #expect(result.worked == 0 && result.error as? GitRelayError == .addressNotApproved(remote: "origin", approval))
        }
        #expect(relay.approvals.isEmpty)
    }

    @Test func anAgentWithoutALoginIsNotToldToFetch() throws {
        var request = try GitHubParser.pullRequest(Data(#"{"number":7,"title":"t","url":"https://github.com/me/repo/pull/7","state":"OPEN","isDraft":false,"baseRefName":"main","headRefName":"x"}"#.utf8))
        request.baseBranch = "main"
        let local = ConflictPrompt.text(request: request, conflicts: nil)
        let remote = ConflictPrompt.text(request: request, conflicts: nil, canFetch: false)
        #expect(local.contains("git fetch origin main") && !remote.contains("git fetch"))
        #expect(remote.contains("`git merge origin/main`") && remote.contains("don't fetch or push"))
        // Only what was really fetched is called that.
        #expect(remote.contains("may be out of date"))
        for isCurrent in [true, false] {
            let conflicts = BranchConflicts(remote: "origin", branch: "main", files: ["a"], isCurrent: isCurrent)
            let text = ConflictPrompt.text(request: request, conflicts: conflicts, canFetch: false)
            #expect(text.contains("was just fetched") == isCurrent && text.contains("may be out of date") == !isCurrent)
        }
    }
}
