import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import ChatUI

struct RemoteChatTests {
    let decoy: RemoteDecoy

    init() throws { decoy = try RemoteDecoy() }

    @Test func noAgentStartsForARemoteFolder() throws {
        let before = try decoy.snapshot()
        let launch = ChatLaunch(executable: URL(filePath: "/usr/bin/touch"), arguments: ["touched"])
        #expect(throws: RemoteFolderError()) {
            try ChatAgentConnection.spawn(launch, workingDirectory: decoy.remote.path(percentEncoded: false))
        }
        #expect(try decoy.snapshot() == before)
    }

    @Test func aRemoteAgentsImageIsTakenFromItsDataAndNotFromThisDisk() throws {
        let named = decoy.local.appending(path: RemoteDecoy.fileName)
        let sent = Data("from the agent".utf8)
        let image = ToolCallImage(data: sent.base64EncodedString(), mimeType: "image/png", uri: named.absoluteString)

        // The decoy is a file the call does open for an agent on this Mac.
        #expect(ToolImageCache.fileURL(for: image, workingDirectory: decoy.local.path) == named)

        let opened = try #require(ToolImageCache.fileURL(for: image, workingDirectory: decoy.remote.path))
        defer { try? FileManager.default.removeItem(at: opened.deletingLastPathComponent()) }
        #expect(try Data(contentsOf: opened) == sent)
    }

    @MainActor
    @Test func pathsInARemoteAgentsRepliesAreNotLinkedToThisMac() {
        func session(in folder: URL) -> ChatSession {
            ChatSession(configuration: .init(
                agentName: "Test",
                workingDirectory: folder.path(percentEncoded: false),
                clientInfo: .init(name: "test", version: "1"),
                resolveLaunch: { _ in throw CancellationError() }
            ))
        }
        #expect(session(in: decoy.local).pathLinker != nil)
        #expect(session(in: decoy.remote).pathLinker == nil)
    }
}
