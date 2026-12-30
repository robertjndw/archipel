import CoreGraphics

/// Whether a pane counts as looked at behind the app's other windows. macOS calls a window visible
/// as long as any sliver of it shows, which is not enough to notice a request in it.
public enum PaneSight {
    /// True while at least half of `pane` shows past `windows`, the ones in front of it.
    public static func isInSight(_ pane: CGRect, behind windows: [CGRect]) -> Bool {
        guard !pane.isEmpty else { return false }
        let covers = windows.map { $0.intersection(pane) }.filter { !$0.isEmpty }
        // The covers can overlap each other, so the area is summed over the grid their edges make.
        let xs = Set(covers.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = Set(covers.flatMap { [$0.minY, $0.maxY] }).sorted()
        var covered: CGFloat = 0
        for (left, right) in zip(xs, xs.dropFirst()) {
            for (bottom, top) in zip(ys, ys.dropFirst()) {
                let cell = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
                if covers.contains(where: { $0.contains(CGPoint(x: cell.midX, y: cell.midY)) }) { covered += cell.width * cell.height }
            }
        }
        return covered <= pane.width * pane.height / 2
    }
}
