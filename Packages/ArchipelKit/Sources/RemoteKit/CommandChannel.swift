import Foundation
import Synchronization

/// What a command on another machine printed, and how it ended.
public struct RemoteOutput: Sendable {
    public var exit: RemoteExit
    /// Empty when the output was streamed.
    public var stdout = Data()
    public var stderr = Data()

    public var status: Int32 { exit.status }
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

public enum RemoteOutputStream: Sendable { case stdout, stderr }

/// One command. Ends when its link does.
final class CommandChannel: LinkChannel {
    typealias Chunk = (stream: RemoteOutputStream, bytes: Data)

    /// What a command may put on the wire at once unless it asks for more.
    static let defaultWindow = 256 * 1024
    /// Input that may go out right behind the request, without waiting for `exec_ok`: a round trip
    /// less for nearly every command. `exec_early` in the helper's bridge.zig is the same number.
    ///
    /// - It is part of the window that `exec_ok` names, which is never smaller, and not on top of it.
    /// - `data`, `eof`, `window` and `signal` may all come before `exec_ok`. The helper keeps them, in
    ///   order, for a command it is still starting.
    /// - What was sent to a command that could not be started is dropped without a word.
    static let earlyInput = 64 * 1024

    private struct State {
        var link: Link?
        var channel: UInt32 = 0
        /// The output isn't needed any more, but the command can only end once it has been read.
        var isDiscarding = false
        var result: Result<RemoteExit, RemoteError>?
        var inbox = FIFO<Chunk>()
        var taken = 0
        var window: ReceiveWindow
        var wake: Promise<Void>?
        var stdin: Data
        var sent = 0
        var sentEOF = false
        var credit = Credit()
    }

    private let state: Mutex<State>

    private init(stdin: Data, window: Int) {
        state = Mutex(State(window: ReceiveWindow(size: window), stdin: stdin))
    }

    /// Runs `argv` and waits for it to end. Cancelling the task returns at once and stops the command
    /// with SIGTERM. The helper sends SIGKILL two seconds later if that was not enough.
    static func run(
        _ argv: [String], on link: Link, folder: String?, environment: [String: String?], stdin: Data,
        window: Int = defaultWindow, outputLimit: Int, onOutput: (@Sendable (RemoteOutputStream, Data) async -> Void)?
    ) async throws -> RemoteOutput {
        let command = CommandChannel(stdin: stdin, window: window)
        try Task.checkCancellation()
        let request = ExecRequest(argv: argv, cwd: folder, env: environment, window: UInt32(window))
        try command.start(on: link, try Wording.encode(request))
        return try await withTaskCancellationHandler {
            var output = RemoteOutput(exit: .exited(0))
            while let chunk = await command.next() {
                if let onOutput {
                    await onOutput(chunk.stream, chunk.bytes)
                } else {
                    guard output.stdout.count + output.stderr.count + chunk.bytes.count <= outputLimit else {
                        command.cancel()
                        throw RemoteError.outputTooLarge(limit: outputLimit)
                    }
                    if chunk.stream == .stdout { output.stdout.append(chunk.bytes) } else { output.stderr.append(chunk.bytes) }
                }
            }
            try Task.checkCancellation()
            output.exit = try command.result()
            return output
        } onCancel: {
            command.cancel()
        }
    }

    private func start(on link: Link, _ request: Data) throws(RemoteError) {
        try state.withLock { state throws(RemoteError) in
            state.link = link
            state.channel = try link.open(self, .exec, request)
            state.credit.grant(UInt32(Self.earlyInput))
            pump(&state)
        }
    }

    private func result() throws(RemoteError) -> RemoteExit {
        try state.withLock { $0.result ?? .failure(.notConnected) }.get()
    }

    private func next() async -> Chunk? {
        while true {
            let step: (chunk: Chunk?, wait: Promise<Void>?) = state.withLock { state in
                grant(state.taken, &state)
                state.taken = 0
                guard !state.isDiscarding else { return (nil, nil) }
                if let chunk = state.inbox.popFirst() {
                    state.taken = chunk.bytes.count
                    return (chunk, nil)
                }
                guard state.result == nil else { return (nil, nil) }
                let wake = Promise<Void>()
                state.wake = wake
                return (nil, wake)
            }
            guard let wait = step.wait else { return step.chunk }
            guard (try? await wait.value()) != nil else { return nil }
        }
    }

    private func cancel() {
        let wake: Promise<Void>? = state.withLock { state in
            guard state.result == nil, !state.isDiscarding else { return nil }
            state.isDiscarding = true
            // The link still delivers to us until the exit comes, which keeps the output flowing.
            state.link?.send(.signal, channel: state.channel, Data([UInt8(SIGTERM)]))
            while let chunk = state.inbox.popFirst() { grant(chunk.bytes.count, &state) }
            defer { state.wake = nil }
            return state.wake
        }
        wake?.settle()
    }

    private func grant(_ bytes: Int, _ state: inout State) {
        guard let grant = state.window.consume(bytes), let link = state.link else { return }
        var payload = Data()
        payload.append(littleEndian: grant)
        link.send(.window, channel: state.channel, payload)
    }

    private func pump(_ state: inout State) {
        guard let link = state.link else { return }
        while state.sent < state.stdin.count, state.credit.available > 0 {
            let count = min(state.credit.available, Frame.dataChunk, state.stdin.count - state.sent)
            let start = state.stdin.startIndex + state.sent
            link.send(.data, channel: state.channel, Data(state.stdin[start..<start + count]))
            state.credit.spend(count)
            state.sent += count
        }
        if state.sent == state.stdin.count, !state.sentEOF {
            state.sentEOF = true
            link.send(.eof, channel: state.channel)
        }
    }

    func received(_ frame: Frame, on link: Link) throws(RemoteError) {
        let wake: Promise<Void>? = try state.withLock { state throws(RemoteError) in
            guard state.result == nil else { return nil }
            switch frame.type {
            case .execOK:
                let window = try Wording.decode(ExecReply.self, from: frame.payload).window
                state.credit.grant(window - min(window, UInt32(Self.earlyInput)))
                pump(&state)
            case .window:
                guard let bytes = frame.payload.littleEndian(UInt32.self) else { throw .brokenProtocol("window") }
                state.credit.grant(bytes)
                pump(&state)
            case .data:
                try state.window.receive(frame.payload.count)
                if state.isDiscarding {
                    grant(frame.payload.count, &state)
                } else if !frame.payload.isEmpty {
                    state.inbox.append((frame.flags == 0 ? .stdout : .stderr, frame.payload))
                }
            case .exit:
                state.result = .success(try Wording.decode(ExitMessage.self, from: frame.payload).exit)
            case .err:
                state.result = .failure(FailureMessage.error(from: frame.payload))
            default:
                break
            }
            guard state.result != nil || !state.inbox.isEmpty else { return nil }
            if state.result != nil { state.link = nil }
            defer { state.wake = nil }
            return state.wake
        }
        if state.withLock({ $0.result != nil }) { link.forget(frame.channel) }
        wake?.settle()
    }

    func closed(_: Link, _ reason: RemoteError) {
        let wake: Promise<Void>? = state.withLock { state in
            if state.result == nil { state.result = .failure(reason) }
            state.link = nil
            defer { state.wake = nil }
            return state.wake
        }
        wake?.settle()
    }
}
