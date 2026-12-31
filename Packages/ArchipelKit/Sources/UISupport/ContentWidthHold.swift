import SwiftUI

/// The width a pane gives its content while a column beside it slides. The pane sets it in the
/// environment.
///
/// Compared by `id` and read only by `keepsHeldWidth`. A plain number would change the environment of
/// the whole pane when the slide starts and ends, and every view of a long chat would be checked.
public struct ContentWidthHold: Equatable {
    private let id: AnyHashable?
    private let read: @MainActor () -> CGFloat?

    /// `read` returns nil while nothing slides. It is called in a view's body, which observes what it reads.
    public init(id: some Hashable, read: @escaping @MainActor () -> CGFloat?) {
        self.id = AnyHashable(id)
        self.read = read
    }

    fileprivate init() {
        id = nil
        read = { nil }
    }

    @MainActor fileprivate var width: CGFloat? { read() }

    /// For content that shares the pane with something of a fixed width, `inset`.
    public func inset(by inset: CGFloat) -> ContentWidthHold {
        ContentWidthHold(id: [id, AnyHashable(inset)]) { [read] in read().map { $0 - inset } }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

public extension EnvironmentValues {
    @Entry var contentWidthHold = ContentWidthHold()
}

public extension View {
    /// For content that is slow to lay out: it keeps one width while a column beside its pane slides,
    /// instead of being laid out again on every frame.
    ///
    /// `alignment` is only read during a slide. Centered content that is quick to lay out doesn't need
    /// this and can follow the pane.
    func keepsHeldWidth(_ alignment: @autoclosure @escaping @MainActor () -> HeldContentAlignment) -> some View {
        modifier(KeepsHeldWidth(alignment: alignment))
    }
}

/// Where held content sits in its pane, so that nothing in it moves sideways when the slide ends.
public enum HeldContentAlignment: Equatable, Sendable {
    /// Text that starts at the pane's edge.
    case leading
    /// A centered column, at most this wide. In a narrower pane it starts at the edge.
    case column(CGFloat)
    /// Centered at any width.
    public static let center = column(0)

    /// Where content laid out at `width` starts in a pane that is `available` wide.
    public func offset(of width: CGFloat, in available: CGFloat) -> CGFloat {
        switch self {
        case .leading: 0
        case .column(let column): ((max(0, available - column) - max(0, width - column)) / 2).rounded()
        }
    }
}

private struct KeepsHeldWidth: ViewModifier {
    @Environment(\.contentWidthHold) private var hold
    let alignment: @MainActor () -> HeldContentAlignment

    func body(content: Content) -> some View {
        let width = hold.width
        HeldWidth(width: width, alignment: width == nil ? .leading : alignment()) { content }
    }
}

private struct HeldWidth: Layout {
    let width: CGFloat?
    let alignment: HeldContentAlignment

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let width = proposal.width, let height = proposal.height else { return subviews.first?.sizeThatFits(proposal) ?? .zero }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Never wider than the pane, which something else may have made smaller during the slide.
        let width = min(width ?? bounds.width, bounds.width)
        let x = bounds.minX + alignment.offset(of: width, in: bounds.width)
        subviews.first?.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}
