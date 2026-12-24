import Synchronization
import Testing

/// Lets only a few tests of all suites that carry it run at once.
///
/// For tests that start hundreds of processes each. All together they keep a CI machine with three
/// cores so busy that tests elsewhere run out of time.
public struct AFewAtATime: SuiteTrait, TestTrait, TestScoping {
    public var isRecursive: Bool { true }

    private static let turns = Turns(3)

    public func provideScope(for _: Test, testCase _: Test.Case?, performing work: @concurrent @Sendable () async throws -> Void) async throws {
        await Self.turns.take()
        defer { Self.turns.giveBack() }
        try await work()
    }
}

extension Trait where Self == AFewAtATime {
    public static var aFewAtATime: Self { Self() }
}

private final class Turns: Sendable {
    private let state: Mutex<(free: Int, waiting: [CheckedContinuation<Void, Never>])>

    init(_ count: Int) { state = Mutex((count, [])) }

    func take() async {
        await withCheckedContinuation { continuation in
            let isFree = state.withLock { state in
                guard state.free > 0 else {
                    state.waiting.append(continuation)
                    return false
                }
                state.free -= 1
                return true
            }
            if isFree { continuation.resume() }
        }
    }

    /// Hands the turn on without freeing it, so nobody can slip in between.
    func giveBack() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard state.waiting.isEmpty else { return state.waiting.removeFirst() }
            state.free += 1
            return nil
        }
        next?.resume()
    }
}
