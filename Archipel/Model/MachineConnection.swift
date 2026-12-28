import ArchipelCore
import Foundation
import Observation
import RemoteKit

/// The connection to one machine, together with what ssh is asking on it at the moment. A view that
/// lets the user connect also shows the question and answers it here.
@Observable
final class MachineConnection {
    struct Asked: Identifiable, Equatable {
        let id = UUID()
        let question: SSHQuestion
        /// ssh asks for the same secret again when the last one was wrong, without saying so.
        var isRepeated = false
    }

    /// Where the user connects from. What ssh asks appears there and nowhere else.
    enum Origin: Equatable {
        case settings
        /// A sheet that connects by itself.
        case sheet
        /// `reportsFailure` is false where the place that was clicked says by itself how it went.
        case window(WindowPlace.ID, reportsFailure: Bool)
    }

    let machine: Machine
    private(set) var asked: Asked?
    /// Nil once the user has seen how it went.
    private(set) var origin: Origin?
    var phase: RemoteMachine.Phase { standIn ?? remote?.phase ?? .idle }
    var reach: MachineReach { standIn.map { MachineReach($0) } ?? remote?.reach ?? .disconnected(nil) }

    /// Nil for a stand-in.
    private(set) var remote: RemoteMachine?
    /// Shown instead of a real connection, which is then never made.
    private var standIn: RemoteMachine.Phase?
    @ObservationIgnored private var reply: CheckedContinuation<SSHAnswer?, Never>?
    @ObservationIgnored private var lastSecretPrompt: String?

    /// `hasConnected` is whether the machine was reached before, by an earlier run of the app too.
    init(_ machine: Machine, hasConnected: Bool = false) {
        self.machine = machine
        #if UITESTS
        // ssh finds its folder through the user database and not through HOME, so it would read the
        // real one of whoever runs the tests.
        standIn = .idle
        #else
        remote = RemoteMachine(
            machine,
            helpers: Bundle.main.bundleURL.appending(path: "Contents/Resources/remote-helper", directoryHint: .isDirectory),
            askpass: Bundle.main.bundleURL.appending(path: "Contents/Helpers/archipel-askpass"),
            hasConnected: hasConnected,
            environment: {
                var environment = await LoginEnvironment.resolvedEnvironment()
                environment["PATH"] = await LoginEnvironment.resolvePATH()
                return environment
            }
        ) { [weak self] in await self?.ask($0) }
        #endif
    }

    #if DEBUG
    /// For previews. The phase never changes.
    init(_ machine: Machine, preview phase: RemoteMachine.Phase, asking question: SSHQuestion? = nil, isRepeated: Bool = false) {
        self.machine = machine
        standIn = phase
        asked = question.map { Asked(question: $0, isRepeated: isRepeated) }
    }
    #endif

    // MARK: Connecting

    /// `asking` is false when the user isn't waiting for it; see `RemoteMachine.connect(asking:)`.
    func connect(asking: Bool = true, from origin: Origin = .settings) {
        // From here on nobody waits for an outcome any more.
        guard system == nil else { return }
        if asking { self.origin = origin }
        lastSecretPrompt = nil
        remote?.connect(asking: asking)
        #if UITESTS
        standIn = .waiting(until: .distantFuture, .unreachable("ssh: connect to host \(machine.destination) port 22: Connection refused"))
        #endif
    }

    /// Connects and waits for the outcome, for someone who is watching. Throws what stopped the
    /// first try. The connection may go on trying after that, until `disconnect()`.
    func connectAndWait() async throws -> RemoteSystem {
        connect(from: .sheet)
        for await phase in Observations({ self.phase }) {
            switch phase {
            case .connected(let system): return system
            case .waiting(_, let error), .failed(let error): throw error
            case .idle: throw CancellationError()
            case .connecting, .installing: continue
            }
        }
        throw CancellationError()
    }

    func disconnect() {
        // First, so that the open question ends with the attempt and not as its failure.
        remote?.disconnect()
        settle(nil)
        origin = nil
        #if UITESTS
        standIn = .idle
        #endif
    }

    /// The user knows how their attempt ended. A connection that is lost later is not part of it.
    func finishAttempt() { origin = nil }

    func networkChanged() { remote?.networkChanged() }
    func wake() { remote?.wake() }
    func screenUnlocked() { remote?.screenUnlocked() }

    /// What the machine says about itself, while connected.
    var system: RemoteSystem? {
        if case .connected(let system) = phase { system } else { nil }
    }

    // MARK: Questions

    func answer(_ answer: SSHAnswer) { settle(answer) }

    private func ask(_ question: SSHQuestion) async -> SSHAnswer? {
        settle(nil)
        var asked = Asked(question: question)
        if case .secret(let prompt) = question {
            asked.isRepeated = prompt == lastSecretPrompt
            lastSecretPrompt = prompt
        }
        let id = asked.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                reply = continuation
                self.asked = asked
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.asked?.id == id { self?.settle(nil) }
            }
        }
    }

    private func settle(_ answer: SSHAnswer?) {
        asked = nil
        reply?.resume(returning: answer)
        reply = nil
    }

    // MARK: Leaving

    /// Sessions that would be affected by removing the machine.
    struct RunningSessions: Equatable {
        var ours = 0
        var others = 0
        var isEmpty: Bool { ours == 0 && others == 0 }
    }

    func runningSessions() async throws -> RunningSessions {
        guard let remote else { throw RemoteError.notConnected }
        let sessions = try await remote.sessions()
        // One that has ended still belongs to whoever started it, and they may want its output.
        return RunningSessions(ours: sessions.count { $0.isOurs && $0.isRunning }, others: sessions.count { !$0.isOurs })
    }

    func uninstall(force: Bool) async throws {
        guard let remote else { throw RemoteError.notConnected }
        try await remote.uninstall(force: force)
    }
}
