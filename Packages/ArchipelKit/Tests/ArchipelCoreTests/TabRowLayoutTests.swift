import Testing
@testable import ArchipelCore

struct TabRowLayoutTests {
    /// Nine tabs in a row with room for about four.
    private let row = TabRowLayout(rowWidth: 420, tabWidth: 100, tabCount: 9, spacing: 2, inset: 6, fade: 24)

    @Test func theLastTabBringsTheRowToItsEnd() {
        #expect(row.maximumOffset == 508)
        #expect(row.offset(showing: 8, from: 0) == 508)
    }

    @Test func theFirstTabBringsTheRowToItsStart() {
        #expect(row.offset(showing: 0, from: 508) == 0)
        // Flush with the edge is not enough: the fade would lie over it.
        #expect(row.offset(showing: 0, from: 6) == 0)
    }

    @Test func aTabInTheMiddleComesClearOfTheFades() {
        // It ends at 514, and 24 more keep it out of the fade.
        #expect(row.offset(showing: 4, from: 0) == 514 + 24 - 420)
        #expect(row.offset(showing: 4, from: 508) == 414 - 24)
    }

    @Test func aTabInFullViewMovesNothing() {
        #expect(row.offset(showing: 4, from: 200) == 200)
    }

    @Test func aRowThatFitsDoesNotScroll() {
        let short = TabRowLayout(rowWidth: 420, tabWidth: 200, tabCount: 2, spacing: 2, inset: 6, fade: 24)
        #expect(short.maximumOffset == 0)
        #expect(short.offset(showing: 1, from: 0) == 0)
    }

    @Test func aTabThatBarelyFitsIsCentered() {
        let narrow = TabRowLayout(rowWidth: 110, tabWidth: 100, tabCount: 5, spacing: 2, inset: 6, fade: 24)
        #expect(narrow.offset(showing: 2, from: 0) == 210 - 5)
        #expect(narrow.offset(showing: 2, from: 400) == 210 - 5)
    }
}
