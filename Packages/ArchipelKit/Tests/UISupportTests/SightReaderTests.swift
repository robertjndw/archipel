import AppKit
import Testing
@testable import UISupport

@MainActor
struct SightReaderTests {
    /// Stands in for a window on screen, which a test does not have.
    private final class PretendWindow: NSWindow {
        var isSeen = true {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    @MainActor
    private final class Fixture {
        let window = PretendWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: .borderless, backing: .buffered, defer: true)
        let page = NSView()
        let view = SightView()
        var reports: [Bool] = []

        init() {
            window.isReleasedWhenClosed = false
            view.action = { [weak self] in self?.reports.append($0) }
            page.addSubview(view)
        }

        /// The view reports on the next turn of the main queue; this comes after it.
        func settle() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
    }

    @Test func aCoveredWindowIsReportedAndItsReturnToo() async {
        let fixture = Fixture()
        fixture.window.contentView?.addSubview(fixture.page)
        await fixture.settle()
        #expect(fixture.reports == [true])
        fixture.window.isSeen = false
        await fixture.settle()
        #expect(fixture.reports == [true, false])
        fixture.window.isSeen = true
        await fixture.settle()
        #expect(fixture.reports == [true, false, true])
    }

    /// The list of the island visited last is kept this way.
    @Test func aHiddenViewAboveIsReported() async {
        let fixture = Fixture()
        fixture.window.contentView?.addSubview(fixture.page)
        await fixture.settle()
        fixture.page.isHidden = true
        await fixture.settle()
        #expect(fixture.reports == [true, false])
        fixture.page.isHidden = false
        await fixture.settle()
        #expect(fixture.reports == [true, false, true])
    }

    @Test func aViewThatStartsOutOfSightSaysSo() async {
        let fixture = Fixture()
        fixture.window.isSeen = false
        fixture.window.contentView?.addSubview(fixture.page)
        await fixture.settle()
        #expect(fixture.reports == [false])
    }

    @Test func theWindowItLeftIsNoLongerListenedTo() async {
        let fixture = Fixture()
        fixture.window.contentView?.addSubview(fixture.page)
        await fixture.settle()
        fixture.page.removeFromSuperview()
        await fixture.settle()
        fixture.window.isSeen = false
        fixture.window.isSeen = true
        await fixture.settle()
        #expect(fixture.reports == [true, false])
    }
}
