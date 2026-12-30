import SwiftUI

/// Black or white, whichever can be read on a solid fill: for a glyph on the island's color, where
/// white is all but invisible on yellow.
public struct LegibleStyle: ShapeStyle {
    /// Nil for the tint of the window, see `EnvironmentValues.solidTint`.
    var fill: Color?

    /// What Apple and WCAG ask of glyphs. White stays wherever it reaches this, though black would
    /// read better on most of the system colors: it is what the system puts on them.
    static let minimumContrast = 3.0

    public func resolve(in environment: EnvironmentValues) -> Color {
        let fill = (fill ?? environment.solidTint).resolve(in: environment)
        return Self.whiteContrast(on: fill) >= Self.minimumContrast ? .white : .black
    }

    /// WCAG's contrast ratio of white on `fill`.
    static func whiteContrast(on fill: Color.Resolved) -> Double {
        let luminance = 0.2126 * Double(fill.linearRed) + 0.7152 * Double(fill.linearGreen) + 0.0722 * Double(fill.linearBlue)
        return 1.05 / (luminance + 0.05)
    }
}

extension ShapeStyle where Self == LegibleStyle {
    public static func legible(on fill: Color) -> LegibleStyle { LegibleStyle(fill: fill) }

    /// For what sits on a `.tint` fill.
    public static var legibleOnTint: LegibleStyle { LegibleStyle(fill: nil) }
}

extension EnvironmentValues {
    /// The color given to `tint(_:)` for the window. The tint itself can be drawn with but not read,
    /// so the two are set together.
    @Entry public var solidTint: Color = .accentColor
}
