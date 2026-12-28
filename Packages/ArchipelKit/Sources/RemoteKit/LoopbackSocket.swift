import Darwin
import Dispatch

/// The two addresses `localhost` can mean. Nothing here ever uses another one.
enum LoopbackHost: String, Sendable, CaseIterable {
    case v4 = "127.0.0.1"
    case v6 = "::1"

    /// Calls `body` with the address and `port`, 0 for one the system picks.
    fileprivate func withAddress<T>(port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        func call<Address>(_ address: Address) -> T {
            withUnsafePointer(to: address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<Address>.size)) }
            }
        }
        switch self {
        case .v4:
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            return call(address)
        case .v6:
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            return call(address)
        }
    }
}

/// A TCP socket that never blocks and is closed once nobody uses it any more. Not earlier: a closed
/// number is given to the next socket at once, and a dispatch source still on it would watch that one.
final class LoopbackSocket: Sendable {
    let descriptor: Int32

    private init(_ descriptor: Int32) {
        self.descriptor = descriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        set(SOL_SOCKET, SO_NOSIGPIPE, 1)
    }

    deinit { close(descriptor) }

    private convenience init?(_ host: LoopbackHost) {
        let descriptor = socket(host == .v4 ? AF_INET : AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { return nil }
        self.init(descriptor)
    }

    private func set(_ level: Int32, _ option: Int32, _ value: Int32) {
        var value = value
        setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    /// The next connection, or nil with the reason in `errno`.
    func accept() -> LoopbackSocket? {
        let accepted = Darwin.accept(descriptor, nil, nil)
        guard accepted >= 0 else { return nil }
        let socket = LoopbackSocket(accepted)
        socket.set(IPPROTO_TCP, TCP_NODELAY, 1)
        return socket
    }

    /// Closes it so that the other side sees a failure, and not the end of what it asked for.
    ///
    /// Lets it read what is already on its way first. macOS ignores a reset that arrives ahead of
    /// data, and the browser would then wait for the rest of a page forever.
    func breakOff(on queue: DispatchQueue, until deadline: DispatchTime = .now() + 10) {
        var unread: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(descriptor, SOL_SOCKET, SO_NWRITE, &unread, &length) == 0, unread > 0, .now() < deadline {
            return queue.asyncAfter(deadline: .now() + .milliseconds(20)) { self.breakOff(on: queue, until: deadline) }
        }
        var linger = linger(l_onoff: 1, l_linger: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
    }

    // MARK: Listening

    struct Listening: Sendable {
        let port: Int
        let sockets: [(host: LoopbackHost, socket: LoopbackSocket)]
    }

    /// Listens on both addresses with the same port: `preferred` if nothing here uses it, or else a
    /// free one. A browser asks either address for `localhost`, so having only one of them would send
    /// it to whatever has the other.
    static func listen(preferring preferred: Int) throws(RemoteError) -> Listening {
        // Below 1024 are the system's own, whether or not they are in use.
        if preferred >= 1024, let port = UInt16(exactly: preferred), isUnused(port), let listening = listen(on: port, isKnownFree: true) { return listening }
        for _ in 0..<20 {
            if let listening = listen(on: 0, isKnownFree: false) { return listening }
        }
        throw .noFreePort
    }

    /// Asked by connecting, because binding does not tell: next to a server on all addresses it
    /// succeeds and takes the loopback ones away from it, or fails for a minute after our own last
    /// connection on that port.
    static func isUnused(_ port: UInt16) -> Bool {
        LoopbackHost.allCases.allSatisfy { host in
            guard let socket = LoopbackSocket(host) else { return host == .v6 }
            if host.withAddress(port: port, { connect(socket.descriptor, $0, $1) }) == 0 { return false }
            if errno == EINPROGRESS {
                var waiting = pollfd(fd: socket.descriptor, events: Int16(POLLOUT), revents: 0)
                // No answer is a server too busy to take another connection.
                guard poll(&waiting, 1, 200) == 1 else { return false }
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(socket.descriptor, SOL_SOCKET, SO_ERROR, &error, &length)
                errno = error
            }
            return errno == ECONNREFUSED || (host == .v6 && errno == EADDRNOTAVAIL)
        }
    }

    private static func listen(on wanted: UInt16, isKnownFree: Bool) -> Listening? {
        var port = wanted
        var sockets: [(LoopbackHost, LoopbackSocket)] = []
        for host in LoopbackHost.allCases {
            guard let socket = LoopbackSocket(host) else { continue }
            if isKnownFree { socket.set(SOL_SOCKET, SO_REUSEADDR, 1) }
            guard host.withAddress(port: port, { bind(socket.descriptor, $0, $1) }) == 0 else {
                // A Mac with IPv6 turned off.
                if host == .v6, errno == EADDRNOTAVAIL { continue }
                return nil
            }
            guard Darwin.listen(socket.descriptor, 128) == 0 else { return nil }
            if port == 0 { port = socket.port }
            sockets.append((host, socket))
        }
        return sockets.first?.0 == .v4 ? Listening(port: Int(port), sockets: sockets.map { (host: $0.0, socket: $0.1) }) : nil
    }

    private var port: UInt16 {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            _ = $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }
}

/// Calls back while a socket can be read from or written to, and only while that is wanted. Keeps
/// the socket open until its last call is through.
///
/// Not for use from several threads. Has to be cancelled before it goes away.
struct SocketWatcher: ~Copyable, Sendable {
    enum Event { case readable, writable }

    /// Dispatch objects can be used from any thread, their Swift types just do not say so.
    private nonisolated(unsafe) let source: any DispatchSourceProtocol
    private var isActive = false
    private var isCancelled = false

    init(_ socket: LoopbackSocket, _ event: Event, on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
        source = switch event {
        case .readable: DispatchSource.makeReadSource(fileDescriptor: socket.descriptor, queue: queue)
        case .writable: DispatchSource.makeWriteSource(fileDescriptor: socket.descriptor, queue: queue)
        }
        source.setEventHandler(handler: handler)
        source.setCancelHandler { withExtendedLifetime(socket) {} }
    }

    mutating func watch(_ wanted: Bool) {
        guard wanted != isActive, !isCancelled else { return }
        isActive = wanted
        if wanted { source.resume() } else { source.suspend() }
    }

    mutating func cancel() {
        guard !isCancelled else { return }
        // Dispatch traps when a suspended source goes away.
        watch(true)
        isCancelled = true
        source.cancel()
    }
}
