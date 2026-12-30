import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// What a tool call row shows when opened: the files it touched, its output and its diffs.
struct ToolCallDetail: View {
    let call: ToolCall
    /// The subagents the call's content refers to, by session id.
    var references: [String: SubagentReference] = [:]
    let openFile: (URL, Int?) -> Void

    @Environment(\.chatWorkingDirectory) private var workingDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !call.locations.isEmpty {
                locations
            }
            if call.commandDiffersFromTitle, let command = call.command {
                OutputBlock(text: command)
            }
            ForEach(Array(call.textContent.enumerated()), id: \.offset) { _, text in
                OutputBlock(text: text)
            }
            let images = call.images
            if !images.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                        ToolImageThumbnailView(image: image)
                    }
                }
            }
            if let output = call.terminalOutput, !output.isEmpty {
                OutputBlock(text: output, isGrowing: !call.status.isFinished)
            }
            if let code = call.terminalExitCode, code != 0 {
                Label("Exit code \(code)", systemImage: "exclamationmark.circle")
                    .zoomedFont(.caption)
                    .foregroundStyle(.red)
            }
            ForEach(call.diffs) { diff in
                InlineDiffView(oldText: diff.oldText, newText: diff.newText)
                    .equatable()
            }
            let sessions = call.sessionReferences
            if !sessions.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sessions, id: \.self) { id in
                        sessionLine(id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A session the call names, such as a subagent it waits for: the subagent's own line when
    /// the chat knows it, otherwise only which session it is.
    @ViewBuilder private func sessionLine(_ id: String) -> some View {
        if let reference = references[id] {
            HStack(spacing: ChatMetrics.symbolSpacing) {
                SubagentLine(
                    title: reference.title,
                    note: SubagentStatus.note(phase: reference.status.phase, steps: reference.steps, workingDirectory: workingDirectory),
                    phase: reference.status.phase
                )
                SubagentGlyph(phase: reference.status.phase)
            }
            .zoomedFont(.callout)
            .foregroundStyle(.secondary)
            .zoomedFrame(height: ChatMetrics.activityRowHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(reference.title), \(SubagentStatus.spokenState(of: reference.status.phase))")
            .accessibilityIdentifier("chat.subagent")
        } else {
            Label {
                Text(verbatim: String(localized: "Session: \(id)"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "arrow.triangle.branch")
            }
            .zoomedFont(.callout)
            .foregroundStyle(.tertiary)
        }
    }

    private var locations: some View {
        let (shown, more) = call.listedLocations
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, location in
                Button {
                    if let url = location.url(in: workingDirectory) { openFile(url, location.line) }
                } label: {
                    Label {
                        SearchableText(text: location.displayLabel(relativeTo: workingDirectory))
                    } icon: {
                        Image(systemName: FileSymbol.name(for: (location.path as NSString).lastPathComponent))
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                .buttonStyle(.link)
                .help(location.path)
                .accessibilityHint("Opens the file")
            }
            if more > 0 {
                Text("and \(more) more")
                    .foregroundStyle(.tertiary)
            }
        }
        .zoomedFont(.callout)
    }
}

/// An image a tool call returned, at a size that leaves the transcript readable. A click opens
/// it whole in the app the system picks.
struct ToolImageThumbnailView: View {
    let image: ToolCallImage

    /// The longest side, before zoom. Small images keep their own size.
    nonisolated static let maximumSide: CGFloat = 240

    @Environment(\.chatImageCache) private var cache
    @Environment(\.chatWorkingDirectory) private var workingDirectory
    @Environment(\.contentZoom) private var zoom
    @Environment(\.displayScale) private var displayScale

    private var name: String {
        image.uri.flatMap(URL.init(string:))?.lastPathComponent.nilIfEmpty ?? String(localized: "Image")
    }

    var body: some View {
        switch (cache ?? .fallback).entry(for: image).state {
        case .loading:
            // Decoding takes a moment at most; a placeholder that size would only flash.
            EmptyView()
        case let .ready(thumbnail):
            let size = Self.displaySize(for: thumbnail.pixelSize, zoom: zoom)
            Button {
                ToolImageCache.open(image, workingDirectory: workingDirectory)
            } label: {
                Image(decorative: thumbnail.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .clipShape(.rect(cornerRadius: ChatMetrics.blockRadius, style: .continuous))
                    // A white screenshot on the white page needs an edge to be seen as one.
                    .overlay {
                        RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
                            .strokeBorder(.quaternary, lineWidth: 1 / max(displayScale, 1))
                    }
                    .contentShape(.rect(cornerRadius: ChatMetrics.blockRadius))
            }
            .buttonStyle(.plain)
            .help("Open \(name)")
            .accessibilityLabel(name)
            .accessibilityHint("Opens the image")
            .accessibilityIdentifier("chat.toolCall.image")
            .transition(.fadeIn)
        case .failed:
            Label("Image can't be shown", systemImage: "photo")
                .zoomedFont(.callout)
                .foregroundStyle(.tertiary)
        }
    }

    /// The thumbnail fits a square of `maximumSide` points, never larger than the image itself.
    nonisolated static func displaySize(for pixels: CGSize, zoom: CGFloat) -> CGSize {
        guard pixels.width > 0, pixels.height > 0 else { return .zero }
        let scale = min(1, maximumSide / max(pixels.width, pixels.height)) * zoom
        return CGSize(width: (pixels.width * scale).rounded(), height: (pixels.height * scale).rounded())
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Monospaced text that scrolls both ways inside a capped height: command output, search hits.
struct OutputBlock: View {
    let text: String
    var maximumHeight: CGFloat = 200
    /// Whether the command is still running and more output can come.
    var isGrowing = false

    private static let padding: CGFloat = 10

    @Environment(\.textHighlight) private var highlight
    @Environment(\.contentZoom) private var zoom
    @State private var position = ScrollPosition(edge: .bottom)

    var body: some View {
        let lineHeight = ChatMetrics.codeLineHeight(zoom: zoom)
        let tail = OutputTail.tail(of: text)
        let rows = tail.lineCount + (tail.hiddenLines > 0 ? 1 : 0)
        // Lines never wrap, so the height is known without measuring. A scroll view would
        // otherwise take the whole cap even for two lines.
        let height = CGFloat(max(rows, 1)) * lineHeight + Self.padding * 2
        // The cap grows with the text, so zoomed output shows as many lines as it did before.
        let shownHeight = min(height, maximumHeight * zoom)
        // The line Find is on, when it is in this block. The block shows a dozen lines of up to
        // four hundred, so the hit is brought into it like the transcript brings its row.
        let currentRow = highlight?.currentLine(in: tail.text).map { $0 + (tail.hiddenLines > 0 ? 1 : 0) }

        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 0) {
                if tail.hiddenLines > 0 {
                    Text("\(tail.hiddenLines) earlier lines not shown")
                        .foregroundStyle(.tertiary)
                        .frame(height: lineHeight)
                }
                OutputText(tail: tail, isGrowing: isGrowing, lineSpacing: max(0, lineHeight - Self.naturalLineHeight(zoom: zoom)))
                    .textSelection(.enabled)
            }
            .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
            .foregroundStyle(.secondary)
            .padding(Self.padding)
        }
        .scrollBounceBehavior(.basedOnSize, axes: [.vertical, .horizontal])
        // The end of the output is the result, so a long one opens there.
        .defaultScrollAnchor(.bottomLeading)
        .scrollPosition($position)
        // Also when the block first shows: Find opens the row with the hit already current.
        .onChange(of: currentRow, initial: true) {
            guard let currentRow else { return }
            position.scrollTo(y: CodeBlockScroll.offset(centering: currentRow, lineHeight: lineHeight, padding: Self.padding, blockHeight: shownHeight))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: shownHeight)
        .background(.quinary, in: .rect(cornerRadius: ChatMetrics.blockRadius, style: .continuous))
    }

    /// What AppKit lays a line of the monospaced code font out at; the rest of the line height
    /// is added as spacing so the block is as tall as computed.
    private static func naturalLineHeight(zoom: CGFloat) -> CGFloat {
        if let known = naturalLineHeights[zoom] { return known }
        let font = NSFont.monospacedSystemFont(ofSize: ChatMetrics.codeFontSize * zoom, weight: .regular)
        let height = NSLayoutManager().defaultLineHeight(for: font)
        naturalLineHeights[zoom] = height
        return height
    }

    /// Per zoom, since the block is redrawn with every line of output that arrives.
    private static var naturalLineHeights: [CGFloat: CGFloat] = [:]
}

/// The lines of an `OutputBlock`.
///
/// Split into parts while the command runs, so a new line doesn't lay out all 400 again. Selection can't
/// cross parts and a Find match might, so finished or searched output is a single text.
struct OutputText: View {
    let tail: OutputTail.Result
    let isGrowing: Bool
    let lineSpacing: CGFloat

    @Environment(\.textHighlight) private var highlight

    var body: some View {
        let isSplit = isGrowing && highlight == nil
        VStack(alignment: .leading, spacing: lineSpacing) {
            ForEach(isSplit ? tail.parts() : [OutputTail.Part(id: 0, text: tail.text)]) { part in
                OutputPartView(text: part.text, lineSpacing: lineSpacing)
                    .equatable()
                    .transition(.identity)
            }
        }
        // The two look identical, so switching between them must not fade.
        .animation(nil, value: isSplit)
    }
}

/// Equatable, so unchanged parts are not laid out again.
private struct OutputPartView: View, Equatable {
    let text: String
    let lineSpacing: CGFloat

    var body: some View {
        SearchableText(text: text)
            .lineSpacing(lineSpacing)
            .fixedSize()
    }
}

/// Where a block of fixed-height code lines scrolls to for Find.
enum CodeBlockScroll {
    /// The offset that puts line `row`, counted from zero, in the middle of a block
    /// `blockHeight` tall whose lines start `padding` below its top. Lines never wrap and are
    /// `lineHeight` tall, so nothing has to be measured.
    static func offset(centering row: Int, lineHeight: CGFloat, padding: CGFloat, blockHeight: CGFloat) -> CGFloat {
        max(0, padding + CGFloat(row) * lineHeight - (blockHeight - lineHeight) / 2)
    }
}

extension TextHighlight {
    /// The line of `text` the current hit is in, counted from zero. Nil unless `text` is the
    /// piece the search is on.
    func currentLine(in text: String) -> Int? {
        guard let current, current.text == text else { return nil }
        let ranges = Self.ranges(of: query, in: text)
        guard ranges.indices.contains(current.occurrence) else { return nil }
        let newline = UInt8(ascii: "\n")
        return text[..<ranges[current.occurrence].lowerBound].utf8.count { $0 == newline }
    }
}
