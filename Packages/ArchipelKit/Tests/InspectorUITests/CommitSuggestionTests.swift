import Foundation
import GitKit
import Testing
@testable import InspectorUI

/// A suggestion the test releases by hand, so the model can be inspected while it runs.
@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<String?, Never>?
    private(set) var calls: [(root: URL, staged: Bool)] = []

    func suggest(root: URL, staged: Bool) async -> String? {
        calls.append((root, staged))
        return await withCheckedContinuation { continuation = $0 }
    }

    func answer(_ text: String?) {
        continuation?.resume(returning: text)
        continuation = nil
    }
}

@MainActor
@Suite(.serialized)
struct CommitSuggestionTests {
    private let gate = Gate()

    /// Drafts are shared by path, so each test names its own root.
    private func model(_ message: String = "", status: GitStatusSample = .staged, root: String = #function) -> ChangesModel {
        ChangesModel.previewSample(status.status, root: URL(filePath: "/tmp/archipel-suggestion-tests/\(root)"), message: message)
    }

    private func start(_ model: ChangesModel) async {
        let gate = gate
        model.suggestMessage { root, staged in await gate.suggest(root: root, staged: staged) }
        // Lets the task reach the gate.
        while gate.calls.isEmpty { await Task.yield() }
    }

    private func settle(_ model: ChangesModel) async {
        while model.isSuggestingMessage { await Task.yield() }
    }

    @Test func theAnswerFillsAnEmptyField() async {
        let model = model()
        await start(model)
        #expect(model.isSuggestingMessage)
        gate.answer("  fix login crash\n")
        await settle(model)
        #expect(model.message == "fix login crash")
        #expect(model.suggestionArrivals == 1)
    }

    @Test func onlyAnAcceptedAnswerCountsAsAnArrival() async {
        let model = model()
        model.message = "typed"
        #expect(model.suggestionArrivals == 0)
        await start(model)
        gate.answer(nil)
        await settle(model)
        #expect(model.suggestionArrivals == 0)
    }

    @Test func theAnswerReplacesWhatTheFieldHeldWhenPressed() async {
        let model = model("wip")
        await start(model)
        gate.answer("fix login crash")
        await settle(model)
        #expect(model.message == "fix login crash")
    }

    /// An undo manager that needs no event loop to close its groups.
    private func undoManager(_ register: (UndoManager) -> Void) -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        register(undo)
        undo.endUndoGrouping()
        return undo
    }

    @Test func undoBringsTheReplacedDraftBack() async {
        let model = model("My own subject\n\nAnd why.")
        await start(model)
        gate.answer("fix login crash")
        await settle(model)
        let undo = undoManager { model.registerSuggestionUndo(with: $0) }

        undo.undo()
        #expect(model.message == "My own subject\n\nAnd why.")
        undo.redo()
        #expect(model.message == "fix login crash")
    }

    @Test func undoLeavesAMessageWrittenSinceAlone() async {
        let model = model("draft")
        await start(model)
        gate.answer("fix login crash")
        await settle(model)
        let undo = undoManager { model.registerSuggestionUndo(with: $0) }

        model.message = "written since"
        undo.undo()
        #expect(model.message == "written since")
    }

    @Test func clearingTheUndoOfOneWorktreeKeepsTheOthers() {
        let drafts = CommitMessageDrafts()
        let (here, there) = (URL(filePath: "/drafts/here"), URL(filePath: "/drafts/there"))
        for root in [here, there] { drafts.set("suggested", for: root) }
        let undo = undoManager {
            drafts.registerUndo(to: "mine", from: "suggested", for: here, with: $0)
            drafts.registerUndo(to: "mine", from: "suggested", for: there, with: $0)
        }

        drafts.removeUndo(for: here, from: undo)
        undo.undo()
        #expect(drafts.draft(for: here) == "suggested")
        #expect(drafts.draft(for: there) == "mine")
    }

    @Test func aSuggestionInAnEmptyFieldLeavesNothingToUndo() async {
        let model = model()
        await start(model)
        gate.answer("fix login crash")
        await settle(model)
        #expect(undoManager { model.registerSuggestionUndo(with: $0) }.undoActionName.isEmpty)
    }

    @Test func typingMeanwhileKeepsTheTypedText() async {
        let model = model()
        await start(model)
        model.message = "my own"
        // The view cancels on typing; without it the unchanged check still protects the text.
        gate.answer("fix login crash")
        await settle(model)
        #expect(model.message == "my own")
        #expect(model.suggestionMisses == 1)
    }

    @Test func cancellingDropsALateAnswerWithoutAMiss() async {
        let model = model()
        await start(model)
        model.cancelSuggestion()
        #expect(!model.isSuggestingMessage)
        gate.answer("fix login crash")
        await Task.yield()
        #expect(model.message.isEmpty)
        #expect(model.suggestionMisses == 0)
    }

    @Test func pressingAgainCancels() async {
        let model = model()
        await start(model)
        model.suggestMessage { _, _ in "never asked" }
        #expect(!model.isSuggestingMessage)
        gate.answer("fix login crash")
        await Task.yield()
        #expect(model.message.isEmpty)
    }

    @Test func noAnswerCountsAsAMissAndLeavesTheField() async {
        let model = model("draft")
        await start(model)
        gate.answer(nil)
        await settle(model)
        #expect(model.message == "draft")
        #expect(model.suggestionMisses == 1)
    }

    @Test func aBlankAnswerIsAMiss() async {
        let model = model()
        await start(model)
        gate.answer(" \n")
        await settle(model)
        #expect(model.message.isEmpty)
        #expect(model.suggestionMisses == 1)
    }

    @Test func theRootAndModeAreTheOnesAtPressTime() async {
        let staged = model(status: .staged)
        await start(staged)
        #expect(gate.calls.first?.staged == true)
        #expect(gate.calls.first?.root == staged.root)
        gate.answer(nil)
        await settle(staged)

        let all = model(status: .unstaged, root: "all")
        let second = Gate()
        all.suggestMessage { root, staged in await second.suggest(root: root, staged: staged) }
        while second.calls.isEmpty { await Task.yield() }
        #expect(second.calls.first?.staged == false)
        second.answer(nil)
    }

    @Test func nothingToCommitDoesNotStart() {
        let model = ChangesModel.previewSample(PreviewSamples.clean)
        model.suggestMessage { _, _ in "x" }
        #expect(!model.isSuggestingMessage)
    }

    @Test func anAnswerAfterAWorktreeSwitchLandsInItsOwnDraftOnly() async {
        let first = model(root: "one")
        await start(first)
        // The inspector turned to another worktree: a different model, a different draft.
        let other = model(root: "two")
        gate.answer("fix login crash")
        await settle(first)
        #expect(first.message == "fix login crash")
        #expect(other.message.isEmpty)
    }
}

@MainActor private enum GitStatusSample {
    case staged, unstaged
    var status: GitStatus { self == .staged ? PreviewSamples.stagedOnly : PreviewSamples.unstagedOnly }
}
