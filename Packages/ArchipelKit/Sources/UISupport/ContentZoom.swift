import SwiftUI

/// How much larger or smaller than its designed size a pane's content is drawn, the way a browser
/// zooms a page.
///
/// macOS has no Dynamic Type: a text style is one fixed size, and `dynamicTypeSize` changes nothing.
/// So the views that zoom ask for their fonts and their text-bound measurements through the
/// modifiers below, which multiply by the factor in the environment.
public enum ContentZoom {
    public static let actualSize: CGFloat = 1

    /// The point size of a text style on macOS.
    static func pointSize(of style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption, .caption2: 10
        @unknown default: 13
        }
    }

    /// The weight a text style has when none is asked for.
    static func weight(of style: Font.TextStyle) -> Font.Weight {
        switch style {
        case .headline: .bold
        case .caption2: .medium
        default: .regular
        }
    }
}

extension EnvironmentValues {
    /// The zoom of the content around a view. 1 is the designed size.
    @Entry public var contentZoom: CGFloat = ContentZoom.actualSize
}

extension Font {
    /// A text style at `zoom`. At the designed size it is the system's own font for the style, so
    /// nothing changes for a pane that is not zoomed.
    public static func zoomed(
        _ style: TextStyle, weight: Weight? = nil, design: Design = .default, zoom: CGFloat
    ) -> Font {
        if zoom == ContentZoom.actualSize {
            let font = Font.system(style, design: design)
            return weight.map { font.weight($0) } ?? font
        }
        return .system(size: ContentZoom.pointSize(of: style) * zoom, weight: weight ?? ContentZoom.weight(of: style), design: design)
    }
}

extension View {
    /// `font(_:)` for a text style, drawn at the zoom of the content around the view.
    public func zoomedFont(
        _ style: Font.TextStyle, weight: Font.Weight? = nil, design: Font.Design = .default, monospacedDigit: Bool = false
    ) -> some View {
        modifier(ZoomedFont(source: .style(style), weight: weight, design: design, monospacedDigit: monospacedDigit))
    }

    /// `font(.system(size:))`, drawn at the zoom of the content around the view.
    public func zoomedFont(
        size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default, monospacedDigit: Bool = false
    ) -> some View {
        modifier(ZoomedFont(source: .size(size), weight: weight, design: design, monospacedDigit: monospacedDigit))
    }

    /// `frame(width:height:)` for a measurement that follows the text, such as a row's height or
    /// an icon column, multiplied by the zoom of the content around the view.
    public func zoomedFrame(width: CGFloat? = nil, height: CGFloat? = nil, alignment: Alignment = .center) -> some View {
        modifier(ZoomedFrame(width: width, height: height, alignment: alignment))
    }

    /// `padding(_:_:)` for an inset that lines up with zoomed content, such as an indent by an
    /// icon column.
    public func zoomedPadding(_ edges: Edge.Set, _ length: CGFloat) -> some View {
        modifier(ZoomedPadding(edges: edges, length: length))
    }
}

private struct ZoomedFont: ViewModifier {
    enum Source {
        case style(Font.TextStyle)
        case size(CGFloat)
    }

    let source: Source
    let weight: Font.Weight?
    let design: Font.Design
    let monospacedDigit: Bool
    @Environment(\.contentZoom) private var zoom

    func body(content: Content) -> some View {
        content.font(monospacedDigit ? font.monospacedDigit() : font)
    }

    private var font: Font {
        switch source {
        case .style(let style): .zoomed(style, weight: weight, design: design, zoom: zoom)
        case .size(let size): .system(size: size * zoom, weight: weight ?? .regular, design: design)
        }
    }
}

private struct ZoomedFrame: ViewModifier {
    let width: CGFloat?
    let height: CGFloat?
    let alignment: Alignment
    @Environment(\.contentZoom) private var zoom

    func body(content: Content) -> some View {
        content.frame(width: width.map { $0 * zoom }, height: height.map { $0 * zoom }, alignment: alignment)
    }
}

private struct ZoomedPadding: ViewModifier {
    let edges: Edge.Set
    let length: CGFloat
    @Environment(\.contentZoom) private var zoom

    func body(content: Content) -> some View {
        content.padding(edges, length * zoom)
    }
}
