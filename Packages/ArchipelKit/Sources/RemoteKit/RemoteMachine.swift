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
        didSet { tellPorts() }
    }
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
    }

    typealias Connect = @Sendable (SSHQuestionHandler?, @escaping @Sendable () async -> Void) async throws -> (Link, RemoteSystem)

    @ObservationIgnored private let questions: SSHQuestionHandler
    @ObservationIgnored private let connectLink: Connect
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let helperFolder: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var link: Link?
    @ObservationIgnored private var shouldHurry = false
    @ObservationIgnored private var channels: [SessionChannel] = []
    /// Sessions that were to be ended while there was no connection.
    @ObservationIgnored private var doomed: Set<String> = []

    /// `helpers` holds the helper for each system as `<os>-<arch>/archipel-remote`, and `askpass` is
    /// the `archipel-askpass` program. `onQuestion` is only used while connecting on the user's
    /// request, never when reconnecting.
    public convenience init(_ machine: Machine, helpers: URL, askpass: URL, onQuestion: @escaping SSHQuestionHandler) {
        let connector = Connector(destination: machine.destination, setup: HelperSetup(helpers: helpers), askpass: askpass)
        self.init(machine, onQuestion: onQuestion) { try await connector.connect(asking: $0, onInstall: $1) }
    }

    init(_ machine: Machine, timing: Timing = Timing(), helperFolder: String? = nil, onQuestion: @escaping SSHQuestionHandler, connect: @escaping Connect) {
        self.machine = machine
        self.timing = timing
        self.helperFolder = helperFolder
        questions = onQuestion
        connectLink = connect
    }

    // MARK: Connecting

    /// Starts connecting because the user wants to, which means they are there to answer questions.
    /// Does nothing while connected or on the way there.
    ///
    /// With `asking` false nobody asked for it, as when the app starts. It then fails where ssh would
    /// have had a question.
    public func connect(asking: Bool = true) {
        switch phase {
        case .connecting, .installing, .connected: return
        case .idle, .waiting, .failed: break
        }
        work?.cancel()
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
        phase = .idle
    }

    /// Call when the Mac's network changed. A connection that is still good stays.
    public func networkChanged() { hurry() }

    /// Call when the Mac woke up.
    public func wake() { hurry() }

    private func hurry() {
        if let link {
            Task { [timing] in
                guard await !link.isAnswering(within: timing.probe), !link.isClosed else { return }
                self.shouldHurry = true
                link.close(.disconnected(""))
            }
        } else if case .waiting = phase {
            shouldHurry = true
            pause?.cancel()
        }
    }

    /// Runs until something fails for good or the task is cancelled. After each await the task may
    /// have been cancelled and replaced, and then nothing here may be touched any more.
    private func stayConnected(asking: Bool) async {
        var handler = asking ? questions : nil
        var tries = 0
        while !Task.isCancelled {
            phase = .connecting
            let reason: RemoteError
            do {
                let (link, system) = try await connectLink(handler) { [weak self] in await self?.installing() }
                guard !Task.isCancelled else { return link.close(.disconnected("")) }
                let start = ContinuousClock.now
                begin(link, system)
                reason = try await link.ended()
                guard !Task.isCancelled else { return }
                self.link = nil
                if ContinuousClock.now - start >= timing.settled { tries = 0 }
            } catch {
                guard !Task.isCancelled else { return }
                reason = (error as? RemoteError) ?? .unreachable(error.localizedDescription)
            }
            // Don't keep asking for a password while the user is away.
            handler = nil
            guard reason.isWorthRetrying else {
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
            shouldHurry = false
        }
    }

    private func installing() {
        if phase == .connecting { phase = .installing }
    }

    private func begin(_ link: Link, _ system: RemoteSystem) {
        self.link = link
        channels.removeAll { $0.end != nil }
        channels.forEach { $0.attach(to: link) }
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
    /// `outputLimit`. Cancelling the task stops the command and everything it started.
    ///
    /// A command does not survive a lost connection. It fails, and may or may not have done its work.
    public func run(
        _ argv: [String],
        in folder: String? = nil,
        environment: [String: String?] = [:],
        stdin: Data = Data(),
        outputLimit: Int = 64 << 20,
        onOutput: (@Sendable (RemoteOutputStream, Data) async -> Void)? = nil
    ) async throws -> RemoteOutput {
        try await CommandChannel.run(
            argv, on: try liveLink(), folder: folder, environment: environment, stdin: stdin, outputLimit: outputLimit, onOutput: onOutput
        )
    }

    // MARK: Sessions

    /// All sessions of the helper there, including those of other Macs.
    public func sessions() async throws -> [RemoteSession] {
        let answer = try await liveLink().ask(.list, expecting: .listOK)
        return try Wording.decode(SessionList.self, from: answer).items.map { $0.session(owner: owner) }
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
        guard let session = try await sessions().first(where: { $0.id == id }) else {
            throw RemoteError.refused(code: "NoSuchSession", message: "")
        }
        let stdio = RemoteStdio(id: id, from: session.oldestOutput, window: window)
        try await attach(stdio.channel)
        return stdio
    }

    /// The same as a transport for `ACPKit`. Closing it ends the agent.
    public func attachAgent(_ id: String, window: Int = 128 * 1024) async throws -> RemoteStdioTransport {
        let stdio = try await attachStdio(id, window: window)
        return RemoteStdioTransport(stdio) { [weak self] in _ = try? await self?.endSession(id) }
    }

    /// Goes on with the agent `journal` is about at the byte where `recording`, its content, ends,
    /// and keeps recording. The agent gets what was recorded as sent and never reached it.
    ///
    /// Throws `refused` when that isn't possible because the agent is gone or has said or heard
    /// something the journal doesn't have. Trying again won't help then.
    public func attachAgent(recordedIn journal: ACPJournal, after recording: ACPRecording = ACPRecording(), window: Int = 128 * 1024) async throws -> RemoteStdioTransport {
        let id = journal.agent
        let start = recording.receivedEnd
        guard let session = try await sessions().first(where: { $0.id == id && $0.kind == .stdio }) else {
            throw RemoteError.refused(code: "NoSuchSession", message: "")
        }
        guard session.oldestOutput <= start, start <= session.outputEnd else { throw RemoteError.refused(code: "OutOfStep", message: "") }
        let stdio = RemoteStdio(id: id, from: start, window: window, knownInput: (recording.sentStart, recording.sentBytes))
        try await attach(stdio.channel)
        // The session can't hold more than this. A larger number would only put off the end of the past.
        let backlog = min(session.outputEnd - start, UInt64(RemoteSession.outputLimit))
        return RemoteStdioTransport(stdio, journal: journal, backlog: Int(backlog)) { [weak self] in _ = try? await self?.endSession(id) }
    }

    private func attach(_ channel: SessionChannel) async throws {
        let link = try liveLink()
        channels.removeAll { $0.end != nil }
        channels.append(channel)
        channel.attach(to: link)
        do {
            try await channel.attached()
        } catch {
            channel.detach()
            throw error
        }
    }

    /// Stops the session's program and everything it started, and forgets the session. Also what
    /// clears away one that has ended. Without a connection it happens on the next one.
    public func endSession(_ id: String) async throws {
        doomed.insert(id)
        let attached = channels.filter { $0.id == id }
        guard let link, !link.isClosed else { return attached.forEach { $0.detach() } }
        attached.forEach { $0.expectEnd() }
        do {
            let answer = try await link.ask(.kill, try Wording.encode(SessionName(id: id)), expecting: .exit)
            doomed.remove(id)
            let exit = try Wording.decode(ExitMessage.self, from: answer).exit
            attached.forEach { $0.finish(.exited(exit)) }
        } catch let error as RemoteError {
            // Tried again on the next connection only if the machine never answered.
            guard case let .refused(code, _) = error else { throw error }
            doomed.remove(id)
            attached.forEach { $0.finish(.lost(error)) }
            guard ["NoSuchSession", "SessionDied"].contains(code) else { throw error }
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
                        guard let request = try? Wording.encode(SessionName(id: id)) else { return }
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
        let all = try await sessions()
        let others = all.count { !$0.isOurs }
        guard force || others == 0 else { throw RemoteError.usedByOthers(others) }
        for session in all where session.isOurs { try await endSession(session.id) }
        let result = try await run(["sh", "-c", HelperSetup.removal(folder: helperFolder)])
        guard result.status == 0 else { throw RemoteError.removalFailed(result.stderrText.plain) }
        disconnect()
    }

    private nonisolated var owner: String { machine.id.uuidString.lowercased() }
}
