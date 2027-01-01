import Foundation
import Synchronization

/// A program on a terminal of its own.
public final class PseudoTerminal: Sendable {
    /// Of the terminal, as the program sees it.
    public let path: String
    private let master: Int32
    private let pid: pid_t
    private let output = Mutex(Data())
    /// Its process id can be another process's by then.
    private let hasEnded = Mutex(false)

    /// `answer` gets each piece of output, with everything before it, and returns what to type back. For
    /// programs that ask their terminal something and wait for the reply.
    public init(
        _ executable: String, _ arguments: [String], environment: [String: String], in folder: URL,
        columns: UInt16, rows: UInt16, answer: (@Sendable (_ piece: Data, _ all: Data) -> String?)? = nil
    ) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw POSIXError(.ENXIO) }
        let path = String(cString: ptsname(master))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Opened by the new session itself, which makes it the terminal it is controlled by.
        posix_spawn_file_actions_addopen(&actions, 0, path, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        posix_spawn_file_actions_addchdir(&actions, folder.path(percentEncoded: false))
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let words = ([executable] + arguments).map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { for pointer in words + variables { free(pointer) } }
        var pid: pid_t = 0
        let failure = posix_spawn(&pid, executable, &actions, &attributes, words, variables)
        close(slave)
        guard failure == 0 else {
            close(master)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        Leftovers.watch(group: pid)
        self.path = path
        self.master = master
        self.pid = pid
        Thread { [self, master] in
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = read(master, &buffer, buffer.count)
                guard count > 0 else { return }
                let piece = Data(buffer[..<count])
                let all = output.withLock { output in
                    output.append(piece)
                    return output
                }
                if let reply = answer?(piece, all) { type(reply) }
            }
        }.start()
    }

    public var raw: Data { output.withLock { $0 } }
    public var isRunning: Bool { hasEnded.withLock { !$0 } && kill(pid, 0) == 0 }

    public func type(_ text: String) {
        let bytes = Array(text.utf8)
        _ = write(master, bytes, bytes.count)
    }

    public func clear() { output.withLock { $0.removeAll() } }

    /// What closing a terminal does to its program, which gets `limit` to save what it has.
    public func hangUp(within limit: Duration = .seconds(5)) async {
        kill(-pid, SIGHUP)
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            var status: Int32 = 0
            guard waitpid(pid, &status, WNOHANG) == 0 else {
                hasEnded.withLock { $0 = true }
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    public func end() {
        // What it started can still be there.
        kill(-pid, SIGKILL)
        if !hasEnded.withLock({ $0 }) {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        Leftovers.forget(group: pid)
        close(master)
    }
}
