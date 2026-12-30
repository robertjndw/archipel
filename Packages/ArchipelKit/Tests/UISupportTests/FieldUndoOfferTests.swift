import AppKit
import Testing
@testable import UISupport

@MainActor
struct FieldUndoOfferTests {
    private let window: NSWindow
    private let field = NSTextField()

    init() {
        window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = field
    }

    @Test func undoTakesItBackOnceHoweverOftenItWasOffered() throws {
        let manager = try #require(window.undoManager)
        var undone = 0
        let offer = FieldUndoOffer { undone += 1 }
        offer.offer(named: "Delete Conversation", in: field)
        offer.offer(named: "Delete Conversation", in: field)
        #expect(manager.undoActionName == "Delete Conversation")
        manager.undo()
        #expect(undone == 1 && !manager.canUndo)
        offer.offer(named: "Delete Conversation", in: field)
        #expect(manager.canUndo)
    }

    @Test func aWithdrawnOfferLeavesTheOthersAlone() throws {
        let manager = try #require(window.undoManager)
        var undone: [String] = []
        let kept = FieldUndoOffer { undone.append("kept") }
        let withdrawn = FieldUndoOffer { undone.append("withdrawn") }
        kept.offer(named: "Kept", in: field)
        withdrawn.offer(named: "Withdrawn", in: field)
        withdrawn.withdraw()
        manager.undo()
        #expect(undone == ["kept"])
    }

    @Test func aFieldWithoutAWindowCanBeOfferedLater() {
        let offer = FieldUndoOffer {}
        offer.offer(named: "Delete Conversation", in: NSTextField())
        offer.offer(named: "Delete Conversation", in: field)
        #expect(window.undoManager?.canUndo == true)
    }
}
