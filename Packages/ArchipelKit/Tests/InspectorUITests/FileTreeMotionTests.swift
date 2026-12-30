import Foundation
import Testing
@testable import InspectorUI

struct FileTreeMotionTests {
    private func nodes(_ count: Int) -> [FileNode] {
        (0..<count).map { FileNode(url: URL(filePath: "/repo/f\($0)"), name: "f\($0)", isDirectory: false) }
    }

    @Test func theTreeItselfArrivesAtOnceAndAFolderUnfolds() {
        #expect(!FileTreeMotion.animates(from: nil, to: nodes(3), isRoot: true, shown: 0))
        #expect(FileTreeMotion.animates(from: nil, to: nodes(3), isRoot: false, shown: 5))
        #expect(!FileTreeMotion.animates(from: nil, to: nodes(FileTreeMotion.maxOpenedRows + 1), isRoot: false, shown: 5))
    }

    @Test func aFewNewOrGoneFilesAnimate() {
        #expect(FileTreeMotion.animates(from: nodes(5), to: nodes(7), isRoot: true, shown: 5))
        #expect(FileTreeMotion.animates(from: nodes(7), to: nodes(5), isRoot: false, shown: 7))
        #expect(!FileTreeMotion.animates(from: nodes(5), to: nodes(50), isRoot: true, shown: 5))
    }

    @Test func aLongTreeNeverAnimates() {
        let shown = ChangeListMotion.maxRows
        #expect(!FileTreeMotion.animates(from: nodes(5), to: nodes(6), isRoot: false, shown: shown))
        #expect(!FileTreeMotion.animates(from: nil, to: nodes(1), isRoot: false, shown: shown))
        #expect(!FileTreeMotion.animates(opening: 1, shown: shown))
        #expect(FileTreeMotion.animates(opening: 1, shown: shown - 1))
    }
}
