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

@MainActor private func machine(_ attempts: Attempts, delay: Duration = .milliseconds(1), probe: Duration = .milliseconds(100), patience: Duration = .seconds(3600), hasConnected: Bool = false) -> RemoteMachine {
    RemoteMachine(
        Machine(name: "m", destination: SSHDestination("m")!),
        timing: .init(delays: [delay], probe: probe, patience: patience, busy: .milliseconds(20)),
        hasConnected: hasConnected,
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

@MainActor @Suite(.timeLimit(.minutes(5))) struct ReconnectTests {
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

    @Test(arguments: [RemoteError.hostKeyChanged(nil), .authenticationFailed(""), .unsupportedSystem("Plan 9"), .needsAnswer, .questionUnanswered, .hostKeyNotAccepted, .protocolMismatch("2")])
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
        let machine = machine(attempts, delay: .seconds(3600), probe: .seconds(5))
        machine.connect()
        try await attempts.refuse(.unreachable("offline"))
        try await reach(machine, "waiting", \.isWaiting)
        machine.networkChanged()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)

        // Still good: it stays.
        machine.wake()
        try await eventually("the helper is asked") { helper.probes == 1 }
        try await helper.settled()
        #expect(machine.phase.isConnected && attempts.count == 2)
        // Dead, but nothing reported it: replaced at once.
        helper.goSilent()
        machine.wake()
        _ = try await attempts.accept()
        try await reach(machine, "connected again", \.isConnected)
        #expect(helper.isStopped && attempts.count == 3)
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

    @Test func saysWhyOnceALostConnectionStaysAway() async throws {
        let attempts = Attempts()
        let machine = machine(attempts, delay: .seconds(3600), patience: .milliseconds(200))
        machine.connect()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)
        #expect(machine.reach == .connected)
        helper.end()
        try await reach(machine, "waiting", \.isWaiting)
        try await eventually("the reason") { await machine.reach.error != nil }
        // A try by itself changes nothing. One of the user does.
        machine.connect(asking: false)
        #expect(machine.phase == .connecting && machine.reach.error != nil)
        machine.connect()
        #expect(machine.reach == .connecting)
        machine.disconnect()
        #expect(machine.reach == .disconnected(nil))
    }

    @Test func theUserTakesOverATryThatCouldNotAsk() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect(asking: false)
        #expect(try await !attempts.next().canAsk)
        machine.connect()
        let attended = try await attempts.next()
        #expect(attended.canAsk)
        // That one stays.
        machine.connect()
        machine.connect(asking: false)
        attended.outcome.settle(.failure(RemoteError.needsAnswer))
        try await reach(machine, "failed") { $0 == .failed(.needsAnswer) }
        #expect(attempts.count == 2)
        machine.disconnect()
    }

    @Test func aChangeOfNetworkDuringATryIsNotForgotten() async throws {
        let attempts = Attempts()
        let machine = machine(attempts, delay: .seconds(3600))
        machine.connect()
        let first = try await attempts.next()
        machine.networkChanged()
        // The user waits for this one, so it is left to finish, and the next one can still ask.
        try await Task.sleep(for: .milliseconds(300))
        #expect(attempts.count == 1)
        first.outcome.settle(.failure(RemoteError.timedOut))
        let second = try await attempts.next()
        #expect(second.canAsk)

        // Nothing changed under this one.
        second.outcome.settle(.failure(RemoteError.timedOut))
        try await reach(machine, "waiting", \.isWaiting)
        machine.wake()
        // Never answers, like a try over the route that is gone. It is replaced.
        #expect(try await !attempts.next().canAsk)
        machine.networkChanged()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)

        // One that came before the connection does not count for its end.
        helper.end()
        try await reach(machine, "waiting", \.isWaiting)
        #expect(attempts.count == 4)
        machine.disconnect()
    }

    @Test func aRefusalWhileTheUserWasAwayIsTriedAgainOnceTheyAreBack() async throws {
        for reason in [RemoteError.authenticationFailed("Permission denied (publickey)."), .needsAnswer] {
            let attempts = Attempts()
            let machine = machine(attempts)
            machine.connect()
            try await attempts.accept().end()
            try await attempts.refuse(reason)
            try await reach(machine, "failed") { $0 == .failed(reason) }

            // Never by itself.
            try await Task.sleep(for: .milliseconds(100))
            #expect(attempts.count == 2)
            machine.wake()
            let third = try await attempts.next()
            #expect(!third.canAsk)
            // Unlocked while that one was already being refused.
            machine.screenUnlocked()
            third.outcome.settle(.failure(reason))
            try await attempts.refuse(reason)
            try await reach(machine, "failed again") { $0 == .failed(reason) }
            #expect(attempts.count == 4)

            // What the user saw fail is theirs to go on with.
            machine.connect()
            try await attempts.refuse(reason)
            try await reach(machine, "failed for the user") { $0 == .failed(reason) }
            machine.screenUnlocked()
            #expect(machine.phase == .failed(reason) && attempts.count == 5)
        }
    }

    /// As when the app starts while the screen is locked.
    @Test func aRefusalOfTheFirstTryAfterALaunchIsTriedAgainToo() async throws {
        let reason = RemoteError.authenticationFailed("agent refused operation")
        let attempts = Attempts()
        let known = machine(attempts, hasConnected: true)
        known.connect(asking: false)
        try await attempts.refuse(reason)
        try await reach(known, "failed") { $0 == .failed(reason) }
        known.screenUnlocked()
        _ = try await attempts.accept()
        try await reach(known, "connected", \.isConnected)
        known.disconnect()

        // Nothing says that it could work on one that was never reached.
        let others = Attempts()
        let new = machine(others)
        new.connect(asking: false)
        try await others.refuse(reason)
        try await reach(new, "failed") { $0 == .failed(reason) }
        new.screenUnlocked()
        #expect(new.phase == .failed(reason) && others.count == 1)
    }

    @Test func aChangedKeyIsNeverTriedAgain() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        try await attempts.accept().end()
        try await attempts.refuse(.hostKeyChanged(nil))
        try await reach(machine, "failed") { $0 == .failed(.hostKeyChanged(nil)) }
        machine.wake()
        machine.screenUnlocked()
        #expect(machine.phase == .failed(.hostKeyChanged(nil)) && attempts.count == 2)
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

    /// Taken for gone, its agent would be started a second time beside the first.
    @Test func aSessionThatDoesNotAnswerIsNotGone() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        let helper = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)
        let silent = RemoteError.refused(code: "SessionBusy", message: "")
        func answer() async throws {
            helper.send(.listOK, try await helper.next(.list).channel, json: #"{"sessions":[{"id":"a","kind":"stdio"}],"silent":["b"]}"#)
        }

        let known = Task { try await machine.session("a") }
        try await answer()
        #expect(try await known.value?.id == "a")
        let stuck = Task { try await machine.session("b") }
        try await answer()
        await #expect(throws: silent) { try await stuck.value }
        let gone = Task { try await machine.session("c") }
        try await answer()
        #expect(try await gone.value == nil)

        // Nobody could end it any more without the helper.
        let leaving = Task { try await machine.uninstall() }
        try await answer()
        await #expect(throws: silent) { try await leaving.value }
        #expect(helper.sent(.kill).isEmpty && helper.sent(.exec).isEmpty)
        machine.disconnect()
    }

    /// Its process can be suspended while the network drops. The answer is neither the end of the
    /// session nor an outcome for the one who wants it ended.
    @Test func aSessionThatIsBusyIsAttachedAndEndedLater() async throws {
        let attempts = Attempts()
        let machine = machine(attempts)
        machine.connect()
        let first = try await attempts.accept()
        try await reach(machine, "connected", \.isConnected)
        let busy = #"{"code":"SessionBusy","message":""}"#
        let attached = #"{"kind":"terminal","window":100,"in_next":0}"#
        let attaching = Task { try await machine.attachTerminal("a", size: TerminalSize(columns: 80, rows: 24)) }
        first.send(.attachOK, try await first.next(.attach).channel, json: attached)
        let terminal = try await attaching.value

        first.end()
        let second = try await attempts.accept()
        second.send(.err, try await second.next(.attach).channel, json: busy)
        let again = try await second.next(.attach).channel
        #expect(terminal.channel.end == nil)
        second.send(.attachOK, again, json: attached)

        let ending = Task { try await machine.endSession("a") }
        second.send(.err, try await second.next(.kill).channel, json: busy)
        await #expect(throws: RemoteError.refused(code: "SessionBusy", message: "")) { try await ending.value }
        second.send(.exit, try await second.next(.kill).channel, json: #"{"code":0,"out_end":0}"#)
        try await eventually("it ended") { terminal.channel.end != nil }
        try await Task.sleep(for: .milliseconds(60))
        // And nobody asks a third time.
        #expect(second.sent(.kill).isEmpty)
        machine.disconnect()
    }
}
