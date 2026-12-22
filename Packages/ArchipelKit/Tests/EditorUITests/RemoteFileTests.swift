import AppKit
import RemoteFolderKit
import Testing
import TestSupport
@testable import EditorUI

@MainActor
struct RemoteFileTests {
    let decoy: RemoteDecoy
    let store = FileDocumentStore()

    init() throws { decoy = try RemoteDecoy() }

    @Test func aRemoteFileIsNeitherReadNorSaved() async throws {
        let before = try decoy.snapshot()
        let url = decoy.remote.appending(path: RemoteDecoy.fileName)
        let buffer = store.buffer(for: url)
        buffer.beginWatching()
        defer { buffer.endWatching() }
        await buffer.reload()
        // Not `missing`, which the editor shows as a deleted file.
        #expect(buffer.state == .unreadable(RemoteFolderError().localizedDescription))
        #expect(buffer.text.isEmpty)

        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "edit")
        #expect(throws: RemoteFolderError()) { try store.save(url) }
        #expect(buffer.saveError == RemoteFolderError().localizedDescription)
        #expect(try decoy.snapshot() == before)
    }

    @Test func aRemoteFileHasNoFingerprint() {
        #expect(FileFingerprint(decoy.local.appending(path: RemoteDecoy.fileName)) != nil)
        #expect(FileFingerprint(decoy.remote.appending(path: RemoteDecoy.fileName)) == nil)
    }
}
