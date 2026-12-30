import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// Waits for something that other threads bring about. The limit is only for a failing test.
func eventually(_ what: Comment, within limit: Duration = .seconds(30), _ isTrue: @Sendable () async throws -> Bool) async throws {
    let end = ContinuousClock.now + limit
    while try await !isTrue() {
        guard ContinuousClock.now < end else {
            Issue.record("never happened: \(what)")
            throw RemoteError.timedOut
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}

/// The far side of a link, in memory. Greets and answers pings by itself, and leaves the rest to
/// the test: `next` takes what the client sent, `send` answers.
final class FakeHelper: Wire {
    private struct State {
        var onBytes: (@Sendable (Data) -> Void)?
        var onEnd: (@Sendable (WireEnd) -> Void)?
        var decoder = FrameDecoder()
        var frames: [Frame] = []
        var isStopped = false
        var answersPings = true
        var probes = 0
        var onFrame: (@Sendable (Frame) -> Void)?
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "fake-helper")
    private let greeting: Data

    init(greeting: Data = MarkerScanner.preamble) {
        self.greeting = greeting
    }

    static func link(idle: Duration = .seconds(20)) async throws -> (link: Link, helper: FakeHelper) {
        let helper = FakeHelper()
        let link = Link(helper, hasSetup: false, idle: idle)
        try link.start()
        _ = try await link.greet()
        return (link, helper)
    }

    var isStopped: Bool { state.withLock { $0.isStopped } }
    /// How often the client asked whether this still answers. The pings that only keep a connection
    /// open carry nothing.
    var probes: Int { state.withLock { $0.probes } }
    /// Called while the client sends, before it goes on.
    func watch(_ onFrame: @escaping @Sendable (Frame) -> Void) { state.withLock { $0.onFrame = onFrame } }
    func goSilent() { state.withLock { $0.answersPings = false } }

    func start(onBytes: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (WireEnd) -> Void) {
        state.withLock { ($0.onBytes, $0.onEnd) = (onBytes, onEnd) }
        sendRaw(greeting)
    }

    func send(_ data: Data, done: @escaping @Sendable () -> Void) {
        state.withLock { state in
            state.decoder.feed(data)
            while let frame = try? state.decoder.next() {
                state.onFrame?(frame)
                switch frame.type {
                case .hello: sendRaw(try! Frame(type: .helloOK, channel: 0, payload: Data(#"{"proto":1,"version":"9","os":"linux","arch":"aarch64","home":"/home/me","shell":"/bin/sh","max_payload":262144,"ports":true}"#.utf8)).encoded())
                case .ping:
                    if !frame.payload.isEmpty { state.probes += 1 }
                    if state.answersPings { sendRaw(try! Frame(type: .pong, channel: 0, payload: frame.payload).encoded()) }
                default: state.frames.append(frame)
                }
            }
        }
        done()
    }

    func stop() {
        guard !state.withLock({ state in defer { state.isStopped = true }; return state.isStopped }) else { return }
        end(WireEnd(status: 0))
    }

    /// The connection breaks.
    func end(_ end: WireEnd = WireEnd(status: 255, stderr: "Connection reset")) {
        queue.async { self.state.withLock { $0.onEnd }?(end) }
    }

    func sendRaw(_ bytes: Data) {
        queue.async { self.state.withLock { $0.onBytes }?(bytes) }
    }

    func send(_ type: FrameType, _ channel: UInt32, _ payload: Data = Data(), flags: UInt8 = 0) {
        sendRaw(try! Frame(type: type, flags: flags, channel: channel, payload: payload).encoded())
    }

    func send(_ type: FrameType, _ channel: UInt32, json: String) {
        send(type, channel, Data(json.utf8))
    }

    /// Frames of one type that the client sent and the test has not taken yet.
    func sent(_ type: FrameType) -> [Frame] {
        state.withLock { $0.frames.filter { $0.type == type } }
    }

    func next(_ type: FrameType) async throws -> Frame {
        try await eventually("the client sends \(type)") { !self.sent(type).isEmpty }
        return state.withLock { state in
            state.frames.remove(at: state.frames.firstIndex { $0.type == type }!)
        }
    }

    /// Returns once the client has handled everything sent before.
    func settled() async throws {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}

extension Data {
    static func number(_ value: UInt64, _ rest: String = "") -> Data {
        var data = Data()
        data.append(littleEndian: value)
        return data + Data(rest.utf8)
    }

    /// A whole report from Claude, as a frame carries it.
    static func report(_ number: UInt64, _ payload: String) -> Data {
        .number(number, "\u{6}claude" + payload)
    }

    static func number(_ value: UInt32) -> Data {
        var data = Data()
        data.append(littleEndian: value)
        return data
    }

    var text: String { String(decoding: self, as: UTF8.self) }
}

extension RemoteReport {
    init?(source: String, payload: String) { self.init(Data([UInt8(source.utf8.count)]) + Data((source + payload).utf8)) }
}

/// A folder with a short path, since a unix socket's has to stay below 104 bytes.
final class ShortFolder: Sendable {
    let url: URL
    var path: String { url.path(percentEncoded: false) }

    init() throws {
        let name = "ark-" + String(UInt32.random(in: .min ... .max), radix: 36)
        url = URL(filePath: "/private/tmp/\(name)", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ text: String, to name: String, executable: Bool = false) throws -> URL {
        let file = url.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        return file
    }
}

/// Kills session processes that are still there, since nothing else would end them after a failed
/// test. `folder` is unique to the test, so no other sessions are hit.
func killLeftovers(in folder: String) async throws {
    let found = try await runProcess(URL(filePath: "/usr/bin/pgrep"), ["-f", "archipel-remote session --dir \(folder)"]).text
    found.split(separator: "\n").compactMap { pid_t($0) }.forEach { kill($0, SIGKILL) }
}

enum Shells {
    static let fish = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"].first(where: FileManager.default.isExecutableFile)
    static let all = ["/bin/sh", "/bin/bash", "/bin/zsh"] + (fish.map { [$0] } ?? [])
}

private final class BundleToken {}

enum Products {
    static let askpass = program("archipel-askpass")
    static let relay = program("archipel-relay")

    private static func program(_ name: String) -> URL? {
        [Bundle(for: BundleToken.self), Bundle.main]
            .map { $0.bundleURL.deletingLastPathComponent().appending(path: name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static let repository = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardizedFileURL
    static let release = repository.appending(path: "RemoteHelper/zig-out/release")
}
