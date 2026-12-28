import CoreGraphics

/// How far a list has to be scrolled to show one of its rows.
public enum RowReveal {
    /// Where the visible part has to start for all of `row` to show, moving as little as possible.
    /// Nil when it shows already. A row taller than the visible part is shown from its top.
    public static func start(showing row: ClosedRange<CGFloat>, visible: ClosedRange<CGFloat>) -> CGFloat? {
        let height = visible.upperBound - visible.lowerBound
        // Row heights are measured, and half a point of one is not worth a scroll.
        if row.lowerBound < visible.lowerBound - 0.5 { return row.lowerBound }
        guard row.upperBound > visible.upperBound + 0.5 else { return nil }
        let start = min(row.lowerBound, row.upperBound - height)
        return abs(start - visible.lowerBound) > 0.5 ? start : nil
    }
}
