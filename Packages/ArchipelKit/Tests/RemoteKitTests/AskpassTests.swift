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
        #expect(try await run(askpass, "Confirm user presence for key", kind: "none").status == 0)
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
