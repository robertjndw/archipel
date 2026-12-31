import Darwin
import Foundation

public enum UnixSocketError: Error, Equatable, Sendable {
    case pathTooLong(path: String, limit: Int)
    /// Another process is listening on the socket, most likely a second copy of the app.
    case socketInUse(path: String)
    case system(call: String, errno: Int32)
}

/// A listening Unix domain socket that only the user can connect to, shared by the app's servers.
/// It takes over a socket file a crashed run left behind but never one that still answers, and on
/// `stop` removes the file only if it is still its own.
///
/// Each accepted descriptor is handed to `accept` on `queue`, still blocking; from then on it is
/// the caller's to close.
public final class UnixSocketListener: @unchecked Sendable {
    public let path: String
    // Set once in init and only cancelled after that, which dispatch allows from any thread.
    private let source: any DispatchSourceRead
    private let identity: FileIdentity?

    /// Binds and starts accepting at once.
    public init(path: String, queue: DispatchQueue, accept: @escaping @Sendable (Int32) -> Void) throws {
        self.path = path
        let fd = try Self.makeListeningSocket(path: path)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            Self.acceptPending(on: fd, accept: accept)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        identity = FileIdentity(path: path)
    }

    /// Stops accepting. Connections already handed out are not touched. Safe to call twice.
    public func stop() {
        source.cancel()
        // Someone may have cleared the path and started listening there since. Removing their
        // socket would cut them off from every agent without either side noticing.
        if let identity, FileIdentity(path: path) == identity {
            unlink(path)
        }
    }

    /// The longest path `sockaddr_un` holds.
    public static var maxPathLength: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    private static func makeListeningSocket(path: String) throws -> Int32 {
        var address = sockaddr_un()
        let limit = maxPathLength
        guard path.utf8.count <= limit else { throw UnixSocketError.pathTooLong(path: path, limit: limit) }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // A previous run that crashed leaves the socket file behind and bind would fail. One that is
        // still running answers, though, and taking the path from it would silence its agents.
        guard listeningProcess(path: path) == nil else { throw UnixSocketError.socketInUse(path: path) }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocketError.system(call: "socket", errno: errno) }
        // A shell or agent that outlives the app would otherwise keep answering for it.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        do {
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: path.utf8)
            }
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw UnixSocketError.system(call: "bind", errno: errno) }
            guard chmod(path, 0o600) == 0 else { throw UnixSocketError.system(call: "chmod", errno: errno) }
            guard listen(fd, SOMAXCONN) == 0 else { throw UnixSocketError.system(call: "listen", errno: errno) }
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
                throw UnixSocketError.system(call: "fcntl", errno: errno)
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    /// The process listening on `path`, 0 when one is but it can't be told which, and nil when nobody is.
    static func listeningProcess(path: String) -> pid_t? {
        guard path.utf8.count <= maxPathLength else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // A leftover file refuses at once, and so does anything that is not a socket. A listener
        // accepts from its backlog even while its process is busy, so this never waits on it.
        let isAnswering = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
        guard isAnswering else { return nil }
        var process: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0, process > 0 else { return 0 }
        // The process that began listening is gone, so this is only a child that inherited the socket.
        if kill(process, 0) != 0, errno == ESRCH { return nil }
        return process
    }

    private static func acceptPending(on listener: Int32, accept handOver: (Int32) -> Void) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else {
                switch errno {
                case EINTR, ECONNABORTED:
                    continue
                case EAGAIN:
                    return
                default:
                    // Out of descriptors, typically. The pending client keeps the listener readable,
                    // so returning right away would have the source fire again at once and spin.
                    // Sleeping holds up the queue, which is fine: nothing can be accepted anyway.
                    usleep(100_000)
                    return
                }
            }
            handOver(fd)
        }
    }
}

/// Which file a path names right now, so a path that was cleared and reused is not taken for the original.
private struct FileIdentity: Equatable {
    var device: dev_t
    var inode: ino_t

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }
}
