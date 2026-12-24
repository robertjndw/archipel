import Foundation
import Testing
@testable import TerminalKit

extension TerminalAppTests {
    @MainActor
    struct RemoteFolderTests {
        /// Ghostty ignores a folder it cannot enter and runs the command in the app's own.
        @Test func noCommandRunsForAFolderOnAnotherMachine() async throws {
            let decoy = FileManager.default.temporaryDirectory.appending(path: "RemoteFolderTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: decoy) }
            let id = UUID().uuidString.lowercased()
            let remote = try #require(URL(string: "archipel-remote://\(id)/.archipel-remote/\(id)\(decoy.path)"))
            let ran = decoy.appending(path: "ran")

            TerminalAppTests.useConfig
            let app = try TerminalApp()
            for folder in [remote, URL(filePath: remote.path)] {
                #expect(throws: TerminalError.folderOnAnotherMachine) {
                    try app.makeSession(.init(workingDirectory: folder, command: "/usr/bin/touch '\(ran.path)'"))
                }
            }
            #expect(TerminalError.folderOnAnotherMachine.localizedDescription.contains("another machine"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: decoy.path).isEmpty)
        }
    }
}
