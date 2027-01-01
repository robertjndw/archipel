import AppKit
import GitKit
import RemoteFolderKit
import SwiftUI
import Synchronization
import UISupport

/// Diff of one changed file in a git checkout, side by side or inline.
/// staged true: HEAD vs index. staged false: index vs working tree (an untracked file is all-added).
public struct DiffViewer: View {
    private let root: URL
    private let path: String
    private let staged: Bool
    private let review: DiffReview?
    private let onOpenFile: ((URL) -> Void)?
    private let kept: (store: DiffViewerStore, tab: UUID)?

    /// `onOpenFile` adds an Open File button to the header. Leave it nil to hide the button,
    /// e.g. where there is no editor to open.
    public init(root: URL, path: String, staged: Bool, onOpenFile: ((URL) -> Void)? = nil) {
        self.root = root
        self.path = path
        self.staged = staged
        review = nil
        self.onOpenFile = onOpenFile
        kept = nil
    }

    /// A diff the user can comment on line by line. Comments go to `comments` under `root`, and the
    /// header lists every comment of the worktree with a control that calls `onSend` with the chosen
    /// target. Sending is the app's job: format with `ReviewPrompt`, deliver, then clear the store.
    /// `onOpenComment` makes the listed comments buttons; see `DiffReveal` for showing the line.
    ///
    /// `tab` names the tab the diff is in, and `store` keeps what it shows while another tab is
    /// selected. Without them it starts at the top every time.
    public init(
        root: URL,
        path: String,
        staged: Bool,
        comments: ReviewCommentStore,
        targets: [ReviewTarget],
        onSend: @escaping (ReviewTarget.ID) -> Void,
        onOpenComment: ((ReviewComment) -> Void)? = nil,
        onOpenFile: ((URL) -> Void)? = nil,
        tab: UUID? = nil,
        store: DiffViewerStore? = nil
    ) {
        self.root = root
        self.path = path
        self.staged = staged
        review = DiffReview(store: comments, targets: targets, onSend: onSend, onOpen: onOpenComment)
        self.onOpenFile = onOpenFile
        kept = if let store, let tab { (store, tab) } else { nil }
    }

    public var body: some View {
        DiffViewerHost(root: root, path: path, staged: staged, review: review, onOpenFile: onOpenFile, kept: kept)
            .id(DiffKey(root: root, path: path, staged: staged, tab: kept?.tab))
    }

    private struct DiffKey: Hashable {
        var root: URL
        var path: String
        var staged: Bool
        var tab: UUID?
    }
}

/// Holds the model for one diff. It is made on appear rather than in init because the parent rebuilds
/// this struct on every update, and a model made in init would be allocated each time and discarded.
private struct DiffViewerHost: View {
    let root: URL
    let path: String
    let staged: Bool
    let review: DiffReview?
    let onOpenFile: ((URL) -> Void)?
    let kept: (store: DiffViewerStore, tab: UUID)?
    @State private var model: DiffViewerModel?

    init(
        root: URL, path: String, staged: Bool, review: DiffReview?, onOpenFile: ((URL) -> Void)?, kept: (store: DiffViewerStore, tab: UUID)?
    ) {
        self.root = root
        self.path = path
        self.staged = staged
        self.review = review
        self.onOpenFile = onOpenFile
        self.kept = kept
    }

    var body: some View {
        Group {
            if let model {
                DiffViewerContent(model: model, review: review, onOpenFile: onOpenFile)
            } else {
                Color(nsColor: .textBackgroundColor)
            }
        }
        .onAppear {
            guard model == nil else { return }
            model = kept.map { $0.store.model(for: $0.tab, root: root, path: path, staged: staged) }
                ?? DiffViewerModel(root: root, path: path, staged: staged)
        }
    }
}

private struct DiffViewerContent: View {
    @Bindable var model: DiffViewerModel
    let review: DiffReview?
    let onOpenFile: ((URL) -> Void)?
    @AppStorage("EditorUI.diffPresentation") private var presentation: DiffPresentation = .sideBySide
    @AppStorage(LineWrapping.key) private var wrapsLines = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            DiffHeader(model: model, review: review, openFile: openFile, presentation: $presentation, showsAllLines: $model.showsAllLines)
            Divider()
            if let problem = model.connectionProblem {
                VStack(spacing: 0) {
                    InlineBar(systemImage: "network.slash", tint: .orange) {
                        Text("\(problem) These changes may be out of date.")
                    } actions: {}
                    Divider()
                }
                .motionTransition(.disclosure, reduced: .fadeIn)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: model.connectionProblem != nil)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: model.documentVersion, initial: true) {
            guard let review, let document = model.document else { return }
            review.store.follow(document, path: model.path, staged: model.staged, in: model.root)
        }
        // In the background as often as the sidebar and the Changes list, or the three would disagree.
        .refreshing(every: .seconds(3), inBackground: .seconds(10)) { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: RemoteFiles.didChange)) { change in
            if RemoteFiles.isAbout(change, model.root) { Task { await model.refresh() } }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            if model.root.isRemote { LateOrbitIndicator() } else { Color.clear }
        case .ready:
            if let document = model.document {
                DiffTextView(
                    document: document,
                    version: model.documentVersion,
                    presentation: presentation,
                    showsAllLines: model.showsAllLines,
                    wrapsLines: wrapsLines,
                    highlights: model.highlights,
                    commenting: commenting,
                    path: model.path,
                    viewState: model.viewState
                )
                .keepsHeldWidth(.leading)
            }
        case .noDifferences:
            ContentUnavailableView(
                "No Changes",
                systemImage: "checkmark.circle",
                description: Text(model.staged ? "Nothing staged for this file differs from the last commit." : "This file matches the staged version.")
            )
        case .binary:
            ContentUnavailableView("Binary File", systemImage: "doc.zipper", description: Text("Binary files can't be compared as text."))
        case .contentUnchanged:
            ContentUnavailableView("No Content Changes", systemImage: "doc.on.doc", description: Text("Only the file's name or permissions changed."))
        case .conflicted:
            ContentUnavailableView {
                Label("Merge Conflict", systemImage: "arrow.triangle.merge")
            } description: {
                Text("This file has merge conflicts, which can't be shown as a comparison. Open it in the editor to resolve them, then stage it.")
            } actions: {
                if let openFile {
                    Button("Open File", action: openFile)
                        .buttonStyle(.glass)
                        .controlSize(.large)
                }
            }
        case .tooLarge(let size):
            ContentUnavailableView {
                Label("File Too Large", systemImage: "doc.text.magnifyingglass")
            } description: {
                Text("This version of the file is \(size.formatted(.byteCount(style: .file))). Changes to files over \(DiffViewerModel.maximumFileSize.formatted(.byteCount(style: .file))) aren't shown.")
            } actions: {
                if model.fileExists, !model.root.isRemote {
                    // Same rule as the editor's button: a file that would run is only shown.
                    let file = model.root.appending(path: model.path, directoryHint: .notDirectory)
                    Button(ExternalFileOpen.runsCodeWhenOpened(file) ? "Show in Finder" : "Open in Default App") {
                        ExternalFileOpen.openOrReveal(file)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
            }
        case .failed(let message):
            ContentUnavailableView("Can't Show Changes", systemImage: "exclamationmark.triangle", description: Text(message))
        }
    }

    /// Nil if the caller can't open files or the file has been deleted.
    private var openFile: (() -> Void)? {
        guard let onOpenFile, model.fileExists else { return nil }
        let url = model.root.appending(path: model.path, directoryHint: .notDirectory)
        return { onOpenFile(url) }
    }

    private var commenting: DiffCommentContext? {
        guard let review else { return nil }
        let comments = review.store.comments(in: model.root).filter { $0.path == model.path && $0.staged == model.staged }
        return DiffCommentContext(store: review.store, root: model.root, path: model.path, staged: model.staged, comments: comments)
    }
}

private struct DiffHeader: View {
    let model: DiffViewerModel
    let review: DiffReview?
    let openFile: (() -> Void)?
    @Binding var presentation: DiffPresentation
    @Binding var showsAllLines: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            title
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            // Named like the diff's tab in the app.
            Text(model.staged ? "Staged" : "Working Tree")
                .foregroundStyle(.secondary)
            if let document = model.document, model.phase == .ready {
                counts(document)
                lineEndings(document)
            }
            Spacer(minLength: 8)
            if let review {
                ReviewCommentsButton(root: model.root, review: review)
            }
            if let openFile {
                Button("Open File", systemImage: "doc.text", action: openFile)
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("Open File")
            }
            if model.phase == .ready {
                Toggle(isOn: $showsAllLines) {
                    Label(showsAllLines ? "Collapse Unchanged Lines" : "Show Unchanged Lines",
                          systemImage: showsAllLines ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .contentTransition(.symbolEffect(.replace))
                // The toggle flips outside any animation, and the replace only plays inside one.
                // Scoped to the button: the diff below must re-lay out at once, not animate.
                .animation(reduceMotion ? nil : Motion.disclosure, value: showsAllLines)
                .help(showsAllLines ? "Collapse Unchanged Lines" : "Show Unchanged Lines")

                Picker("Presentation", selection: $presentation) {
                    Label("Side by Side", systemImage: "rectangle.split.2x1").tag(DiffPresentation.sideBySide)
                    Label("Inline", systemImage: "rectangle.split.1x2").tag(DiffPresentation.inline)
                }
                .pickerStyle(.segmented)
                .labelStyle(.iconOnly)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("Choose how changes are presented")
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 32)
    }

    @ViewBuilder
    private var title: some View {
        let name = (model.path as NSString).lastPathComponent
        HStack(spacing: 4) {
            Image(systemName: FileSymbol.name(for: name))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let original = model.renamedFrom {
                Text(verbatim: original)
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                    .accessibilityLabel("renamed to")
                Text(verbatim: model.path)
            } else {
                Text(verbatim: name)
                let folder = (model.path as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(verbatim: folder)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .help(model.path)
    }

    private func counts(_ document: DiffDocument) -> some View {
        HStack(spacing: 6) {
            if document.additions > 0 {
                Text(verbatim: "+\(document.additions)")
                    .foregroundStyle(.green)
                    .contentTransition(.numericText(value: Double(document.additions)))
            }
            if document.deletions > 0 {
                Text(verbatim: "-\(document.deletions)")
                    .foregroundStyle(.red)
                    .contentTransition(.numericText(value: Double(document.deletions)))
            }
        }
        .monospacedDigit()
        .animation(reduceMotion ? nil : Motion.change, value: document.additions)
        .animation(reduceMotion ? nil : Motion.change, value: document.deletions)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(document.additions) lines added, \(document.deletions) lines removed")
    }

    @ViewBuilder
    private func lineEndings(_ document: DiffDocument) -> some View {
        if let old = document.old.lineEnding, let new = document.new.lineEnding, old != new {
            HStack(spacing: 3) {
                Text(verbatim: old.label)
                Image(systemName: "arrow.right")
                    .imageScale(.small)
                Text(verbatim: new.label)
            }
            .foregroundStyle(.orange)
            .help("Line endings changed")
        }
    }
}

/// Thrown by a diff loader instead of loading a file over `DiffViewerModel.maximumFileSize`.
struct DiffTooLargeError: Error, Equatable {
    var size: Int64
}

@MainActor @Observable
final class DiffViewerModel {
    enum Phase: Equatable {
        case loading, ready, noDifferences, binary, contentUnchanged, conflicted
        /// The larger side of the comparison, in bytes, over `maximumFileSize`.
        case tooLarge(Int64)
        case failed(String)

        /// Whether `diff` describes what is on screen, so identical output can be skipped. Not for
        /// a file over the limit: no diff was loaded, so `diff` is nil, and a file that goes back
        /// to having no differences would compare equal to that and leave the placeholder up.
        var isSettled: Bool {
            switch self {
            case .loading, .failed, .tooLarge: false
            default: true
            }
        }
    }

    /// The editor's limit: a file it would not open is not worth comparing either, and a whole-file
    /// diff of one holds both versions several times over and is rebuilt on every poll.
    static let maximumFileSize = TextBuffer.maximumTextSize

    let root: URL
    let path: String
    let staged: Bool
    private(set) var phase = Phase.loading
    private(set) var document: DiffDocument?
    private(set) var documentVersion = 0
    private(set) var highlights: DiffHighlights?
    private(set) var renamedFrom: String?
    /// False for a deleted file, which has nothing to open in the editor.
    private(set) var fileExists = true
    /// Why the machine can't be asked right now. What it said last stays on screen.
    private(set) var connectionProblem: String?
    var showsAllLines = false
    @ObservationIgnored let viewState = DiffViewState()
    @ObservationIgnored private var diff: GitFileDiff?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var highlightTask: Task<Void, Never>?
    /// The highlighting of both sides of `document`, reused for the next one where the text is the same.
    @ObservationIgnored private var sideRuns = SideRuns()
    private let findRuns: SyntaxHighlighter.FindRuns
    private let loadDiff: @Sendable (_ path: String, _ staged: Bool, _ root: URL) async throws -> GitFileDiff?

    /// A side is nil if its highlighting hasn't finished, failed or was cancelled. `highlights` can't tell
    /// that apart from text that has nothing to colour.
    private struct SideRuns: Sendable {
        var old: [HighlightRun]?
        var new: [HighlightRun]?
    }

    /// Only previews and tests replace `loadDiff`, since they have no repository. Tests also replace
    /// `findRuns`, to count the passes.
    init(
        root: URL,
        path: String,
        staged: Bool,
        loadDiff: @escaping @Sendable (_ path: String, _ staged: Bool, _ root: URL) async throws -> GitFileDiff? = { path, staged, root in
            let git = GitClient()
            let size = try await git.fileDiffSize(path: path, staged: staged, in: root)
            if size > DiffViewerModel.maximumFileSize { throw DiffTooLargeError(size: size) }
            return try await git.fileDiff(path: path, staged: staged, in: root)
        },
        findRuns: @escaping SyntaxHighlighter.FindRuns = SyntaxHighlighter.findRuns
    ) {
        self.root = root
        self.path = path
        self.staged = staged
        self.loadDiff = loadDiff
        self.findRuns = findRuns
    }

    func refresh() async {
        // The poll, app activation and the first appearance can overlap; only the newest may write.
        generation += 1
        let current = generation
        do {
            let diff = try await loadDiff(path, staged, root)
            guard current == generation else { return }
            if connectionProblem != nil { connectionProblem = nil }
            // Unchanged output leaves the view alone, so scroll position and expanded folds survive the poll.
            if phase.isSettled, diff == self.diff { return }
            if root.isRemote {
                await lookForRemoteFile()
                guard current == generation else { return }
            }

            guard let diff else {
                settle(on: nil)
                return show(.noDifferences)
            }
            let placeholder: Phase? = if diff.isConflicted { .conflicted }
                else if diff.isBinary { .binary }
                else if diff.hunks.isEmpty { .contentUnchanged }
                else { nil }
            if let placeholder {
                settle(on: diff)
                return show(placeholder)
            }

            let document = await Self.makeDocument(diff)
            guard current == generation else { return }
            // A diff already on screen stays, highlighted, until the new one is highlighted too, so a
            // refresh never flashes plain text. Only the first version shows before its colours.
            let known = knownRuns(for: document)
            var runs: SideRuns?
            if self.document != nil, phase == .ready, let grammar {
                // Nil when SwiftUI cancelled the refresh task (the app resigned active, the view went
                // away) or highlighting failed. The document still goes up, and is highlighted by a
                // task of its own like a first load: empty runs installed here would stay, since
                // the next poll sees the same diff and stops.
                runs = await completeHighlightRuns(document, grammar: grammar, known: known)
                guard current == generation else { return }
            }
            settle(on: diff)
            self.document = document
            documentVersion += 1
            phase = .ready
            if let runs {
                highlightTask?.cancel()
                use(runs)
            } else {
                highlight(document, version: documentVersion, known: known)
            }
        } catch let error as DiffTooLargeError {
            guard current == generation else { return }
            // Checked on every poll, so a file that keeps growing costs a size lookup and no diff.
            connectionProblem = nil
            guard phase != .tooLarge(error.size) else { return }
            settle(on: nil)
            show(.tooLarge(error.size))
        } catch {
            guard current == generation else { return }
            if phase.isSettled, root.isRemote, Self.isConnectionProblem(error) {
                let problem = error.localizedDescription
                if connectionProblem != problem { connectionProblem = problem }
                return
            }
            connectionProblem = nil
            self.diff = nil
            show(.failed(error.localizedDescription))
        }
    }

    /// Whether an error only says that the machine didn't answer. Git, or what it needs over there,
    /// having failed is an answer.
    private static func isConnectionProblem(_ error: any Error) -> Bool {
        switch error {
        case RemoteCommandError.notConnected, RemoteCommandError.timedOut: true
        case is RemoteCommandError, is GitError, is RemoteFolderError: false
        // The connection's own errors, whose type lives in RemoteKit.
        default: true
        }
    }

    /// `diff` is written only together with what goes on screen. Written earlier, a refresh that
    /// overlaps one still building its document would take the new diff as already shown and stop,
    /// and the first one would then be dropped by the generation check, leaving a stale document.
    private func settle(on diff: GitFileDiff?) {
        self.diff = diff
        let renamedFrom = diff?.status == .renamed && diff?.oldPath != path ? diff?.oldPath : nil
        if self.renamedFrom != renamedFrom { self.renamedFrom = renamedFrom }
        if root.isRemote { return }
        let fileExists = FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false))
        if self.fileExists != fileExists { self.fileExists = fileExists }
    }

    /// Only when the diff changed, since it costs a round trip. Without an answer it stays as it was.
    private func lookForRemoteFile() async {
        guard let existing = try? await RemoteFolderListing.existing([root.appending(path: path)]) else { return }
        if fileExists != !existing.isEmpty { fileExists = !existing.isEmpty }
    }

    private func show(_ phase: Phase) {
        highlightTask?.cancel()
        document = nil
        highlights = nil
        sideRuns = SideRuns()
        self.phase = phase
    }

    private var grammar: String? {
        SourceLanguage.grammar(forFileName: (path as NSString).lastPathComponent)
    }

    /// The runs that can be reused because that side's text hasn't changed. While an agent edits a file,
    /// that is usually the old side. Compares bytes: runs are UTF-16 offsets, and Swift treats strings as
    /// equal even if their accents are encoded differently.
    private func knownRuns(for document: DiffDocument) -> SideRuns {
        guard let shown = self.document else { return SideRuns() }
        func isSame(_ first: DiffSide, _ second: DiffSide) -> Bool {
            first.lines.elementsEqual(second.lines) { $0.utf8.elementsEqual($1.utf8) }
        }
        return SideRuns(
            old: sideRuns.old.flatMap { isSame(shown.old, document.old) ? $0 : nil },
            new: sideRuns.new.flatMap { isSame(shown.new, document.new) ? $0 : nil }
        )
    }

    /// `runs` must belong to the document on screen.
    private func use(_ runs: SideRuns) {
        sideRuns = runs
        highlights = DiffHighlights(documentVersion: documentVersion, old: runs.old ?? [], new: runs.new ?? [])
    }

    private func highlight(_ document: DiffDocument, version: Int, known: SideRuns) {
        highlightTask?.cancel()
        // What we already know about the new document, until the task finishes.
        sideRuns = known
        guard let grammar else { return }
        highlightTask = Task { [weak self, findRuns] in
            let runs = await Self.sideRuns(old: document.old.text, new: document.new.text, grammar: grammar, known: known, findRuns: findRuns)
            guard let self, !Task.isCancelled, self.documentVersion == version else { return }
            self.use(runs)
        }
    }

    /// Nil unless both sides were highlighted, or were never going to be (empty or too large).
    private func completeHighlightRuns(_ document: DiffDocument, grammar: String, known: SideRuns) async -> SideRuns? {
        let (oldText, newText) = (document.old.text, document.new.text)
        let runs = await Self.sideRuns(old: oldText, new: newText, grammar: grammar, known: known, findRuns: findRuns)
        if Task.isCancelled { return nil }
        func highlightable(_ text: String) -> Bool {
            let length = text.utf16.count
            return length > 0 && length <= SyntaxHighlighter.maximumLength
        }
        if runs.old == nil, highlightable(oldText) { return nil }
        if runs.new == nil, highlightable(newText) { return nil }
        return runs
    }

    private static func sideRuns(
        old oldText: String, new newText: String, grammar: String, known: SideRuns, findRuns: @escaping SyntaxHighlighter.FindRuns
    ) async -> SideRuns {
        func runs(_ known: [HighlightRun]?, _ text: String) async -> [HighlightRun]? {
            if let known { return known }
            return await findRuns(text, grammar)
        }
        async let old = runs(known.old, oldText)
        async let new = runs(known.new, newText)
        return await SideRuns(old: old, new: new)
    }

    @concurrent
    private nonisolated static func makeDocument(_ diff: GitFileDiff) async -> DiffDocument {
        DiffDocument(diff: diff)
    }
}

#if DEBUG
@MainActor
private func previewViewer(
    _ result: Result<GitFileDiff?, GitError>,
    path: String,
    staged: Bool = false,
    review: DiffReview? = nil
) -> some View {
    let model = DiffViewerModel(root: PreviewSamples.root, path: path, staged: staged) { _, _, _ in try result.get() }
    return DiffViewerContent(model: model, review: review, onOpenFile: { _ in })
        .frame(width: 900, height: 520)
}

#Preview("Modified") {
    previewViewer(.success(PreviewSamples.mixed), path: PreviewSamples.mixedPath)
}

#Preview("Review Comments") {
    previewViewer(.success(PreviewSamples.mixed), path: PreviewSamples.mixedPath, review: PreviewSamples.review(comments: 4, targets: 2))
}

#Preview("Review Comments, Dark") {
    previewViewer(.success(PreviewSamples.mixed), path: PreviewSamples.mixedPath, review: PreviewSamples.review(comments: 4, targets: 2))
        .preferredColorScheme(.dark)
}

#Preview("Staged New File") {
    previewViewer(.success(PreviewSamples.newFile), path: "Sources/Sessions/SessionBadge.swift", staged: true)
}

#Preview("Renamed") {
    previewViewer(.success(PreviewSamples.renamed), path: "Sources/Util/StringHelpers.swift")
}

#Preview("Line Endings Changed") {
    previewViewer(.success(PreviewSamples.lineEndings), path: ".editorconfig")
}

#Preview("Binary") {
    previewViewer(.success(PreviewSamples.binary), path: "Assets/AppIcon.png")
}

#Preview("Renamed Without Changes") {
    previewViewer(.success(PreviewSamples.renamedOnly), path: "Sources/Util/StringHelpers.swift", staged: true)
}

#Preview("Too Large") {
    let model = DiffViewerModel(root: PreviewSamples.root, path: "logs/agent.log", staged: false) { _, _, _ in
        throw DiffTooLargeError(size: 61_400_000)
    }
    return DiffViewerContent(model: model, review: nil, onOpenFile: { _ in })
        .frame(width: 900, height: 520)
}

#Preview("Merge Conflict") {
    previewViewer(.success(PreviewSamples.conflicted), path: PreviewSamples.mixedPath)
}

/// Loads once and then loses the machine.
private struct DisconnectedPreview: View {
    @State private var model: DiffViewerModel = {
        let loads = Mutex(0)
        let diff = PreviewSamples.mixed
        return DiffViewerModel(root: PreviewSamples.remoteRoot, path: PreviewSamples.mixedPath, staged: false) { _, _, _ in
            let isFirst = loads.withLock { $0 += 1; return $0 == 1 }
            if isFirst { return diff }
            throw RemoteCommandError.notConnected
        }
    }()

    var body: some View {
        DiffViewerContent(model: model, review: nil, onOpenFile: { _ in })
            .onChange(of: model.documentVersion) { Task { await model.refresh() } }
            .frame(width: 900, height: 520)
    }
}

#Preview("Machine Not Connected") {
    DisconnectedPreview()
}

#Preview("Zoomed") {
    previewViewer(.success(PreviewSamples.mixed), path: PreviewSamples.mixedPath, review: PreviewSamples.review(comments: 4))
        .environment(\.contentZoom, 1.5)
}

#Preview("No Changes") {
    previewViewer(.success(nil), path: PreviewSamples.mixedPath, staged: true)
}

#Preview("Failed") {
    previewViewer(.failure(GitError(message: "fatal: not a git repository (or any of the parent directories): .git")), path: PreviewSamples.mixedPath)
}
#endif
