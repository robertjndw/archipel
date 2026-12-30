import CoreGraphics

/// What the reader did to a transcript that has to be there again when its tab comes back: how far
/// up they are and what they opened.
struct TranscriptReading: Equatable {
    var isFollowing = true
    var expanded: Set<String> = []
    var closedFolds: Set<String> = []
    var openedByFind: Set<String> = []
    /// Nil while following, which leads to the end instead.
    var anchor: Anchor?

    /// A point in the text rather than an offset: the rows above are only as tall as a guess until
    /// they are built again, and may have changed while the tab was away.
    struct Anchor: Equatable {
        /// The first row on screen.
        var rowID: String
        /// How far that row was scrolled past the top. Negative for one that starts below it.
        var depth: CGFloat
    }

    /// `tops` and `heights` are of the rows as last laid out, in the scrolled content.
    static func anchor(offset: CGFloat, tops: [String: CGFloat], heights: [String: CGFloat]) -> Anchor? {
        var first: (id: String, top: CGFloat)?
        for (id, top) in tops {
            guard let height = heights[id], top + height > offset, top < first?.top ?? .infinity else { continue }
            first = (id, top)
        }
        return first.map { Anchor(rowID: $0.id, depth: offset - $0.top) }
    }
}
