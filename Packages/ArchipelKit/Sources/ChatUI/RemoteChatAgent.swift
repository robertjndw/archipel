import ACPKit
import Foundation
import RemoteFolderKit
import RemoteKit

/// The agent of one chat, on another machine. Makes a chat's configuration start it there, let go of
/// it when the app quits, and go on with it in the next run.
///
/// The machine's sessions carry the chat's id in their note. That tells which agents belong to a chat
/// even when nothing on this Mac does any more, and is how there is never a second one.
@MainActor
public final class RemoteChatAgent {
    private let machine: RemoteMachine
    private let url: URL
    private let note: String
    private let limits: ACPJournal.Limits

    private static let chatPrefix = "chat "
    private static let errandPrefix = "errand "
    /// Tells the errands of this run of the app from those an earlier one left behind.
    private static let run = UUID().uuidString.lowercased()

    /// `chat` has to be the same in every run of the app. `journals` is a folder for the chats'
    /// records, which hold whole conversations and are only readable for this account.
    public init(chat: UUID, on machine: RemoteMachine, journals: URL, limits: ACPJournal.Limits = ACPJournal.Limits()) {
        self.machine = machine
        self.limits = limits
        url = Self.journal(of: chat, in: journals)
        note = Self.chatPrefix + chat.uuidString.lowercased()
    }

    /// The rest of the configuration stays as it is. `resolveLaunch` has to return a launch for this
    /// machine, as `RemoteChatLauncher` makes it.
    public func configure(_ configuration: inout ChatSession.Configuration) {
        configuration.connect = { [self] launch, folder in try await start(launch, in: folder) }
        configuration.continuation = { [self] in await find() }
        configuration.reachability = { [machine] in Self.reachability(of: machine) }
    }

    /// For an agent that does something on the side and has no conversation to keep. Ends with the app.
    public static func errand(on machine: RemoteMachine) -> ChatAgentConnector {
        { launch, folder in
            let request = try await request(launch, in: folder, note: errandPrefix + run, on: machine)
            return try await started(request.id, on: machine) {
                let sessions = try await machine.sessions(with: request.id)
                // The app can have ended without a chance to end these. One of them may still be at work
                // on the conversation and the files the new one is for.
                try await endStrays(among: sessions, on: machine, keeping: nil)
                errands.removeAll { $0.connection?.hasExited() == true || $0.machine == nil }
                if !errands.contains(where: { $0.id == request.id }) { errands.append(RunningErrand(id: request.id, machine: machine)) }
                if !sessions.contains(where: { $0.id == request.id }) { try await machine.createSession(request) }
                let connection = connection(over: try await machine.attachAgent(request.id), journal: nil)
                if let index = errands.firstIndex(where: { $0.id == request.id }) { errands[index].connection = connection }
                return connection
            }
        }
    }

    /// For the agents of an orchestrator run: they end with the app, as they do on this Mac, and wait
    /// for the machine while it is offline.
    public static func configureErrand(_ configuration: inout ChatSession.Configuration, on machine: RemoteMachine) {
        configuration.connect = errand(on: machine)
        configuration.reachability = { Self.reachability(of: machine) }
        // The others open a browser where the agent runs, and nobody sits there.
        configuration.signInMethods = { $0.filter { $0.type == .terminal } }
    }

    private struct RunningErrand {
        let id: String
        weak var machine: RemoteMachine?
        /// Nil while it is being started.
        var connection: ChatAgentConnection?
    }

    private static var errands: [RunningErrand] = []

    /// Call when the app quits, before the machines are disconnected. `terminateNow` only asks for an
    /// end that comes after the app is gone. Blocks for up to `limit` in all. What is on a machine that
    /// can't be reached is ended by the next run of the app.
    public static func endErrandsBeforeQuitting(limit: Duration = .seconds(1)) {
        let start = ContinuousClock.now
        for machine in Dictionary(errands.compactMap { errand in errand.machine.map { (ObjectIdentifier($0), $0) } }, uniquingKeysWith: { first, _ in first }).values {
            endErrands(on: machine, limit: max(.zero, limit - (ContinuousClock.now - start)))
        }
    }

    static func endErrands(on machine: RemoteMachine, limit: Duration) {
        let theirs = errands.filter { $0.machine === machine && $0.connection?.hasExited() != true }
        errands.removeAll { $0.machine === machine }
        machine.endSessionsBlocking(theirs.map(\.id), limit: limit)
    }

    private nonisolated static func journal(of chat: UUID, in folder: URL) -> URL {
        folder.appending(path: chat.uuidString.lowercased() + ".journal", directoryHint: .notDirectory)
    }

    /// Whether `chat` had an agent when the app was last quit, which may still be at work.
    public nonisolated static func hasJournal(of chat: UUID, in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: journal(of: chat, in: folder).path(percentEncoded: false))
    }

    /// Every chat with a journal in `folder`.
    public nonisolated static func chatsWithJournals(in folder: URL) -> Set<UUID> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return Set(files.filter { $0.hasSuffix(".journal") }.compactMap { UUID(uuidString: String($0.dropLast(".journal".count))) })
    }

    // MARK: Cleaning up

    /// Ends agents on `machine` whose chat is gone, and errands of earlier runs. They are left when a
    /// tab was closed while the machine was offline and the app quit before it was back. Call it once
    /// per run, when the machine is connected. `chats` are all there are, open or not. Nil when that
    /// isn't known, and then only errands are ended.
    public static func endStrays(on machine: RemoteMachine, keeping chats: Set<UUID>?) async throws {
        try await endStrays(among: try await machine.sessions(), on: machine, keeping: chats)
    }

    private static func endStrays(among sessions: [RemoteSession], on machine: RemoteMachine, keeping chats: Set<UUID>?) async throws {
        let kept = Set((chats ?? []).map { chatPrefix + $0.uuidString.lowercased() })
        // By connection: when a machine gets another address, its agents stay behind on the old one.
        let errands = Set(errands.filter { $0.machine === machine }.map(\.id))
        for session in sessions where session.isOurs && session.kind == .stdio && !kept.contains(session.note) && !errands.contains(session.id) {
            guard (chats != nil && session.note.hasPrefix(chatPrefix)) || session.note.hasPrefix(errandPrefix) else { continue }
            try await machine.endSession(session.id)
        }
    }

    /// Deletes what is recorded of chats that are gone. `chats` are those of all machines.
    public nonisolated static func removeJournals(in folder: URL, keeping chats: Set<UUID>) {
        let kept = Set(chats.map { journal(of: $0, in: folder).lastPathComponent })
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where ([""] + ACPJournal.leftoverSuffixes).map({ ".journal" + $0 }).contains(where: file.lastPathComponent.hasSuffix) && !kept.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Starting and going on

    private func start(_ launch: ChatLaunch, in folder: String) async throws -> ChatAgentConnection {
        let request = try Self.request(launch, in: folder, note: note, on: machine)
        let journal = try ACPJournal.create(at: url, agent: request.id, limits: limits)
        do {
            return try await Self.started(request.id, on: machine) { [self] in
                // Asked each time: a connection that broke may have done so after the session was there.
                if try await endOthers(than: request.id) == false { try await machine.createSession(request) }
                return Self.connection(over: try await machine.attachAgent(recordedIn: journal), journal: journal)
            }
        } catch {
            journal.remove()
            throw error
        }
    }

    private func find() async -> ChatContinuation? {
        let (url, limits) = (url, limits)
        guard let (journal, recording) = await Task.detached(operation: { ACPJournal.open(at: url, limits: limits) }).value else { return nil }
        return ChatContinuation(recording: recording, journal: journal) { [self] onSilence in
            try await Self.whenConnected(machine, onSilence: onSilence) { [self] in
                _ = try await endOthers(than: journal.agent)
                let transport = try await machine.attachAgent(recordedIn: journal, after: recording)
                return (Self.connection(over: transport, journal: journal), transport.backlog)
            }
        } end: { [machine] in
            journal.remove()
            Task { try? await machine.endSession(journal.agent) }
        }
    }

    /// Ends every other agent of this chat, and returns whether `id` is there.
    private func endOthers(than id: String) async throws -> Bool {
        let sessions = try await machine.sessions(with: id).filter { $0.isOurs && $0.note == note }
        for other in sessions where other.id != id { try await machine.endSession(other.id) }
        return sessions.contains { $0.id == id }
    }

    /// Runs `work`, which starts the session `id`, and leaves nothing running when that fails.
    private static func started(_ id: String, on machine: RemoteMachine, _ work: @MainActor () async throws -> ChatAgentConnection) async throws -> ChatAgentConnection {
        do {
            return try await whenConnected(machine, work)
        } catch {
            // Not from here: this task may be cancelled already.
            Task { try? await machine.endSession(id) }
            throw error
        }
    }

    static var busyRetry: Duration = .seconds(5)

    /// Runs `work` once the machine is connected, and again when the connection breaks in the middle.
    private static func whenConnected<Value: Sendable>(
        _ machine: RemoteMachine, onSilence: @MainActor (any Error) -> Void = { _ in }, _ work: @MainActor () async throws -> Value
    ) async throws -> Value {
        while true {
            for await isConnected in Observations({ isConnected(machine) }) where isConnected { break }
            try Task.checkCancellation()
            do {
                return try await work()
            } catch let error as RemoteError where error == .notConnected || error.isWorthRetrying {
                // The machine can take a moment to notice that it isn't connected any more.
                try await Task.sleep(for: .milliseconds(100))
            } catch let error as RemoteError where error.isBusySession {
                // It is still there, only stuck or suspended. Giving up would start a second agent
                // beside it.
                onSilence(error)
                try await Task.sleep(for: busyRetry)
            }
        }
    }

    private static func isConnected(_ machine: RemoteMachine) -> Bool {
        if case .connected = machine.phase { true } else { false }
    }

    private nonisolated static func reachability(of machine: RemoteMachine) -> AsyncStream<Bool> {
        let (states, sink) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .unbounded)
        let task = Task { @MainActor in
            for await state in Observations({ isConnected(machine) }) { sink.yield(state) }
        }
        sink.onTermination = { _ in task.cancel() }
        return states
    }

    private static func request(_ launch: ChatLaunch, in folder: String, note: String, on machine: RemoteMachine) throws -> RemoteSessionRequest {
        // A folder of this Mac names something else over there.
        // So does a program found here.
        guard RemotePath.isRemote(path: folder), launch.place?.machine == machine.machine.id, let argv = launch.machineArguments else { throw RemoteFolderError() }
        return RemoteSessionRequest(
            kind: .stdio,
            argv: argv,
            folder: try RemotePath.argument(folder, on: machine.machine.id),
            environment: launch.machineEnvironment,
            note: note
        )
    }

    private nonisolated static func connection(over transport: RemoteStdioTransport, journal: ACPJournal?) -> ChatAgentConnection {
        var connection = ChatAgentConnection(
            transport: transport,
            stderrText: { transport.stderrText },
            readStderr: { await transport.readStderr() },
            terminateNow: { Task { await transport.terminate() } },
            waitForExit: { await transport.waitUntilClosed(for: $0) },
            hasExited: { transport.isOver }
        )
        if let journal {
            connection.journal = journal
            connection.letGo = { transport.detach() }
        }
        return connection
    }
}
