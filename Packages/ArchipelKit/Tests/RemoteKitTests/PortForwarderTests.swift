import CryptoKit
import Darwin
import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// A plain connection to a port of this Mac, for what a browser does not let a test decide.
final class Visitor: Sendable {
    enum End: Error { case refused, reset, silent }

    private let descriptor: Int32

    init(_ port: Int, _ host: LoopbackHost = .v4, limit: Int = 20) async throws {
        descriptor = try await blocking {
            let descriptor = socket(host == .v4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            var limit = timeval(tv_sec: limit, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            guard connectTo(host.rawValue, port, descriptor) else {
                close(descriptor)
                throw End.refused
            }
            return descriptor
        }
    }

    deinit { close(descriptor) }

    func send(_ data: Data) async throws {
        let descriptor = descriptor
        try await blocking {
            var rest = data[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                guard count > 0 else { throw End.reset }
                rest = rest.dropFirst(count)
            }
        }
    }

    func send(_ text: String) async throws { try await send(Data(text.utf8)) }

    /// Says that nothing more comes, and still listens.
    func finish() { shutdown(descriptor, SHUT_WR) }

    /// The next bytes, empty at the end.
    func read(_ limit: Int = 65536) async throws -> Data {
        let descriptor = descriptor
        return try await blocking {
            var bytes = Data(count: limit)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            guard count >= 0 else { throw errno == EAGAIN ? End.silent : .reset }
            return bytes.prefix(count)
        }
    }

    /// Blocks, for a loop on a thread of its own.
    func readNow() throws -> Data? {
        var bytes = Data(count: 1 << 18)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count >= 0 else { throw errno == EAGAIN ? End.silent : .reset }
        return bytes.prefix(count)
    }

    func stop() { shutdown(descriptor, SHUT_RDWR) }

    func rest() async throws -> Data {
        var all = Data()
        while true {
            let next = try await read()
            if next.isEmpty { return all }
            all += next
        }
    }
}

/// `host` can be any IPv4 or IPv6 address.
private func connectTo(_ host: String, _ port: Int, _ descriptor: Int32) -> Bool {
    withEndpoint(host, port) { connect(descriptor, $0, $1) } == 0
}

private func withEndpoint(_ host: String, _ port: Int, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    var hints = addrinfo()
    hints.ai_flags = AI_NUMERICHOST
    hints.ai_socktype = SOCK_STREAM
    var found: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &found) == 0, let first = found else { return -1 }
    defer { freeaddrinfo(found) }
    return body(first.pointee.ai_addr, first.pointee.ai_addrlen)
}

/// Something else on this Mac that has a port.
final class Occupant: Sendable {
    let port: Int
    private let descriptor: Int32

    init?(_ host: String, port: Int = 0) {
        let descriptor = socket(host.contains(":") ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        guard withEndpoint(host, port, { bind(descriptor, $0, $1) }) == 0, listen(descriptor, 5) == 0 else {
            close(descriptor)
            return nil
        }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            _ = $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        self.descriptor = descriptor
        self.port = Int(UInt16(bigEndian: address.sin_port))
    }

    deinit { close(descriptor) }

    private static let next = Atomic(Int.random(in: 20_000..<48_000))

    /// A port nobody has, and that no other test gets: the system hands out higher ones to whoever asks
    /// for any, so one of those could be gone again by the time it is used.
    static func freePort() -> Int {
        while true {
            let port = 20_000 + next.wrappingAdd(1, ordering: .relaxed).newValue % 28_000
            if Occupant("127.0.0.1", port: port) != nil, Occupant("::1", port: port) != nil { return port }
        }
    }
}

private extension RemoteSystem {
    static let new = try! JSONDecoder().decode(RemoteSystem.self, from: Data(#"{"proto":1,"ports":true}"#.utf8))
    static let old = try! JSONDecoder().decode(RemoteSystem.self, from: Data(#"{"proto":1}"#.utf8))
}

/// A forwarder on a link to a helper that the test plays.
private struct Played {
    let forwarder: PortForwarder
    let link: Link
    let helper: FakeHelper
    let owner = UUID()

    init(patience: Duration = .seconds(10), uploads: Int = 256 * 1024) async throws {
        forwarder = PortForwarder(patience: patience)
        (link, helper) = try await FakeHelper.link()
        helper.send(.window, 0, .number(UInt32(uploads)))
        forwarder.connected(link, .new)
        #expect(try await helper.next(.window) == Frame(type: .window, channel: 0, payload: .number(UInt32(512 * 1024))))
    }

    /// Opens a connection to a port of its own and answers for the machine.
    func connect(window: UInt32 = 256 * 1024, to port: Int = Occupant.freePort()) async throws -> (Visitor, UInt32) {
        let visitor = try await Visitor(try await forwarder.open(port, for: owner))
        let channel = try await helper.next(.dial).channel
        helper.send(.dialOK, channel, json: #"{"window":\#(window)}"#)
        return (visitor, channel)
    }

    private var uploaded: Int { helper.sent(.data).reduce(0) { $0 + $1.payload.count } }

    /// Waits until the helper has got `count` bytes that the test has not taken.
    func uploaded(_ count: Int) async throws {
        try await eventually("\(count) bytes arrive") { uploaded >= count }
        #expect(uploaded == count)
    }

    /// There is nothing to wait for when something is not sent.
    func staysAt(_ count: Int) async throws {
        try await Task.sleep(for: .milliseconds(100))
        #expect(uploaded == count)
    }
}

@Suite(.timeLimit(.minutes(2))) struct PortForwarderTests {
    // MARK: Ports

    @Test func keepsTheNumberAndListensOnBothLoopbackAddressesOnly() async throws {
        let played = try await Played()
        let port = Occupant.freePort()
        await #expect(throws: Visitor.End.refused) { try await Visitor(port) }
        #expect(try await played.forwarder.open(port, for: played.owner) == port)
        for host in LoopbackHost.allCases {
            let visitor = try await Visitor(port, host)
            let request = try await played.helper.next(.dial)
            let asked = try #require(try JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
            #expect(asked["port"] as? Int == port && asked["host"] as? String == host.rawValue)
            withExtendedLifetime(visitor) {}
        }
        // From the network it is as if nothing were there.
        for address in Self.networkAddresses() {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(descriptor) }
            #expect(!connectTo(address, port, descriptor), "\(address)")
        }
    }

    private static func networkAddresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { entry in
            guard let entry, let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { return nil }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
            let text = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return text.hasPrefix("127.") ? nil : text
        }
    }

    /// On all addresses it would even be possible to bind the port next to it.
    @Test(arguments: ["127.0.0.1", "::1", "0.0.0.0", "::"]) func aPortInUseIsNeverTakenOver(_ host: String) async throws {
        let played = try await Played()
        let occupant = try #require(Occupant(host))
        let port = try await played.forwarder.open(occupant.port, for: played.owner)
        #expect(port != occupant.port && port >= 1024)
        let visitor = try await Visitor(port)
        #expect(try await played.helper.next(.dial).payload.text.contains("\"port\":\(occupant.port)"))
        withExtendedLifetime((visitor, occupant)) {}
    }

    @Test func privilegedPortsGetAnotherNumber() async throws {
        let played = try await Played()
        #expect(try await played.forwarder.open(80, for: played.owner) >= 1024)
        for port in [0, -1, 65536] {
            await #expect(throws: RemoteError.noFreePort) { try await played.forwarder.open(port, for: played.owner) }
        }
    }

    @Test func manyWhoAskGetTheSamePort() async throws {
        let played = try await Played()
        let wanted = Occupant.freePort()
        let ports = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<20 { group.addTask { try await played.forwarder.open(wanted, for: UUID()) } }
            return try await group.reduce(into: Set()) { $0.insert($1) }
        }
        #expect(ports == [wanted])
    }

    /// Whoever looks for servers of this Mac has to leave these out.
    @Test func knowsWhichPortsHereAreNoServersOfThisMac() async throws {
        let played = try await Played()
        let occupant = try #require(Occupant("127.0.0.1"))
        let free = Occupant.freePort()
        let moved = try await played.forwarder.open(occupant.port, for: played.owner)
        _ = try await played.forwarder.open(free, for: played.owner)
        #expect(played.forwarder.localPorts == [moved, free])
        played.forwarder.retain(only: [])
        #expect(played.forwarder.localPorts.isEmpty)
    }

    @Test func closesWithItsLastOwner() async throws {
        let played = try await Played()
        let port = Occupant.freePort()
        let other = UUID()
        let (visitor, channel) = try await played.connect(to: port)
        _ = try await played.forwarder.open(port, for: other)
        played.forwarder.retain(only: [other])
        played.helper.send(.data, channel, Data("still".utf8))
        #expect(try await visitor.read().text == "still")
        played.forwarder.retain(only: [UUID()])
        await #expect(throws: Visitor.End.reset) { try await visitor.read() }
        #expect(try await played.helper.next(.close).channel == channel)
        try await eventually("the port is free") { LoopbackSocket.isUnused(UInt16(port)) }
        // Although our own last connection there was a moment ago.
        #expect(try await played.forwarder.open(port, for: other) == port)
    }

    @Test func anOlderHelperIsNotAsked() async throws {
        let forwarder = PortForwarder()
        let (link, helper) = try await FakeHelper.link()
        forwarder.connected(link, .old)
        await #expect(throws: RemoteError.helperOutdated) { try await forwarder.open(Occupant.freePort(), for: UUID()) }
        #expect(helper.sent(.window).isEmpty)
    }

    // MARK: Bytes

    @Test func bothDirectionsEndByThemselves() async throws {
        let played = try await Played()
        let (visitor, channel) = try await played.connect()
        try await visitor.send("abc")
        #expect(try await played.helper.next(.data).payload.text == "abc")
        visitor.finish()
        #expect(try await played.helper.next(.eof).channel == channel)
        played.helper.send(.data, channel, Data("answer".utf8))
        played.helper.send(.eof, channel)
        #expect(try await visitor.rest().text == "answer")
        #expect(played.helper.sent(.close).isEmpty)
    }

    /// The browser's request is on its way before anyone knows whether there is a server.
    @Test func whatTheBrowserSaysFirstDoesNotWait() async throws {
        let played = try await Played()
        let visitor = try await Visitor(try await played.forwarder.open(Occupant.freePort(), for: played.owner))
        try await visitor.send("GET /")
        visitor.finish()
        let channel = try await played.helper.next(.dial).channel
        #expect(try await played.helper.next(.data) == Frame(type: .data, flags: Frame.dialed, channel: channel, payload: Data("GET /".utf8)))
        #expect(try await played.helper.next(.eof).channel == channel)
        played.helper.send(.dialOK, channel, json: #"{"window":262144}"#)
        played.helper.send(.data, channel, Data("answer".utf8))
        played.helper.send(.eof, channel)
        #expect(try await visitor.rest().text == "answer")
    }

    /// A connection has a window of its own, whatever is left of the shared one. `dialOK` adds nothing to it.
    @Test(arguments: [false, true]) func sendsOnlyWhatItsWindowAllows(_ isEarly: Bool) async throws {
        let played = try await Played(uploads: 1 << 20)
        let visitor = try await Visitor(try await played.forwarder.open(Occupant.freePort(), for: played.owner))
        let channel = try await played.helper.next(.dial).channel
        if !isEarly { played.helper.send(.dialOK, channel, json: #"{"window":262144}"#) }
        let sending = Task { try await visitor.send(Data(count: 2 << 20)) }
        try await played.uploaded(256 * 1024)
        if isEarly { played.helper.send(.dialOK, channel, json: #"{"window":262144}"#) }
        try await played.staysAt(256 * 1024)
        played.helper.send(.window, channel, .number(UInt32(1000)))
        try await played.uploaded(257 * 1024 - 24)
        visitor.stop()
        _ = await sending.result
    }

    /// Without a shared limit this would be 32 MB in front of what is typed into a terminal.
    @Test func manyUploadsShareOneWindow() async throws {
        let played = try await Played()
        let port = try await played.forwarder.open(Occupant.freePort(), for: played.owner)
        var visitors: [Visitor] = []
        for _ in 0..<PortForwarder.limit { visitors.append(try await Visitor(port)) }
        for visitor in visitors { try await visitor.send(Data(count: 20_000)) }
        try await played.uploaded(256 * 1024)
        try await played.staysAt(256 * 1024)
        // Each one gets its turn, and those who had one go to the end of the line.
        for round in 1..<10 {
            played.helper.send(.window, 0, .number(UInt32(256 * 1024)))
            try await played.uploaded(min((round + 1) * 256 * 1024, PortForwarder.limit * 20_000))
        }
        let amounts = Dictionary(grouping: played.helper.sent(.data), by: \.channel).mapValues { $0.reduce(0) { $0 + $1.payload.count } }
        #expect(amounts.count == PortForwarder.limit && amounts.values.allSatisfy { $0 == 20_000 })
        #expect(!played.link.isClosed)
    }

    @Test func aSmallRequestWaitsForOneTurnOnly() async throws {
        let played = try await Played(uploads: 64 * 1024)
        let (large, _) = try await played.connect()
        let sending = Task { try await large.send(Data(count: 2 << 20)) }
        try await played.uploaded(64 * 1024)
        let (small, channel) = try await played.connect()
        try await small.send("GET /")
        try await played.staysAt(64 * 1024)
        played.helper.send(.window, 0, .number(UInt32(32 * 1024)))
        try await eventually("its turn") { played.helper.sent(.data).contains { $0.channel == channel } }
        large.stop()
        _ = await sending.result
    }

    /// What was meant for one that is gone goes to the next.
    @Test func thoseWhoLeaveTheLineTakeNothing() async throws {
        let played = try await Played(uploads: 1000)
        let (first, _) = try await played.connect()
        try await first.send(Data(count: 1000))
        try await played.uploaded(1000)
        let port = Occupant.freePort()
        let other = UUID()
        let leaving = try await Visitor(try await played.forwarder.open(port, for: other))
        try await leaving.send("a")
        _ = try await played.helper.next(.dial)
        try await played.staysAt(1000)
        try await first.send("b")
        played.forwarder.retain(only: [played.owner])
        _ = try await played.helper.next(.close)
        played.helper.send(.window, 0, .number(UInt32(1)))
        try await played.uploaded(1001)
        #expect(played.helper.sent(.data).last?.payload.text == "b")
        withExtendedLifetime(leaving) {}
    }

    @Test func theServerCanEndFirst() async throws {
        let played = try await Played()
        let (visitor, channel) = try await played.connect()
        played.helper.send(.eof, channel)
        #expect(try await visitor.read().isEmpty)
        try await visitor.send("more")
        #expect(try await played.helper.next(.data).payload.text == "more")
    }

    @Test func aRefusedOneBreaksAtOnce() async throws {
        let played = try await Played()
        let visitor = try await Visitor(try await played.forwarder.open(Occupant.freePort(), for: played.owner))
        played.helper.send(.err, try await played.helper.next(.dial).channel, json: #"{"code":"ConnectionRefused"}"#)
        await #expect(throws: Visitor.End.reset) { try await visitor.read() }
    }

    /// One page stops reading. The machine still gets back the room that all share, and others go on.
    @Test func aStalledPageHoldsUpNobody() async throws {
        let played = try await Played()
        let (stalled, channel) = try await played.connect()
        let chunk = Data(repeating: 7, count: 16 * 1024)
        for _ in 0..<16 { played.helper.send(.data, channel, chunk) }
        try await eventually("the shared window is returned") { played.helper.sent(.window).contains { $0.channel == 0 } }

        let (other, second) = try await played.connect()
        played.helper.send(.data, second, Data("hi".utf8))
        #expect(try await other.read().text == "hi")
        withExtendedLifetime(stalled) {}
    }

    @Test func moreThanTheLimitWait() async throws {
        let played = try await Played()
        let port = try await played.forwarder.open(Occupant.freePort(), for: played.owner)
        var visitors: [Visitor] = []
        for _ in 0..<PortForwarder.limit + 1 { visitors.append(try await Visitor(port)) }
        try await eventually("the first ones are passed on") { played.helper.sent(.dial).count >= PortForwarder.limit }
        try await played.helper.settled()
        #expect(played.helper.sent(.dial).count == PortForwarder.limit)
        played.helper.send(.err, played.helper.sent(.dial)[0].channel, json: "{}")
        try await eventually("the last one's turn") { played.helper.sent(.dial).count == PortForwarder.limit + 1 }
        withExtendedLifetime(visitors) {}
    }

    // MARK: A hostile machine

    @Test(arguments: [0, 256 * 1024]) func dataItMayNotSendEndsTheLink(_ allowed: Int) async throws {
        let played = try await Played()
        let port = try await played.forwarder.open(Occupant.freePort(), for: played.owner)
        let visitor = try await Visitor(port)
        let channel = try await played.helper.next(.dial).channel
        if allowed > 0 {
            played.helper.send(.dialOK, channel, json: #"{"window":1}"#)
            // Without a reader, so that the window is not given back. It takes more than this Mac buffers.
            for _ in 0..<200 { played.helper.send(.data, channel, Data(count: 64 * 1024)) }
        } else {
            played.helper.send(.data, channel, Data("early".utf8))
        }
        guard case .brokenProtocol = try await played.link.ended() else { throw RemoteError.timedOut }
        _ = try? await visitor.rest()
    }

    /// Gone for us, but not confirmed. It can go on sending into the void only as far as it was
    /// allowed to, and gets no more.
    @Test func aDroppedConnectionTakesOnlyItsWindow() async throws {
        let played = try await Played()
        let (visitor, channel) = try await played.connect()
        withExtendedLifetime(visitor) {}
        played.forwarder.retain(only: [])
        #expect(try await played.helper.next(.close).channel == channel)
        for _ in 0..<4 { played.helper.send(.data, channel, Data(count: 64 * 1024)) }
        try await played.helper.settled()
        // The room that all share comes back, or closing pages would use it up. Its own does not.
        #expect(!played.link.isClosed && Set(played.helper.sent(.window).map(\.channel)) == [0])
        played.helper.send(.data, channel, Data(count: 1))
        guard case .brokenProtocol = try await played.link.ended() else { throw RemoteError.timedOut }
    }

    @Test func nothingItSendsOpensAnything() async throws {
        let played = try await Played()
        let port = Occupant.freePort()
        for channel: UInt32 in [0, 1, 77, .max] {
            for type: FrameType in [.dial, .dialOK, .ports, .portsOK, .data, .window, .eof, .close] {
                played.helper.send(type, channel, json: #"{"port":\#(port),"host":"127.0.0.1","window":1000}"#)
            }
        }
        try await played.helper.settled()
        #expect(!played.link.isClosed && LoopbackSocket.isUnused(UInt16(port)))
        #expect(played.helper.sent(.dialOK).isEmpty && played.helper.sent(.data).isEmpty)
    }

    // MARK: Losing the machine

    @Test func openOnesEndAndNewOnesWaitForItsReturn() async throws {
        let played = try await Played(patience: .seconds(3600))
        let port = Occupant.freePort()
        let (visitor, _) = try await played.connect(to: port)
        played.helper.end()
        // Between this and the news about it, the forwarder still has the old link.
        await #expect(throws: Visitor.End.reset) { try await visitor.read() }
        let early = try await Visitor(port)
        played.forwarder.disconnected(isComingBack: true)
        let late = try await Visitor(port)
        try await early.send("a")
        try await late.send("b")

        let (link, helper) = try await FakeHelper.link()
        helper.send(.window, 0, .number(UInt32(1000)))
        played.forwarder.connected(link, .new)
        var said: Set<String> = []
        for _ in 0..<2 {
            let channel = try await helper.next(.dial).channel
            helper.send(.dialOK, channel, json: #"{"window":10}"#)
            said.insert(try await helper.next(.data).payload.text)
        }
        #expect(said == ["a", "b"])
    }

    /// macOS drops a reset that overtakes data, and a page would load forever.
    @Test func aBreakIsSeenBehindUnreadData() async throws {
        let played = try await Played()
        let (visitor, channel) = try await played.connect()
        // More than this Mac buffers for someone who does not read.
        var sent = 0
        while sent < 4 << 20 {
            played.helper.send(.data, channel, Data(count: 16 * 1024))
            sent += 16 * 1024
            try await played.helper.settled()
            // Stops being granted once the buffers are full.
            let granted = 256 * 1024 + played.helper.sent(.window).filter { $0.channel == channel }.reduce(0) { $0 + Int($1.payload.littleEndian(UInt32.self)!) }
            if sent + 16 * 1024 > granted { break }
        }
        played.helper.end()
        await #expect(throws: Visitor.End.reset) { try await visitor.rest() }
    }

    @Test func waitingEnds() async throws {
        let played = try await Played(patience: .milliseconds(50))
        let port = try await played.forwarder.open(Occupant.freePort(), for: played.owner)
        played.forwarder.disconnected(isComingBack: true)
        // Can be over before connecting has even returned.
        let end = await #expect(throws: Visitor.End.self) { try await Visitor(port).read() }
        #expect(end != .silent && played.forwarder.localPorts.contains(port))
    }

    @Test func nobodyWaitsForAMachineThatStaysAway() async throws {
        let played = try await Played(patience: .seconds(3600))
        let port = try await played.forwarder.open(Occupant.freePort(), for: played.owner)
        played.forwarder.disconnected(isComingBack: true)
        let early = try await Visitor(port)
        played.forwarder.disconnected(isComingBack: false)
        await #expect(throws: Visitor.End.reset) { try await early.read() }
        // Can be over before connecting has even returned.
        let end = await #expect(throws: Visitor.End.self) { try await Visitor(port).read() }
        #expect(end != .silent && played.forwarder.localPorts.contains(port))
    }

    @MainActor @Test func hangingUpClosesThePorts() async throws {
        let (link, helper) = try await FakeHelper.link()
        let machine = RemoteMachine(Machine(name: "m", destination: SSHDestination("m")!), onQuestion: { _ in nil }) { _, _ in (link, .new) }
        // A page restored at launch asks before anything is connected.
        let port = try await machine.ports.open(Occupant.freePort(), for: UUID())
        machine.connect()
        try await eventually("connected") { await machine.phase.isConnected }
        let visitor = try await Visitor(port)
        _ = try await helper.next(.dial)
        machine.disconnect()
        await #expect(throws: Visitor.End.reset) { try await visitor.read() }
        try await eventually("nobody listens") { LoopbackSocket.isUnused(UInt16(port)) }
    }

    // MARK: Finding servers

    @MainActor @Test func onlyPortsThatWereAskedForAreFound() async throws {
        let (link, helper) = try await FakeHelper.link()
        let machine = RemoteMachine(Machine(name: "m", destination: SSHDestination("m")!), onQuestion: { _ in nil }) { _, _ in (link, .new) }
        await #expect(throws: RemoteError.notConnected) { try await machine.listeningPorts([1], owners: true) }
        machine.connect()
        try await eventually("connected") { await machine.phase.isConnected }
        let asking = Task { try await machine.listeningPorts([5173, 3000, 70000, 0], owners: true, limit: .seconds(60)) }
        let question = try await helper.next(.ports)
        #expect(question.payload.text.contains("[3000,5173]"))
        helper.send(.portsOK, question.channel, json: #"{"ports":[{"port":5173,"owners":["a-1","../x",""]},{"port":22},{"port":"x"},{}]}"#)
        #expect(try await asking.value == [5173: ["a-1"]])
        #expect(try await machine.listeningPorts([], owners: true).isEmpty)
        machine.disconnect()
    }
}
