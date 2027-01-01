import Darwin
import Foundation

/// Keeps a second copy of the app away from a support folder that is in use. Two copies on one
/// workspace file overwrite each other's changes and start the same agents twice.
///
/// The bundle id can't tell: a copy in a mounted disk image shares it with the installed one, and a
/// throwaway run shares it while working in a folder of its own. The lock goes with the process, so a
/// crashed copy leaves none behind. The file itself stays, since removing it would let two copies
/// lock two different files.
public final class InstanceLock: Sendable {
    public enum Failure: Error, Equatable {
        /// Another copy has the folder. Nil when it could not be told which process that is.
        case held(by: pid_t?)
        /// The folder can't be locked, as on some network volumes, and no other copy answers.
        case system(call: String, errno: Int32)
    }

    public static let fileName = "instance.lock"

    private let descriptor: Int32

    /// Tries for as long as `patience`, because an app reopened right after quitting meets the old
    /// process on its way out. `socket` is one the app listens on in `folder`: copies from before
    /// there was a lock only give themselves away by answering there.
    public init(folder: URL, socket: URL, patience: Duration = .zero) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appending(path: Self.fileName).path(percentEncoded: false)
        let deadline = ContinuousClock.now + patience
        while true {
            do {
                descriptor = try Self.lock(path, socket: socket.path(percentEncoded: false))
                return
            } catch Failure.held where ContinuousClock.now < deadline {
                usleep(50_000)
            }
        }
    }

    deinit { close(descriptor) }

    private static func lock(_ path: String, socket: String) throws -> Int32 {
        // Close-on-exec, or every shell and agent would inherit the descriptor and keep the lock for
        // as long as it outlives the app.
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else {
            let code = errno
            guard code != EWOULDBLOCK else { throw Failure.held(by: owner(path)) }
            // The other copy couldn't lock it either, but it still answers.
            try refuse(ifAnyoneListensOn: socket)
            throw Failure.system(call: "open", errno: code)
        }
        do {
            try refuse(ifAnyoneListensOn: socket)
        } catch {
            close(descriptor)
            throw error
        }
        ftruncate(descriptor, 0)
        let pid = Array("\(getpid())\n".utf8)
        _ = pwrite(descriptor, pid, pid.count, 0)
        return descriptor
    }

    private static func refuse(ifAnyoneListensOn socket: String) throws {
        guard let process = UnixSocketListener.listeningProcess(path: socket) else { return }
        throw Failure.held(by: process > 0 ? process : nil)
    }

    private static func owner(_ path: String) -> pid_t? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
