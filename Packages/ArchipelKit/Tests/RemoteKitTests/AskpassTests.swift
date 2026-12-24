import Darwin
import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

private let hostKeyPrompt = """
The authenticity of host '[127.0.0.1]:2222 ([127.0.0.1]:2222)' can't be established.
ED25519 key fingerprint is: SHA256:abc/def+123
This key is not known by any other names.
Are you sure you want to continue connecting (yes/no/[fingerprint])? 
"""

@Suite(.enabled(if: Products.askpass != nil, "archipel-askpass was not built next to the tests"), .timeLimit(.minutes(1)))
struct AskpassTests {
    private func run(_ askpass: Askpass, _ prompt: String, kind: String? = nil, change: [String: String] = [:]) async throws -> ProcessOutput {
        let program = try #require(Products.askpass)
        var environment = askpass.environment(program: program).merging(change) { _, new in new }
        #expect(environment["SSH_ASKPASS"] == program.path)
        environment["SSH_ASKPASS_PROMPT"] = kind
        return try await runProcess(program, [prompt], environment: environment)
    }

    @Test func carriesASecretBothWays() async throws {
        let asked = Mutex<[SSHQuestion]>([])
        let askpass = try Askpass(handler: { question in
            asked.withLock { $0.append(question) }
            return .secret("pä ss'w\\ord ")
        }, onFailure: { _ in Issue.record("failed") })
        let result = try await run(askpass, "me@host's password: ")
        #expect(result.status == 0 && result.stdout.text == "pä ss'w\\ord \n")
        #expect(asked.withLock { $0 } == [.secret(prompt: "me@host's password:")])
        #expect(askpass.failure == nil && !askpass.isWaiting)
    }

    @Test func confirmsAHostKey() async throws {
        let asked = Mutex<[SSHQuestion]>([])
        let askpass = try Askpass(handler: { question in
            asked.withLock { $0.append(question) }
            return .accept
        }, onFailure: { _ in })
        #expect(try await run(askpass, hostKeyPrompt).stdout.text == "yes\n")
        #expect(asked.withLock { $0 } == [.hostKey(.init(host: "[127.0.0.1]:2222 ([127.0.0.1]:2222)", algorithm: "ED25519", fingerprint: "SHA256:abc/def+123"))])
    }

    /// A dismissed question, no one to ask, the wrong kind of answer, and an answer that would run
    /// into the next one.
    @Test func everythingElseIsANo() async throws {
        let cases: [(String, SSHQuestionHandler?, RemoteError)] = [
            (hostKeyPrompt, { _ in nil }, .hostKeyNotAccepted),
            (hostKeyPrompt, { _ in .secret("yes") }, .hostKeyNotAccepted),
            ("Password: ", { _ in nil }, .questionUnanswered),
            ("Password: ", { _ in .accept }, .questionUnanswered),
            ("Password: ", { _ in .secret("a\nb") }, .questionUnanswered),
            ("Password: ", nil, .needsAnswer),
            (hostKeyPrompt, nil, .needsAnswer),
        ]
        for (prompt, handler, expected) in cases {
            let failures = Mutex<[RemoteError]>([])
            let askpass = try Askpass(handler: handler, onFailure: { error in
                // Slow, to notice if ssh hears the no before this is through.
                usleep(50000)
                failures.withLock { $0.append(error) }
            })
            let result = try await run(askpass, prompt)
            #expect(result.status == 1 && result.stdout.isEmpty)
            #expect(askpass.failure == expected && failures.withLock { $0 } == [expected])
        }
    }

    @Test func aQuestionNobodyAnswersRunsOutEvenIfTheHandlerNeverReturns() async throws {
        let askpass = try Askpass(handler: { _ in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    continuation.resume()
                }
            }
            return .secret("late")
        }, limit: .milliseconds(50), onFailure: { _ in })
        let start = ContinuousClock.now
        #expect(try await run(askpass, "Password: ").status == 1)
        #expect(ContinuousClock.now - start < .seconds(2.5))
        #expect(askpass.failure == .questionUnanswered)
    }

    @Test func onlyTheRightTokenIsHeard() async throws {
        let askpass = try Askpass(handler: { _ in
            Issue.record("asked")
            return .secret("x")
        }, onFailure: { _ in Issue.record("failed") })
        #expect(try await run(askpass, "Password: ", change: [Askpass.tokenVariable: "guess"]).status == 1)
        #expect(askpass.failure == nil)
    }

    @Test func otherQuestionsAreNeitherShownNorFatal() async throws {
        let askpass = try Askpass(handler: { _ in
            Issue.record("asked")
            return .accept
        }, onFailure: { _ in Issue.record("failed") })
        #expect(try await run(askpass, "Accept updated hostkeys? (yes/no): ").status == 1)
        #expect(try await run(askpass, "Allow use of key?", kind: "confirm").status == 1)
    }

    /// ssh shows it by starting the program, and kills that once the key was touched.
    @Test func aNoticeStaysUntilSSHIsDone() async throws {
        let program = try #require(Products.askpass)
        let shown = Mutex<[SSHQuestion]>([])
        let isGone = Mutex(false)
        let askpass = try Askpass(handler: { question in
            shown.withLock { $0.append(question) }
            await withTaskCancellationHandler { _ = try? await Promise<Void>().value() } onCancel: { isGone.withLock { $0 = true } }
            return nil
        }, onFailure: { _ in Issue.record("failed") })
        var environment = askpass.environment(program: program)
        environment["SSH_ASKPASS_PROMPT"] = "none"
        let process = Process()
        process.executableURL = program
        process.arguments = ["Confirm user presence for key ED25519-SK SHA256:abc"]
        process.environment = environment
        try process.run()
        try await eventually("it is shown") { shown.withLock { $0.count } == 1 }
        #expect(shown.withLock { $0 } == [.notice("Confirm user presence for key ED25519-SK SHA256:abc")])
        #expect(askpass.isWaiting && !isGone.withLock { $0 })
        process.terminate()
        try await eventually("it goes away") { isGone.withLock { $0 } && !askpass.isWaiting }
        #expect(askpass.failure == nil)
    }

    @Test func aNoticeEndsWithTheAttemptAndWithItsTime() async throws {
        let isShown = Promise<Void>()
        let stopped = try Askpass(handler: { _ in isShown.settle(); return nil }, onFailure: { _ in Issue.record("failed") })
        let running = Task { try await run(stopped, "Confirm user presence for key", kind: "none") }
        try await isShown.value()
        stopped.stop()
        #expect(try await running.value.status == 1)
        #expect(stopped.failure == nil)

        // Nobody touches it, and nobody is there to.
        let cases: [(SSHQuestionHandler?, RemoteError)] = [({ _ in nil }, .questionUnanswered), (nil, .needsAnswer)]
        for (handler, expected) in cases {
            let failures = Mutex<[RemoteError]>([])
            let askpass = try Askpass(handler: handler, limit: .milliseconds(50), onFailure: { error in failures.withLock { $0.append(error) } })
            #expect(try await run(askpass, "Confirm user presence for key", kind: "none").status == 1)
            #expect(askpass.failure == expected && failures.withLock { $0 } == [expected])
        }
    }

    @Test func theSocketIsPrivateAndGoesAway() throws {
        let askpass = try Askpass(handler: nil, onFailure: { _ in })
        let socket = try #require(askpass.environment(program: URL(filePath: "/x"))[Askpass.socketVariable])
        let folder = (socket as NSString).deletingLastPathComponent
        func mode(_ path: String) -> mode_t? {
            var info = stat()
            return lstat(path, &info) == 0 ? info.st_mode & 0o777 : nil
        }
        #expect(mode(folder) == 0o700 && mode(socket) == 0o600)
        askpass.stop()
        askpass.stop()
        #expect(mode(folder) == nil)
    }

    @Test func anAnswerDoesNotShowUpInText() {
        let answer = SSHAnswer.secret("hunter2")
        var dumped = ""
        dump(answer, to: &dumped)
        #expect(!"\(answer) \(String(reflecting: answer)) \(dumped) \(Optional(answer) as Any)".contains("hunter2"))
    }
}
