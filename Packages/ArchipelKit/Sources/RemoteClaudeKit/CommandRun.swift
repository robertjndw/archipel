import Foundation
import Synchronization

/// A command on the machine and what it has printed so far.
final class CommandRun: Sendable {
    private struct State {
        var output = OutputExcerpt()
        var status: Int32?
        var isFinished = false
        var waiting: [AsyncStream<Never>.Continuation] = []
    }

    private let state = Mutex(State())

    func run(_ command: String, in folder: String, with commands: any RemoteCommands) async throws {
        let status = try await commands.run(ToolScripts.argv(ToolScripts.command, [folder]), stdin: Data(command.utf8)) { [self] _, bytes in
            state.withLock { $0.output.append(bytes) }
        }
        try Task.checkCancellation()
        state.withLock { $0.status = status }
    }

    var text: String { state.withLock { $0.output.text } }
    var lastLine: String { state.withLock { $0.output.lastLine } }
    var status: Int32? { state.withLock { $0.status } }
    var isFinished: Bool { state.withLock { $0.isFinished } }

    func finish() {
        let waiting = state.withLock { state in
            state.isFinished = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.finish() }
    }

    /// Returns early when the task is cancelled, which waiting for another task's value would not.
    func finished() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Never.self)
        state.withLock { state in
            if state.isFinished { continuation.finish() } else { state.waiting.append(continuation) }
        }
        for await _ in stream {}
    }

    var result: ToolResult {
        let text = text
        guard let status, status != 0 else { return ToolResult(text: text.isEmpty ? "(no output)" : text) }
        return ToolResult(text: "Exit code \(status)\n" + text, isError: true)
    }
}

/// Commands Claude goes on without. They live as long as the session.
final class BackgroundCommands: Sendable {
    private struct Entry {
        let run: CommandRun
        /// Why there is no exit code, if there is none.
        let task: Task<String?, Never>
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var started = 0
        var isStopped = false
    }

    private let commands: any RemoteCommands
    private let state = Mutex(State())

    init(_ commands: any RemoteCommands) {
        self.commands = commands
    }

    func start(_ command: String, in folder: String) throws(ToolFailure) -> String {
        try state.withLock { state throws(ToolFailure) in
            guard !state.isStopped else { throw ToolFailure("The session has ended.") }
            guard state.entries.count(where: { !$0.value.run.isFinished }) < 16 else { throw ToolFailure("16 commands are running in the background already. Stop one with TaskStop.") }
            if state.entries.count >= 64 { state.entries = state.entries.filter { !$0.value.run.isFinished } }
            state.started += 1
            let id = "bash_\(state.started)"
            let run = CommandRun()
            let task = Task { [commands] () -> String? in
                defer { run.finish() }
                do {
                    try await run.run(command, in: folder, with: commands)
                    return nil
                } catch is CancellationError {
                    return "Stopped."
                } catch {
                    return "Lost: \(ToolText.line(error.localizedDescription))"
                }
            }
            state.entries[id] = Entry(run: run, task: task)
            return id
        }
    }

    func output(_ arguments: ToolArguments) async throws -> ToolResult {
        let entry = try entry(arguments)
        let timeout = min(try arguments.int("timeout") ?? 30_000, 600_000)
        if try arguments.bool("block") != false {
            _ = try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { await entry.run.finished() }
                group.addTask { try await Task.sleep(for: .milliseconds(timeout)) }
                defer { group.cancelAll() }
                try await group.next()
            }
        }
        guard entry.run.isFinished else { return ToolResult(text: "Still running.\n" + entry.run.text) }
        if let reason = await entry.task.value { return ToolResult(text: reason + "\n" + entry.run.text) }
        return ToolResult(text: "Ended with exit code \(entry.run.status ?? 0).\n" + entry.run.text)
    }

    func stop(_ arguments: ToolArguments) throws(ToolFailure) -> ToolResult {
        let entry = try entry(arguments)
        guard !entry.run.isFinished else { return ToolResult(text: "It has ended already.") }
        entry.task.cancel()
        return ToolResult(text: "Stopped.")
    }

    func stopAll() {
        let entries = state.withLock { state in
            state.isStopped = true
            return state.entries.values
        }
        for entry in entries { entry.task.cancel() }
    }

    private func entry(_ arguments: ToolArguments) throws(ToolFailure) -> Entry {
        let id = try arguments.string("task_id")
        guard let entry = state.withLock({ $0.entries[id] }) else { throw ToolFailure("There is no background command \(ToolText.line(id, limit: 40)).") }
        return entry
    }
}
