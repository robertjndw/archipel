import Foundation
import Synchronization

/// Makes one connection to a machine: ssh, its questions, the helper, the greeting.
struct Connector: Sendable {
    let destination: SSHDestination
    let setup: HelperSetup
    let askpass: URL
    /// The user's shell environment. `SSH` picks what ssh gets to see of it.
    var environment: @Sendable () async -> [String: String] = { ProcessInfo.processInfo.environment }
    var ssh = SSH()
    var idle: Duration = .seconds(20)
    var limits = Limits()

    struct Limits: Sendable {
        /// From the start to the helper's greeting, not counting time spent on questions.
        var answer: Duration = .seconds(45)
        /// The same when a helper has to be copied, which takes a while on a slow line.
        var install: Duration = .seconds(300)
        var question: Duration = .seconds(120)
    }

    func connect(asking handler: SSHQuestionHandler?, onInstall: @escaping @Sendable () async -> Void) async throws -> (Link, RemoteSystem) {
        // The shell may still be starting. That is not the machine's time, so it counts against no limit.
        let environment = await environment()
        try Task.checkCancellation()
        let link = Mutex<Link?>(nil)
        let questions = try Askpass(handler: handler, limit: limits.question) { error in
            link.withLock { $0 }?.close(error)
        }
        defer { questions.stop() }
        let launch = ssh.launch(destination, command: Shell.command(setup.script), environment: environment, askpass: questions.environment(program: askpass))
        let made = Link(ProcessWire(launch), hasSetup: true, idle: idle)
        link.withLock { $0 = made }

        let isInstalling = Atomic(false)
        let watch = Task { [limits] in
            // Counts in steps, since the time in front of a question has to be left out.
            let step = Duration.milliseconds(500)
            var waited = Duration.zero
            while waited < (isInstalling.load(ordering: .relaxed) ? limits.install : limits.answer) {
                try await Task.sleep(for: step)
                if !questions.isWaiting { waited += step }
            }
            made.close(.timedOut)
        }
        defer { watch.cancel() }

        do {
            let system = try await withTaskCancellationHandler {
                try made.start()
                try await setup.run(on: made) {
                    isInstalling.store(true, ordering: .relaxed)
                    await onInstall()
                }
                return try await made.greet()
            } onCancel: {
                made.close(.disconnected(""))
            }
            try Task.checkCancellation()
            return (made, system)
        } catch {
            made.close(.disconnected(""))
            throw questions.failure ?? error
        }
    }
}
