import Dispatch
import Observation
import Synchronization
import Testing
@testable import ArchipelCore

@MainActor
struct ScreenSharingStateTests {
    /// Gives the answers in order, then repeats the last one.
    private final class Answers: Sendable {
        private let left: Mutex<[Bool?]>

        init(_ answers: [Bool?]) { left = Mutex(answers) }

        func next() -> Bool? {
            left.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
        }
    }

    /// Whether text is hidden on screen, kept up to date the way the Live Activity does it.
    @MainActor
    private final class Screen {
        private let state: ScreenSharingState
        private(set) var hidesText = true

        init(_ state: ScreenSharingState) {
            self.state = state
            follow()
        }

        private func follow() {
            withObservationTracking { hidesText = state.isShared } onChange: { [weak self] in
                Task { @MainActor in self?.follow() }
            }
        }
    }

    private func state(_ answers: Bool?...) -> ScreenSharingState {
        let answers = Answers(answers)
        return ScreenSharingState { answers.next() }
    }

    @Test func countsAsSharedUntilItIsKnown() async {
        let state = state(false)
        #expect(state.isShared)
        #expect(await state.refresh() == false)
        #expect(!state.isShared)
    }

    @Test func notBeingAbleToTellCountsAsShared() async {
        let state = state(false, nil, false)
        await state.refresh()
        #expect(await state.refresh())
        #expect(await state.refresh() == false)
    }

    /// Sharing stops and starts again between two polls, and the app comes to the front in between.
    /// The activity only updates on a change, so both have to be reported, whoever called `refresh()`.
    @Test func everyChangeIsReportedWhoeverReadIt() async {
        let state = state(true, false, true)
        let screen = Screen(state)
        await state.refresh()
        #expect(screen.hidesText)
        await state.refresh()
        while screen.hidesText { await Task.yield() }
        await state.refresh()
        while !screen.hidesText { await Task.yield() }
        #expect(state.isShared)
    }

    @Test func callersAtTheSameTimeShareOneRead() async {
        let reads = Mutex(0)
        let bothAsked = DispatchSemaphore(value: 0)
        let state = ScreenSharingState {
            reads.withLock { $0 += 1 }
            bothAsked.wait()
            return false
        }
        var asked = 0
        // On the main actor nothing comes between the count and the call.
        let callers = (0..<2).map { _ in
            Task {
                asked += 1
                await state.refresh()
            }
        }
        while asked < 2 { await Task.yield() }
        // One for each read there could be, so that a second one fails the test and doesn't hang it.
        for _ in callers { bothAsked.signal() }
        for caller in callers { _ = await caller.value }
        #expect(reads.withLock { $0 } == 1)
        #expect(!state.isShared)
    }
}
