import Foundation
import Testing
@testable import RemoteKit

@Suite struct HeardMachinesTests {
    private let id = UUID()

    @Test func aMachineIsHeardFromTheConnectionOnUntilItIsReallyGone() {
        var heard = HeardMachines()
        func follow(_ reach: MachineReach) -> Bool {
            heard.follow([id: reach])
            return heard.contains(id)
        }
        // At launch, before there was any connection.
        #expect(!follow(.disconnected(nil)))
        #expect(!follow(.connecting))
        #expect(follow(.connected))
        #expect(follow(.connecting))
        #expect(!follow(.retrying(.timedOut)))
        #expect(!follow(.connecting))
        #expect(follow(.connected))
        #expect(!follow(.disconnected(.needsAnswer)))
    }

    @Test func aRemovedMachineIsNotHeard() {
        var heard = HeardMachines()
        heard.follow([id: .connected])
        heard.follow([:])
        #expect(!heard.contains(id))
        heard.follow([id: .connecting])
        #expect(!heard.contains(id))
    }
}
