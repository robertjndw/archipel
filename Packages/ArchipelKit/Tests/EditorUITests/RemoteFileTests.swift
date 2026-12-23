import AppKit
import Foundation
import RemoteFolderKit
import Synchronization
import Testing
import TestSupport
@testable import EditorUI

/// A machine whose commands really run, with a connection the test can hold up and cut.
private final class Line: Sendable {
    enum Fault: Sendable {
        /// Nothing reaches the machine.
        case down
        /// Only the first bytes of the input arrive, and no answer comes back.
        case cutWhileSending
        /// All of it arrives, and no answer comes back.
        case cutBeforeAnswer
    }

    struct Lost: Error, LocalizedError { var errorDescription: String? { "The connection was lost." } }

    let machine: PretendMachine
    let id: UUID
    private let state = Mutex<(fault: Fault?, gate: Gate?, writes: Int)>((nil, nil, 0))

    init() async throws {
        let machine = try await PretendMachine()
        self.machine = machine
        id = UUID()
        RemoteCommandRunners.register(Runner(line: self), for: id)
    }

    /// What the next commands run into.
    func breakDown(_ fault: Fault?) { state.withLock { $0.fault = fault } }
    /// Holds up commands that send something, right before they run over there.
    func holdWrites(at gate: Gate?) { state.withLock { $0.gate = gate } }
    var writes: Int { state.withLock { $0.writes } }

    func url(_ name: String) throws -> URL {
        try #require(RemotePath(machine: id, absolutePath: machine.home + "/" + name)).url(isDirectory: false)
    }

    private struct Runner: RemoteCommandRunner {
        // The registry outlives the test.
        weak let line: Line?

        func run(_ command: RemoteCommand, onStdout: (@Sendable (Data) async throws -> Void)?) async throws -> RemoteCommandOutput {
            guard let line else { throw RemoteCommandError.notConnected }
            var command = command
            let isWrite = command.argv[2].contains("archipel-save")
            let (fault, gate) = line.state.withLock { state in
                if isWrite { state.writes += 1 }
                return (state.fault, isWrite ? state.gate : nil)
            }
            await gate?.pass()
            switch fault {
            case .down: throw RemoteCommandError.notConnected
            case .cutWhileSending: command.stdin = command.stdin.prefix(2)
            case .cutBeforeAnswer, nil: break
            }
            let output = try await RemoteCommandRunners.run(command, on: line.machine.id, onStdout: onStdout)
            if fault != nil { throw Lost() }
            return output
        }
    }
}

private final class Counter: Sendable {
    private let state = Mutex((now: 0, all: 0, most: 0))
    var value: Int { state.withLock { $0.all } }
    var now: Int { state.withLock { $0.now } }
    var most: Int { state.withLock { $0.most } }
    func add() { state.withLock { $0.all += 1 } }
    func enter() { state.withLock { $0.all += 1; $0.now += 1; $0.most = max($0.most, $0.now) } }
    func leave() { state.withLock { $0.now -= 1 } }
}

@MainActor
struct RemoteFileTests {
    let store = FileDocumentStore()

    private func open(_ url: URL) async -> TextBuffer {
        let buffer = store.buffer(for: url)
        await buffer.reload()
        return buffer
    }

    private func type(_ text: String, in buffer: TextBuffer) {
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    }

    // MARK: This Mac

    @Test func theFileAtTheSamePathHereIsNotTouched() async throws {
        let decoy = try RemoteDecoy()
        let before = try decoy.snapshot()
        let url = decoy.remote.appending(path: RemoteDecoy.fileName)
        let buffer = store.buffer(for: url)
        buffer.beginWatching()
        defer { buffer.endWatching() }
        await buffer.reload()
        // Not `missing`, which the editor shows as a deleted file.
        #expect(buffer.state == .unreachable(RemoteCommandError.notConnected.localizedDescription))
        #expect(buffer.text.isEmpty && !store.isDirty(url))
        try store.saveAll()
        try await store.saveAllAndWait()
        #expect(FileFingerprint(url) == nil)
        #expect(FileFingerprint(decoy.local.appending(path: RemoteDecoy.fileName)) != nil)
        #expect(!store.sharesBuffer(url, decoy.local.appending(path: RemoteDecoy.fileName)))
        #expect(try decoy.snapshot() == before)
    }

    // MARK: Saving

    @Test func savesAndKeepsTheFormat() async throws {
        let line = try await Line()
        try await line.machine.sh(#"printf '\357\273\277one\r\ntwo\r\n' > f.txt; chmod 640 f.txt"#)
        let url = try line.url("f.txt")
        let buffer = await open(url)
        #expect(buffer.state == .text && buffer.text == "one\ntwo\n")
        type("zero\n", in: buffer)
        #expect(store.dirtyURLs == [url])
        try await store.saveAndWait(url)
        #expect(store.dirtyURLs.isEmpty && store.savingURLs.isEmpty)
        #expect(try await line.machine.sh("od -An -c f.txt | tr -d ' \\n'; ls -l f.txt | cut -c 1-10") == #"357273277zero\r\none\r\ntwo\r\n-rw-r-----"# + "\n")
        await buffer.reload()
        #expect(buffer.conflict == nil && buffer.text == "zero\none\ntwo\n")
        // Nothing to save is no round trip.
        let writes = line.writes
        try await store.saveAndWait(url)
        #expect(line.writes == writes)
    }

    @Test func editsDuringASaveStayDirtyAndTheNextSaveWaits() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("1 ", in: buffer)
        let gate = Gate()
        line.holdWrites(at: gate)
        let first = Task { try await store.saveAndWait(url) }
        await gate.reached()
        #expect(store.isDirty(url) && store.savingURLs == [url])
        type("2 ", in: buffer)
        let second = Task { try await store.saveAndWait(url) }
        for _ in 0..<20 { await Task.yield() }
        #expect(line.writes == 1)
        line.holdWrites(at: nil)
        gate.open()
        try await first.value
        try await second.value
        #expect(line.writes == 2)
        #expect(!store.isDirty(url))
        #expect(try await line.machine.sh("cat f") == "2 1 old\n")
    }

    @Test func anEditDuringASaveIsNotCountedAsSaved() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("1 ", in: buffer)
        let gate = Gate()
        line.holdWrites(at: gate)
        let save = Task { try await store.saveAndWait(url) }
        await gate.reached()
        type("2 ", in: buffer)
        gate.open()
        try await save.value
        #expect(store.isDirty(url) && store.savingURLs.isEmpty)
        #expect(try await line.machine.sh("cat f") == "1 old\n")
        // Back to what was saved, and it is clean.
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 2), with: "")
        #expect(!store.isDirty(url))
    }

    /// Undone while the save is on its way, the text matches what was loaded and not what will be there.
    @Test func undoingDuringASaveDoesNotLookClean() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("1", in: buffer)
        let gate = Gate()
        line.holdWrites(at: gate)
        let save = Task { try await store.saveAndWait(url) }
        await gate.reached()
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "")
        #expect(store.isDirty(url))
        gate.open()
        try await save.value
        #expect(store.isDirty(url))
    }

    @Test func aConflictIsFoundOverThere() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        // Nobody looked since: the tab is hidden.
        try await line.machine.sh("echo new > f")
        await #expect(throws: SaveConflictError(fileName: "f", conflict: .changed)) { try await store.saveAndWait(url) }
        #expect(buffer.conflict == .changed && buffer.refusedSaveCount == 1 && store.isDirty(url))
        #expect(try await line.machine.sh("cat f") == "new\n")
        // Refused until it is answered.
        await #expect(throws: SaveConflictError.self) { try await store.saveAllAndWait() }

        buffer.keepChanges()
        // The answer was about that version and no later one.
        try await line.machine.sh("echo newer > f")
        await #expect(throws: SaveConflictError.self) { try await store.saveAndWait(url) }
        #expect(try await line.machine.sh("cat f") == "newer\n")
        buffer.keepChanges()
        try await store.saveAndWait(url)
        #expect(try await line.machine.sh("cat f") == "mine old\n")
        #expect(!store.isDirty(url))
    }

    @Test func reloadingAfterAConflictShowsTheirs() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        try await line.machine.sh("echo new > f")
        try? await store.saveAndWait(url)
        store.discardChanges(url)
        #expect(buffer.text == "new\n" && !store.isDirty(url) && buffer.conflict == nil)
        type("more ", in: buffer)
        try await store.saveAndWait(url)
        #expect(try await line.machine.sh("cat f") == "more new\n")
    }

    @Test func aDeletedFileIsAConflictAndCanBeBroughtBack() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        try await line.machine.sh("rm f")
        await #expect(throws: SaveConflictError(fileName: "f", conflict: .deleted)) { try await store.saveAndWait(url) }
        buffer.keepChanges()
        try await store.saveAndWait(url)
        #expect(try await line.machine.sh("cat f") == "mine old\n")
    }

    @Test func aRewriteWithTheSameTextIsNoConflictAndKeepsItsLineEndings() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine\n", in: buffer)
        try await line.machine.sh(#"printf 'old\r\n' > f"#)
        try await store.saveAndWait(url)
        #expect(try await line.machine.sh("od -An -c f | tr -d ' \\n'") == #"mine\r\nold\r\n"#)
        #expect(buffer.conflict == nil && !store.isDirty(url))
    }

    /// Equal as Swift strings, and still an edit somebody made.
    @Test func anotherSpellingOfAnAccentIsAConflict() async throws {
        let line = try await Line()
        try await line.machine.sh(#"printf 'caf\303\251' > f"#)
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        try await line.machine.sh(#"printf 'cafe\314\201' > f"#)
        await #expect(throws: SaveConflictError.self) { try await store.saveAndWait(url) }
        #expect(buffer.conflict == .changed)
    }

    @Test func aFileCanBeEditedOfflineAndSavedLater() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        line.breakDown(.down)
        await buffer.reload()
        await buffer.poll()
        #expect(buffer.state == .text)
        type("mine ", in: buffer)
        await #expect(throws: RemoteCommandError.notConnected) { try await store.saveAndWait(url) }
        #expect(buffer.saveError == RemoteCommandError.notConnected.localizedDescription && !buffer.isSaveUnconfirmed)
        #expect(store.isDirty(url) && buffer.text == "mine old\n")
        line.breakDown(nil)
        try await store.saveAndWait(url)
        #expect(buffer.saveError == nil && !store.isDirty(url))
        #expect(try await line.machine.sh("cat f") == "mine old\n")
    }

    @Test func aConnectionLostWhileSendingLeavesTheOldFileAndTheText() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        line.breakDown(.cutWhileSending)
        await #expect(throws: RemoteFiles.Failure.self) { try await store.saveAndWait(url) }
        #expect(store.isDirty(url) && buffer.isSaveUnconfirmed && buffer.saveError != nil && buffer.text == "mine old\n")
        #expect(try await line.machine.sh("cat f; ls -A") == "old\nf\n")
        line.breakDown(nil)
        await buffer.reload()
        // It is known now that it didn't arrive.
        #expect(store.isDirty(url) && buffer.conflict == nil && buffer.saveError != nil && !buffer.isSaveUnconfirmed)
        try await store.saveAndWait(url)
        #expect(try await line.machine.sh("cat f") == "mine old\n")
        #expect(!store.isDirty(url) && buffer.saveError == nil)
    }

    /// The text did arrive. Neither a look nor the next save may take it for somebody else's.
    @Test(arguments: [true, false]) func aSaveWithoutAnAnswerIsRecognisedLater(byLooking: Bool) async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("1 ", in: buffer)
        line.breakDown(.cutBeforeAnswer)
        await #expect(throws: RemoteFiles.Failure.self) { try await store.saveAndWait(url) }
        #expect(store.isDirty(url) && buffer.isSaveUnconfirmed)
        type("2 ", in: buffer)
        line.breakDown(nil)
        if byLooking {
            await buffer.reload()
            #expect(buffer.conflict == nil && buffer.saveError == nil && !buffer.isSaveUnconfirmed && store.isDirty(url))
        }
        try await store.saveAndWait(url)
        #expect(buffer.conflict == nil && !store.isDirty(url))
        #expect(try await line.machine.sh("cat f") == "2 1 old\n")
    }

    @Test func saysWhyASaveFailed() async throws {
        let line = try await Line()
        try await line.machine.sh("mkdir d; echo old > d/f")
        let url = try line.url("d/f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        try await line.machine.sh("rm d/f; rmdir d")
        try? await store.saveAndWait(url)
        buffer.keepChanges()
        await #expect(throws: RemoteFiles.Failure.folderMissing(line.machine.home + "/d/f")) { try await store.saveAndWait(url) }
        #expect(buffer.saveError == RemoteFiles.Failure.folderMissing(line.machine.home + "/d/f").localizedDescription)
        #expect(buffer.text == "mine old\n" && store.isDirty(url))
    }

    @Test func textThatDoesNotFitItsEncodingIsNotSent() async throws {
        let line = try await Line()
        try await line.machine.sh(#"printf 'caf\351' > f"#)
        let url = try line.url("f")
        let buffer = await open(url)
        type("\u{1F600}", in: buffer)
        await #expect(throws: TextFileFormat.EncodingError.self) { try await store.saveAndWait(url) }
        #expect(buffer.saveFailedOnEncoding && line.writes == 0)
        try await buffer.saveRemotely(encoding: (.utf8, false))
        #expect(try await line.machine.sh("cat f") == "\u{1F600}café")
        #expect(!buffer.saveFailedOnEncoding && buffer.saveError == nil)
    }

    // MARK: Closing and quitting

    /// A machine whose answer never comes. `stopped` counts the commands that were cancelled.
    private func endless() throws -> (url: URL, asked: Gate, stopped: @Sendable () -> Int) {
        let asked = Gate()
        asked.open()
        let counter = Counter()
        let id = ScriptedMachine.register { _ in
            await asked.pass()
            do { try await Task.sleep(for: .seconds(60)) } catch { counter.add(); throw error }
            return .printed("")
        }
        return (try #require(RemotePath(machine: id, absolutePath: "/movie.mp4")).url(isDirectory: false), asked, { counter.value })
    }

    @Test func closingATabStopsItsDownload() async throws {
        let (url, asked, stopped) = try endless()
        let buffer = store.buffer(for: url)
        let look = Task { await buffer.poll() }
        await asked.reached()
        store.close(url)
        await look.value
        #expect(stopped() == 1)
    }

    @Test func aTabInTheBackgroundStopsItsDownloadAndStartsAgain() async throws {
        let (url, asked, stopped) = try endless()
        let buffer = store.buffer(for: url)
        buffer.beginWatching()
        let look = Task { await buffer.poll() }
        await asked.reached()
        buffer.endWatching()
        await look.value
        // Not a machine that can't be reached.
        #expect(stopped() == 1 && buffer.state == .loading)
        buffer.beginWatching()
        let again = Task { await buffer.poll() }
        try await Task.sleep(for: .milliseconds(50))
        buffer.endWatching()
        await again.value
        #expect(stopped() == 2)
    }

    @Test func quittingCanWaitForASaveThatIsUnderWay() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f; echo old > g")
        let urls = try [line.url("f"), line.url("g")]
        for url in urls { type("mine ", in: await open(url)) }
        let gate = Gate()
        line.holdWrites(at: gate)
        try store.save(urls[0])
        await gate.reached()
        // What the app asks at quit, and what it must not take for done.
        #expect(store.dirtyURLs == Set(urls))
        #expect(throws: SaveUnderWayError.self) { try self.store.saveAll() }
        let all = Task { try await store.saveAllAndWait() }
        gate.open()
        try await all.value
        #expect(store.dirtyURLs.isEmpty)
        #expect(try await line.machine.sh("cat f g") == "mine old\nmine old\n")
    }

    @Test func quittingLearnsThatASaveFailed() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        type("mine ", in: await open(url))
        line.breakDown(.cutWhileSending)
        await #expect(throws: RemoteFiles.Failure.self) { try await store.saveAllAndWait() }
        #expect(store.dirtyURLs == [url])
    }

    @Test func localFilesAreSavedAlongside() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteFileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = folder.appending(path: "f")
        try Data("old\n".utf8).write(to: local)
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let remote = try line.url("f")
        for url in [local, remote] { type("mine ", in: await open(url)) }
        #expect(store.dirtyURLs.count == 2)
        line.breakDown(.down)
        await #expect(throws: RemoteCommandError.notConnected) { try await store.saveAllAndWait() }
        #expect(try String(contentsOf: local, encoding: .utf8) == "mine old\n")
        #expect(store.dirtyURLs == [remote])
    }

    @Test func discardingDuringASaveEndsWithWhatIsOverThere() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        type("mine ", in: buffer)
        let gate = Gate()
        line.holdWrites(at: gate)
        let save = Task { try await store.saveAndWait(url) }
        await gate.reached()
        store.discardChanges(url)
        #expect(buffer.text == "old\n")
        gate.open()
        try await save.value
        #expect(buffer.text == "mine old\n" && !store.isDirty(url))
    }

    @Test func aClosedBufferDoesNotReportForItsSuccessor() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        type("mine ", in: await open(url))
        let gate = Gate()
        line.holdWrites(at: gate)
        let save = Task { try await store.saveAndWait(url) }
        await gate.reached()
        store.forget(url)
        let next = await open(url)
        type("other ", in: next)
        gate.open()
        try await save.value
        #expect(store.isDirty(url))
    }

    // MARK: Watching

    @Test func looksFindWhatAnAgentDid() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        let url = try line.url("f")
        let buffer = await open(url)
        try await line.machine.sh("echo new > f")
        await buffer.poll()
        #expect(buffer.text == "new\n" && !store.isDirty(url))
        type("mine ", in: buffer)
        try await line.machine.sh("echo newer > f")
        await buffer.poll()
        #expect(buffer.conflict == .changed && buffer.text == "mine new\n")
        store.discardChanges(url)
        try await line.machine.sh("rm f")
        await buffer.reload()
        #expect(buffer.state == .missing)
        try await line.machine.sh("echo back > f")
        await buffer.poll()
        #expect(buffer.state == .text && buffer.text == "back\n")
    }

    /// The look read the old file, and its answer comes after the save.
    @Test func aLookFromBeforeTheSaveBringsNothingBack() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo old > f")
        let gate = Mutex<Gate?>(nil)
        let id = ScriptedMachine.register { command in
            let output = try await RemoteCommandRunners.run(command, on: machine.id)
            if command.stdin.isEmpty { await gate.withLock { $0 }?.pass() }
            return output
        }
        let url = try #require(RemotePath(machine: id, absolutePath: machine.home + "/f")).url(isDirectory: false)
        let buffer = await open(url)
        try await machine.sh("echo agent > f")
        let late = Gate()
        gate.withLock { $0 = late }
        let look = Task { await buffer.reload() }
        await late.reached()
        gate.withLock { $0 = nil }
        try await machine.sh("echo old > f")
        type("mine ", in: buffer)
        try await store.saveAndWait(url)
        late.open()
        await look.value
        #expect(buffer.text == "mine old\n" && buffer.conflict == nil && !store.isDirty(url))
    }

    @Test func aFileThatCouldNotBeLoadedComesByItself() async throws {
        let line = try await Line()
        try await line.machine.sh("echo old > f")
        line.breakDown(.down)
        let buffer = await open(try line.url("f"))
        #expect(buffer.state == .unreachable(RemoteCommandError.notConnected.localizedDescription))
        line.breakDown(nil)
        await buffer.poll()
        #expect(buffer.state == .text && buffer.text == "old\n")
    }

    // MARK: Other files

    @Test func saysWhatCannotBeShown() async throws {
        let line = try await Line()
        try await line.machine.sh(#"mkdir d; head -c 6000000 /dev/zero > big.bin; printf 'a\000b' > small.bin; i=0; head -c 60000 /dev/zero | tr '\000' x > long.txt"#)
        #expect(await open(try line.url("d")).state == .unreadable("This is a folder."))
        let big = await open(try line.url("big.bin"))
        #expect(big.state == .tooLarge(6_000_000) && big.sizeLimit == TextBuffer.maximumTextSize)
        #expect(await open(try line.url("small.bin")).state == .binary)
        #expect(await open(try line.url("long.txt")).state == .lineTooLong(60000))
        #expect(await open(try line.url("nope")).state == .missing)
    }

    @Test func aPictureIsShownFromAPrivateCopy() async throws {
        let line = try await Line()
        // An executable one: nothing of that may arrive here.
        try await line.machine.sh(#"printf '\211PNG 1' > "a b.png"; chmod 755 "a b.png"; echo 'let a = 1' > text.ts; head -c 6000000 /dev/zero > movie.ts"#)
        let url = try line.url("a b.png")
        var copy: URL
        do {
            let buffer = await open(url)
            #expect(buffer.state == .preview)
            copy = try #require(buffer.previewURL)
            #expect(copy.isFileURL && copy.lastPathComponent == "a b.png")
            #expect(try Data(contentsOf: copy) == Data([0x89]) + Data("PNG 1".utf8))
            let path = copy.path(percentEncoded: false)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o400)
            #expect(try FileManager.default.attributesOfItem(atPath: copy.deletingLastPathComponent().path(percentEncoded: false))[.posixPermissions] as? Int == 0o700)
            #expect(try copy.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)

            let old = copy
            try await line.machine.sh(#"printf '\211PNG 22' > "a b.png""#)
            await buffer.poll()
            copy = try #require(buffer.previewURL)
            #expect(copy != old && !FileManager.default.fileExists(atPath: old.path(percentEncoded: false)))
            #expect(FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))
        }
        store.close(url)
        #expect(!FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))

        #expect(await open(try line.url("text.ts")).text == "let a = 1\n")
        let movie = await open(try line.url("movie.ts"))
        #expect(movie.state == .preview && movie.previewURL != nil)
    }

    @Test func copiesOfACrashedAppAreCleared() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteFileTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        // 99999998 is above what macOS gives out.
        let names = ["ArchipelRemoteFiles-99999998", "ArchipelRemoteFiles-\(getpid())", "ArchipelRemoteFiles-x", "Other-99999998"]
        for name in names { try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true) }
        RemoteDownload.removeLeftovers(in: folder)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) == Set(names.dropFirst()))
    }

    // MARK: Markdown

    /// `decoy` is on this Mac, at the path the document's links name on the other machine.
    @Test func previewLinksStayOnTheMachine() throws {
        let decoy = try RemoteDecoy()
        let root = decoy.remote
        let document = PreviewScheme.url(for: root.appending(path: "docs/README.md"))
        let place = try #require(RemotePath(root))
        func action(_ link: String) -> PreviewLinkPolicy.Action? {
            let decision = PreviewNavigation.decide(
                url: URL(string: link, relativeTo: document)?.absoluteURL, isLinkActivated: true, isMainFrame: true, gateIsOpen: false,
                documentURL: document, loadedDocument: nil
            )
            guard case .open(let url) = decision else { return nil }
            return PreviewLinkPolicy.action(for: url, root: root)
        }
        #expect(action("../decoy.txt") == .file(root.appending(path: "decoy.txt")))
        #expect(action("\(place.absolutePath)/decoy.txt") == .file(root.appending(path: "decoy.txt")))
        #expect(action("file://\(place.absolutePath)/decoy.txt") == .file(root.appending(path: "decoy.txt")))
        // Before any policy has a say, for a caller with rules of its own.
        #expect(PreviewScheme.fileURL(for: URL(string: "archipel-preview://local/etc/hosts")!, from: document)?.isRemote == true)
        let hosts = try #require(RemotePath(machine: place.machine, absolutePath: "/etc/hosts")).url(isDirectory: false)
        for link in ["/etc/hosts", "file:///etc/hosts", String(repeating: "../", count: 40) + "etc/hosts"] {
            #expect(action(link) == .fileOutsideRoot(hosts), "\(link)")
        }
        #expect(PreviewLinkPolicy.prompt(forFileOutsideRoot: hosts).detail.hasPrefix("/etc/hosts\n"))
        // Another machine, spelled out in full.
        let other = try #require(RemotePath(machine: UUID(), absolutePath: "/etc/hosts")).url(isDirectory: false)
        #expect(action(other.absoluteString) == .ignore)
        #expect(PreviewLinkPolicy.action(for: hosts, root: decoy.local) == .ignore)
        #expect(PreviewLinkPolicy.action(for: hosts, root: nil) == .ignore)
        #expect(PreviewLinkPolicy.defaultAction(for: hosts) == .ignore)
        #expect(action("https://example.com/") == .web(URL(string: "https://example.com/")!))
    }

    @Test func previewImagesComeFromTheMachine() async throws {
        let line = try await Line()
        try await line.machine.sh("mkdir -p repo/docs repo/images; echo there > repo/images/a.png; echo out > out.png; ln -s ../../out.png repo/images/leak.png; echo x > repo/notes.txt; echo x > repo/docs/README.md")
        let document = try line.url("repo/docs/README.md")
        let handler = PreviewScheme.Handler(root: try line.url("repo"), document: document)
        let base = PreviewScheme.url(for: document)
        func load(_ link: String) async throws -> PreviewScheme.Handler.Resource {
            try await handler.remoteResource(for: #require(URL(string: link, relativeTo: base)?.absoluteURL))
        }
        let image = try await load("../images/a.png")
        #expect(image.data == Data("there\n".utf8) && image.mimeType == "image/png")
        for link in ["../images/leak.png", "../../out.png", "../notes.txt", "../images/none.png", "README.md", "//elsewhere/a.png"] {
            await #expect(throws: (any Error).self, "\(link)") { try await load(link) }
        }
    }

    /// WebKit asks for every image of a page at once.
    @Test func aPageFullOfImagesLoadsAFewAtATimeAndStopsWithThePreview() async throws {
        let reads = Counter()
        let id = ScriptedMachine.register { _ in
            reads.enter()
            defer { reads.leave() }
            try await Task.sleep(for: .seconds(60))
            return .printed("")
        }
        let document = try #require(RemotePath(machine: id, absolutePath: "/repo/README.md")).url(isDirectory: false)
        let handler = PreviewScheme.Handler(root: document.deletingLastPathComponent(), document: document)
        let base = PreviewScheme.url(for: document)
        let page = Task {
            await withTaskGroup { group in
                for number in 0..<50 {
                    guard let url = URL(string: "x.png?\(number)", relativeTo: base)?.absoluteURL else { continue }
                    group.addTask { do { for try await _ in handler.reply(for: URLRequest(url: url)) {} } catch {} }
                }
            }
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while reads.now < RemoteImageAllowance.atOnce, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.value == RemoteImageAllowance.atOnce)
        page.cancel()
        await page.value
        let end = ContinuousClock.now + .seconds(20)
        while reads.now > 0, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        // One that waited can still get its turn between two that are dropped, and stops then.
        #expect(reads.now == 0 && reads.most == RemoteImageAllowance.atOnce)
    }

    @Test func imagesOfOnePageShareATotal() async throws {
        let allowance = RemoteImageAllowance(total: 100)
        let limits = Mutex<[Int]>([])
        func load(_ size: Int) async throws -> Int {
            try await allowance.load(atMost: 60) { limit in limits.withLock { $0.append(limit) }; return Data(count: size) }.count
        }
        #expect(try await load(60) == 60)
        // A small one still fits when a large one was refused.
        await #expect(throws: URLError.self) { try await load(50) }
        #expect(try await load(40) == 40)
        await #expect(throws: URLError.self) { try await load(1) }
        #expect(limits.withLock { $0 } == [60, 40, 40])
    }

    @Test func previewImagesAreNotLookedUpHere() async throws {
        let decoy = try RemoteDecoy()
        let local = decoy.local.appending(path: "a.png")
        try Data("here".utf8).write(to: local)
        let handler = PreviewScheme.Handler(root: decoy.remote, document: decoy.remote.appending(path: "README.md"))
        for path in [decoy.remote.appending(path: "a.png").path(percentEncoded: false), local.path(percentEncoded: false)] {
            let request = URLRequest(url: PreviewScheme.url(for: URL(filePath: path)))
            await #expect(throws: (any Error).self) { for try await _ in handler.reply(for: request) {} }
        }
    }

    @Test func pathsInTextAreNoLinksToThisMac() throws {
        let decoy = try RemoteDecoy()
        let path = decoy.local.appending(path: RemoteDecoy.fileName).path(percentEncoded: false)
        #expect(MarkdownPathLinker(base: decoy.local).link(forCode: path) != nil)
        let linker = MarkdownPathLinker(base: decoy.remote)
        #expect(linker.link(forCode: path) == nil && linker.link(forCode: RemoteDecoy.fileName) == nil && linker.link(forCode: "~/.zshrc") == nil)
        #expect(SafeFileLookup.lookUp(decoy.remote.path(percentEncoded: false), refusing: []) == nil)
    }

    @Test func theEditorOfARemoteFileAnswersToItsURL() async throws {
        let line = try await Line()
        try await line.machine.sh("echo x > 'a b'")
        let url = try line.url("a b")
        let buffer = await open(url)
        EditorReveal.request(url, line: 3, column: nil)
        #expect(EditorReveal.claim(buffer.url)?.line == 3)
        EditorFocus.request(url)
        #expect(EditorFocus.claim(buffer.url))
        // As a listing spells it, and with the slash some callers leave on.
        let folder = try #require(RemotePath(url)).url(isDirectory: true)
        #expect(store.sharesBuffer(url, folder))
    }

    // MARK: Diffs

    @Test func aDiffAsksTheMachineWhetherTheFileIsThere() async throws {
        let decoy = try RemoteDecoy()
        let line = try await Line()
        try await line.machine.sh("echo x > there")
        for (name, exists) in [("there", true), (RemoteDecoy.fileName, false)] {
            let model = DiffViewerModel(root: try line.url(""), path: name, staged: false) { _, _, _ in nil }
            await model.refresh()
            #expect(model.fileExists == exists, "\(name)")
        }
        _ = decoy
    }
}
