import CoreGraphics
import UISupport

/// How large a chat is drawn: the stops Zoom In and Zoom Out move between. 1 is the designed size.
public enum ChatZoom {
    /// A browser's stops.
    public static let steps: [CGFloat] = [0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2]
    public static let actualSize = ContentZoom.actualSize

    /// The next stop above `zoom`, or nil at the largest.
    public static func step(above zoom: CGFloat) -> CGFloat? {
        steps.first { $0 > zoom + tolerance }
    }

    /// The next stop below `zoom`, or nil at the smallest.
    public static func step(below zoom: CGFloat) -> CGFloat? {
        steps.last { $0 < zoom - tolerance }
    }

    /// A stored value as a factor that can be drawn: whatever was written to the defaults by hand,
    /// or by a version with other stops, still lands between the smallest stop and the largest.
    public static func clamped(_ zoom: CGFloat) -> CGFloat {
        guard zoom.isFinite, zoom > 0 else { return actualSize }
        return min(max(zoom, steps[0]), steps[steps.count - 1])
    }

    /// A stored factor comes back from the defaults as a double that is not exactly a stop.
    private static let tolerance: CGFloat = 0.001
}
