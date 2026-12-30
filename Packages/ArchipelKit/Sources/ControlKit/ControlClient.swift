import Darwin
import Foundation

public enum ControlClientError: Error, Equatable, Sendable {
    /// Nothing answers at the path: no socket file, nobody listening, or a path no socket can have.
    case unreachable
    /// The socket is there but connecting to it is not allowed, which is what an agent's sandbox
    /// typically does.
    case denied
    /// The app hung up without answering.
    case disconnected
    /// The app answered with something that is not a reply.
    case unreadableReply
}

/// The command's side of the control socket.
public enum ControlClient {
    /// The most a reply may hold. Even a long worktree list is far below this; it is only there so
    /// that whatever else listens at the path cannot make the command read forever.
    static let maxReplyBytes = 64 << 20

    /// Sends one request and waits for the reply as long as it takes, since a command such as
    /// creating a worktree may wait on a fetch for minutes. Quitting the command while it waits
    /// hangs up, which cancels the command in the app.
    public static func send(_ request: ControlRequest, to socketPath: String) throws -> ControlResponse {
        var address = sockaddr_un()
        let limit = MemoryLayout.size(ofValue: address.sun_path) - 1
        guard !socketPath.isEmpty, socketPath.utf8.count <= limit else { throw ControlClientError.unreachable }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketPath.utf8) }

        // Before connecting, because the app only waits a few seconds for the request after that.
        var line: Data
        do {
            line = try JSONEncoder().encode(request)
        } catch {
            // Only a value JSON cannot hold fails here, and a request is strings, numbers and flags.
            preconditionFailure("A control request could not be encoded: \(error)")
        }
        line.append(UInt8(ascii: "\n"))

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlClientError.unreachable }
        defer { close(fd) }
        // An app that hangs up while the request is still going out must not kill the command
        // with SIGPIPE before it can say what happened.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var connected: Int32
        repeat {
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        } while connected != 0 && errno == EINTR
        guard connected == 0 else {
            throw [EPERM, EACCES].contains(errno) ? ControlClientError.denied : ControlClientError.unreachable
        }

        writeAll(line, to: fd)
        return try readReply(from: fd)
    }

    /// A failed write is not the end: the app answers a request it refuses, one that is too
    /// large for instance, and then hangs up while the rest is still being sent. That answer is
    /// already waiting to be read.
    private static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    private static func readReply(from fd: Int32) throws -> ControlResponse {
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let bytes = chunk[..<count]
                if let newline = bytes.firstIndex(of: UInt8(ascii: "\n")) {
                    reply.append(contentsOf: bytes[..<newline])
                    break
                }
                reply.append(contentsOf: bytes)
                guard reply.count <= maxReplyBytes else { throw ControlClientError.unreadableReply }
            } else if count < 0, errno == EINTR {
                continue
            } else if reply.isEmpty {
                throw ControlClientError.disconnected
            } else {
                // Cut off before the line ended. It may still decode, if the app only left out the
                // newline; otherwise it is not a reply.
                break
            }
        }
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: reply) else {
            throw ControlClientError.unreadableReply
        }
        return response
    }
}
