import Foundation
import RemoteFolderKit
import Testing
@testable import GitKit

/// What the app shows of an operation while it runs.
@MainActor @Suite(.aFewAtATime) struct GitTransferTests {
    @Test func saysHowFarItIsAndCanBeStopped() async throws {
        let world = try await RelayWorld()
        try Data().write(to: world.base.appending(path: "hang"))
        let state = GitWorktreeState(root: world.repository)
        #expect(state.begin(.fetch))
        let (relay, repository) = (world.relay, world.repository)
        let fetch = Task { try await state.runTransfer(showingAfter: .zero) { try await relay.fetch(in: repository, userInitiated: true, progress: $0) } }
        try await waitForRelay { FileManager.default.fileExists(atPath: world.base.appending(path: "hanging").path) && state.transfer?.progress != nil }
        #expect(state.transfer == GitTransfer(.fetch, progress: .fromServer(nil)))
        state.stopTransfer()
        await #expect(throws: CancellationError.self) { try await fetch.value }
        #expect(state.transfer == nil)
        state.end(.fetch)
        #expect(state.operation == nil)

        // The next one is as good as if nothing had been.
        try FileManager.default.removeItem(at: world.base.appending(path: "hang"))
        #expect(state.begin(.fetch))
        try await state.runTransfer { try await relay.fetch(in: repository, userInitiated: true, progress: $0) }
    }

    @Test func aShortOneShowsNothing() async throws {
        let local = GitWorktreeState(root: URL(filePath: "/tmp"))
        let remote = GitWorktreeState(root: try #require(RemotePath(machine: UUID(), absolutePath: "/repo")).url(isDirectory: true))
        for state in [local, remote] {
            #expect(state.begin(.push))
            try await state.runTransfer(showingAfter: .seconds(600)) { [weak state] report in
                report(.toServer(0.5))
                try await Task.sleep(for: .milliseconds(50))
                #expect(await state?.transfer == nil)
            }
            state.end(.push)
        }
        // An error of its own stays what it is.
        #expect(remote.begin(.push))
        await #expect(throws: GitRelayError.neverFetched) { try await remote.runTransfer { _ in throw GitRelayError.neverFetched } }
    }

    @Test func words() {
        #expect(GitTransfer(.push).title == "Pushing")
        #expect(GitTransfer(.push, progress: .fromServer(nil)).title == "Downloading history")
        #expect(GitTransfer(.push, progress: .fromServer(0.4)).title.hasPrefix("Downloading history, 40"))
        #expect(GitTransfer(.pull, progress: .toMachine(1)).percentage?.hasPrefix("100") == true)
        #expect(GitTransfer(.push, progress: .fromMachine(bytes: 0)).title == "Waiting for the machine")
        #expect(GitTransfer(.push, progress: .fromMachine(bytes: 12_000_000)).percentage == nil)
    }
}
