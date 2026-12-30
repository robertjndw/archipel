import GitKit
import Testing
@testable import InspectorUI

struct ChangeListMotionTests {
    private func ids(_ count: Int, staged: Bool = false, prefix: String = "f") -> [ChangeID] {
        (0..<count).map { ChangeID(path: "\(prefix)\($0).txt", staged: staged) }
    }

    @Test func nothingShownYetNeverAnimates() {
        #expect(!ChangeListMotion.animates(from: nil, to: ids(3)))
    }

    @Test func aListCanAllowMoreChangedRows() {
        #expect(!ChangeListMotion.animates(from: [], to: ids(20)))
        #expect(ChangeListMotion.animates(from: [], to: ids(20), maxChanged: 30))
        #expect(!ChangeListMotion.animates(from: [], to: ids(31), maxChanged: 30))
    }

    @Test func stagingAFileAnimates() {
        let before = ids(5)
        var after = before
        after[2].staged = true
        #expect(ChangeListMotion.animates(from: before, to: after))
        #expect(ChangeListMotion.animates(from: after, to: before))
    }

    @Test func aHandfulOfNewOrGoneFilesAnimates() {
        #expect(ChangeListMotion.animates(from: ids(5), to: ids(8)))
        #expect(ChangeListMotion.animates(from: ids(8), to: ids(5)))
    }

    @Test func manyChangedRowsDoNotAnimate() {
        let before = ids(20)
        let after = before.map { ChangeID(path: $0.path, staged: true) }
        #expect(!ChangeListMotion.animates(from: before, to: after))
        #expect(!ChangeListMotion.animates(from: ids(6), to: ids(6, prefix: "g")))
    }

    @Test func boundsAreInclusive() {
        let before = ids(ChangeListMotion.maxRows)
        #expect(ChangeListMotion.animates(from: before, to: before))
        let moved = ChangeListMotion.maxChangedRows / 2
        var after = before
        for index in 0..<moved { after[index].staged = true }
        #expect(ChangeListMotion.animates(from: before, to: after))
        after[moved].staged = true
        #expect(!ChangeListMotion.animates(from: before, to: after))
    }

    @Test func largeListsNeverAnimateEvenForOneRow() {
        let before = ids(ChangeListMotion.maxRows + 1)
        var after = before
        after[0].staged = true
        #expect(!ChangeListMotion.animates(from: before, to: after))
        #expect(!ChangeListMotion.animates(from: ids(3), to: ids(ChangeListMotion.maxRows + 1)))
        #expect(!ChangeListMotion.animates(from: before, to: before))
    }

    @Test func listingKeepsBothSidesOfAPartlyStagedFile() {
        let change = GitFileChange(path: "a.txt", kind: .modified)
        let status = GitStatus(branch: "main", staged: [change], unstaged: [change])
        #expect(ChangeListMotion.listing(of: status) == [
            ChangeID(path: "a.txt", staged: true),
            ChangeID(path: "a.txt", staged: false),
        ])
    }
}
