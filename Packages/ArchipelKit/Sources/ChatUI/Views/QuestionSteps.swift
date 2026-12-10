import AppKit
import SwiftUI
import UISupport

/// The questions of a card that asks several, named in one row with Review at the end: which one
/// is showing, which have an answer, and each a click away. One fill marks the step showing and
/// slides to the next, the way a segmented control's selection does.
struct QuestionStepStrip: View {
    let steps: [QuestionStep]
    /// The page showing.
    let current: Int
    let select: @MainActor (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selectionSpace
    @State private var fades = Fades()

    /// Which ends have steps scrolled out past them.
    private struct Fades: Equatable {
        var leading = false
        var trailing = false
    }

    private static let fadeWidth: CGFloat = 20

    private var questionCount: Int { steps.filter { !$0.isReview }.count }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(steps) { step in
                        QuestionStepLabel(
                            step: step, questionCount: questionCount, isCurrent: step.id == current,
                            selectionSpace: selectionSpace, reduceMotion: reduceMotion
                        ) {
                            select(step.id)
                        }
                        .id(step.id)
                    }
                }
            }
            .scrollIndicators(.never)
            .onScrollGeometryChange(for: Fades.self) { geometry in
                let offset = geometry.contentOffset.x
                return Fades(leading: offset > 1, trailing: offset + geometry.containerSize.width < geometry.contentSize.width - 1)
            } action: { _, new in
                fades = new
            }
            .mask { fadeMask }
            // Centered rather than only brought into view: flush with an edge the step would sit
            // under the fade, and the neighbours on both sides say there is more to scroll to.
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { _, current in
                withAnimation(reduceMotion ? nil : Motion.selection) { proxy.scrollTo(current, anchor: .center) }
            }
        }
        .animation(reduceMotion ? nil : Motion.selection, value: current)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .accessibilityLabel("Questions")
        .accessibilityIdentifier("chat.question.steps")
    }

    /// Steps scrolled out of sight fade into the edge rather than being cut through a word, which
    /// would read as a step that is simply short.
    private var fadeMask: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: fades.leading ? Self.fadeWidth : 0)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: fades.trailing ? Self.fadeWidth : 0)
        }
        .animation(reduceMotion ? nil : Motion.hover, value: fades)
    }
}

private struct QuestionStepLabel: View {
    let step: QuestionStep
    let questionCount: Int
    let isCurrent: Bool
    let selectionSpace: Namespace.ID
    let reduceMotion: Bool
    let select: @MainActor () -> Void

    @Environment(\.contentZoom) private var zoom
    @State private var isHovered = false

    /// Room for "Database" or "Error handling"; a header longer than that is cut, and the tooltip
    /// has it whole.
    private static let maximumWidth: CGFloat = 140

    var body: some View {
        Button(action: select) {
            label
                .frame(maxWidth: Self.maximumWidth * zoom)
                .padding(.horizontal, 8 * zoom)
                .zoomedFrame(height: 24)
                .background { fill }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
        .animation(reduceMotion ? nil : Motion.selection, value: step.isAnswered)
        .help(step.isReview ? String(localized: "Review Answers") : step.title)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
        .accessibilityIdentifier(step.isReview ? "chat.question.step.review" : "chat.question.step.\(step.id + 1)")
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if step.isAnswered {
                Image(systemName: "checkmark")
                    .imageScale(.small)
                    .fontWeight(.semibold)
                    .foregroundStyle(.tint)
                    .transition(checkTransition)
            }
            Text(verbatim: step.title)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .zoomedFont(.callout)
        .foregroundStyle(isCurrent || isHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    }

    /// The tick draws itself in as the answer is given, and goes the same way when it is cleared.
    private var checkTransition: AnyTransition {
        reduceMotion ? .opacity : AnyTransition(.symbolEffect(.drawOn)).combined(with: .opacity)
    }

    @ViewBuilder private var fill: some View {
        let shape = RoundedRectangle(cornerRadius: CornerRadius.control, style: .continuous)
        if isCurrent {
            shape.fill(.quaternary)
                .matchedGeometryEffect(id: "selection", in: selectionSpace)
        } else if isHovered {
            // Fainter than the selection, so the step showing stays the one that stands out.
            shape.fill(.quinary)
                .transition(.opacity)
        }
    }

    private var accessibilityLabel: String {
        QuestionWording.stepLabel(step, of: questionCount)
    }
}

/// The last page of a card that asks several things: every question with its answer, before
/// anything is sent. A row goes back to its question.
struct QuestionReview: View {
    let rows: [QuestionReviewRow]
    let select: @MainActor (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.contentZoom) private var zoom
    @Namespace private var hoverSpace
    @State private var hovered: Int?
    @State private var pointer = PointerLocation()

    /// A header longer than this is cut, so the answers keep most of the row.
    private static let maximumTitleWidth: CGFloat = 160

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                self.row(row)
            }
        }
        // The fills reach past the text, which stays on the card's column.
        .padding(.horizontal, -QuestionRowMetrics.inset)
        .animation(reduceMotion ? nil : Motion.selection, value: hovered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review answers")
        .accessibilityIdentifier("chat.question.review")
    }

    private func row(_ row: QuestionReviewRow) -> some View {
        Button {
            select(row.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                QuestionRowNumber(number: row.id + 1)
                title(row)
                    .padding(.trailing, 16)
                if let answer = row.answer {
                    Text(verbatim: answer)
                        .zoomedFont(.body, weight: .medium)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No answer")
                        .zoomedFont(.body)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 8)
            }
            .modifier(QuestionRowChrome(isHighlighted: hovered == row.id, highlightSpace: hoverSpace))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                // Not when the page slides in under a still pointer: nothing was pointed at.
                guard pointer.moved(to: NSEvent.mouseLocation) else { return }
                if hovered != row.id { hovered = row.id }
            case .ended:
                if hovered == row.id { hovered = nil }
            }
        }
        .help("Change This Answer")
        .accessibilityLabel("\(row.title): \(row.answer ?? String(localized: "No answer"))")
        .accessibilityValue("\(row.id + 1) of \(rows.count)")
        .accessibilityHint("Goes back to this question")
        .accessibilityIdentifier("chat.question.review.row.\(row.id + 1)")
    }

    /// The question's header, in a column as wide as the widest of them, so the answers start on
    /// one line. Every header is laid out in every row, hidden but the row's own: a column without
    /// measuring, and so without state that changes after the first layout.
    private func title(_ row: QuestionReviewRow) -> some View {
        ZStack(alignment: .leading) {
            ForEach(rows) { other in
                Text(verbatim: other.title)
                    .lineLimit(1)
                    .hidden()
            }
            Text(verbatim: row.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
        }
        .zoomedFont(.body)
        .frame(maxWidth: Self.maximumTitleWidth * zoom, alignment: .leading)
        // As wide as the headers need, not as wide as the row would give.
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityHidden(true)
    }
}
