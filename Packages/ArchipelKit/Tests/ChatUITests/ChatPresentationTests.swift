import Testing
@testable import ChatUI

struct ChatPresentationTests {
    private let presentation = ChatPresentation(foldedBlocks: ["archipel-plan": "Plan proposed"])

    @Test func aNamedBlockBecomesOneLine() {
        let text = "Here is the plan.\n\n```archipel-plan\n{\"summary\": \"x\"}\n```\n\nShall I start?"
        #expect(presentation.folding(text) == "Here is the plan.\n\n*Plan proposed*\n\nShall I start?")
    }

    @Test func otherCodeBlocksStay() {
        let text = "Run this:\n```sh\nswift test\n```"
        #expect(presentation.folding(text) == text)
    }

    @Test func aBlockStillBeingWrittenIsFoldedToTheEnd() {
        let text = "Planning.\n```archipel-plan\n{\"summary\": \"half"
        #expect(presentation.folding(text) == "Planning.\n*Plan proposed*")
    }

    @Test func aShorterFenceInsideDoesNotCloseTheBlock() {
        let text = "````archipel-plan\n{\"instructions\": \"use\n```\nfences\"}\n````\nDone."
        #expect(presentation.folding(text) == "*Plan proposed*\nDone.")
    }

    @Test func tildesIndentationAndAttributesAreFences() {
        let text = "  ~~~archipel-plan json\n{}\n  ~~~\nafter"
        #expect(presentation.folding(text) == "*Plan proposed*\nafter")
    }

    @Test func nothingToFoldLeavesTheTextAlone() {
        let text = "```archipel-plan\n{}\n```"
        #expect(ChatPresentation().folding(text) == text)
    }
}
