import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// A compact unified diff of one edit: tinted lines, no line numbers, capped in height.
///
/// The diff comes from the chat's `DiffCache`; until it is ready, a placeholder of a few lines
/// stands in.
struct InlineDiffView: View, Equatable {
    let oldText: HeldText?
    let newText: HeldText
    var maximumHeight: CGFloat = 240
    /// Off where the diff already sits on a surface of its own, such as the permission card:
    /// a gray block on gray glass would be one layer too many.
    var showsBackground = true

    @Environment(\.chatDiffCache) private var cache
    @Environment(\.contentZoom) private var zoom

    nonisolated static func == (lhs: InlineDiffView, rhs: InlineDiffView) -> Bool {
        lhs.oldText == rhs.oldText && lhs.newText == rhs.newText && lhs.maximumHeight == rhs.maximumHeight
            && lhs.showsBackground == rhs.showsBackground
    }

    var body: some View {
        let entry = (cache ?? .fallback).entry(for: DiffCache.Key(oldText: oldText, newText: newText))
        Group {
            if let analysis = entry.analysis {
                diff(analysis)
                    .transition(.fadeIn)
            } else {
                // Late, since most diffs are ready before it would be seen.
                LateOrbitIndicator("Loading changes")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .frame(height: min(placeholderHeight, maximumHeight * zoom))
            }
        }
        .background(showsBackground ? AnyShapeStyle(.quinary) : AnyShapeStyle(.clear))
        .clipShape(.rect(cornerRadius: ChatMetrics.blockRadius, style: .continuous))
    }

    private var placeholderHeight: CGFloat {
        3 * ChatMetrics.codeLineHeight(zoom: zoom) + Self.verticalPadding * 2
    }

    private func diff(_ analysis: DiffAnalysis) -> some View {
        DiffLines(analysis: analysis, maximumHeight: maximumHeight)
    }

    fileprivate static let verticalPadding: CGFloat = 6
    fileprivate static let markerWidth: CGFloat = 24
}

/// The lines of a diff in their capped scroller. A view of its own for what Find needs of it:
/// the scroller's position, and the search to read.
private struct DiffLines: View {
    let analysis: DiffAnalysis
    let maximumHeight: CGFloat

    @Environment(\.textHighlight) private var highlight
    @Environment(\.contentZoom) private var zoom
    @State private var position = ScrollPosition(edge: .top)

    var body: some View {
        let lineHeight = ChatMetrics.codeLineHeight(zoom: zoom)
        let lines = analysis.lines
        let hidden = analysis.hiddenLineCount
        let rowCount = lines.count + (hidden > 0 ? 1 : 0)
        let height = CGFloat(rowCount) * lineHeight + InlineDiffView.verticalPadding * 2
        // The cap grows with the text, so a zoomed diff shows as many lines as it did before.
        let shownHeight = min(height, maximumHeight * zoom)
        let isCut = shownHeight < height
        // The line Find is on. Lines that read alike share the mark, and the first is shown.
        let currentRow = highlight?.current.flatMap { current in lines.firstIndex { $0.kind != .gap && $0.text == current.text } }

        ScrollView(.vertical) {
            // The tints span the block and stay put; only the text scrolls sideways over them.
            // Tinting each line's own background would end at the line's last character.
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    ForEach(lines) { line in
                        DiffLineBackground(kind: line.kind, height: lineHeight)
                    }
                }
                .accessibilityHidden(true)
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(lines) { line in
                            // Marks Find's hits; without a search it is the plain text it was.
                            SearchableText(text: line.text)
                                .lineLimit(1)
                                .fixedSize()
                                .frame(height: lineHeight)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(line.spokenText ?? "")
                                .accessibilityHidden(line.spokenText == nil)
                        }
                        if hidden > 0 {
                            Text("\(hidden) more lines")
                                .foregroundStyle(.secondary)
                                .frame(height: lineHeight)
                        }
                    }
                    .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                    .textSelection(.enabled)
                    .padding(.leading, InlineDiffView.markerWidth * zoom)
                    .padding(.trailing, 10)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .padding(.vertical, InlineDiffView.verticalPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollPosition($position)
        // Also when the diff first shows: Find opens the row with the hit already current.
        .onChange(of: currentRow, initial: true) {
            guard let currentRow else { return }
            position.scrollTo(y: CodeBlockScroll.offset(
                centering: currentRow, lineHeight: lineHeight, padding: InlineDiffView.verticalPadding, blockHeight: shownHeight
            ))
        }
        // A diff shown whole takes its own height, which has a sideways scroller in it where those
        // are always visible.
        .frame(height: isCut ? shownHeight : nil)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changes: \(analysis.stats.added) lines added, \(analysis.stats.removed) removed")
    }
}

private struct DiffLineBackground: View {
    let kind: DiffLine.Kind
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(tint)
            Text(verbatim: marker)
                .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                .foregroundStyle(kind == .gap ? .tertiary : .secondary)
                .zoomedFrame(width: InlineDiffView.markerWidth)
        }
        .frame(height: height)
    }

    private var marker: String {
        switch kind {
        case .added: "+"
        case .removed: "-"
        case .gap: "⋯"
        case .context: ""
        }
    }

    private var tint: Color {
        switch kind {
        case .added: .green.opacity(0.16)
        case .removed: .red.opacity(0.14)
        case .context, .gap: .clear
        }
    }
}

/// The added and removed lines of a call's edits, once they are counted. Nothing until then, and
/// "Large change" for files too long to compare.
struct DiffStatsBadge: View, Equatable {
    let diffs: [ToolCallDiff]

    @Environment(\.chatDiffCache) private var cache

    nonisolated static func == (lhs: DiffStatsBadge, rhs: DiffStatsBadge) -> Bool {
        lhs.diffs == rhs.diffs
    }

    var body: some View {
        let cache = cache ?? .fallback
        let analyses = diffs.map { cache.entry(for: $0.texts).analysis }
        if !analyses.isEmpty, analyses.allSatisfy({ $0 != nil }) {
            let ready = analyses.compactMap(\.self)
            if ready.contains(where: \.isApproximate) {
                Text("Large change")
                    .zoomedFont(.caption)
                    .foregroundStyle(.tertiary)
                    .transition(.fadeIn)
            } else {
                DiffStatsLabel(stats: ready.reduce(into: LineDiff.Stats(added: 0, removed: 0)) { total, analysis in
                    total.added += analysis.stats.added
                    total.removed += analysis.stats.removed
                })
                .transition(.fadeIn)
            }
        }
    }
}

/// "+3 -1" for an edit, in the colors of the diff.
struct DiffStatsLabel: View {
    let stats: LineDiff.Stats

    var body: some View {
        HStack(spacing: 4) {
            if stats.added > 0 {
                Text(verbatim: "+\(stats.added)").foregroundStyle(.green)
            }
            if stats.removed > 0 {
                Text(verbatim: "-\(stats.removed)").foregroundStyle(.red)
            }
        }
        .zoomedFont(.caption, monospacedDigit: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(stats.added) lines added, \(stats.removed) removed")
    }
}

#if DEBUG
#Preview("Diff") {
    InlineDiffView(
        oldText: "var isFormValid: Bool {\n    !email.isEmpty\n}\n",
        newText: "var isFormValid: Bool {\n    !email.isEmpty && !password.trimmingCharacters(in: .whitespaces).isEmpty\n}\n"
    )
    .padding(20)
    .frame(width: 420)
}
#endif
