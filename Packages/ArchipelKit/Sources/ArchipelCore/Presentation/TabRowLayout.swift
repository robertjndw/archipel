import Foundation

/// The measurements of a tab row that is scrolled sideways once its tabs no longer fit. All tabs have
/// the same width.
public struct TabRowLayout: Equatable, Sendable {
    /// The width of the part that scrolls.
    public var rowWidth: Double
    public var tabWidth: Double
    public var tabCount: Int
    public var spacing: Double
    /// Room before the first tab and after the last one.
    public var inset: Double
    /// How far the fade at a cut off edge reaches into the row.
    public var fade: Double

    public init(rowWidth: Double, tabWidth: Double, tabCount: Int, spacing: Double, inset: Double, fade: Double) {
        self.rowWidth = rowWidth
        self.tabWidth = tabWidth
        self.tabCount = tabCount
        self.spacing = spacing
        self.inset = inset
        self.fade = fade
    }

    public var maximumOffset: Double {
        let content = 2 * inset + tabWidth * Double(tabCount) + spacing * Double(max(tabCount - 1, 0))
        return max(0, content - rowWidth)
    }

    /// The offset nearest to `offset` that shows the tab clear of both fades. For the first and the last tab
    /// that is the end of the row, where there is no fade.
    public func offset(showing index: Int, from offset: Double) -> Double {
        let start = inset + Double(index) * (tabWidth + spacing)
        // A narrow row may not have room for the whole fade on both sides of the tab.
        let margin = min(fade, max(0, (rowWidth - tabWidth) / 2))
        let nearest = min(max(offset, start + tabWidth + margin - rowWidth), start - margin)
        return min(max(nearest, 0), maximumOffset)
    }
}
