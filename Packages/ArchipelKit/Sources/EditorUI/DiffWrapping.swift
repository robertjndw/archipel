import CoreText
import Foundation

/// Where the lines of a diff break when they wrap at the width of their pane.
@MainActor
final class DiffWrapping {
    /// The room for text in each pane.
    struct Widths: Equatable {
        var old: CGFloat
        var new: CGFloat
    }

    let widths: Widths
    private let document: DiffDocument
    private let metrics: EditorMetrics
    private let columns: DiffColumns
    /// By line index, only for lines that don't fit.
    private var oldBreaks: [Int: [Range<Int>]] = [:]
    private var newBreaks: [Int: [Range<Int>]] = [:]

    init(widths: Widths, document: DiffDocument, columns: DiffColumns, metrics: EditorMetrics) {
        self.widths = widths
        self.document = document
        self.columns = columns
        self.metrics = metrics
    }

    /// The UTF-16 ranges a line wraps into, or nil when it fits.
    func breaks(ofLine index: Int, isOld: Bool) -> [Range<Int>]? {
        let width = isOld ? widths.old : widths.new
        guard CGFloat((isOld ? columns.old : columns.new)[index]) * metrics.characterWidth > width else { return nil }
        if let known = isOld ? oldBreaks[index] : newBreaks[index] { return known }
        let text = DiffLineRenderer.drawn((isOld ? document.old : document.new).lines[index]).text
        let breaks = Self.breaks(in: text, width: width, metrics: metrics)
        if isOld { oldBreaks[index] = breaks } else { newBreaks[index] = breaks }
        return breaks
    }

    /// Narrower than this, a line would be a column of letters.
    private static let minimumColumns = 8

    static func breaks(in text: String, width: CGFloat, metrics: EditorMetrics) -> [Range<Int>] {
        let columns = max(minimumColumns, Int(width / metrics.characterWidth))
        return breaksInASCII(text, columns: columns)
            ?? typesetBreaks(in: text, width: max(width, CGFloat(minimumColumns) * metrics.characterWidth), metrics: metrics)
    }

    /// Counts columns, since all ASCII characters are equally wide. Measuring would be too slow while a
    /// window is resized, when thousands of lines may wrap again at every step. Nil for other text.
    ///
    /// Breaks after a space where there is one. Spaces that no longer fit hang past the end of their line,
    /// and the indentation is never left on a line by itself.
    static func breaksInASCII(_ text: String, columns limit: Int) -> [Range<Int>]? {
        var text = text
        return text.withUTF8 { bytes in
            guard bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
            var ranges: [Range<Int>] = []
            var start = 0
            var column = 0
            var lastBreak: Int?
            var hasText = false
            var index = 0
            while index < bytes.count {
                let isSpace = bytes[index] == 0x20 || bytes[index] == 0x09
                let advance = bytes[index] == 0x09 ? EditorTheme.tabWidth - column % EditorTheme.tabWidth : 1
                if column + advance > limit, !(isSpace && hasText) {
                    let end = lastBreak ?? max(index, start + 1)
                    ranges.append(start..<end)
                    (start, index, column, lastBreak, hasText) = (end, end, 0, nil, false)
                    continue
                }
                column += advance
                index += 1
                if !isSpace { hasText = true } else if hasText { lastBreak = index }
            }
            if start < bytes.count || ranges.isEmpty { ranges.append(start..<bytes.count) }
            return ranges
        }
    }

    private static func typesetBreaks(in text: String, width: CGFloat, metrics: EditorMetrics) -> [Range<Int>] {
        let string = NSAttributedString(string: text, attributes: DiffLineRenderer.baseAttributes(metrics))
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        var ranges: [Range<Int>] = []
        var start = 0
        while start < string.length {
            let end = min(string.length, start + max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(width))))
            ranges.append(start..<end)
            start = end
        }
        return ranges.isEmpty ? [0..<0] : ranges
    }
}

/// An upper bound for the columns of each line, so that most are known to fit without being measured.
@MainActor
struct DiffColumns {
    let old: [Int]
    let new: [Int]

    init(_ document: DiffDocument) {
        old = document.old.lines.map(Self.columns)
        new = document.new.lines.map(Self.columns)
    }

    /// Two for anything that isn't ASCII, which can be a wide character.
    private static func columns(of line: String) -> Int {
        var count = 0
        for byte in line.utf8.prefix(DiffLineRenderer.maximumDrawnLength * 4) {
            switch byte {
            case 0x09: count += EditorTheme.tabWidth
            case ..<0x80: count += 1
            // The first byte of a character. The bytes after it don't count.
            case 0xC0...: count += 2
            default: break
            }
        }
        return count
    }
}

/// One drawn line of a diff line, which has several when it wraps.
@MainActor
struct DiffLinePart {
    let line: CTLine
    /// What it shows of the whole line, in UTF-16 units.
    let range: Range<Int>
    let isLast: Bool

    /// Where columns of the whole line are drawn, or nil when they are on other parts. The elided end of a
    /// long line stands for everything past it.
    func span(of columns: Range<Int>) -> ClosedRange<CGFloat>? {
        let isElided = columns.upperBound > DiffLineRenderer.maximumDrawnLength
        let lower = max(range.lowerBound, min(columns.lowerBound, DiffLineRenderer.maximumDrawnLength))
        let upper = isElided && isLast ? range.upperBound : min(columns.upperBound, range.upperBound)
        guard lower < upper || (columns.isEmpty && isLast && lower == upper) else { return nil }
        let start = CTLineGetOffsetForStringIndex(line, lower, nil)
        let end = CTLineGetOffsetForStringIndex(line, upper, nil)
        return min(start, end)...max(start, end)
    }
}
