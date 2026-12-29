import SwiftUI

/// One result in a type-to-search sheet such as Add Worktree.
struct SearchResultRow: View {
    let symbol: String
    let title: Text
    let detail: String
    /// Draws the detail in red, for a row that cannot be used as typed.
    var detailIsWarning = false
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .frame(width: 18)
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            title
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Spacer(minLength: 8)
            Text(detail)
                .font(.callout)
                .foregroundStyle(detailStyle)
                .lineLimit(1)
                // The branch name is the part worth truncating.
                .fixedSize()
        }
        .searchRowSelection(isSelected)
    }

    private var detailStyle: AnyShapeStyle {
        detailIsWarning ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)
    }
}

extension Text {
    /// Bolds and tints the characters a fuzzy match hit. Built per run so long names don't create one
    /// Text per letter. The first `dimmedPrefix` characters are drawn in the secondary color, for a
    /// number in front of a title. In the selected row matches are only bold: that row is filled with
    /// the accent color, and the same color on top of it is hard to read.
    static func highlighting(_ string: String, matches: some Collection<Int>, isSelected: Bool, dimmedPrefix: Int = 0) -> Text {
        let matches = Set(matches)
        guard !matches.isEmpty || dimmedPrefix > 0 else { return Text(string) }
        var result = AttributedString()
        var run = ""
        var runMatches = false
        var runIsDimmed = false
        func flush() {
            guard !run.isEmpty else { return }
            var piece = AttributedString(run)
            if runMatches {
                piece.inlinePresentationIntent = .stronglyEmphasized
                piece.foregroundColor = isSelected ? .primary : .accentColor
            } else if runIsDimmed {
                piece.foregroundColor = .secondary
            }
            result += piece
            run = ""
        }
        for (index, character) in string.enumerated() {
            let isMatch = matches.contains(index)
            let isDimmed = index < dimmedPrefix
            if isMatch != runMatches || isDimmed != runIsDimmed { flush() }
            runMatches = isMatch
            runIsDimmed = isDimmed
            run.append(character)
        }
        flush()
        return Text(result)
    }
}
