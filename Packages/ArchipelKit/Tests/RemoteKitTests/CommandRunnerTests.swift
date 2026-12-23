import Foundation
import RemoteFolderKit
import Testing
@testable import RemoteKit

/// `RemoteMachine` as the runner the other packages know.
@MainActor struct CommandRunnerTests {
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
        async let output = runner.run(RemoteCommand(["git", "status"], in: "/home/me", environment: ["A": "1", "B": nil], timeout: .seconds(60)))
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
        // Long enough to be sent on a busy Mac. One that never was has nothing to stop.
        let output = Task { try await runner.run(RemoteCommand(["sleep", "9"], timeout: .seconds(1))) }
        _ = try await helper.next(.exec)
        await #expect(throws: RemoteCommandError.timedOut) { try await output.value }
        #expect(try await helper.next(.signal).payload == Data([UInt8(SIGTERM)]))
    }

    @Test func aCommandThatSaysTooMuchIsStopped() async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let output = Task { try await runner.run(RemoteCommand(["yes"], timeout: nil, outputLimit: 10)) }
        let request = try await helper.next(.exec)
        helper.send(.execOK, request.channel, json: #"{"window":1000}"#)
        helper.send(.data, request.channel, Data(count: 11))
        await #expect(throws: RemoteCommandError.outputTooLarge) { try await output.value }
        _ = try await helper.next(.signal)
    }

    @Test func aMachineThatIsNotConnectedSaysSo() async throws {
        let machine = RemoteMachine(Machine(name: "m", destination: try #require(SSHDestination("h"))), onQuestion: { _ in nil }) { _, _ in throw RemoteError.timedOut }
        let runner = machine.commandRunner
        await #expect(throws: RemoteCommandError.notConnected) { try await runner.run(RemoteCommand(["true"], timeout: nil)) }
    }

    @Test(arguments: [
        ("exec: NOENT", RemoteCommandError.programNotFound("git")), ("chdir: NOENT", .folderNotFound("/x")), ("chdir: NOTDIR", .folderNotFound("/x")), ("exec: ACCES", nil),
    ])
    func tellsAMissingProgramFromAMissingFolder(_ message: String, _ expected: RemoteCommandError?) async throws {
        let (machine, helper) = try await connected()
        defer { machine.disconnect() }
        let runner = machine.commandRunner
        let output = Task { try await runner.run(RemoteCommand(["git"], in: "/x", timeout: nil)) }
        let request = try await helper.next(.exec)
        helper.send(.err, request.channel, json: #"{"code":"SpawnFailed","message":"\#(message)"}"#)
        let error = await #expect(throws: (any Error).self) { try await output.value }
        #expect(error as? RemoteCommandError == expected)
        if expected == nil { #expect(error is RemoteError) }
    }
}
