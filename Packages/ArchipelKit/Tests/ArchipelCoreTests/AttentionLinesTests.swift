import Foundation
import Testing
@testable import ArchipelCore

struct AttentionLineTests {
    @Test func aShortPlainMessageIsItsOwnLine() {
        #expect(AttentionLine.withoutModel("Fixed the login crash and added a test.") == "Fixed the login crash and added a test.")
        #expect(AttentionLine.withoutModel("Done - tests pass") == "Done - tests pass")
    }

    @Test func inlineMarkdownIsTakenOut() {
        #expect(AttentionLine.withoutModel("**Done.** Updated `Package.swift`") == "Done. Updated Package.swift")
        #expect(AttentionLine.withoutModel("See [the PR](https://example.com/pr/1) for _details_") == "See the PR for details")
        #expect(AttentionLine.withoutModel("- Renamed the helper") == "Renamed the helper")
        #expect(AttentionLine.withoutModel("> Waiting for review") == "Waiting for review")
    }

    @Test func identifiersAndArithmeticSurvive() {
        #expect(AttentionLine.withoutModel("Renamed user_id to account_id") == "Renamed user_id to account_id")
        #expect(AttentionLine.withoutModel("Area is a * b now") == "Area is a * b now")
    }

    @Test func longOrCutMessagesNeedTheModel() {
        #expect(AttentionLine.withoutModel(String(repeating: "word ", count: 30)) == nil)
        #expect(AttentionLine.withoutModel("Short but cut…") == nil)
        // Fits only once the link target is gone, which is fine.
        let link = "Opened [the issue](https://example.com/" + String(repeating: "x", count: 120) + ")"
        #expect(AttentionLine.withoutModel(link) == "Opened the issue")
    }

    @Test func structuredMessagesNeedTheModel() {
        #expect(AttentionLine.withoutModel("Run ```swift test``` again") == nil)
        #expect(AttentionLine.withoutModel("## Summary Fixed it") == nil)
        #expect(AttentionLine.withoutModel("Changes: - parser - tests") == nil)
        #expect(AttentionLine.withoutModel("1. Parser 2. Tests") == nil)
        #expect(AttentionLine.withoutModel("| a | b | | --- | --- |") == nil)
    }

    @Test func nothingLeftIsNoLine() {
        #expect(AttentionLine.withoutModel("``") == nil)
        #expect(AttentionLine.withoutModel("") == nil)
    }
}

struct AttentionLinesTests {
    private let id = UUID()

    private func finished(_ message: String?) -> SessionActivity {
        SessionActivity(status: .finished, unread: true, lastMessage: message, completedTurn: true)
    }

    @Test func aLineOnlyCountsForTheMessageItWasMadeFrom() {
        var lines = AttentionLines()
        lines.set(id, source: "first", line: "One")
        #expect(lines.display(for: id, activity: finished("first")) == .line("One"))
        #expect(lines.display(for: id, activity: finished("second")) == .raw)
        #expect(lines.display(for: id, activity: finished(nil)) == .raw)
        #expect(lines.display(for: UUID(), activity: finished("first")) == .raw)
    }

    @Test func aPendingLineSettlesOnce() {
        var lines = AttentionLines()
        let generation = lines.begin(id, source: "message")
        #expect(lines.isPending(id, source: "message"))
        #expect(!lines.isPending(id, source: "other"))
        #expect(lines.display(for: id, activity: finished("message")) == .pending)
        let settled = lines.settle(id, generation: generation, line: "Line")
        #expect(settled)
        #expect(!lines.isPending(id, source: "message"))
        #expect(lines.line(for: id, activity: finished("message")) == "Line")
        // A timeout arriving after the reply changes nothing.
        let lateTimeout = lines.settle(id, generation: generation, line: nil)
        #expect(!lateTimeout)
        #expect(lines.line(for: id, activity: finished("message")) == "Line")
    }

    @Test func aFailedLineShowsTheMessage() {
        var lines = AttentionLines()
        let generation = lines.begin(id, source: "message")
        let settled = lines.settle(id, generation: generation, line: nil)
        #expect(settled)
        #expect(lines.display(for: id, activity: finished("message")) == .raw)
    }

    @Test func aNewerMessageSupersedesALateReply() {
        var lines = AttentionLines()
        let old = lines.begin(id, source: "old")
        let new = lines.begin(id, source: "new")
        let oldSettled = lines.settle(id, generation: old, line: "Old line")
        #expect(!oldSettled)
        #expect(lines.display(for: id, activity: finished("new")) == .pending)
        let newSettled = lines.settle(id, generation: new, line: "New line")
        #expect(newSettled)
        #expect(lines.line(for: id, activity: finished("new")) == "New line")
    }

    @Test func aForgottenSessionTakesNoLateReply() {
        var lines = AttentionLines()
        let generation = lines.begin(id, source: "message")
        lines.forget(id)
        let settled = lines.settle(id, generation: generation, line: "Line")
        #expect(!settled)
        #expect(lines.display(for: id, activity: finished("message")) == .raw)
    }

    @Test func aRequestKeepsItsOwnText() {
        var lines = AttentionLines()
        lines.set(id, source: "Bash: rm -rf build", line: "Wants to delete the build folder")
        var activity = finished(nil)
        activity.apply(.attentionRequested(.permission, message: "Bash: rm -rf build"), isBeingViewed: false)
        #expect(activity.lastMessage == "Bash: rm -rf build")
        #expect(lines.display(for: id, activity: activity) == .raw)
    }

    @Test func aRequestWithoutTextLeavesTheLineOfTheMessageBefore() {
        var lines = AttentionLines()
        lines.set(id, source: "Long result", line: "Result")
        var activity = finished("Long result")
        activity.apply(.attentionRequested(.permission, message: nil), isBeingViewed: false)
        #expect(activity.pendingRequest != nil)
        #expect(lines.display(for: id, activity: activity) == .line("Result"))
    }
}

struct BannerQueueTests {
    private let start = ContinuousClock.now
    private let a = UUID()
    private let b = UUID()

    @Test func aReadyBannerWaitsBehindAnOlderOne() {
        var queue = BannerQueue<String>()
        queue.append("a", for: a, deadline: start + .seconds(1.5))
        queue.append("b", for: b, deadline: start + .seconds(1.6))
        var ready: Set<String> = ["b"]
        let due = queue.takeDue(at: start) { ready.contains($0) }
        #expect(due.isEmpty)
        ready.insert("a")
        let later = queue.takeDue(at: start) { ready.contains($0) }
        #expect(later == ["a", "b"])
        #expect(queue.isEmpty)
    }

    @Test func theFrontGoesOutAtItsDeadline() {
        var queue = BannerQueue<String>()
        queue.append("a", for: a, deadline: start + .seconds(1.5))
        queue.append("b", for: b, deadline: start + .seconds(1.6))
        #expect(queue.nextDeadline == start + .seconds(1.5))
        let due = queue.takeDue(at: start + .seconds(1.5)) { _ in false }
        #expect(due == ["a"])
        #expect(queue.nextDeadline == start + .seconds(1.6))
        let early = queue.takeDue(at: start + .seconds(1.55)) { _ in false }
        #expect(early.isEmpty)
    }

    @Test func aNewerBannerOfTheSameSessionReplacesTheOlder() {
        var queue = BannerQueue<String>()
        queue.append("a1", for: a, deadline: start + .seconds(1))
        queue.append("b", for: b, deadline: start + .seconds(2))
        queue.append("a2", for: a, deadline: start + .seconds(3))
        #expect(queue.contains(a))
        let due = queue.takeDue(at: start) { _ in true }
        #expect(due == ["b", "a2"])
    }

    @Test func removingTheFrontReleasesWhatIsBehind() {
        var queue = BannerQueue<String>()
        queue.append("a", for: a, deadline: start + .seconds(1))
        queue.append("b", for: b, deadline: start + .seconds(2))
        queue.remove(a)
        #expect(!queue.contains(a))
        let due = queue.takeDue(at: start) { $0 == "b" }
        #expect(due == ["b"])
    }
}
