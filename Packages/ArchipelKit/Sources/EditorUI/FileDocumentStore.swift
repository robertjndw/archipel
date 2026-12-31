import AppKit
import Observation
import RemoteFolderKit
import UniformTypeIdentifiers

/// Owns the open text buffers so unsaved edits survive tab switches (the hosting SwiftUI view is
/// destroyed whenever its tab is not selected) and the same file shown in two panes shares one buffer.
///
/// Buffers are keyed by the file a path leads to, with symlinks resolved. Opened once through a
/// link and once directly, a file would otherwise get two buffers, and whichever saved last would
/// silently undo the other's edits.
///
/// Where a path on another machine leads only that machine knows, so there two spellings do get two
/// buffers. What the file has become is checked over there with every save, so the second one ends in
/// a conflict and undoes nothing.
@MainActor @Observable
public final class FileDocumentStore {
    /// The files with unsaved changes, each under the first path it was opened by that is still open. That is the
    /// path the user saw, and for a file inside a worktree it stays inside that worktree, which
    /// the resolved one need not.
    public private(set) var dirtyURLs: Set<URL> = []
    @ObservationIgnored private var buffers: [URL: TextBuffer] = [:]
    /// Every path a buffer was asked for, mapped to the buffer's key. Remembered rather than
    /// resolved again on each lookup: the answer changes when the file is deleted or a link is
    /// repointed, and a buffer that can no longer be found can be neither saved nor closed.
    @ObservationIgnored private var keys: [URL: URL] = [:]
    @ObservationIgnored private let recovery: FileRecovery?

    /// Without `recovery`, unsaved edits are lost in a crash.
    public init(recovery: FileRecovery? = nil) {
        self.recovery = recovery
    }

    /// Opens the files whose unsaved text an earlier run left behind, each with that text as its unsaved
    /// edits, and returns their paths. If the file on disk has changed since, that is handled like any
    /// other change from outside.
    ///
    /// A copy that `canShow` rejects stays on disk for a later start. Without a tab the user couldn't look
    /// at the edits, only save or lose them when quitting.
    public func restoreUnsaved(where canShow: (URL) -> Bool = { _ in true }) -> [URL] {
        guard let recovery else { return [] }
        return recovery.copies().compactMap { copy in
            let opened = Self.standardized(copy.url)
            guard buffers[copy.fileURL] == nil, canShow(opened) else { return nil }
            // Not resolved again: the edits belong to this file, even if the path leads elsewhere by now.
            keys[opened] = copy.fileURL
            let buffer = makeBuffer(opened, key: copy.fileURL)
            buffer.restore(copy)
            // A file on another machine is read once a tab shows it.
            if !buffer.isRemote { Task { await buffer.reload() } }
            return opened
        }
    }

    /// For quitting. The user has already been asked about unsaved edits, so the next start must not bring
    /// back what they chose not to save.
    public func forgetRecovered() {
        for buffer in buffers.values { buffer.dropRecoveryCopy() }
        recovery?.finish()
    }

    public func isDirty(_ url: URL) -> Bool {
        // Read before anything else so an observer is registered even while nothing is dirty.
        let dirty = dirtyURLs
        guard !dirty.isEmpty, let buffer = buffers[key(for: url)] else { return false }
        return dirty.contains(buffer.url)
    }

    /// The files whose text is on its way to another machine. They count as dirty until it confirms.
    public var savingURLs: Set<URL> {
        let dirty = dirtyURLs
        guard !dirty.isEmpty else { return [] }
        return Set(buffers.values.filter { dirty.contains($0.url) && $0.isSaving }.map(\.url))
    }

    /// Does nothing when the file is not open or has no unsaved changes. Throws without writing when
    /// the file changed on disk underneath the edits and the user has not chosen to overwrite it.
    ///
    /// Saving to another machine only starts here. The file stays dirty until that is done, and what
    /// goes wrong shows in the editor. Whoever has to know uses `saveAndWait`.
    public func save(_ url: URL) throws {
        try buffers[key(for: url)]?.save()
    }

    /// Like `save`, and returns once the file is saved wherever it is. Cancelling the task does not
    /// stop a save.
    public func saveAndWait(_ url: URL) async throws {
        guard let buffer = buffers[key(for: url)] else { return }
        if buffer.isRemote { try await buffer.saveRemotely() } else { try buffer.save() }
    }

    /// Saves every dirty buffer it can, then reports the first failure. Before quitting, wait for this.
    public func saveAllAndWait() async throws {
        let dirty = buffers.values.filter { dirtyURLs.contains($0.url) }.sorted { $0.url.path < $1.url.path }
        // All at once, or every file would add a round trip.
        let saves = dirty.map { buffer in
            Task { if buffer.isRemote { try await buffer.saveRemotely() } else { try buffer.save() } }
        }
        var firstError: (any Error)?
        for save in saves {
            if case .failure(let error) = await save.result { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    /// Saves every dirty buffer it can, then reports the first failure. A file on another machine is
    /// one, since nothing is saved there yet: the caller could be about to quit.
    public func saveAll() throws {
        var firstError: Error?
        let dirty = buffers.values.filter { dirtyURLs.contains($0.url) }
        for buffer in dirty.sorted(by: { $0.url.path < $1.url.path }) {
            do {
                try buffer.save()
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
        if let pending = dirty.first(where: \.isRemote) { throw SaveUnderWayError(fileName: pending.name) }
    }

    /// Reverts the buffer to what is on disk.
    public func discardChanges(_ url: URL) {
        buffers[key(for: url)]?.discardChanges()
    }

    /// The app calls this when the last tab showing `url` closes. The buffer goes with the last
    /// path it was opened by: tabs that reached the same file another way are still using it.
    public func close(_ url: URL) {
        let closed = Self.standardized(url)
        let key = keys.removeValue(forKey: closed) ?? key(for: url)
        guard let buffer = buffers[key] else { return }
        // Sorted so the same tabs always leave the buffer under the same name.
        if let survivor = keys.lazy.filter({ $0.value == key }).map(\.key).min(by: { $0.path < $1.path }) {
            // The buffer is reported under the path it goes by. Left on one no tab shows, the quit
            // prompt would name a file the user cannot find, and `forget` could not find the buffer
            // by that path once the link behind it is deleted.
            if buffer.url == closed {
                let wasDirty = dirtyURLs.remove(closed) != nil
                buffer.url = survivor
                if wasDirty { dirtyURLs.insert(survivor) }
            }
            return
        }
        buffers[key] = nil
        buffer.close()
        dirtyURLs.remove(buffer.url)
    }

    /// For a file that is gone for good, such as one in a worktree that was just deleted. Unlike
    /// `close` this takes the buffer whatever other paths still lead to it: left behind, its edits
    /// could never be saved, and would fail every Save All and be asked about at every quit.
    public func forget(_ url: URL) {
        let key = key(for: url)
        keys = keys.filter { $0.value != key }
        guard let buffer = buffers.removeValue(forKey: key) else { return }
        buffer.close()
        dirtyURLs.remove(buffer.url)
    }

    /// Whether both paths lead to the same buffer, which two different paths do when one of them
    /// goes through a symlink.
    public func sharesBuffer(_ first: URL, _ second: URL) -> Bool {
        key(for: first) == key(for: second)
    }

    func buffer(for url: URL) -> TextBuffer {
        let opened = Self.standardized(url)
        let key = key(for: opened)
        keys[opened] = key
        return buffers[key] ?? makeBuffer(opened, key: key)
    }

    private func makeBuffer(_ opened: URL, key: URL) -> TextBuffer {
        let buffer = TextBuffer(url: opened, fileURL: key, recovery: recovery) { [weak self] isDirty in
            // Looked up rather than captured: `close` moves the buffer to another path when the
            // one it was opened by goes away first.
            guard let self, let shown = buffers[key]?.url else { return }
            if isDirty { dirtyURLs.insert(shown) } else { dirtyURLs.remove(shown) }
        }
        buffers[key] = buffer
        return buffer
    }

    private func key(for url: URL) -> URL {
        let standardized = Self.standardized(url)
        return keys[standardized] ?? (standardized.isRemote ? standardized : standardized.resolvingSymlinksInPath())
    }

    /// Never looks at this Mac's disk for a path on another machine.
    private static func standardized(_ url: URL) -> URL {
        guard url.isRemote else { return url.standardizedFileURL }
        return (RemotePath(url) ?? RemotePath(pathOfURL: url.path(percentEncoded: false)))?.url(isDirectory: false) ?? url
    }
}

/// What `saveAll` throws for a file it can't wait for.
struct SaveUnderWayError: LocalizedError, Equatable {
    var fileName: String

    var errorDescription: String? {
        String(localized: "\(fileName) is still being saved on its machine.")
    }
}

/// One open file: its text, undo history, on-disk format and the bookkeeping that tells an
/// external change apart from our own save.
@MainActor @Observable
final class TextBuffer: NSObject, NSTextStorageDelegate {
    enum State: Equatable {
        case loading
        case text
        case preview
        case missing
        case unreadable(String)
        /// Nothing could be loaded yet because its machine didn't answer.
        case unreachable(String)
        case tooLarge(Int64)
        /// Text whose longest line is this many UTF-16 units, over `maximumLineLength`.
        case lineTooLong(Int)
        case binary
    }

    enum Conflict: Equatable {
        case changed, deleted
    }

    nonisolated static let maximumTextSize: Int64 = 5_000_000
    /// TextKit lays out a whole line at once, even where the editor wraps it, on the main thread, each
    /// time a view shows it. A minified bundle on one line would hang every tab switch. Well above
    /// the few thousand characters of a long line in ordinary source or a lock file. Counted in
    /// UTF-16 units, the characters TextKit lays out, so CJK text is not refused at a third of it.
    nonisolated static let maximumLineLength = 50_000

    /// The path the file was first opened by that a tab still shows, for showing and for
    /// `FileDocumentStore.dirtyURLs`.
    fileprivate(set) var url: URL
    /// The file itself, with the symlinks of `url` resolved when it was opened. Everything that
    /// touches the disk goes here. Going through `url` would follow a link as it is now: once that
    /// link is deleted or repointed, a save from a tab showing the real file would report the file
    /// as deleted, or write to wherever the link leads today.
    let fileURL: URL
    let grammar: String?
    private(set) var state = State.loading
    /// Also while a save to another machine is under way: until it confirms, the text here is the
    /// only copy known to exist.
    private(set) var isDirty = false
    private(set) var isSaving = false
    /// Set when the file changed on disk while the buffer had unsaved edits.
    private(set) var conflict: Conflict?
    var saveError: String?
    /// The last save failed because the text no longer fits the file's legacy encoding, which only
    /// saving in another encoding gets out of.
    private(set) var saveFailedOnEncoding = false
    /// The last save failed because the file on this Mac is read-only. Only the user can say that it
    /// may be replaced all the same.
    private(set) var saveFailedOnReadOnly = false
    /// The machine never said how the last save went, so `saveError` is not about a failure. The next
    /// look at the file tells.
    private(set) var isSaveUnconfirmed = false
    /// The unsaved edits come from an earlier run of the app, and the user hasn't dealt with them yet.
    var isRestored = false
    /// Bumped by every save the conflict refuses, so the conflict bar can draw the eye to itself.
    private(set) var refusedSaveCount = 0
    /// Bumped whenever the text or the file changed other than by typing, for views that reload
    /// themselves (Quick Look, the Markdown preview).
    private(set) var revision = 0
    /// Markdown shown rendered instead of as source. Kept on the buffer so it survives tab switches.
    var showsPreview = false

    @ObservationIgnored let textStorage = NSTextStorage()
    @ObservationIgnored let undoManager = UndoManager()
    /// The size the text is drawn at. Kept here because the views of a buffer share its text storage,
    /// which carries the font.
    @ObservationIgnored private(set) var metrics = EditorMetrics.actualSize
    @ObservationIgnored private(set) var format = TextFileFormat()
    @ObservationIgnored private(set) var indentation = IndentationStyle.tab
    /// Where views left off, so switching tabs away and back lands in the same place.
    @ObservationIgnored var savedScrollOrigin: NSPoint?
    @ObservationIgnored var savedSelection: [NSValue]?
    @ObservationIgnored var savedPreviewOffset: CGFloat?

    /// Goes up with every text change, whether typed, undone or reloaded. On the buffer and not the view, so
    /// highlighting can be reused by the next view.
    @ObservationIgnored private(set) var textVersion = 0
    /// The highlighting of the current text. The view is recreated on every tab switch, and highlighting a
    /// large file again leaves it plain for a noticeable moment. Nil after an edit until the next pass.
    @ObservationIgnored private(set) var highlightRuns: [HighlightRun]?

    @ObservationIgnored private var savedText = ""
    /// The user kept their edits over something on disk that has no text to compare with: a deleted
    /// file, or one that became binary or too large. The buffer then stays dirty whatever it holds.
    @ObservationIgnored private var differsFromUnknownDisk = false
    /// The user has said once that this read-only file may be overwritten.
    @ObservationIgnored private var overwritesReadOnly = false
    @ObservationIgnored private var fingerprint: FileFingerprint?
    @ObservationIgnored private var pendingDiskText: (text: String, format: TextFileFormat)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var watchCount = 0
    @ObservationIgnored private let onDirtyChange: (Bool) -> Void
    /// A buffer that lost its place in the store can still have a save under way, and must not report
    /// for the one that took its place.
    @ObservationIgnored private var isClosed = false

    @ObservationIgnored private let recovery: FileRecovery?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var hasRecoveryCopy = false
    /// Time of the first edit that is missing from the recovery copy.
    @ObservationIgnored private var unkeptSince: ContinuousClock.Instant?
    /// Set while the text comes from a recovery copy and the version it was edited from hasn't been read
    /// from disk. `savedText` is empty then.
    @ObservationIgnored private var recovered: Recovered?

    private struct Recovered {
        /// Of the version the edits were made to.
        var originalDigest: String?
    }

    /// A copy is written once typing pauses, but no later than `longestRecoveryDelay` after the first edit.
    static let recoveryPause = Duration.seconds(1)
    static let longestRecoveryDelay = Duration.seconds(5)

    /// What is on the other machine, for a file there. `fingerprint` is then unused.
    @ObservationIgnored private var remoteFingerprint: RemoteFiles.Fingerprint?
    /// What Quick Look shows of a file on another machine.
    private var download: RemoteDownload?
    @ObservationIgnored private let check = RemoteCheck()
    @ObservationIgnored private var lastSave: Task<Void, any Error>?
    @ObservationIgnored private var pendingSaves = 0 {
        didSet { if isSaving != (pendingSaves > 0) { isSaving = pendingSaves > 0 } }
    }
    /// Texts whose save never got an answer. Finding one of them over there is no conflict.
    @ObservationIgnored private var unconfirmedTexts: [String] = []
    /// The text the user went back to while a save was under way.
    @ObservationIgnored private var discardedTo: String?
#if DEBUG
    /// Preview samples have no file behind them, so a reload would only turn them into "missing".
    @ObservationIgnored fileprivate var isPreviewSample = false
#endif

    init(url: URL, fileURL: URL? = nil, recovery: FileRecovery? = nil, onDirtyChange: @escaping (Bool) -> Void) {
        self.url = url
        self.fileURL = fileURL ?? url
        self.recovery = recovery
        self.onDirtyChange = onDirtyChange
        grammar = SourceLanguage.grammar(forFileName: url.lastPathComponent)
        super.init()
        textStorage.delegate = self
    }

    var name: String { url.lastPathComponent }
    var text: String { textStorage.string }
    var isMarkdown: Bool { grammar == "markdown" }
    /// Regardless of the user's setting, see `LineWrapping`.
    var alwaysWrapsLines: Bool { LineWrapping.isAlwaysOn(for: url) }
    var isRemote: Bool { fileURL.isRemote }
    /// The file for Quick Look, on this Mac in any case. Nil for a remote one that isn't there yet.
    var previewURL: URL? { isRemote ? download?.file : fileURL }
    /// What `State.tooLarge` is over.
    var sizeLimit: Int64 { isRemote ? Int64(Self.remoteLimit(for: fileURL)) : Self.maximumTextSize }

    func use(_ metrics: EditorMetrics) {
        guard metrics !== self.metrics else { return }
        savedScrollOrigin?.y *= metrics.lineHeight / self.metrics.lineHeight
        self.metrics = metrics
        textStorage.setAttributes(metrics.textAttributes, range: NSRange(location: 0, length: textStorage.length))
    }

    // MARK: Watching

    /// Views call this while they are visible; the buffer watches the file as long as one does.
    func beginWatching() {
        watchCount += 1
        guard watcher == nil, !isRemote else { return }
        let watcher = FileWatcher(url: fileURL) { [weak self] in
            Task { await self?.reload() }
        }
        watcher.rearm()
        self.watcher = watcher
    }

    func endWatching() {
        watchCount = max(0, watchCount - 1)
        guard watchCount == 0 else { return }
        // It may be fetching megabytes that nobody will see. A text is small, and its edits are better
        // off when it is known what became of the file.
        if isRemote, state != .text { check.cancel() }
        watcher?.stop()
        watcher = nil
    }

    fileprivate func close() {
        isClosed = true
        dropRecoveryCopy()
        highlightRuns = nil
        check.cancel()
        watcher?.stop()
        watcher = nil
    }

    // MARK: Loading

    /// Reads the file if it changed since the last look. A clean buffer takes the new contents; a
    /// dirty one keeps the user's edits and raises a conflict instead.
    func reload() async {
#if DEBUG
        if isPreviewSample { return }
#endif
        if isRemote { return await check.run(isUrgent: true) { try await self.lookOnMachine() } }
        generation += 1
        let current = generation
        watcher?.rearm()
        let result = await Self.load(fileURL, unlessMatching: state == .loading ? nil : fingerprint)
        guard current == generation, let result else { return }
        fingerprint = result.fingerprint
        revision += 1
        show(result.content)
    }

    /// The regular look while a view shows the file. On another machine it is left out when the last
    /// ones failed.
    func poll() async {
        guard isRemote else { return await reload() }
#if DEBUG
        if isPreviewSample { return }
#endif
        await check.run(isUrgent: false) { try await self.lookOnMachine() }
    }

    private func show(_ content: Content) {
        switch content {
        case .text(let text, let format):
            if state == .text {
                // The same edit made on both sides leaves nothing to decide.
                if unconfirmedTexts.contains(text) || text == textStorage.string {
                    confirm(text, format: format)
                    return
                }
                if isOriginal(text) {
                    // Only the line endings, BOM or encoding changed. Taking them is what keeps the
                    // next save from quietly turning an agent's CRLF-to-LF rewrite back.
                    self.format = format
                    adoptOriginal(text)
                    conflict = nil
                    pendingDiskText = nil
                    differsFromUnknownDisk = false
                    updateDirty()
                    return
                }
                if isDirty {
                    pendingDiskText = (text, format)
                    conflict = .changed
                    return
                }
            }
            replaceFromDisk(text, format: format)
            state = .text
        case .other(let newState):
            if state == .text, isDirty {
                // The fingerprint above already describes this version, so the check at save time
                // will not notice it again. Without a conflict here the next save would replace
                // whatever the file has become with the edits, unasked.
                pendingDiskText = nil
                conflict = newState == .missing ? .deleted : .changed
                return
            }
            if state != newState { state = newState }
        }
    }

    /// Whether `text` is the version the unsaved edits were made to.
    private func isOriginal(_ text: String) -> Bool {
        guard let recovered else { return text == savedText }
        return recovered.originalDigest == FileRecovery.digest(of: text)
    }

    /// Takes `text` as the saved version, which the recovered edits can then be compared with.
    private func adoptOriginal(_ text: String) {
        guard recovered != nil else { return }
        recovered = nil
        savedText = text
        differsFromUnknownDisk = false
    }

    /// Takes the disk version, throwing away unsaved edits.
    func discardChanges() {
        // There is nothing to show in their place until the file is read.
        let isUnseen = recovered != nil && pendingDiskText == nil && conflict != .deleted
        if let pending = pendingDiskText {
            replaceFromDisk(pending.text, format: pending.format)
        } else if conflict == .deleted {
            replaceFromDisk("", format: format)
            state = .missing
        } else {
            if conflict == .changed || differsFromUnknownDisk {
                // The disk version could not be read as text (too large, binary), so there is nothing
                // to show yet. Forgetting the fingerprint makes the reload below look at the file
                // again instead of trusting that the buffer already matches it.
                fingerprint = nil
                remoteFingerprint = nil
            }
            replaceFromDisk(savedText, format: format)
            if isUnseen { state = .loading }
        }
        // A failed save was about edits that are gone now.
        saveError = nil
        saveFailedOnEncoding = false
        saveFailedOnReadOnly = false
        if pendingSaves > 0 { discardedTo = textStorage.string }
        Task { await reload() }
    }

    /// Dismisses a conflict; the next save overwrites the version on disk that raised it. A later
    /// change on disk no longer matches `fingerprint` and raises a new conflict.
    ///
    /// From here on the buffer is compared with that version. Compared with the one the edits were
    /// made to, undoing them would show an outdated text as saved.
    func keepChanges() {
        if let pending = pendingDiskText {
            savedText = pending.text
            differsFromUnknownDisk = false
        } else if conflict != nil {
            differsFromUnknownDisk = true
        }
        conflict = nil
        pendingDiskText = nil
        recovered = nil
        updateDirty()
    }

    private func replaceFromDisk(_ text: String, format: TextFileFormat) {
        pendingDiskText = nil
        conflict = nil
        differsFromUnknownDisk = false
        recovered = nil
        self.format = format
        savedText = text
        indentation = IndentationStyle.detect(in: text)
        if textStorage.string != text {
            // Only the changed middle is replaced, so views keep their scroll position.
            let (range, replacement) = CodeScrollView.changedRange(from: textStorage.string, to: text)
            textStorage.beginEditing()
            textStorage.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: metrics.textAttributes))
            textStorage.endEditing()
            revision += 1
        }
        // Undo steps recorded against the old text would corrupt the new one.
        undoManager.removeAllActions()
        updateDirty()
    }

    // MARK: Saving

    /// `encoding` overrides the file's own for this save and every later one, once it succeeds.
    /// A read-only file is only replaced after a save that asked for it.
    func save(encoding: (encoding: String.Encoding, hasBOM: Bool)? = nil, overwritingReadOnly: Bool = false) throws {
        if isRemote {
            Task { try? await saveRemotely(encoding: encoding) }
            return
        }
        guard state == .text, isDirty || conflict != nil else { return }
        do {
            try checkForExternalChange()
        } catch {
            refusedSaveCount += 1
            throw error
        }
        if overwritingReadOnly { overwritesReadOnly = true }
        do {
            let text = textStorage.string
            // Applied only after the external-change check, which can adopt the format a rewrite
            // on disk chose, so an encoding the user picked is not undone by a touch of the file.
            var written = format
            if let encoding {
                written.encoding = encoding.encoding
                written.hasBOM = encoding.hasBOM
            }
            let data = try written.encode(text)
            // Write through a symlink to its target rather than replacing the link with a file. The
            // file can have become a link since it was opened.
            let target = fileURL.resolvingSymlinksInPath()
            // Writing atomically only needs a folder that can be written to, and would replace a
            // locked file without a word.
            if !overwritesReadOnly, Darwin.access(target.path, F_OK) == 0, Darwin.access(target.path, W_OK) != 0 {
                throw ReadOnlyFileError(fileName: name)
            }
            var replacedFile = stat()
            let hasOtherLinks = stat(target.path, &replacedFile) == 0 && replacedFile.st_nlink > 1
            // A file with other links is written in place, and a power loss halfway would destroy both
            // versions. If no copy can be made first, it is replaced, which only costs it its links.
            if hasOtherLinks, recovery?.keepNow(recoveryCopy(of: text), original: recoveryOriginal) != false {
                hasRecoveryCopy = recovery != nil
                try Self.writeOver(target, with: data, permissions: replacedFile.st_mode & 0o7777, dropsEncoding: written.encoding != format.encoding)
            } else {
                try Self.replace(target, with: data, dropsEncoding: written.encoding != format.encoding)
            }
            format = written
            savedText = text
            // Recording what we just wrote is what keeps our own watcher from calling it a conflict.
            fingerprint = FileFingerprint(fileURL)
            recovered = nil
            // A reload that read the file before this write would put the old text back.
            generation += 1
            conflict = nil
            pendingDiskText = nil
            differsFromUnknownDisk = false
            saveError = nil
            saveFailedOnEncoding = false
            saveFailedOnReadOnly = false
            updateDirty()
        } catch {
            let isReadOnly = error is ReadOnlyFileError
            // The bar has a button for it. The error itself also turns up where there is none.
            saveError = isReadOnly ? String(localized: "\(name) is read-only.") : error.localizedDescription
            saveFailedOnEncoding = error is TextFileFormat.EncodingError
            saveFailedOnReadOnly = isReadOnly
            throw error
        }
    }

    private static func replace(_ target: URL, with data: Data, dropsEncoding: Bool) throws {
        let permissions = try? FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
        // Held open, so the replaced file's tags and access list can still be read afterwards.
        let replaced = Darwin.open(target.path, O_RDONLY | O_CLOEXEC)
        defer { if replaced >= 0 { Darwin.close(replaced) } }
        try data.write(to: target, options: .atomic)
        if replaced >= 0 { copyMetadata(from: replaced, to: target, dropsEncoding: dropsEncoding) }
        if let permissions {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path)
        }
    }

    /// For a file with other hard links. Replacing it would leave those with the old text.
    private static func writeOver(_ target: URL, with data: Data, permissions: mode_t, dropsEncoding: Bool) throws {
        func failure() -> any Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Checked up front, because a full disk would only show once the old text is partly overwritten.
        if let free = try? target.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity, free < data.count {
            throw CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: target.path])
        }
        var descriptor = Darwin.open(target.path, O_RDWR | O_CLOEXEC)
        // Read-only, and the user agreed to overwrite it.
        if descriptor < 0, errno == EACCES {
            guard chmod(target.path, permissions | S_IRUSR | S_IWUSR) == 0 else { throw failure() }
            descriptor = Darwin.open(target.path, O_RDWR | O_CLOEXEC)
            let error = failure()
            chmod(target.path, permissions)
            if descriptor < 0 { throw error }
        }
        guard descriptor >= 0 else { throw failure() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        func write(_ data: Data) throws {
            try file.seek(toOffset: 0)
            try file.write(contentsOf: data)
            try file.truncate(atOffset: UInt64(data.count))
            try file.synchronize()
        }
        let old = try file.readToEnd() ?? Data()
        do {
            try write(data)
        } catch {
            try? write(old)
            throw error
        }
        if dropsEncoding { fremovexattr(descriptor, "com.apple.TextEncoding", 0) }
    }

    /// Finder tags, other extended attributes and the access list stay with the path, not with the
    /// file that was replaced. Whatever can't be copied is no reason to call the save failed.
    private static func copyMetadata(from replaced: Int32, to target: URL, dropsEncoding: Bool) {
        let written = Darwin.open(target.path, O_RDONLY | O_CLOEXEC)
        guard written >= 0 else { return }
        defer { Darwin.close(written) }
        fcopyfile(replaced, written, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
        // It names the encoding the text no longer has.
        if dropsEncoding { fremovexattr(written, "com.apple.TextEncoding", 0) }
    }

    /// For text that no longer fits a legacy encoding. Line endings stay as they are, and no BOM is
    /// added: a UTF-8 BOM trips up more tools than it helps.
    func saveAsUTF8() throws {
        try save(encoding: (.utf8, false))
    }

    /// The watcher only runs while a view shows the file, so a save from a hidden tab, Save All or
    /// quitting may be the first to notice an external change. Writing then would silently destroy
    /// it, so the save is refused until the user has answered the conflict bar.
    ///
    /// A pending conflict blocks the save as well. "Keep My Changes" clears it, and since
    /// `fingerprint` then already describes the version on disk the user agreed to overwrite, the
    /// next save goes through unless the file changed once more.
    private func checkForExternalChange() throws {
        let current = FileFingerprint(fileURL) ?? .missing
        // Text without a fingerprint is `discardChanges` waiting for its reload: what the buffer
        // shows is not what is on disk, so the disk has to be looked at before it is overwritten.
        var isUnchecked = fingerprint == nil
#if DEBUG
        // Preview samples never have a fingerprint, and nothing on disk to protect.
        if isPreviewSample { isUnchecked = false }
#endif
        if isUnchecked || (fingerprint != nil && current != fingerprint) {
            self.fingerprint = current
            let disk = current.exists ? Self.readText(fileURL, fingerprint: current) : nil
            if !current.exists {
                pendingDiskText = nil
                conflict = .deleted
            } else if let disk, isOriginal(disk.text) || disk.text == textStorage.string {
                // Touched, or rewritten with the same contents or the same edit: nothing would be lost,
                // as long as the save keeps whatever line endings or encoding the rewrite chose.
                format = disk.format
                adoptOriginal(disk.text)
                pendingDiskText = nil
                conflict = nil
            } else {
                // A version the editor would refuse to open is no text to offer for Reload; without
                // one, Reload reads the file again and shows why it can't be edited.
                pendingDiskText = disk.flatMap { TextSniffer.longestLineLength($0.text) <= Self.maximumLineLength ? $0 : nil }
                conflict = .changed
            }
        }
        if let conflict { throw SaveConflictError(fileName: name, conflict: conflict) }
    }

    /// No long-line refusal here: the text is compared with what the buffer saved, and a long line
    /// the user saved themselves has to compare equal.
    private nonisolated static func readText(_ url: URL, fingerprint: FileFingerprint) -> (text: String, format: TextFileFormat)? {
        guard !fingerprint.isDirectory, fingerprint.size <= maximumTextSize, let data = try? Data(contentsOf: url) else { return nil }
        return TextSniffer.decodeWithFormat(data)
    }

    // MARK: On another machine

    /// Saves once the saves before it are done. Edits made in the meantime are not part of it and
    /// stay dirty. Cancelling the caller leaves the save alone.
    ///
    /// Whether the file is still the one the edits were made to is checked by the machine, right
    /// before it puts the new one in place.
    func saveRemotely(encoding: (encoding: String.Encoding, hasBOM: Bool)? = nil) async throws {
        guard pendingSaves > 0 || (state == .text && (hasEdits || conflict != nil)) else { return }
        let previous = lastSave
        pendingSaves += 1
        updateDirty()
        let save = Task {
            defer {
                pendingSaves -= 1
                if pendingSaves == 0 { discardedTo = nil }
                updateDirty()
            }
            _ = await previous?.result
            try await replaceOnMachine(encoding: encoding)
        }
        lastSave = save
        try await save.value
    }

    private func replaceOnMachine(encoding: (encoding: String.Encoding, hasBOM: Bool)?) async throws {
        guard state == .text, hasEdits || conflict != nil else { return }
        // A look that is under way may have read the file before this save and would bring that back.
        generation += 1
        let text = textStorage.string
        do {
            if let conflict { throw SaveConflictError(fileName: name, conflict: conflict) }
            // More than once only when the file was touched without anything to lose, see `lookBeforeSaving`.
            for _ in 0..<3 {
                var written = format
                if let encoding {
                    written.encoding = encoding.encoding
                    written.hasBOM = encoding.hasBOM
                }
                let data = try written.encode(text)
                if let expected = remoteFingerprint {
                    do {
                        remoteFingerprint = try await RemoteFiles.write(data, to: fileURL, expecting: expected)
                        return confirm(text, format: written)
                    } catch RemoteFiles.Failure.changed {
                        // Shown as a conflict below, unless it is none.
                    }
                }
                try await lookBeforeSaving()
            }
            throw RemoteFiles.Failure.changed
        } catch let error as SaveConflictError {
            refusedSaveCount += 1
            throw error
        } catch {
            if case RemoteFiles.Failure.unconfirmed = error {
                isSaveUnconfirmed = true
                if !unconfirmedTexts.contains(text) { unconfirmedTexts.append(text) }
                saveError = String(localized: "The machine didn't confirm the save. Your edits are kept here, and Archipel checks again once it answers.")
            } else {
                isSaveUnconfirmed = false
                saveError = error.localizedDescription
            }
            saveFailedOnEncoding = error is TextFileFormat.EncodingError
            throw error
        }
    }

    /// The remote part of `checkForExternalChange`: finds out what the file has become. Throws when the
    /// save would destroy something.
    private func lookBeforeSaving() async throws {
        let reading = try await RemoteFiles.read(fileURL, limit: Int(Self.maximumTextSize))
        pendingDiskText = nil
        switch reading {
        case .contents(let data, let fingerprint):
            remoteFingerprint = fingerprint
            let disk = TextSniffer.decodeWithFormat(data)
            // By bytes: equal strings can still differ in how an accent is written.
            let known = (recovered == nil ? [savedText] : []) + unconfirmedTexts
            if let disk, known.contains(where: { $0.utf8.elementsEqual(disk.text.utf8) }) || (recovered != nil && isOriginal(disk.text)) {
                // Rewritten with the same contents, or an earlier save that did arrive.
                adoptOriginal(disk.text)
                savedText = disk.text
                format = disk.format
                return
            }
            pendingDiskText = disk.flatMap { TextSniffer.longestLineLength($0.text) <= Self.maximumLineLength ? $0 : nil }
            conflict = .changed
        case .tooLarge(_, let fingerprint), .unchanged(let fingerprint):
            remoteFingerprint = fingerprint
            conflict = .changed
        case .notAFile(let fingerprint):
            remoteFingerprint = fingerprint
            conflict = fingerprint.kind == .missing ? .deleted : .changed
        }
        if let conflict { throw SaveConflictError(fileName: name, conflict: conflict) }
    }

    /// `text` is known to be what the machine has.
    private func confirm(_ text: String, format: TextFileFormat) {
        self.format = format
        savedText = text
        recovered = nil
        generation += 1
        conflict = nil
        pendingDiskText = nil
        differsFromUnknownDisk = false
        saveError = nil
        saveFailedOnEncoding = false
        saveFailedOnReadOnly = false
        isSaveUnconfirmed = false
        unconfirmedTexts = []
        // Discarded while it was on its way, which could not be stopped any more. What is over there
        // now is what a discarded file shows, unless the user went on typing.
        if let discardedTo, textStorage.string == discardedTo { replaceFromDisk(text, format: format) }
        discardedTo = nil
        updateDirty()
    }

    private func lookOnMachine() async throws {
        while pendingSaves > 0, let lastSave { _ = await lastSave.result }
        generation += 1
        let current = generation
        let isLoaded = switch state {
        case .loading, .unreachable: false
        default: true
        }
        let result: RemoteContent
        do {
            result = try await Self.loadRemotely(fileURL, unless: isLoaded ? remoteFingerprint : nil)
        } catch {
            guard current == generation else { return }
            // Stopped because nobody was looking any more, which says nothing about the machine.
            if Task.isCancelled { throw error }
            switch error {
            case RemoteFiles.Failure.changedWhileReading:
                break
            case RemoteFiles.Failure.notReadable, is RemoteFolderError:
                // Edits stay on screen. A save says the same.
                if !hasEdits {
                    remoteFingerprint = nil
                    if state != .unreadable(error.localizedDescription) { state = .unreadable(error.localizedDescription) }
                }
            default:
                // What was loaded before stays, and can be edited without the machine.
                if !isLoaded, state != .unreachable(error.localizedDescription) { state = .unreachable(error.localizedDescription) }
            }
            throw error
        }
        guard current == generation else { return }
        switch result {
        case .unchanged(let fingerprint):
            remoteFingerprint = fingerprint
        case .changed(let content, let fingerprint, let download):
            remoteFingerprint = fingerprint
            self.download = download
            revision += 1
            show(content)
        }
        settleUnconfirmedSave()
    }

    /// After a look that found something other than the text whose save got no answer; `confirm` has
    /// dealt with the rest. The text can still arrive late, and is recognised then as well.
    private func settleUnconfirmedSave() {
        guard isSaveUnconfirmed else { return }
        isSaveUnconfirmed = false
        // Not again when it was dismissed. A conflict has a bar of its own, which says what to do.
        guard saveError != nil else { return }
        saveError = conflict == nil ? String(localized: "The connection was lost, and the machine still has the old version. Save again.") : nil
    }

    private enum RemoteContent {
        case unchanged(RemoteFiles.Fingerprint)
        case changed(Content, RemoteFiles.Fingerprint, RemoteDownload?)
    }

    private nonisolated static func remoteLimit(for url: URL) -> Int {
        isPreviewable(url) ? RemoteDownload.maximumSize : Int(maximumTextSize)
    }

    @concurrent
    private nonisolated static func loadRemotely(_ url: URL, unless known: RemoteFiles.Fingerprint?) async throws -> RemoteContent {
        let isPreviewable = isPreviewable(url)
        // The rest of those is text as often as not, see `isTextInMediaClothing`.
        let isSurelyPreviewed = isPreviewable && isRenderedEvenAsText(url)
        var reading = try await RemoteFiles.read(url, limit: isSurelyPreviewed ? RemoteDownload.maximumSize : Int(maximumTextSize), unless: known)
        if isPreviewable, !isSurelyPreviewed, case .tooLarge(let head, _) = reading, TextSniffer.isBinary(head) {
            reading = try await RemoteFiles.read(url, limit: RemoteDownload.maximumSize)
        }
        switch reading {
        case .unchanged(let fingerprint):
            return .unchanged(fingerprint)
        case .notAFile(let fingerprint):
            let state: State = switch fingerprint.kind {
            case .missing: .missing
            case .folder: .unreadable(String(localized: "This is a folder."))
            default: .unreadable(String(localized: "This isn't a regular file."))
            }
            return .changed(.other(state), fingerprint, nil)
        case .tooLarge(_, let fingerprint):
            return .changed(.other(.tooLarge(fingerprint.size)), fingerprint, nil)
        case .contents(let data, let fingerprint):
            if isPreviewable, isSurelyPreviewed || TextSniffer.isBinary(data) {
                do {
                    return .changed(.other(.preview), fingerprint, try RemoteDownload(data, name: url.lastPathComponent))
                } catch {
                    return .changed(.other(.unreadable(error.localizedDescription)), fingerprint, nil)
                }
            }
            return .changed(content(of: data), fingerprint, nil)
        }
    }

    // MARK: Editing

    /// An undo step recorded at another zoom brings its text back in that size.
    nonisolated func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), range.length > 0 else { return }
        MainActor.assumeIsolated {
            var isUniform = true
            self.textStorage.enumerateAttribute(.font, in: range) { font, _, stop in
                if font as? NSFont != metrics.font { isUniform = false; stop.pointee = true }
            }
            if !isUniform { self.textStorage.setAttributes(metrics.textAttributes, range: range) }
        }
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            textVersion += 1
            highlightRuns = nil
            updateDirty()
        }
    }

    /// Stores the runs found for `version` of the text. Ignored if the text has changed since, because the
    /// offsets would be wrong.
    func keep(_ runs: [HighlightRun], for version: Int) {
        guard version == textVersion, !isClosed else { return }
        highlightRuns = runs
    }

    private func updateDirty() {
        // Runs on every keystroke. Most edits change the length, which settles it without comparing
        // the whole bridged string; utf16.count of the native saved text is cached after the first call.
        let dirty = pendingSaves > 0 || hasEdits
        if !dirty, isRestored { isRestored = false }
        updateRecoveryCopy(isDirty: dirty)
        guard dirty != isDirty else { return }
        isDirty = dirty
        if !isClosed { onDirtyChange(dirty) }
    }

    private var hasEdits: Bool {
        state == .text || state == .loading
            ? differsFromUnknownDisk || textStorage.length != savedText.utf16.count || textStorage.string != savedText
            : false
    }

    // MARK: Recovery

    /// Takes the text of an earlier run as unsaved edits. The file itself hasn't been read yet.
    fileprivate func restore(_ copy: FileRecovery.Copy) {
        state = .text
        format = copy.format
        recovered = Recovered(originalDigest: copy.originalDigest)
        // The file may have changed, so saving has to check it first.
        differsFromUnknownDisk = true
        hasRecoveryCopy = true
        isRestored = true
        indentation = IndentationStyle.detect(in: copy.text)
        textStorage.setAttributedString(NSAttributedString(string: copy.text, attributes: metrics.textAttributes))
        updateDirty()
    }

    /// Runs with every edit.
    private func updateRecoveryCopy(isDirty: Bool) {
        guard recovery != nil, !isClosed else { return }
        guard isDirty else { return dropRecoveryCopy() }
        let now = ContinuousClock.now
        let first = unkeptSince ?? now
        unkeptSince = first
        let deadline = min(now + Self.recoveryPause, first + Self.longestRecoveryDelay)
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self, self.isDirty else { return }
            unkeptSince = nil
            hasRecoveryCopy = true
            recovery?.keep(recoveryCopy(of: text), original: recoveryOriginal)
        }
    }

    fileprivate func dropRecoveryCopy() {
        recoveryTask?.cancel()
        recoveryTask = nil
        unkeptSince = nil
        guard hasRecoveryCopy else { return }
        hasRecoveryCopy = false
        recovery?.remove(fileURL)
    }

    private func recoveryCopy(of text: String) -> FileRecovery.Copy {
        FileRecovery.Copy(url: url, fileURL: fileURL, text: text, originalDigest: recovered?.originalDigest, format: format)
    }

    /// The version the edits were made to. Nil when only its digest is known, or nothing at all.
    private var recoveryOriginal: String? {
        differsFromUnknownDisk ? nil : savedText
    }

    // MARK: Disk

    private enum Content {
        case text(String, TextFileFormat)
        case other(State)
    }

    @concurrent
    private nonisolated static func load(_ url: URL, unlessMatching previous: FileFingerprint?) async -> (content: Content, fingerprint: FileFingerprint)? {
        guard let fingerprint = FileFingerprint(url) else {
            return previous == nil || previous?.exists == true ? (.other(.missing), .missing) : nil
        }
        if fingerprint == previous { return nil }
        if fingerprint.isDirectory { return (.other(.unreadable(String(localized: "This is a folder."))), fingerprint) }
        if isPreviewable(url), !isTextInMediaClothing(url) { return (.other(.preview), fingerprint) }
        if fingerprint.size > maximumTextSize { return (.other(.tooLarge(fingerprint.size)), fingerprint) }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return (.other(.unreadable(error.localizedDescription)), fingerprint)
        }
        return (content(of: data), fingerprint)
    }

    private nonisolated static func content(of data: Data) -> Content {
        guard let decoded = TextSniffer.decodeWithFormat(data) else { return .other(.binary) }
        let longest = TextSniffer.longestLineLength(decoded.text)
        if longest > maximumLineLength { return .other(.lineTooLong(longest)) }
        return .text(decoded.text, decoded.format)
    }

    /// Types Quick Look renders better than a text view. SVG and XBM are images to UTType but their
    /// source is what gets edited (an XBM is a C header), so they stay text.
    nonisolated static func isPreviewable(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension), !sourceImageTypes.contains(type.identifier) else { return false }
        let previewable: [UTType] = [.image, .pdf, .audiovisualContent, .font, .threeDContent, .presentation, .spreadsheet, .rtf, .rtfd]
        let documents = ["org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc", "com.apple.iwork.pages.sffpages"]
        return previewable.contains { type.conforms(to: $0) } || documents.contains(type.identifier)
    }

    private nonisolated static let sourceImageTypes: Set<String> = [UTType.svg.identifier, "public.xbitmap-image"]

    /// The extension often promises more than the file holds. `.ts` and `.mts` are MPEG transport
    /// streams to UTType but in a repo they are almost always TypeScript, a PEM `server.key` counts
    /// as a Keynote presentation, and `.obj`, `.ply`, `.stl`, `.dae` and `.usda` models are plain
    /// text more often than not. So look at the bytes: the real binary formats are full of NULs.
    ///
    /// Not for the types of `isRenderedEvenAsText`.
    nonisolated static func isTextInMediaClothing(_ url: URL) -> Bool {
        guard UTType(filenameExtension: url.pathExtension) != nil, !isRenderedEvenAsText(url),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: TextSniffer.sniffLength) else { return false }
        return !TextSniffer.isBinary(head)
    }

    /// Images, PDFs, fonts and RTF can pass for text in their first few kilobytes (a PDF or RTF
    /// header, an ASCII PPM) and are still better off in Quick Look.
    private nonisolated static func isRenderedEvenAsText(_ url: URL) -> Bool {
        let types: [UTType] = [.image, .pdf, .font, .rtf]
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return types.contains { type.conforms(to: $0) }
    }
}

struct ReadOnlyFileError: LocalizedError, Equatable {
    var fileName: String

    var errorDescription: String? {
        String(localized: "\(fileName) is read-only. Open it and choose Save, then Overwrite.")
    }
}

struct SaveConflictError: LocalizedError, Equatable {
    var fileName: String
    var conflict: TextBuffer.Conflict

    var errorDescription: String? {
        switch conflict {
        case .changed:
            String(localized: "\(fileName) changed on disk. Open it and choose Reload or Keep My Changes, then save again.")
        case .deleted:
            String(localized: "\(fileName) was deleted on disk. Open it and choose Keep My Changes to save it anyway.")
        }
    }
}

#if DEBUG
extension TextBuffer {
    /// A buffer in the given state without touching the disk. `edit` is appended after loading, so
    /// the buffer is dirty, which is what the conflict bar needs to show.
    static func previewSample(
        url: URL,
        text: String = "",
        state: State = .text,
        edit: String? = nil,
        conflict: Conflict? = nil,
        saveError: String? = nil,
        saveFailedOnEncoding: Bool = false,
        saveFailedOnReadOnly: Bool = false,
        isSaveUnconfirmed: Bool = false
    ) -> TextBuffer {
        let buffer = TextBuffer(url: url) { _ in }
        buffer.isPreviewSample = true
        buffer.replaceFromDisk(text, format: TextFileFormat())
        buffer.state = state
        if let edit {
            buffer.textStorage.append(NSAttributedString(string: edit, attributes: buffer.metrics.textAttributes))
        }
        buffer.conflict = conflict
        buffer.saveError = saveError
        buffer.saveFailedOnEncoding = saveFailedOnEncoding
        buffer.saveFailedOnReadOnly = saveFailedOnReadOnly
        buffer.isSaveUnconfirmed = isSaveUnconfirmed
        return buffer
    }
}
#endif

/// Enough of `stat` to tell whether a file changed, including being replaced by a rename.
struct FileFingerprint: Equatable, Sendable {
    var exists = true
    var isDirectory = false
    var size: Int64 = 0
    var inode: UInt64 = 0
    var modified = timespec()

    static let missing = FileFingerprint(exists: false)

    init(exists: Bool) {
        self.exists = exists
    }

    /// Nil when there is no such file on this Mac, which includes every file on another machine.
    init?(_ url: URL) {
        guard !url.isRemote else { return nil }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        size = Int64(info.st_size)
        inode = UInt64(info.st_ino)
        modified = info.st_mtimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.exists == rhs.exists && lhs.isDirectory == rhs.isDirectory && lhs.size == rhs.size && lhs.inode == rhs.inode
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
    }
}
