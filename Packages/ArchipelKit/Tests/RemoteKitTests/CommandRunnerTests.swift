import Foundation
import RemoteFolderKit
import Synchronization
import Testing
@testable import RemoteKit

/// `RemoteMachine` as the runner the other packages know.
@MainActor @Suite(.timeLimit(.minutes(5))) struct CommandRunnerTests {
    private func connected() async throws -> (machine: RemoteMachine, helper: FakeHelper) {
        let (link, helper) = try await FakeHelper.link()
        let system = try JSONDecoder().decode(RemoteSystem.self, from: Data(#"{"proto":1,"version":"9","os":"linux","arch":"aarch64","home":"/home/me","shell":"/bin/sh"}"#.utf8))
        let machine = RemoteMachine(Machine(name: "m", destination: try #require(SSHDestination("h"))), onQuestion: { _ in nil }) { _, _ in (link, system) }
        machine.connect()
        try await eventually("connected") { await MainActor.run { machine.phase == .connected(system) } }
        return (machine, helper)
    }

    @Test func passesTheCommandOnAndTheAnswerBack() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        async let output = runner.run(RemoteCommand(["git", "status"], in: "/home/me", environment: ["A": "1", "B": nil], timeout: .seconds(60)), onStdout: nil)
        let request = try await helper.next(.exec)
        let sent = try #require(try JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
        #expect(sent["argv"] as? [String] == ["git", "status"] && sent["cwd"] as? String == "/home/me")
        #expect((sent["env"] as? [String: Any])?["A"] as? String == "1" && (sent["env"] as? [String: Any])?["B"] is NSNull)
        helper.send(.execOK, request.channel, json: #"{"window":1000}"#)
        helper.send(.data, request.channel, Data("out".utf8))
        helper.send(.data, request.channel, Data("err".utf8), flags: 1)
        helper.send(.exit, request.channel, json: #"{"code":3,"out_end":0}"#)
        let result = try await output
        #expect(result.status == 3 && result.stdout == Data("out".utf8) && result.stderr == Data("err".utf8))
    }

    @Test func aCommandThatTakesTooLongIsStopped() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        // On a busy Mac the time can be over before the command was sent, and then there is nothing to stop.
        for limit in [1, 5, 25] where helper.sent(.exec).isEmpty {
            let output = Task { try await runner.run(RemoteCommand(["sleep", "9"], timeout: .seconds(limit)), onStdout: nil) }
            await #expect(throws: RemoteCommandError.timedOut) { try await output.value }
        }
        #expect(helper.sent(.exec).count == 1)
        #expect(try await helper.next(.signal).payload == Data([UInt8(SIGTERM)]))
    }

    @Test func aCommandThatSaysTooMuchIsStopped() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let output = Task { try await runner.run(RemoteCommand(["yes"], timeout: nil, outputLimit: 10), onStdout: nil) }
        let request = try await helper.next(.exec)
        helper.send(.execOK, request.channel, json: #"{"window":1000}"#)
        helper.send(.data, request.channel, Data(count: 11))
        await #expect(throws: RemoteCommandError.outputTooLarge) { try await output.value }
        _ = try await helper.next(.signal)
    }

    @Test func takesInputAndHandsOutputOnInPieces() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let pieces = Mutex<[Data]>([])
        let output = Task { try await runner.run(RemoteCommand(["cat"], stdin: Data("in".utf8), timeout: nil)) { piece in pieces.withLock { $0.append(piece) } } }
        let request = try await helper.next(.exec)
        helper.send(.execOK, request.channel, json: #"{"window":1000}"#)
        #expect(try await helper.next(.data).payload == Data("in".utf8))
        _ = try await helper.next(.eof)
        helper.send(.data, request.channel, Data("one".utf8))
        helper.send(.data, request.channel, Data("bad".utf8), flags: 1)
        helper.send(.data, request.channel, Data("two".utf8))
        helper.send(.exit, request.channel, json: #"{"code":0,"out_end":0}"#)
        let result = try await output.value
        #expect(result.stdout.isEmpty && result.stderr == Data("bad".utf8))
        #expect(pieces.withLock { $0 } == [Data("one".utf8), Data("two".utf8)])
    }

    /// Waiting for `exec_ok` first would cost every save and commit another round trip.
    @Test func inputDoesNotWaitForTheCommandToStart() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let small = Task { try await runner.run(RemoteCommand(["cat"], stdin: Data("in".utf8), timeout: nil), onStdout: nil) }
        var request = try await helper.next(.exec)
        #expect(try await helper.next(.data).payload == Data("in".utf8))
        _ = try await helper.next(.eof)
        helper.send(.execOK, request.channel, json: #"{"window":262144}"#)
        helper.send(.exit, request.channel, json: #"{"code":0,"out_end":0}"#)
        #expect(try await small.value.status == 0)
        #expect(helper.sent(.eof).isEmpty)

        // What goes out early is part of the window and not on top of it.
        let large = Task { try await runner.run(RemoteCommand(["cat"], stdin: Data(count: 1 << 20), timeout: nil), onStdout: nil) }
        request = try await helper.next(.exec)
        func sent() -> Int { helper.sent(.data).reduce(0) { $0 + $1.payload.count } }
        try await eventually("the early input") { helper.sent(.data).reduce(0) { $0 + $1.payload.count } >= CommandChannel.earlyInput }
        #expect(sent() == CommandChannel.earlyInput)
        helper.send(.execOK, request.channel, json: #"{"window":262144}"#)
        try await eventually("a whole window") { helper.sent(.data).reduce(0) { $0 + $1.payload.count } >= 262_144 }
        try await helper.settled()
        #expect(sent() == 262_144 && helper.sent(.eof).isEmpty)
        helper.send(.window, request.channel, .number(UInt32(1 << 20)))
        _ = try await helper.next(.eof)
        #expect(sent() == 1 << 20)
        helper.send(.exit, request.channel, json: #"{"code":0,"out_end":0}"#)
        _ = try await large.value
    }

    @Test func aDownloadCanAskForALargerWindow() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        var command = RemoteCommand(["cat"], timeout: nil, outputLimit: 1 << 30)
        for window in [RemoteCommand.usualWindow, RemoteCommand.downloadWindow] {
            command.outputWindow = window
            let count = Mutex(0)
            let output = Task { [command] in try await runner.run(command) { piece in count.withLock { $0 += piece.count } } }
            let request = try await helper.next(.exec)
            let asked = try #require(try JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
            #expect(asked["window"] as? Int == window)
            helper.send(.execOK, request.channel, json: #"{"window":262144}"#)
            for _ in 0..<(window / (16 << 10)) { helper.send(.data, request.channel, Data(count: 16 << 10)) }
            helper.send(.exit, request.channel, json: #"{"code":0,"out_end":0}"#)
            _ = try await output.value
            #expect(count.withLock { $0 } == window)
        }
    }

    /// The limit on output that only passes through can be gigabytes, and errors are kept in memory.
    @Test func errorsAreNotKeptWithoutEndWhileStreaming() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let output = Task { try await runner.run(RemoteCommand(["x"], timeout: nil, outputLimit: 1 << 30)) { _ in } }
        let request = try await helper.next(.exec)
        helper.send(.execOK, request.channel, json: #"{"window":1000}"#)
        for _ in 0..<10 {
            // Half the window, which is when it is refilled.
            for _ in 0..<8 { helper.send(.data, request.channel, Data(count: 16 << 10), flags: 1) }
            _ = try await helper.next(.window)
        }
        helper.send(.exit, request.channel, json: #"{"code":0,"out_end":0}"#)
        #expect(try await output.value.stderr.count == 1 << 20)
    }

    @Test func aStreamEndsWithItsReaderOrItsLimit() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        for limit in [1000, 2] {
            let output = Task { try await runner.run(RemoteCommand(["yes"], timeout: nil, outputLimit: limit)) { _ in throw CocoaError(.fileWriteOutOfSpace) } }
            let request = try await helper.next(.exec)
            helper.send(.execOK, request.channel, json: #"{"window":1000}"#)
            helper.send(.data, request.channel, Data("yyy".utf8))
            let error = await #expect(throws: (any Error).self) { try await output.value }
            #expect(limit == 2 ? error as? RemoteCommandError == .outputTooLarge : (error as? CocoaError)?.code == .fileWriteOutOfSpace)
            _ = try await helper.next(.signal)
        }
    }

    @Test func aMachineThatIsNotConnectedSaysSo() async throws {
        let machine = RemoteMachine(Machine(name: "m", destination: try #require(SSHDestination("h"))), onQuestion: { _ in nil }) { _, _ in throw RemoteError.timedOut }
        let runner = machine.commandRunner
        await #expect(throws: RemoteCommandError.notConnected) { try await runner.run(RemoteCommand(["true"], timeout: nil), onStdout: nil) }
    }

    @Test(arguments: [
        ("exec: NOENT", RemoteCommandError.programNotFound("git")), ("chdir: NOENT", .folderNotFound("/x")), ("chdir: NOTDIR", .folderNotFound("/x")), ("exec: ACCES", nil),
    ])
    func tellsAMissingProgramFromAMissingFolder(_ message: String, _ expected: RemoteCommandError?) async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let output = Task { try await runner.run(RemoteCommand(["git"], in: "/x", timeout: nil), onStdout: nil) }
        let request = try await helper.next(.exec)
        helper.send(.err, request.channel, json: #"{"code":"SpawnFailed","message":"\#(message)"}"#)
        let error = await #expect(throws: (any Error).self) { try await output.value }
        #expect(error as? RemoteCommandError == expected)
        if expected == nil { #expect(error is RemoteError) }
    }
}
