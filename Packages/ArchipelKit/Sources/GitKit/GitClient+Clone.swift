import Foundation
import RemoteFolderKit
import Synchronization

extension GitClient {
    /// Clones `url` into `destination`, which must not exist yet; its parent is created if needed.
    ///
    /// Treated like a fetch the user asked for: ssh may prompt, see `fetch(in:userInitiated:)`.
    /// Cancelling the task stops git and throws `CancellationError`. Whatever a failed or cancelled
    /// clone left behind is removed, so a retry into the same folder works.
    public func clone(_ url: String, to destination: URL, progress: @escaping @Sendable (CloneProgress) -> Void) async throws {
        // Before the parent folder is made, which comes before git gets to refuse.
        try destination.requireLocal()
        // attributesOfItem rather than fileExists, which follows a symlink and misses a dangling one.
        if (try? FileManager.default.attributesOfItem(atPath: destination.path)) != nil {
            throw GitError(message: String(localized: "\(destination.path) already exists."))
        }
        let parent = destination.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw GitError(message: error.localizedDescription)
        }

        progress(CloneProgress(phase: .connecting, fraction: 0))
        let parser = Mutex(CloneProgressParser())
        try await Self.removingOnFailure(destination) {
            let result = try await GitProcess.run(
                Self.stallOptions + ["clone", "--progress", "--", url, destination.path], in: parent, readOnly: false,
                // The progress labels are matched in English.
                environment: (await sshEnvironment(batchMode: false, in: parent)).merging(["LC_ALL": "C"]) { _, new in new },
                lane: .network,
                onStderr: { chunk in
                    if let update = parser.withLock({ $0.feed(chunk) }) { progress(update) }
                }
            )
            guard result.status == 0 else { throw GitError(cloneFailure: result) }
        }
        progress(CloneProgress(phase: .checkingOut, fraction: 1))
    }

    /// git cleans up after most failures itself, but not when it is killed, which is how a
    /// cancelled clone ends. The folder did not exist before, so whatever is there now is git's.
    static func removingOnFailure(_ destination: URL, _ work: () async throws -> Void) async throws {
        do {
            try await work()
        } catch {
            if (try? FileManager.default.attributesOfItem(atPath: destination.path)) != nil {
                try? FileManager.default.removeItem(at: destination)
            }
            throw error
        }
    }
}

extension GitError {
    /// Keeps what git said went wrong, without the progress lines that come before it.
    init(cloneFailure output: GitProcess.Output) {
        let lines = output.stderr
            .split(omittingEmptySubsequences: true) { $0 == "\r" || $0 == "\n" }
            .filter { !CloneProgressParser.isNoise($0) }
        if lines.isEmpty {
            self.init(command: "git clone", output: GitProcess.Output(status: output.status, stdout: output.stdout, stderr: ""))
        } else {
            self.init(message: lines.joined(separator: "\n"))
        }
    }
}
