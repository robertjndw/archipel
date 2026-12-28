import Foundation
import Testing
@testable import ArchipelCore

struct DevServerScanTests {
    private let banner = "Local: http://localhost:5173/"

    private func look(_ scan: inout DevServerScan, open: Set<Int>, _ verdict: DevServerAttribution.Verdict = .accept) {
        scan.update(probed: scan.links + scan.candidates, open: open) { _, _ in verdict }
    }

    private func read(_ text: String, into scan: inout DevServerScan) {
        if scan.isNew(text) { scan.read(DevServerDetector.links(in: text)) }
    }

    @Test func aNamedPortIsShownOnceItIsOpen() {
        var scan = DevServerScan()
        read(banner, into: &scan)
        #expect(scan.links.isEmpty && scan.candidates.map(\.port) == [5173])
        look(&scan, open: [])
        #expect(scan.links.isEmpty)
        // A port nobody named is no server of this session, whoever says that it is open.
        look(&scan, open: [5173, 22])
        #expect(scan.links.map(\.port) == [5173] && scan.candidates.isEmpty)
    }

    @Test func oneThatNeverOpensIsGivenUpAndCanComeBack() {
        var scan = DevServerScan()
        read(banner, into: &scan)
        for _ in 0..<5 { look(&scan, open: []) }
        #expect(scan.candidates.isEmpty)
        read(banner, into: &scan)
        #expect(scan.candidates.isEmpty)
        read(banner + "\nrestarted", into: &scan)
        look(&scan, open: [5173])
        #expect(scan.links.count == 1)
    }

    @Test func anothersServerIsNotShown() {
        var scan = DevServerScan()
        read(banner, into: &scan)
        for _ in 0..<5 { look(&scan, open: [5173], .veto) }
        #expect(scan.links.isEmpty && scan.candidates.isEmpty)
    }

    @Test func waitingForTheOwnerCostsNoProbes() {
        var scan = DevServerScan()
        let start = ContinuousClock.now
        read(banner, into: &scan)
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
        read(banner, into: &scan)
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
        read(banner, into: &scan)
        look(&scan, open: [5173])
        for _ in 0..<5 { scan.update(probed: [], open: []) { _, _ in .accept } }
        #expect(scan.links.count == 1)
    }

    /// The text is searched while machines answer about the ports named before.
    @Test func aServerConfirmedDuringTheSearchIsNotAskedAboutAgain() {
        var scan = DevServerScan()
        read(banner, into: &scan)
        let text = banner + "\nready"
        let isNew = scan.isNew(text)
        #expect(isNew)
        let detected = DevServerDetector.links(in: text)
        look(&scan, open: [5173])
        scan.read(detected)
        #expect(scan.links.map(\.port) == [5173] && scan.candidates.isEmpty)
    }

    @Test func manyTextsAreSearchedApart() async {
        let found = await DevServerDetector.links(inEach: [1: banner, 2: "nothing here", 3: "http://localhost:3000"])
        #expect(found.mapValues { $0.map(\.port) } == [1: [5173], 2: [], 3: [3000]])
    }
}
