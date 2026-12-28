import ACPKit
import Foundation
import Observation

/// The connection to one machine. Installs the helper if needed, reconnects on its own and then
/// reattaches the sessions that were open.
///
/// Keeps itself alive while it has a connection or tries for one, until `disconnect()`.
@MainActor @Observable
public final class RemoteMachine {
    public enum Phase: Sendable, Equatable {
        case idle
        case connecting
        /// Copying the helper to the machine, the first time and after an update of the app.
        case installing
        case connected(RemoteSystem)
        /// Lost or not reached. Tries again by itself at the given time.
        case waiting(until: Date, RemoteError)
        /// Trying again would not help. `connect()` starts over once the user has done something.
        case failed(RemoteError)
    }

    public private(set) var phase = Phase.idle {
        didSet {
            follow(from: oldValue)
            tellPorts()
        }
    }
    /// The phase as the user should see it.
    public var reach: MachineReach { MachineReach(phase, after: history) }
    private var history = MachineReach.History()
    public nonisolated let machine: Machine
    /// Servers on the machine, made reachable here. Closed by `disconnect()`.
    public nonisolated let ports = PortForwarder()

    /// How long to wait before the nth try in a row.
    struct Timing: Sendable {
        var delays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(60)]
        /// A connection that lasted this long was a good one, and the delays start over after it.
        var settled: Duration = .seconds(10)
        /// How long a connection has to prove itself after a change of network.
        var probe: Duration = .seconds(3)
        /// How long a lost connection counts as on its way back.
        var patience: Duration = .seconds(15)
        /// How long to leave a session alone that doesn't answer.
        var busy: Duration = .seconds(5)
    }

    typealias Connect = @Sendable (SSHQuestionHandler?, @escaping @Sendable () async -> Void) async throws -> (Link, RemoteSystem)

    @ObservationIgnored private let questions: SSHQuestionHandler
    @ObservationIgnored private let connectLink: Connect
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let helperFolder: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var patience: Task<Void, Never>?
    /// Whether the user is there to answer what ssh asks during this try.
    @ObservationIgnored private var isAttended = false
    @ObservationIgnored private var link: Link?
    /// The try under way, if it is one the user is not there for.
    @ObservationIgnored private var unattended: Task<(Link, RemoteSystem), any Error>?
    @ObservationIgnored private var restart: Task<Void, Never>?
    /// The network changed or the Mac woke up since the last connection or the last try.
    @ObservationIgnored private var shouldHurry = false
    @ObservationIgnored private var hasConnected: Bool
    /// Failed in a way that may only mean the user was away, such as a key agent that was locked.
    @ObservationIgnored private var canResume = false
    @ObservationIgnored private var channels: [SessionChannel] = []
    /// Sessions that were to be ended while there was no connection.
    @ObservationIgnored private var doomed: Set<String> = []
    @ObservationIgnored private var endingLater: Task<Void, Never>?

    /// `helpers` holds the helper for each system as `<os>-<arch>/archipel-remote`, and `askpass` is
    /// the `archipel-askpass` program. `onQuestion` is only used while connecting on the user's
    /// request, never when reconnecting. `environment` is what a program started from the user's shell
    /// would see, for the key agent and proxy commands ssh finds through it. `hasConnected` is whether
    /// that ever worked in an earlier run of the app: a sign-in refused while nobody was there is then
    /// tried again once they are back.
    public convenience init(
        _ machine: Machine, helpers: URL, askpass: URL, hasConnected: Bool = false,
        environment: @escaping @Sendable () async -> [String: String], onQuestion: @escaping SSHQuestionHandler
    ) {
        let connector = Connector(destination: machine.destination, setup: HelperSetup(helpers: helpers), askpass: askpass, environment: environment)
        self.init(machine, hasConnected: hasConnected, onQuestion: onQuestion) { try await connector.connect(asking: $0, onInstall: $1) }
    }

    init(_ machine: Machine, timing: Timing = Timing(), helperFolder: String? = nil, hasConnected: Bool = false, onQuestion: @escaping SSHQuestionHandler, connect: @escaping Connect) {
        self.machine = machine
        self.timing = timing
        self.helperFolder = helperFolder
        self.hasConnected = hasConnected
        questions = onQuestion
        connectLink = connect
    }

    // MARK: Connecting

    /// Starts connecting because the user wants to, which means they are there to answer questions.
    /// Does nothing while connected or on the way there. A try nobody could answer questions for is
    /// replaced.
    ///
    /// With `asking` false nobody asked for it, as when the app starts. It then fails where ssh would
    /// have had a question.
    public func connect(asking: Bool = true) {
        switch phase {
        case .connecting where asking && !isAttended: break
        case .connecting, .installing, .connected: return
        case .idle, .waiting, .failed: break
        }
        start(asking: asking)
    }

    private func start(asking: Bool) {
        work?.cancel()
        if asking { history.startOver() }
        isAttended = asking
        forgetAttempt()
        canResume = false
        phase = .connecting
        work = Task { [weak self] in await self?.stayConnected(asking: asking) }
    }

    /// Hangs up. Sessions go on over there, and attached ones come back with the next `connect()`.
    public func disconnect() {
        work?.cancel()
        work = nil
        pause?.cancel()
        link?.close(.disconnected(""))
        link = nil
        forgetAttempt()
        phase = .idle
    }

    /// Call when the Mac's network changed. A connection that is still good stays.
    public func networkChanged() { hurry() }

    /// Call when the Mac woke up.
    public func wake() { hurry() }

    /// Call when the user unlocked the screen. Key agents often refuse everything until then.
    public func screenUnlocked() { hurry() }

    private func hurry() {
        if let link {
            Task { [timing] in
                guard await !link.isAnswering(within: timing.probe) else { return }
                // It may have ended by itself in the meantime, and then the next try is what has to hurry.
                guard self.link === link else { return self.hurry() }
                self.shouldHurry = true
                link.close(.disconnected(""))
            }
            return
        }
        switch phase {
        case .waiting:
            shouldHurry = true
            pause?.cancel()
        case .connecting:
            shouldHurry = true
            restartSoon()
        case .installing:
            // Bytes are flowing, or it fails by itself.
            shouldHurry = true
        case .failed where canResume:
            start(asking: false)
        case .idle, .connected, .failed:
            break
        }
    }

    /// A try over the route that is gone would only end with ssh's own timeout. One over a good route
    /// is through by the end of the probe. One the user answers questions for is left alone.
    private func restartSoon() {
        guard let unattended, restart == nil else { return }
        restart = Task { [timing] in
            try? await Task.sleep(for: timing.probe)
            guard !Task.isCancelled, self.phase == .connecting else { return }
            unattended.cancel()
        }
    }

    /// Runs until something fails for good or the task is cancelled. After each await the task may
    /// have been cancelled and replaced, and then nothing here may be touched any more.
    private func stayConnected(asking: Bool) async {
        var handler = asking ? questions : nil
        var tries = 0
        while !Task.isCancelled {
            phase = .connecting
            shouldHurry = false
            isAttended = handler != nil
            let reason: RemoteError
            do {
                let (link, system) = try await attempt(handler)
                guard !Task.isCancelled else { return link.close(.disconnected("")) }
                // Don't ask for a password again while the user is away.
                handler = nil
                let start = ContinuousClock.now
                begin(link, system)
                reason = try await link.ended()
                guard !Task.isCancelled else { return }
                self.link = nil
                if ContinuousClock.now - start >= timing.settled { tries = 0 }
            } catch {
                guard !Task.isCancelled else { return }
                reason = (error as? RemoteError) ?? .unreachable(error.localizedDescription)
                // Unless the network changed under the try the user is waiting for.
                if !shouldHurry { handler = nil }
            }
            guard reason.isWorthRetrying else {
                if !isAttended, hasConnected, reason.canPass {
                    if shouldHurry { continue }
                    canResume = true
                }
                phase = .failed(reason)
                return
            }
            if shouldHurry {
                tries = 0
            } else {
                // Spread out, so that several Macs or machines behind one router do not come back in step.
                let delay = (timing.delays[min(tries, timing.delays.count - 1)]) * Double.random(in: 0.8...1.2)
                tries += 1
                phase = .waiting(until: Date(timeIntervalSinceNow: delay / .seconds(1)), reason)
                let pause = Task { _ = try? await Task.sleep(for: delay) }
                self.pause = pause
                await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
                guard !Task.isCancelled else { return }
                if shouldHurry { tries = 0 }
            }
        }
    }

    private func follow(from last: Phase) {
        history.follow(phase)
        switch phase {
        case .waiting, .connecting, .installing:
            guard case .connected = last else { return }
            patience = Task { [weak self, timing] in
                guard (try? await Task.sleep(for: timing.patience)) != nil else { return }
                self?.history.runOutOfPatience()
            }
        case .idle, .connected, .failed:
            patience?.cancel()
        }
    }

    /// In a task of its own, so that it can be given up without giving up on the machine.
    private func attempt(_ handler: SSHQuestionHandler?) async throws -> (Link, RemoteSystem) {
        let attempt = Task { [weak self, connectLink] in
            try await connectLink(handler) { [weak self] in await self?.installing() }
        }
        if handler == nil { unattended = attempt }
        defer { if !Task.isCancelled { forgetAttempt() } }
        return try await withTaskCancellationHandler { try await attempt.value } onCancel: { attempt.cancel() }
    }

    private func forgetAttempt() {
        unattended = nil
        restart?.cancel()
        restart = nil
    }

    private func installing() {
        if phase == .connecting { phase = .installing }
    }

    private func begin(_ link: Link, _ system: RemoteSystem) {
        self.link = link
        hasConnected = true
        shouldHurry = false
        channels.removeAll { $0.end != nil }
        channels.forEach { $0.attach(to: link, busyRetry: timing.busy) }
        for id in doomed {
            Task { try? await self.endSession(id) }
        }
        phase = .connected(system)
    }

    private func tellPorts() {
        switch phase {
        case let .connected(system): if let link { ports.connected(link, system) }
        case .connecting, .installing, .waiting: ports.disconnected(isComingBack: true)
        case .failed: ports.disconnected(isComingBack: false)
        case .idle:
            ports.disconnected(isComingBack: false)
            ports.closeAll()
        }
    }

    func liveLink() throws(RemoteError) -> Link {
        guard let link, !link.isClosed else { throw .notConnected }
        return link
    }

    // MARK: Commands

    /// Runs a program and waits for it. No shell takes part, so nothing in an argument can turn
    /// into a command. `environment` is set on top of the machine's own, nil removes a variable.
    /// Nothing of this Mac's environment goes along.
    ///
    /// With `onOutput` the output goes there piece by piece, and the program waits while one is
    /// handled. Otherwise it is collected, and the command is stopped if there is more than
    /// `outputLimit`. `window` is how much of it may be on its way at once: more is faster over a long
    /// distance, and on a slow line everything else waits behind it. Cancelling the task stops the command and everything it started.
    ///
    /// A command does not survive a lost connection. It fails, and may or may not have done its work.
    public func run(
        _ argv: [String],
        in folder: String? = nil,
        environment: [String: String?] = [:],
        stdin: Data = Data(),
        window: Int = 256 << 10,
        outputLimit: Int = 64 << 20,
        onOutput: (@Sendable (RemoteOutputStream, Data) async -> Void)? = nil
    ) async throws -> RemoteOutput {
        try await CommandChannel.run(
            argv, on: try liveLink(), folder: folder, environment: environment, stdin: stdin, window: window, outputLimit: outputLimit,
            onOutput: onOutput
        )
    }

    // MARK: Sessions

    /// All sessions of the helper there that answer, including those of other Macs. One that is
    /// missing may still be running: to find out whether a certain one is gone, use `session(_:)`.
    public func sessions() async throws -> [RemoteSession] {
        try await listing().items.map { $0.session(owner: owner) }
    }

    /// The same, for deciding whether to start `id`: throws when that one is there and doesn't answer.
    public func sessions(with id: String) async throws -> [RemoteSession] {
        let listing = try await listing()
        if listing.silent.contains(id) { throw RemoteError.refused(code: "SessionBusy", message: "") }
        return listing.items.map { $0.session(owner: owner) }
    }

    /// Nil only if the machine no longer has the session. Throws when it has it and it doesn't
    /// answer, because its program would otherwise be started a second time.
    public func session(_ id: String) async throws -> RemoteSession? {
        try await sessions(with: id).first { $0.id == id }
    }

    private func listing() async throws -> SessionList {
        try Wording.decode(SessionList.self, from: try await liveLink().ask(.list, expecting: .listOK))
    }

    /// Starts a session. It runs until its program ends or `endSession` is called, even if this Mac goes offline.
    public func createSession(_ request: RemoteSessionRequest) async throws {
        let body = try Wording.encode(try CreateRequest(request, owner: owner))
        _ = try await liveLink().ask(.create, body, expecting: .createOK)
    }

    /// Opens a terminal session. A window that had it open before, here or elsewhere, loses it.
    /// `window` is how much output may be on its way before the program has to wait.
    public func attachTerminal(_ id: String, size: TerminalSize, theme: TerminalTheme? = nil, window: Int = 128 * 1024) async throws -> RemoteTerminal {
        let terminal = RemoteTerminal(id: id, size: size, theme: theme, window: window)
        try await attach(terminal.channel)
        return terminal
    }

    /// Opens a stdio session, starting with the oldest output that was not read yet.
    public func attachStdio(_ id: String, window: Int = 128 * 1024) async throws -> RemoteStdio {
        guard let session = try await session(id) else {
            throw RemoteError.refused(code: "NoSuchSession", message: "")
        }
        let stdio = RemoteStdio(id: id, from: session.oldestOutput, window: window)
        try await attach(stdio.channel)
        return stdio
    }

    /// The same as a transport for `ACPKit`. Closing it ends the agent.
    ///
    /// The larger `window` is for loading a long conversation from a machine that is far away, which
    /// gets no further than one window in each round trip. A terminal's is small so that Ctrl-C is quick.
    public func attachAgent(_ id: String, window: Int = 1 << 20) async throws -> RemoteStdioTransport {
        let stdio = try await attachStdio(id, window: window)
        return RemoteStdioTransport(stdio) { [weak self] in _ = try? await self?.endSession(id, now: $0) }
    }

    /// Goes on with the agent `journal` is about at the byte where `recording`, its content, ends,
    /// and keeps recording. The agent gets what was recorded as sent and never reached it.
    ///
    /// Throws `refused` when that isn't possible because the agent is gone or has said or heard
    /// something the journal doesn't have. Trying again won't help then.
    public func attachAgent(recordedIn journal: ACPJournal, after recording: ACPRecording = ACPRecording(), window: Int = 1 << 20) async throws -> RemoteStdioTransport {
        let id = journal.agent
        let start = recording.receivedEnd
        guard let session = try await session(id), session.kind == .stdio else {
            throw RemoteError.refused(code: "NoSuchSession", message: "")
        }
        guard session.oldestOutput <= start, start <= session.outputEnd else { throw RemoteError.refused(code: "OutOfStep", message: "") }
        let stdio = RemoteStdio(id: id, from: start, window: window, knownInput: (recording.sentStart, recording.sentBytes))
        try await attach(stdio.channel)
        // The session can't hold more than this. A larger number would only put off the end of the past.
        let backlog = min(session.outputEnd - start, UInt64(RemoteSession.outputLimit))
        return RemoteStdioTransport(stdio, journal: journal, backlog: Int(backlog)) { [weak self] in _ = try? await self?.endSession(id, now: $0) }
    }

    private func attach(_ channel: SessionChannel) async throws {
        let link = try liveLink()
        // The ones held are for `endSession` to let go of.
        channels.removeAll { $0.end != nil && !$0.isHeldAfterExit }
        channels.append(channel)
        channel.attach(to: link, busyRetry: timing.busy)
        do {
            try await channel.attached()
        } catch {
            channel.detach()
            throw error
        }
    }

    /// Stops the session's program and everything it started, and forgets the session. Also what
    /// clears away one that has ended. Without a connection it happens on the next one.
    ///
    /// An agent gets a few seconds to end by itself after its input closed. With `now` it doesn't, and
    /// that also cuts short an earlier call that is still waiting.
    public func endSession(_ id: String, now: Bool = false) async throws {
        doomed.insert(id)
        let attached = channels.filter { $0.id == id }
        guard let link, !link.isClosed else { return attached.forEach { $0.detach() } }
        attached.forEach { $0.expectEnd() }
        do {
            let answer = try await link.ask(.kill, try Wording.encode(KillRequest(id: id, now: now ? true : nil)), expecting: .exit)
            doomed.remove(id)
            let exit = try Wording.decode(ExitMessage.self, from: answer).exit
            attached.forEach { $0.finish(.exited(exit)) }
            forget(attached)
        } catch let error as RemoteError {
            // Tried again on the next connection if the machine never answered, and on this one if
            // the session didn't.
            if error.isBusySession { endDoomedLater() }
            guard case let .refused(code, _) = error, !error.isBusySession else { throw error }
            doomed.remove(id)
            attached.forEach { $0.finish(.lost(error)) }
            forget(attached)
            guard ["NoSuchSession", "SessionDied"].contains(code) else { throw error }
        }
    }

    private func forget(_ ended: [SessionChannel]) {
        ended.forEach { $0.release() }
        channels.removeAll { channel in ended.contains { $0 === channel } }
    }

    private func endDoomedLater() {
        guard endingLater == nil else { return }
        endingLater = Task { [weak self, timing] in
            try? await Task.sleep(for: timing.busy)
            guard let self else { return }
            endingLater = nil
            // The next connection ends them otherwise.
            guard link != nil else { return }
            for id in doomed { Task { try? await self.endSession(id) } }
        }
    }

    /// Ends sessions when the app quits, where nothing asynchronous gets to run any more. Blocks until
    /// the machine has confirmed it, for up to `limit`. Without a connection nothing happens.
    public func endSessionsBlocking(_ ids: [String], limit: Duration) {
        guard let link, !link.isClosed, !ids.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await withTaskGroup { group in
                for id in ids {
                    group.addTask {
                        guard let request = try? Wording.encode(KillRequest(id: id, now: true)) else { return }
                        _ = try? await link.ask(.kill, request, expecting: .exit, limit: limit)
                    }
                }
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + limit / .seconds(1))
    }

    // MARK: Leaving

    /// Ends the sessions started through this `Machine`, removes the helper and hangs up. When
    /// other Macs have sessions there it throws `usedByOthers` and changes nothing, unless `force`
    /// is set. Those sessions then go on, out of reach until a helper is installed again.
    public func uninstall(force: Bool = false) async throws {
        let listing = try await listing()
        // Whose it is can't be told, and without the helper nobody could end it.
        guard force || listing.silent.isEmpty else { throw RemoteError.refused(code: "SessionBusy", message: "") }
        let all = listing.items.map { $0.session(owner: owner) }
        let others = all.count { !$0.isOurs }
        guard force || others == 0 else { throw RemoteError.usedByOthers(others) }
        for session in all where session.isOurs { try await endSession(session.id) }
        let result = try await run(["sh", "-c", HelperSetup.removal(folder: helperFolder)])
        guard result.status == 0 else { throw RemoteError.removalFailed(result.stderrText.plain) }
        disconnect()
    }

    private nonisolated var owner: String { machine.id.uuidString.lowercased() }
}

extension RemoteError {
    /// Whether a sign-in that worked before may work again once the user is back at the Mac.
    fileprivate var canPass: Bool {
        switch self {
        case .authenticationFailed, .needsAnswer: true
        default: false
        }
    }
}
