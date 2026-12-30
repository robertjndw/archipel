import Foundation
import RemoteFolderKit
import Testing
@testable import ArchipelCore

struct EngineTimedOut: Error, CustomStringConvertible {
    var description: String
}

/// Polls a condition while the engine's tasks run. The deadline only guards against a hang; no test
/// logic depends on wall-clock time.
@MainActor
func waitUntil(
    _ what: String,
    timeout: Duration = .seconds(10),
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting until \(what)", sourceLocation: sourceLocation)
            throw EngineTimedOut(description: what)
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

final class Guarded<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { withLock { $0 } }
}

/// Suspends callers until a test opens it.
final class AsyncGate: Sendable {
    private let state = Guarded<(isOpen: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    var waiting: Int { state.current.waiters.count }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let pass = state.withLock { s -> Bool in
                if s.isOpen { return true }
                s.waiters.append(continuation)
                return false
            }
            if pass { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { s in
            s.isOpen = true
            defer { s.waiters = [] }
            return s.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// A clock that only moves when a test advances it.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UUID: (deadline: Instant, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = Guarded(State())

    var now: Instant { state.current.now }
    var minimumResolution: Duration { .zero }
    var sleeperCount: Int { state.current.sleepers.count }
    /// When each sleeper wakes, as offsets from the start, soonest first.
    var deadlines: [Duration] { state.current.sleepers.values.map(\.deadline.offset).sorted() }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resume: Result<Void, any Error>? = state.withLock { s in
                    if s.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= s.now { return .success(()) }
                    s.sleepers[id] = (deadline, continuation)
                    return nil
                }
                if let resume { continuation.resume(with: resume) }
            }
        } onCancel: {
            let sleeper = state.withLock { s in
                if let sleeper = s.sleepers.removeValue(forKey: id) { return sleeper.continuation as CheckedContinuation<Void, any Error>? }
                s.cancelled.insert(id)
                return nil
            }
            sleeper?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { s in
            s.now = s.now.advanced(by: duration)
            let now = s.now
            let ready = s.sleepers.filter { $0.value.deadline <= now }
            for id in ready.keys { s.sleepers[id] = nil }
            return ready.values.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

/// One turn the engine started, as the fake runtime saw it.
struct FakeTurn: Sendable {
    var session: UUID
    var role: RunRole
    var taskID: String?
    var prompt: String
    var display: String?
    /// 1 for the first turn in the session.
    var number: Int
}

@MainActor
final class FakeRuntime: RunRuntime {
    /// Every call in order, such as "start worker T1", "turn worker T1", "finish worker T1".
    let log: Guarded<[String]>
    private(set) var requests: [AgentSessionRequest] = []
    private(set) var turns: [FakeTurn] = []
    private(set) var responses: [(askID: String, optionID: String)] = []
    private(set) var openSessions: Set<UUID> = []
    private var waiting: [(turn: FakeTurn, continuation: CheckedContinuation<TurnResult, Never>)] = []

    /// Replies at once when it returns a result; otherwise the turn waits for `finish`.
    var script: @MainActor (FakeTurn) -> TurnResult? = { _ in nil }
    /// Thrown by `startSession` for matching requests.
    var startError: @MainActor (AgentSessionRequest) -> (any Error)? = { _ in nil }
    var reportsAgentIDs = true
    /// When set, every start waits here before returning.
    var startGate: AsyncGate?
    /// Runs as a session starts, before anything else, for checks against what was saved.
    var onStart: @MainActor (AgentSessionRequest) -> Void = { _ in }

    let events: AsyncStream<RuntimeEvent>
    private let eventSink: AsyncStream<RuntimeEvent>.Continuation

    init(log: Guarded<[String]>) {
        self.log = log
        (events, eventSink) = AsyncStream.makeStream(of: RuntimeEvent.self)
    }

    var waitingTurns: [FakeTurn] { waiting.map(\.turn) }

    func request(_ session: UUID) -> AgentSessionRequest? {
        requests.first { $0.sessionID == session }
    }

    private func label(_ session: UUID) -> String {
        guard let request = request(session) else { return "unknown" }
        return "\(request.role.rawValue) \(request.taskID ?? "-")"
    }

    func startSession(_ request: AgentSessionRequest) async throws -> AgentSessionInfo {
        requests.append(request)
        onStart(request)
        log.withLock { $0.append("start \(request.role.rawValue) \(request.taskID ?? "-")") }
        if let startGate { await startGate.wait() }
        await Task.yield()
        if let error = startError(request) { throw error }
        openSessions.insert(request.sessionID)
        let id = request.resumeAgentSessionID ?? "agent-\(requests.count)"
        return AgentSessionInfo(agentSessionID: reportsAgentIDs ? id : nil, resolvedModel: request.model?.model)
    }

    func runTurn(_ prompt: String, displayedAs: String?, in session: UUID) async -> TurnResult {
        let request = request(session)
        let turn = FakeTurn(
            session: session,
            role: request?.role ?? .worker,
            taskID: request?.taskID,
            prompt: prompt,
            display: displayedAs,
            number: turns.filter { $0.session == session }.count + 1
        )
        turns.append(turn)
        log.withLock { $0.append("turn \(label(session))") }
        let result: TurnResult
        if let scripted = script(turn) {
            await Task.yield()
            result = scripted
        } else {
            result = await withCheckedContinuation { waiting.append((turn, $0)) }
        }
        log.withLock { $0.append("finish \(label(session))") }
        return result
    }

    /// Ends the oldest waiting turn that matches.
    func finish(where match: (FakeTurn) -> Bool = { _ in true }, with result: TurnResult) {
        guard let index = waiting.firstIndex(where: { match($0.turn) }) else {
            Issue.record("No waiting turn matches")
            return
        }
        waiting.remove(at: index).continuation.resume(returning: result)
    }

    func finish(task taskID: String, with result: TurnResult) {
        finish(where: { $0.taskID == taskID }, with: result)
    }

    func cancelTurn(in session: UUID) async {
        log.withLock { $0.append("cancel \(label(session))") }
        if let index = waiting.firstIndex(where: { $0.turn.session == session }) {
            waiting.remove(at: index).continuation.resume(returning: TurnResult(outcome: .cancelled))
        }
    }

    func endSession(_ session: UUID) async {
        log.withLock { $0.append("end \(label(session))") }
        openSessions.remove(session)
        if let index = waiting.firstIndex(where: { $0.turn.session == session }) {
            waiting.remove(at: index).continuation.resume(returning: TurnResult(outcome: .processExited))
        }
    }

    func respond(to askID: String, in session: UUID, optionID: String) async {
        responses.append((askID, optionID))
    }

    func emit(_ event: RuntimeEvent) {
        eventSink.yield(event)
    }
}

final class FakeWorkspace: RunWorkspace, @unchecked Sendable {
    let root: URL
    let log: Guarded<[String]>
    let failures = Guarded(0)
    /// When set, `branch()` and `checkpoint` wait here.
    let branchGate = Guarded<AsyncGate?>(nil)
    let checkpointGate = Guarded<AsyncGate?>(nil)
    /// For a worktree on another machine: whether that can be reached, and what it says about paths.
    let machine = AsyncStream.makeStream(of: Bool.self)
    let placesGate = Guarded<AsyncGate?>(nil)
    let answer = Guarded<[[String]?]>([])
    /// What the worktree is on, nil for a detached HEAD.
    let checkedOut = Guarded<String?>("feature")
    let changed = Guarded<[String]?>(nil)
    let asked = Guarded<[[String]]>([])
    /// Runs before each checkpoint, for checks against what was saved.
    let onCheckpoint: @Sendable (Int) -> Void

    init(root: URL, log: Guarded<[String]>, onCheckpoint: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.root = root
        self.log = log
        self.onCheckpoint = onCheckpoint
    }

    func reachability() -> AsyncStream<Bool>? { root.isRemote ? machine.stream : nil }

    func places(of paths: [String]) async -> [[String]?] {
        asked.withLock { $0.append(paths) }
        if let gate = placesGate.current { await gate.wait() }
        return answer.current
    }

    func branch() async -> String? {
        if let gate = branchGate.current { await gate.wait() }
        return checkedOut.current
    }

    func changedFiles(from: String, to: String) async -> [String]? { changed.current }

    func checkpoint(mode: CheckpointMode, runID: UUID, index: Int, message: String) async throws -> String {
        onCheckpoint(index)
        if let gate = checkpointGate.current { await gate.wait() }
        if root.isRemote, Task.isCancelled {
            log.withLock { $0.append("checkpoint \(index) not wanted") }
            throw CancellationError()
        }
        log.withLock { $0.append("checkpoint \(index) \(message)") }
        let fail = failures.withLock { count -> Bool in
            guard count > 0 else { return false }
            count -= 1
            return true
        }
        if fail { throw CocoaError(.fileWriteOutOfSpace) }
        return "cp\(index)"
    }
}

struct EngineError: Error {}

/// An engine over fakes, with every start and checkpoint checked against the saved run.
@MainActor
final class EngineHarness {
    let log = Guarded<[String]>([])
    let runtime: FakeRuntime
    let workspace: FakeWorkspace
    let clock = ManualClock()
    let store: RunStore
    let directory: URL
    private(set) var engine: RunEngine
    /// One entry per session start or checkpoint: whether the saved run already knew about it.
    private(set) var savedFirst: [Bool] = []
    private(set) var changes = 0
    let checkpointsSavedFirst = Guarded<[Bool]>([])

    init(
        settings: RunSettings = RunSettings(autonomy: .handsOff),
        goal: String = "Build the thing",
        storeRoot: URL? = nil,
        directory: URL? = nil,
        root: URL? = nil
    ) throws {
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("archipel-engine-tests-\(UUID().uuidString)")
        let work = directory.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        self.directory = directory
        let store = RunStore(root: storeRoot ?? directory.appendingPathComponent("runs"))
        self.store = store
        runtime = FakeRuntime(log: log)
        let run = OrchestratorRun(goal: goal, settings: settings, createdAt: orchestratorEpoch)
        let runID = run.id
        let checks = checkpointsSavedFirst
        workspace = FakeWorkspace(root: root ?? work.resolvingSymlinksInPath(), log: log) { index in
            let saved = try? store.load(runID)
            checks.withLock { $0.append(saved?.pendingCheckpoint?.index == index) }
        }
        engine = RunEngine(
            run: run, runtime: runtime, workspace: workspace, store: store, clock: clock,
            modelPreference: { _, _, _ in ModelPreference(model: "test-model") },
            date: { orchestratorEpoch }
        )
        wire()
    }

    private func wire() {
        let store = store
        runtime.onStart = { [weak self] request in
            let saved = try? store.load(request.runID)
            self?.savedFirst.append(saved?.agentSessions.contains { $0.id == request.sessionID } == true)
        }
        engine.onChange = { [weak self] before, after in
            #expect(before != after)
            self?.changes += 1
        }
    }

    /// A new engine over a new runtime, loading the run from disk as the app does at launch.
    func relaunch() async throws -> FakeRuntime {
        await engine.terminate()
        let loaded = try store.load(engine.run.id)
        let fresh = FakeRuntime(log: log)
        fresh.script = runtime.script
        engine = RunEngine(run: loaded, runtime: fresh, workspace: workspace, store: store, clock: clock, date: { orchestratorEpoch })
        return fresh
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    var run: OrchestratorRun { engine.run }

    func task(_ id: String) -> PlanTask? { engine.run.plan.task(id: id) }

    func wait(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool) async throws {
        try await waitUntil(what, sourceLocation: sourceLocation, condition)
    }

    /// Plans with the given plan and waits for approval.
    func plan(_ plan: Plan) async throws {
        let script = runtime.script
        runtime.script = { turn in
            turn.role == .planner && turn.number == 1 ? planReply(plan) : script(turn)
        }
        engine.submitGoal(engine.run.goal)
        try await wait("the plan is proposed") { self.run.phase != .planning }
        runtime.script = script
    }
}

// MARK: Replies

func structured(_ object: [String: Any]) -> TurnResult {
    TurnResult(outcome: .endTurn, text: "Done.", structured: try! JSONSerialization.data(withJSONObject: object), cost: 0.01, currency: "USD")
}

func planReply(_ plan: Plan, needsUser: String? = nil) -> TurnResult {
    var object: [String: Any] = [
        "summary": plan.summary,
        "milestones": plan.milestones.map { m in
            [
                "id": m.id,
                "title": m.title,
                "tasks": m.tasks.map { t in
                    [
                        "id": t.id,
                        "title": t.title,
                        "instructions": t.instructions,
                        "kind": t.kind.rawValue,
                        "dependsOn": t.dependsOn,
                        "acceptanceChecks": t.acceptanceChecks,
                    ] as [String: Any]
                },
            ] as [String: Any]
        },
    ]
    if let needsUser { object["needsUser"] = needsUser }
    return structured(object)
}

func handoffReply(_ taskID: String, status: String = "done", outcome: String = "pass", blocker: String? = nil, deviations: [String] = []) -> TurnResult {
    var object: [String: Any] = [
        "status": status,
        "summary": "Worked on \(taskID)",
        "deviations": deviations,
        "checks": [["check": "check \(taskID)", "outcome": outcome]],
    ]
    if let blocker { object["blocker"] = blocker }
    return structured(object)
}

func findingsReply(_ findings: [[String: Any]] = []) -> TurnResult {
    structured(["verdict": findings.isEmpty ? "pass" : "changesRequested", "summary": "Reviewed", "findings": findings])
}

/// Workers pass, reviewers pass. Planners are scripted per test.
@MainActor
func passingScript(_ turn: FakeTurn) -> TurnResult? {
    switch turn.role {
    case .worker: handoffReply(turn.taskID ?? "")
    case .reviewer: findingsReply()
    case .planner: nil
    }
}

extension Array where Element == String {
    /// The workers whose turns overlap, as pairs, from a log of "turn" and "finish" lines.
    func overlappingWorkers(writers: Set<String>) -> [String] {
        var active: [String] = []
        var problems: [String] = []
        for line in self {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count == 3, parts[1] == "worker" else { continue }
            let task = parts[2]
            if parts[0] == "turn" {
                if writers.contains(task), !active.isEmpty { problems.append("\(task) started beside \(active)") }
                if let writer = active.first(where: writers.contains) { problems.append("\(task) started beside writer \(writer)") }
                active.append(task)
            } else if parts[0] == "finish" {
                if let index = active.firstIndex(of: task) { active.remove(at: index) }
            }
        }
        return problems
    }
}
