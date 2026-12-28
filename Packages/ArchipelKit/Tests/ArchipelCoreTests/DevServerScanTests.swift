import Foundation
import Testing
@testable import ArchipelCore

struct DevServerScanTests {
    private let banner = "Local: http://localhost:5173/"

    private func look(_ scan: inout DevServerScan, open: Set<Int>, _ verdict: DevServerAttribution.Verdict = .accept) {
        scan.update(probed: scan.links + scan.candidates, open: open) { _, _ in verdict }
    }

    @Test func aNamedPortIsShownOnceItIsOpen() {
        var scan = DevServerScan()
        scan.read(banner)
        #expect(scan.links.isEmpty && scan.candidates.map(\.port) == [5173])
        look(&scan, open: [])
        #expect(scan.links.isEmpty)
        // A port nobody named is no server of this session, whoever says that it is open.
        look(&scan, open: [5173, 22])
        #expect(scan.links.map(\.port) == [5173] && scan.candidates.isEmpty)
    }

    @Test func oneThatNeverOpensIsGivenUpAndCanComeBack() {
        var scan = DevServerScan()
        scan.read(banner)
        for _ in 0..<5 { look(&scan, open: []) }
        #expect(scan.candidates.isEmpty)
        scan.read(banner)
        #expect(scan.candidates.isEmpty)
        scan.read(banner + "\nrestarted")
        look(&scan, open: [5173])
        #expect(scan.links.count == 1)
    }

    @Test func anothersServerIsNotShown() {
        var scan = DevServerScan()
        scan.read(banner)
        for _ in 0..<5 { look(&scan, open: [5173], .veto) }
        #expect(scan.links.isEmpty && scan.candidates.isEmpty)
    }

    @Test func waitingForTheOwnerCostsNoProbes() {
        var scan = DevServerScan()
        let start = ContinuousClock.now
        scan.read(banner)
        for second in 0..<20 {
            scan.update(probed: scan.candidates, open: [5173], now: start + .seconds(second)) { _, since in
                #expect(since == start)
                return .wait
            }
        }
        look(&scan, open: [5173])
        #expect(scan.links.count == 1)
    }

    @Test func aStoppedServerGoesAfterTwoMisses() {
        var scan = DevServerScan()
        scan.read(banner)
        look(&scan, open: [5173])
        look(&scan, open: [])
        #expect(scan.links.count == 1)
        look(&scan, open: [5173])
        look(&scan, open: [])
        #expect(scan.links.count == 1)
        look(&scan, open: [])
        #expect(scan.links.isEmpty)
    }

    /// Confirmed ones are looked at less often, and not looking is not a miss.
    @Test func whatWasNotLookedAtStays() {
        var scan = DevServerScan()
        scan.read(banner)
        look(&scan, open: [5173])
        for _ in 0..<5 { scan.update(probed: [], open: []) { _, _ in .accept } }
        #expect(scan.links.count == 1)
    }
}
