import Foundation
import Testing
@testable import RemoteKit

@Suite struct ReachTests {
    private let error = RemoteError.unreachable("Connection refused")
    private var waiting: RemoteMachine.Phase { .waiting(until: .distantFuture, error) }
    private var connected: RemoteMachine.Phase {
        get throws { .connected(try JSONDecoder().decode(RemoteSystem.self, from: Data(#"{"os":"linux","arch":"aarch64"}"#.utf8))) }
    }

    /// The reach after each of `phases`, which follow each other.
    private func reaches(_ phases: [RemoteMachine.Phase], history: inout MachineReach.History) -> [MachineReach] {
        phases.map { phase in
            history.follow(phase)
            return MachineReach(phase, after: history)
        }
    }

    @Test func aFirstTryIsConnectingAndItsFailureStays() {
        var history = MachineReach.History()
        #expect(reaches([.connecting, .installing, waiting, .connecting, waiting, .connecting], history: &history)
            == [.connecting, .connecting, .retrying(error), .retrying(error), .retrying(error), .retrying(error)])
    }

    @Test func aBriefLossIsOnlyConnecting() throws {
        var history = MachineReach.History()
        #expect(reaches([try connected, waiting, .connecting, waiting, try connected], history: &history)
            == [.connected, .connecting, .connecting, .connecting, .connected])
    }

    @Test func aLongLossIsAFailureWithItsReason() throws {
        var history = MachineReach.History()
        _ = reaches([try connected, waiting], history: &history)
        history.runOutOfPatience()
        #expect(MachineReach(waiting, after: history) == .retrying(error))
        #expect(reaches([.connecting], history: &history) == [.retrying(error)])
        // Another loss later on starts from the beginning.
        #expect(reaches([try connected, waiting], history: &history) == [.connected, .connecting])
    }

    @Test func whoeverAsksGetsAnAnswer() throws {
        var history = MachineReach.History()
        _ = reaches([try connected, waiting], history: &history)
        history.startOver()
        #expect(reaches([.connecting, waiting], history: &history) == [.connecting, .retrying(error)])
        history.startOver()
        #expect(reaches([.connecting, .failed(.hostKeyChanged(nil))], history: &history) == [.connecting, .disconnected(.hostKeyChanged(nil))])
    }

    /// Cancelling a question hangs up. Nothing is on its way then, and nothing went wrong.
    @Test func hangingUpLeavesNothingBehind() {
        var history = MachineReach.History()
        #expect(reaches([.connecting, .idle], history: &history) == [.connecting, .disconnected(nil)])
        #expect(reaches([waiting, .idle, .connecting], history: &history) == [.retrying(error), .disconnected(nil), .connecting])
    }
}
