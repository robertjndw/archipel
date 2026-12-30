import Foundation
import Testing
@testable import ArchipelCore

@MainActor struct UndoSubjectTests {
    private final class Target {}
    private let target = Target()

    private func register(_ ids: [UUID]?, on undo: UndoManager) {
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: target) { _ in }
        undo.setActionName("Archive Worktree")
        if let ids { undo.setUndoSubject(ids) }
        undo.endUndoGrouping()
    }

    private func manager() -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        return undo
    }

    @Test func twoWindowsWithActionsOfTheSameNameAreToldApart() {
        let first = UUID(), second = UUID()
        let a = manager(), b = manager()
        register([first], on: a)
        register([second], on: b)
        #expect(a.undoActionName == b.undoActionName)
        #expect(!a.undoes([second]))
        #expect(b.undoes([second]))
    }

    @Test func onlyTheActionOnTopCounts() {
        let first = UUID(), second = UUID()
        let undo = manager()
        #expect(!undo.undoes([first]))
        register([first], on: undo)
        register([second], on: undo)
        #expect(undo.undoes([second]) && !undo.undoes([first]))
        undo.undo()
        #expect(undo.undoes([first]))
        register(nil, on: undo)
        #expect(!undo.undoes([first]))
    }
}
