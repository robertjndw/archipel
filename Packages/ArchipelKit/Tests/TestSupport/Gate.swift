import Synchronization

/// Stops the code under test at a known point: `pass` waits until `open`, and `reached` returns once
/// somebody waits there.
public final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var isReached = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        var watching: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func pass() async {
        await withCheckedContinuation { continuation in
            let (isOpen, watching) = state.withLock { state in
                defer { state.watching = [] }
                state.isReached = true
                if !state.isOpen { state.waiting.append(continuation) }
                return (state.isOpen, state.watching)
            }
            watching.forEach { $0.resume() }
            if isOpen { continuation.resume() }
        }
    }

    public func reached() async {
        await withCheckedContinuation { continuation in
            let isReached = state.withLock { state in
                if !state.isReached { state.watching.append(continuation) }
                return state.isReached
            }
            if isReached { continuation.resume() }
        }
    }

    public func open() {
        let waiting = state.withLock { state in
            defer { state.waiting = [] }
            state.isOpen = true
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
}
