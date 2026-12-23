import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// Hands out connections one after the other, as the test decides.
private final class Attempts: Sendable {
    struct Attempt: Sendable {
        let canAsk: Bool
        let outcome: Promise<(Link, RemoteSystem)>
        let onInstall: @Sendable () async -> Void
    }

    private let state = Mutex<[Attempt]>([])
    private let taken = Mutex(0)

    var count: Int { state.withLock { $0.count } }

    func connect(_ handler: SSHQuestionHandler?, _ onInstall: @escaping @Sendable () async -> Void) async throws -> (Link, RemoteSystem) {
        let attempt = Attempt(canAsk: handler != nil, outcome: Promise(), onInstall: onInstall)
        state.withLock { $0.append(attempt) }
        return try await attempt.outcome.value()
    }

    func next() async throws -> Attempt {
        let index = taken.withLock { taken in
            defer { taken += 1 }
            return taken
        }
        try await eventually("another attempt") { self.count > index }
        return state.withLock { $0[index] }
    }

    /// The next attempt succeeds.
    func accept() async throws -> FakeHelper {
        let attempt = try await next()
        let helper = FakeHelper()
        let link = Link(helper, hasSetup: false)
        try link.start()
        attempt.outcome.settle(.success((link, try await link.greet())))
        return helper
    }

    func refuse(_ error: RemoteError) async throws {
        try await next().outcome.settle(.failure(error))
    }
}

@MainActor private func machine(_ attempts: Attempts, delay: Duration = .milliseconds(1)) -> RemoteMachine {
    RemoteMachine(
        Machine(name: "m", destination: SSHDestination("m")!),
        timing: .init(delays: [delay], probe: .milliseconds(100)),
        onQuestion: { _ in nil },
        connect: { try await attempts.connect($0, $1) }
    )
}

@MainActor private func reach(_ machine: RemoteMachine, _ what: Comment, _ isTrue: (RemoteMachine.Phase) -> Bool) async throws {
    for await phase in Observations({ machine.phase }) where isTrue(phase) { return }
}

extension RemoteMachine.Phase {
    var isConnected: Bool { if case .connected = self { true } else { false } }
    var isWaiting: Bool { if case .waiting = self { true } else { false } }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct ReconnectTests {
    @Test func goesThroughItsPhases() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        #expect(machine.phase == .idle)
        await #expect(throws: RemoteError.notConnected) { try await machine.run(["x"]) }
        machine.connect()
        #expect(machine.phase == .connecting)
        machine.connect()
        let attempt = try await attempts.next()
        await attempt.onInstall()
        #expect(machine.phase == .installing)
        let helper = FakeHelper()
        let link = Link(helper, hasSetup: false)
        try link.start()
        attempt.outcome.settle(.success((link, try await link.greet())))
        try await reach(machine, "connected", \.isConnected)
        guard case let .connected(system) = machine.phase else { return }
        #expect(system.os == "linux" && system.home == "/home/me" && system.helperVersion == "9")
        machine.disconnect()
        #expect(machine.phase == .idle && helper.isStopped)
        #expect(attempts.count == 1)
    }

    @Test func comesBackByItselfAndNeverAsksThen() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        #expect(try await attempts.next().canAsk)
        machine.disconnect()

        machine.connect()
        let first = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)
        let attaching = Task { try await machine.attachTerminal("t", size: TerminalSize(columns: 80, rows: 24)) }
        let channel = try await first.next(.attach).channel
        first.send(.attachOK, channel, json: #"{"kind":"terminal","window":100,"in_next":0}"#)
        let terminal = try await attaching.value
        first.end()
        try await attempts.refuse(.unreachable("no route"))
        let third = try await attempts.next()
        #expect(!third.canAsk)
        try terminal.send(Data("typed offline".utf8))
        third.outcome.settle(.failure(RemoteError.timedOut))

        let second = try await attempts.accept()
        let again = try await second.next(.attach).channel
        second.send(.attachOK, again, json: #"{"kind":"terminal","window":100,"in_next":0}"#)
        #expect(try await second.next(.dataAt).payload == .number(0, "typed offline"))
        machine.disconnect()
    }

    @Test(arguments: [RemoteError.hostKeyChanged, .authenticationFailed(""), .unsupportedSystem("Plan 9"), .needsAnswer, .questionUnanswered, .hostKeyNotAccepted, .protocolMismatch("2")])
    func stopsWhereTryingAgainIsPointless(_ error: RemoteError) async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        try await attempts.refuse(.unreachable(""))
        try await attempts.refuse(error)
        try await reach(machine, "failed") { $0 == .failed(error) }
        machine.networkChanged()
        machine.wake()
        #expect(machine.phase == .failed(error) && attempts.count == 2)
        // The user can start over, and is asked again.
        machine.connect()
        #expect(try await attempts.next().canAsk)
        machine.disconnect()
    }

    @Test func aChangeOfNetworkEndsTheWaiting() async throws {
        let attempts = Attempts()
        let machine = machine(attempts, delay: .seconds(3600))
        machine.connect()
        try await attempts.refuse(.unreachable("offline"))
        try await reach(machine, "waiting", \.isWaiting)
        machine.networkChanged()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)

        // Still good: it stays.
        machine.wake()
        try await eventually("the helper is asked") { await machine.phase.isConnected }
        // Dead, but nothing reported it: replaced at once.
        helper.goSilent()
        machine.wake()
        _ = try await attempts.accept()
        try await reach(machine, "connected again", \.isConnected)
        #expect(helper.isStopped)
        machine.disconnect()
    }

    /// Its last words can be asked for after the exit, so its link still knows it then. Nothing may
    /// be left of it once it is ended, as the connection can last for days.
    @Test(arguments: [true, false]) func anEndedSessionIsLetGoOfWhileTheConnectionLasts(isRefused: Bool) async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)

        func attach(_ id: String) async throws -> (RemoteStdio, UInt32) {
            let attaching = Task { try await machine.attachStdio(id) }
            let list = try await helper.next(.list).channel
            helper.send(.listOK, list, json: #"{"sessions":[{"id":"\#(id)","kind":"stdio","running":true,"attached":false,"meta":"","out_end":0,"out_held":0}]}"#)
            let channel = try await helper.next(.attach).channel
            helper.send(.attachOK, channel, json: #"{"kind":"stdio","window":100,"in_next":0}"#)
            return (try await attaching.value, channel)
        }
        var (session, channel): (RemoteStdio?, UInt32) = try await attach("one")
        weak let left = session?.channel
        helper.send(.exit, channel, json: #"{"code":0,"out_end":0}"#)
        try await eventually("it ended") { [session] in session?.end != nil }
        // Another one comes in the meantime.
        _ = try await attach("two")
        let words = Task { [session] in try await session?.stderrTail() }
        _ = try await helper.next(.stderrTail)
        helper.send(.stderrTail, channel, Data("bye".utf8))
        #expect(try await words.value == "bye")

        let ending = Task { try await machine.endSession("one") }
        let kill = try await helper.next(.kill).channel
        if isRefused {
            helper.send(.err, kill, json: #"{"code":"NoSuchSession","message":""}"#)
        } else {
            helper.send(.exit, kill, json: #"{"code":0,"out_end":0}"#)
        }
        try await ending.value
        session = nil
        try await eventually("nothing holds it") { left == nil }
        #expect(machine.phase.isConnected)
        machine.disconnect()
    }

    @Test func disconnectingEndsTheWaitingToo() async throws {
        let attempts = Attempts()
        let machine = machine(attempts, delay: .seconds(3600))
        machine.connect()
        try await attempts.refuse(.unreachable("offline"))
        try await reach(machine, "waiting", \.isWaiting)
        machine.disconnect()
        #expect(machine.phase == .idle)
        machine.networkChanged()
        #expect(machine.phase == .idle && attempts.count == 1)
    }

    @Test func aSessionEndedOfflineIsEndedLater() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        try await machine.endSession("gone")
        machine.connect()
        let helper = try await attempts.accept()
        let kill = try await helper.next(.kill)
        #expect(kill.payload.text == #"{"id":"gone"}"#)
        helper.send(.exit, kill.channel, json: #"{"signal":15}"#)
        machine.disconnect()
    }

    @Test func othersSessionsProtectTheHelper() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)
        let leaving = Task { try await machine.uninstall() }
        helper.send(.listOK, try await helper.next(.list).channel, json: #"{"sessions":[{"id":"a","kind":"stdio","meta":"other"}]}"#)
        await #expect(throws: RemoteError.usedByOthers(1)) { try await leaving.value }
        #expect(machine.phase.isConnected && helper.sent(.kill).isEmpty && helper.sent(.exec).isEmpty)
        machine.disconnect()
    }
}
