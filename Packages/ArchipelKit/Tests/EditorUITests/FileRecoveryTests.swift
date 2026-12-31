import AppKit
import RemoteFolderKit
import Testing
import TestSupport
@testable import EditorUI

/// Each store on the folder stands for one run of the app. One that is dropped without quitting has crashed.
@MainActor
final class FileRecoveryTests {
    private let folder: URL
    private let copies: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "FileRecoveryTests-\(UUID().uuidString)")
        copies = folder.appending(path: "copies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private func launch() -> FileDocumentStore { FileDocumentStore(recovery: FileRecovery(folder: copies)) }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = folder.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func type(_ text: String, in buffer: TextBuffer) {
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    }

    private var kept: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: copies, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
    }

    /// Edits the file and waits until the copy has them.
    private func crash(editing url: URL, adding text: String) async throws {
        let store = launch()
        let buffer = store.buffer(for: url)
        await buffer.reload()
        type(text, in: buffer)
        try await waitUntil("the copies are up to date") { !self.kept.isEmpty }
    }

    /// The next run, once it has read the file.
    private func relaunch(expecting url: URL) async throws -> (store: FileDocumentStore, buffer: TextBuffer) {
        let store = launch()
        #expect(store.restoreUnsaved().map(\.path) == [url.path])
        let buffer = store.buffer(for: url)
        #expect(store.isDirty(url) && buffer.isRestored)
        try await waitUntil("the file is read") { buffer.revision > 0 }
        return (store, buffer)
    }

    @Test func unsavedEditsAreBackAfterACrash() async throws {
        let url = try file("a.txt", "one\r\ntwo\r\n")
        try await crash(editing: url, adding: "x")
        #expect(try FileManager.default.attributesOfItem(atPath: try #require(kept.first).path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: copies.path)[.posixPermissions] as? Int == 0o700)

        let (store, buffer) = try await relaunch(expecting: url)
        #expect(buffer.text == "xone\ntwo\n")
        #expect(buffer.conflict == nil && store.isDirty(url))
        #expect(try String(contentsOf: url, encoding: .utf8) == "one\r\ntwo\r\n")

        try store.save(url)
        #expect(!store.isDirty(url) && !buffer.isRestored)
        #expect(try String(contentsOf: url, encoding: .utf8) == "xone\r\ntwo\r\n")
        try await waitUntil("the copies are up to date") { self.kept.isEmpty }
        #expect(launch().restoreUnsaved().isEmpty)
    }

    @Test func undoingToTheSavedTextLeavesNoCopy() async throws {
        let url = try file("a.txt", "one\n")
        let store = launch()
        let buffer = store.buffer(for: url)
        await buffer.reload()
        type("x", in: buffer)
        try await waitUntil("the copies are up to date") { !self.kept.isEmpty }
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "")
        try await waitUntil("the copies are up to date") { self.kept.isEmpty }
    }

    @Test func aFileThatChangedSinceIsAConflict() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        try Data("two\n".utf8).write(to: url)

        let (store, buffer) = try await relaunch(expecting: url)
        #expect(buffer.conflict == .changed && buffer.text == "xone\n")
        #expect(throws: SaveConflictError(fileName: "a.txt", conflict: .changed)) { try store.save(url) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "two\n")
        buffer.discardChanges()
        #expect(buffer.text == "two\n" && !store.isDirty(url))
    }

    /// Save All or the question when quitting can come before the tab is ever shown.
    @Test func savingWithoutALookFindsTheChangeToo() async throws {
        let url = try file("a.txt", "")
        try await crash(editing: url, adding: "x")
        try Data("two\n".utf8).write(to: url)
        let store = launch()
        _ = store.restoreUnsaved()
        #expect(throws: SaveConflictError.self) { try store.saveAll() }
        store.buffer(for: url).keepChanges()
        try store.saveAll()
        #expect(try String(contentsOf: url, encoding: .utf8) == "x")

        let other = try file("b.txt", "one\n")
        try await waitUntil("the copies are up to date") { self.kept.isEmpty }
        try await crash(editing: other, adding: "x")
        let next = launch()
        _ = next.restoreUnsaved()
        try next.saveAll()
        #expect(try String(contentsOf: other, encoding: .utf8) == "xone\n")
    }

    @Test func aDeletedFileIsAConflictAndCanBeWrittenAgain() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        try FileManager.default.removeItem(at: url)
        let (store, buffer) = try await relaunch(expecting: url)
        #expect(buffer.conflict == .deleted)
        buffer.keepChanges()
        try store.save(url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "xone\n")
    }

    @Test func discardingRestoredEditsShowsTheFile() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        let store = launch()
        _ = store.restoreUnsaved()
        let buffer = store.buffer(for: url)
        store.discardChanges(url)
        #expect(!store.isDirty(url))
        try await waitUntil("the file's text is back") { buffer.state == .text && buffer.text == "one\n" }
        try await waitUntil("the copies are up to date") { self.kept.isEmpty }
    }

    @Test func textThatReachedTheFileAfterAllIsNotUnsaved() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        try Data("xone\n".utf8).write(to: url)
        let (store, buffer) = try await relaunch(expecting: url)
        #expect(!store.isDirty(url) && buffer.conflict == nil && !buffer.isRestored)
        try await waitUntil("the copies are up to date") { self.kept.isEmpty }
    }

    @Test func aSecondCrashLosesNothing() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        let store = launch()
        _ = store.restoreUnsaved()
        // The copy is written again without an edit, still with the digest of the original version.
        try await Task.sleep(for: TextBuffer.recoveryPause + .milliseconds(500))
        #expect(kept.count == 1)
        let (_, buffer) = try await relaunch(expecting: url)
        #expect(buffer.text == "xone\n" && buffer.conflict == nil)
        _ = store
    }

    @Test func quittingLeavesNothingBehind() async throws {
        let url = try file("a.txt", "one\n")
        let store = launch()
        let buffer = store.buffer(for: url)
        await buffer.reload()
        type("x", in: buffer)
        try await waitUntil("the copies are up to date") { !self.kept.isEmpty }
        // The user chose Don't Save when quitting.
        store.forgetRecovered()
        #expect(kept.isEmpty)
        #expect(launch().restoreUnsaved().isEmpty)
    }

    /// There may be no tab for it, for example when the workspace could not be read.
    @Test func aCopyThatCannotBeShownWaitsForALaterStart() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        let store = launch()
        #expect(store.restoreUnsaved(where: { _ in false }).isEmpty)
        #expect(!store.isDirty(url))
        store.forgetRecovered()
        #expect(kept.count == 1)
        #expect(launch().restoreUnsaved().map(\.path) == [url.path])
    }

    @Test func forgettingAFileForgetsItsCopy() async throws {
        let url = try file("a.txt", "one\n")
        try await crash(editing: url, adding: "x")
        let store = launch()
        _ = store.restoreUnsaved()
        store.forget(url)
        try await waitUntil("the copies are up to date") { self.kept.isEmpty }
    }

    @Test func aFileOnAMachineIsRestoredWithoutItAndComparedOnceItAnswers() async throws {
        let machine = try await PretendMachine()
        _ = try await machine.sh("printf 'one\\n' > a.txt")
        let url = try machine.url("a.txt")
        do {
            let store = launch()
            let buffer = store.buffer(for: url)
            await buffer.reload()
            type("x", in: buffer)
            try await waitUntil("the copies are up to date") { !self.kept.isEmpty }
        }
        machine.disconnect()
        let store = launch()
        #expect(store.restoreUnsaved().count == 1)
        let buffer = store.buffer(for: url)
        await buffer.reload()
        #expect(buffer.state == .text && buffer.text == "xone\n" && buffer.isDirty && buffer.conflict == nil)
        machine.connect()
        try await store.saveAndWait(url)
        #expect(!buffer.isDirty)
        #expect(try await machine.sh("cat a.txt").contains("xone"))
    }
}
