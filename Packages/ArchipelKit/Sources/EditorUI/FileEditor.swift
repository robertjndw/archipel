import AppKit
import RemoteFolderKit
import SwiftUI
import UISupport

/// Editor for one file. Text files are editable; images, PDFs and other previewable types show in
/// Quick Look; binaries and very large files get an explanation instead. Markdown can also be shown
/// rendered.
public struct FileEditor: View {
    private let url: URL
    private let store: FileDocumentStore
    private let root: URL?
    private let onOpenLink: (URL) -> Void

    /// `root` is the repository or worktree the file belongs to. A Markdown preview loads images
    /// from inside it only, or from the file's own folder when it is left out.
    /// `onOpenLink` gets the links clicked in a Markdown preview: file URLs for relative links,
    /// anything else as written. The Markdown may come from a repository nobody has read, so do
    /// not pass every scheme on to the system; see `PreviewLinkPolicy`. Leave it out to open
    /// web and mail links and to show linked files in Finder.
    public init(url: URL, store: FileDocumentStore, root: URL? = nil, onOpenLink: ((URL) -> Void)? = nil) {
        self.url = url
        self.store = store
        self.root = root
        self.onOpenLink = onOpenLink ?? { PreviewLinkPolicy.openByDefault($0) }
    }

    public var body: some View {
        // A new identity per file drops the old watcher and text view; the buffer lives on in the store.
        FileEditorContent(buffer: store.buffer(for: url), store: store, root: root, onOpenLink: onOpenLink)
            .id(url.standardizedFileURL)
    }
}

private struct FileEditorContent: View {
    let buffer: TextBuffer
    let store: FileDocumentStore
    var root: URL?
    var onOpenLink: (URL) -> Void = { PreviewLinkPolicy.openByDefault($0) }
    @State private var showsSaving = false
    /// Tells a switch from Source to Preview from a tab that comes back with its preview.
    @State private var hasShownSource = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.contentZoom) private var zoom

    var body: some View {
        VStack(spacing: 0) {
            if buffer.state == .text, buffer.isMarkdown {
                MarkdownHeader(buffer: buffer)
                Divider()
            }
            if buffer.state == .text {
                if let conflict = buffer.conflict {
                    VStack(spacing: 0) {
                        ConflictBar(conflict: conflict, buffer: buffer)
                        Divider()
                    }
                    .motionTransition(.disclosure, reduced: .fadeIn)
                }
                if buffer.isRestored, buffer.conflict == nil {
                    VStack(spacing: 0) {
                        RestoredBar(buffer: buffer)
                        Divider()
                    }
                    .motionTransition(.disclosure, reduced: .fadeIn)
                }
                if let error = buffer.saveError {
                    VStack(spacing: 0) {
                        SaveErrorBar(
                            message: error,
                            isUnconfirmed: buffer.isSaveUnconfirmed,
                            // A failed attempt shows its own error in this bar.
                            saveAsUTF8: buffer.saveFailedOnEncoding ? { try? buffer.saveAsUTF8() } : nil,
                            overwrite: buffer.saveFailedOnReadOnly ? { try? buffer.save(overwritingReadOnly: true) } : nil
                        ) { buffer.saveError = nil }
                        Divider()
                    }
                    .motionTransition(.disclosure, reduced: .fadeIn)
                }
                if showsSaving {
                    VStack(spacing: 0) {
                        SavingBar()
                        Divider()
                    }
                    .motionTransition(.disclosure, reduced: .fadeIn)
                }
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The editor below changes height only, never width, so following the bar costs the text
        // view a taller or shorter viewport each frame and no rewrapping. Keyed on the bars being
        // there, not on their text, so a second save error replaces the first in place.
        .animation(reduceMotion ? nil : Motion.disclosure, value: buffer.conflict != nil)
        .animation(reduceMotion ? nil : Motion.disclosure, value: buffer.isRestored)
        .animation(reduceMotion ? nil : Motion.disclosure, value: buffer.saveError != nil)
        .animation(reduceMotion ? nil : Motion.disclosure, value: showsSaving)
        // A save to another machine is over within a round trip as a rule. Only one that takes longer
        // is worth a word, or the bar would jump with every Cmd-S.
        .task(id: buffer.isSaving) {
            if buffer.isSaving { try? await Task.sleep(for: .seconds(2)) }
            if !Task.isCancelled { showsSaving = buffer.isSaving }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear { buffer.beginWatching() }
        .onDisappear { buffer.endWatching() }
        // The watch sees edits; the poll covers a file that comes back after being deleted, which
        // no watch can see, and everything about a file on another machine.
        .refreshing(every: .seconds(2), inBackground: .seconds(10)) { await buffer.poll() }
        .onReceive(NotificationCenter.default.publisher(for: RemoteFiles.didChange)) { change in
            if RemoteFiles.isAbout(change, buffer.fileURL) { Task { await buffer.reload() } }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch buffer.state {
        case .loading:
            if buffer.isRemote { LateOrbitIndicator() } else { Color.clear }
        case .text:
            if buffer.isMarkdown, buffer.showsPreview {
                MarkdownPreview(buffer: buffer, root: root, fadesIn: hasShownSource, onOpenLink: onOpenLink)
                    .keepsHeldWidth(.column(MarkdownPreview.columnWidth * zoom))
            } else {
                CodeTextView(buffer: buffer)
                    .keepsHeldWidth(.leading)
                    .onAppear { hasShownSource = true }
            }
        case .preview:
            if let url = buffer.previewURL { QuickLookPreview(url: url, revision: buffer.revision) }
        case .missing:
            ContentUnavailableView(
                "File Deleted",
                systemImage: "trash",
                description: Text("\(buffer.name) was deleted or moved. It shows up here again if it comes back.")
            )
        case .unreadable(let message):
            ContentUnavailableView("Can't Open File", systemImage: "exclamationmark.triangle", description: Text(message))
        case .unreachable(let message):
            ContentUnavailableView(
                "Can't Reach the Machine",
                systemImage: "network.slash",
                description: Text("\(message) The file shows up here once the machine answers.")
            )
        case .tooLarge(let size):
            ContentUnavailableView {
                Label("File Too Large", systemImage: "doc.text.magnifyingglass")
            } description: {
                let limit = buffer.sizeLimit.formatted(.byteCount(style: .file))
                let size = size.formatted(.byteCount(style: .file))
                if buffer.isRemote {
                    Text("\(buffer.name) is \(size). Files over \(limit) on another machine aren't shown.")
                } else {
                    Text("\(buffer.name) is \(size). Files over \(limit) open in their default app.")
                }
            } actions: {
                openInDefaultApp
            }
        case .lineTooLong(let length):
            ContentUnavailableView {
                Label("Lines Too Long", systemImage: "text.alignleft")
            } description: {
                let limit = TextBuffer.maximumLineLength.formatted()
                if buffer.isRemote {
                    Text("\(buffer.name) has a line of \(length.formatted()) characters, probably minified. Files with lines over \(limit) characters aren't shown.")
                } else {
                    Text("\(buffer.name) has a line of \(length.formatted()) characters, probably minified. Files with lines over \(limit) characters open in their default app.")
                }
            } actions: {
                openInDefaultApp
            }
        case .binary:
            ContentUnavailableView {
                Label("No Preview Available", systemImage: "doc.questionmark")
            } description: {
                Text("\(buffer.name) isn't a text file.")
            } actions: {
                openInDefaultApp
            }
        }
    }

    @ViewBuilder
    private var openInDefaultApp: some View {
        // There is nothing on this Mac to open for a file on another machine.
        if !buffer.isRemote {
            // A script, an executable or an app bundle would run rather than open, and the file may
            // come from a clone nobody has read. Those are shown in Finder, and the button says so.
            Button(ExternalFileOpen.runsCodeWhenOpened(buffer.fileURL) ? "Show in Finder" : "Open in Default App") {
                ExternalFileOpen.openOrReveal(buffer.fileURL)
            }
                .buttonStyle(.glass)
                .controlSize(.large)
        }
    }
}

/// Sits above a Markdown file the way the diff header sits above a diff.
private struct MarkdownHeader: View {
    @Bindable var buffer: TextBuffer

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: FileSymbol.name(for: buffer.name))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: buffer.name)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 8)
            Picker("Presentation", selection: $buffer.showsPreview) {
                Label("Source", systemImage: "chevron.left.forwardslash.chevron.right").tag(false)
                Label("Preview", systemImage: "eye").tag(true)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("Show the Markdown source or the rendered preview")
            .accessibilityIdentifier("editor.markdownPresentation")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 32)
    }
}

private struct ConflictBar: View {
    let conflict: TextBuffer.Conflict
    let buffer: TextBuffer

    var body: some View {
        // A save the conflict refused would otherwise do nothing visible at all.
        InlineBar(systemImage: "exclamationmark.triangle.fill", tint: .orange, attention: buffer.refusedSaveCount) {
            Text(conflict == .deleted ? "This file was deleted on disk." : "This file changed on disk.")
        } actions: {
            Button(conflict == .deleted ? "Discard My Edits" : "Reload") { buffer.discardChanges() }
                .buttonStyle(.glass)
                .help(conflict == .deleted ? "Discard your edits" : "Discard your edits and load the version on disk")
            Button("Keep My Changes") { buffer.keepChanges() }
                .buttonStyle(.glass)
                .help("Your next save overwrites the file on disk")
        }
    }
}

/// Shown above restored text, which would otherwise look like something the user just typed.
private struct RestoredBar: View {
    let buffer: TextBuffer

    var body: some View {
        InlineBar(systemImage: "clock.arrow.circlepath", tint: .accentColor) {
            Text("Archipel restored edits you hadn't saved.")
        } actions: {
            Button("Discard My Edits") { buffer.discardChanges() }
                .buttonStyle(.glass)
                .help("Discard your edits and load the version on disk")
            Button("Dismiss", systemImage: "xmark") { buffer.isRestored = false }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
    }
}

private struct SavingBar: View {
    var body: some View {
        HStack(spacing: 8) {
            OrbitIndicator()
                .controlSize(.small)
            Text("Saving on the machine…")
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private struct SaveErrorBar: View {
    let message: String
    /// The save may have worked, so the bar must not say that it didn't.
    var isUnconfirmed = false
    var saveAsUTF8: (() -> Void)?
    var overwrite: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        InlineBar(systemImage: isUnconfirmed ? "exclamationmark.triangle.fill" : "xmark.octagon.fill", tint: isUnconfirmed ? .orange : .red) {
            (isUnconfirmed ? Text(verbatim: message) : Text("Couldn't save: \(message)"))
                .textSelection(.enabled)
        } actions: {
            if let saveAsUTF8 {
                Button("Save as UTF-8", action: saveAsUTF8)
                    .buttonStyle(.glass)
                    .help("Save the file in UTF-8, which can hold every character")
            }
            if let overwrite {
                Button("Overwrite", action: overwrite)
                    .buttonStyle(.glass)
                    .help("Save anyway and keep the file read-only")
            }
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
    }
}

struct InlineBar<Message: View, Actions: View>: View {
    let systemImage: String
    let tint: Color
    /// Each change wiggles the symbol once.
    var attention = 0
    @ViewBuilder let message: Message
    @ViewBuilder let actions: Actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(systemImage: String, tint: Color, attention: Int = 0, @ViewBuilder message: () -> Message, @ViewBuilder actions: () -> Actions) {
        self.systemImage = systemImage
        self.tint = tint
        self.attention = attention
        self.message = message()
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                // Keyed to a constant under Reduce Motion; the beep that comes with it still tells.
                .symbolEffect(.wiggle, value: reduceMotion ? 0 : attention)
                .accessibilityHidden(true)
            message
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions
                .controlSize(.small)
                // Small glass buttons are rounded rectangles; only large ones are capsules.
                .buttonBorderShape(.capsule)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(tint.opacity(0.1))
    }
}

#if DEBUG
@MainActor
private func previewEditor(_ buffer: TextBuffer) -> some View {
    FileEditorContent(buffer: buffer, store: FileDocumentStore())
        .frame(width: 640, height: 400)
}

@MainActor private let sampleURL = PreviewSamples.url("Sources/ActivityBadge.swift")

#Preview("Text") {
    previewEditor(.previewSample(url: sampleURL, text: PreviewSamples.swiftSource))
}

#Preview("Markdown") {
    previewEditor(.previewSample(url: PreviewSamples.url("README.md"), text: PreviewSamples.markdownSource))
}

#Preview("Markdown Preview") {
    let buffer = TextBuffer.previewSample(url: PreviewSamples.url("README.md"), text: PreviewSamples.markdownSource)
    buffer.showsPreview = true
    return previewEditor(buffer)
}

#Preview("Changed on Disk") {
    previewEditor(.previewSample(url: sampleURL, text: PreviewSamples.swiftSource, edit: "// TODO: pause animation\n", conflict: .changed))
}

#Preview("Changed on Disk, Dark") {
    previewEditor(.previewSample(url: sampleURL, text: PreviewSamples.swiftSource, edit: "// TODO: pause animation\n", conflict: .changed))
        .preferredColorScheme(.dark)
}

#Preview("Deleted on Disk") {
    previewEditor(.previewSample(url: sampleURL, text: PreviewSamples.swiftSource, edit: "// TODO: pause animation\n", conflict: .deleted))
}

#Preview("Restored") {
    let buffer = TextBuffer.previewSample(url: sampleURL, text: PreviewSamples.swiftSource, edit: "// TODO: pause animation\n")
    buffer.isRestored = true
    return previewEditor(buffer)
}

#Preview("Save Failed") {
    previewEditor(.previewSample(
        url: sampleURL,
        text: PreviewSamples.swiftSource,
        edit: "// TODO: pause animation\n",
        saveError: "You don't have permission to save the file \u{201C}ActivityBadge.swift\u{201D} in the folder \u{201C}Sources\u{201D}."
    ))
}

#Preview("Read-Only") {
    previewEditor(.previewSample(
        url: sampleURL,
        text: PreviewSamples.swiftSource,
        edit: "// TODO: pause animation\n",
        saveError: "ActivityBadge.swift is read-only.",
        saveFailedOnReadOnly: true
    ))
}

#Preview("Zoomed") {
    previewEditor(.previewSample(url: sampleURL, text: PreviewSamples.swiftSource))
        .environment(\.contentZoom, 1.5)
}

#Preview("Long Lines in Markdown") {
    previewEditor(.previewSample(url: PreviewSamples.url("PLAN.md"), text: PreviewSamples.longMarkdownSource))
}

#Preview("Save Not Confirmed") {
    previewEditor(.previewSample(
        url: sampleURL,
        text: PreviewSamples.swiftSource,
        edit: "// TODO: pause animation\n",
        saveError: "The machine didn't confirm the save. Your edits are kept here, and Archipel checks again once it answers.",
        isSaveUnconfirmed: true
    ))
}

#Preview("Can't Encode") {
    let buffer = TextBuffer.previewSample(
        url: PreviewSamples.url("legacy.txt"),
        text: "caf\u{e9}\n",
        edit: "\u{1F600}",
        saveError: TextFileFormat.EncodingError(encoding: .windowsCP1252).localizedDescription,
        saveFailedOnEncoding: true
    )
    return previewEditor(buffer)
}

#Preview("Too Large") {
    previewEditor(.previewSample(url: PreviewSamples.url("data/events.log"), state: .tooLarge(48_200_000)))
}

#Preview("Lines Too Long") {
    previewEditor(.previewSample(url: PreviewSamples.url("dist/bundle.min.js"), state: .lineTooLong(1_840_000)))
}

#Preview("Binary") {
    previewEditor(.previewSample(url: PreviewSamples.url("build/archipel.o"), state: .binary))
}

#Preview("Deleted") {
    previewEditor(.previewSample(url: sampleURL, state: .missing))
}

#Preview("Unreadable") {
    previewEditor(.previewSample(url: PreviewSamples.url("Sources"), state: .unreadable("This is a folder.")))
}

#Preview("Machine Not Connected") {
    previewEditor(.previewSample(url: sampleURL, state: .unreachable("The machine isn't connected.")))
}
#endif
