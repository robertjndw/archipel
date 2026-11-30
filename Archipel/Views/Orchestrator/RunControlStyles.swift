import SwiftUI

/// A setting drawn the way the chat composer draws its mode and model: plain secondary text and a
/// small chevron, with a faint rounded highlight under the pointer or while its menu is open. The
/// chat's own modifier lives in ChatUI and is not public, so this matches it by its values.
struct RunBarItem: ViewModifier {
    static let inset: CGFloat = 6

    var isActive = false

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Self.inset)
            .frame(height: 24)
            .contentShape(.rect)
            .background(
                .quaternary.opacity(isHovered || isActive ? 1 : 0),
                in: .rect(cornerRadius: Chrome.controlRadius, style: .continuous)
            )
            .onHover { isHovered = $0 }
            .animation(reduceMotion ? nil : Motion.hover, value: isHovered || isActive)
    }
}

extension View {
    /// Put it on the button's label, not the button: a plain button takes clicks on its label only.
    func runBarItem(isActive: Bool = false) -> some View {
        modifier(RunBarItem(isActive: isActive))
    }
}

/// The small chevron after a bar item's text, as in the chat composer.
struct RunBarChevron: View {
    var body: some View {
        Image(systemName: "chevron.down")
            .font(.caption2.weight(.bold))
            .imageScale(.small)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

/// A few choices in one glass capsule with a fill that slides to the chosen one: the inspector's
/// Files | Changes switch, for a detail's Transcript | Handoff | Task. The system segmented control
/// fills its selection with the accent color, which is one more blue shape in a tab that already
/// has its prominent button.
struct RunSegmentedSwitch<Value: Hashable>: View {
    struct Segment {
        let title: String
        let value: Value
        var isEnabled = true
        var help: String?
    }

    let segments: [Segment]
    @Binding var selection: Value
    let label: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                let isSelected = segment.value == selection
                Button {
                    withAnimation(reduceMotion ? nil : Motion.selection) { selection = segment.value }
                } label: {
                    Text(segment.title)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .frame(minHeight: 22)
                        .anchorPreference(key: SelectedSegmentBounds.self, value: .bounds) { isSelected ? $0 : nil }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .disabled(!segment.isEnabled)
                .opacity(segment.isEnabled ? 1 : 0.45)
                .help(segment.help ?? segment.title)
                .accessibilityLabel(segment.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        // One fill behind the row, placed on the selected segment, as the inspector's switch does.
        .backgroundPreferenceValue(SelectedSegmentBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let rect = proxy[anchor]
                    // A fill, not a second layer of glass on the capsule's glass.
                    Capsule()
                        .fill(.tint.opacity(0.18))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        // A mouse click skips the button's withAnimation; this keeps the slide.
                        .animation(reduceMotion ? nil : Motion.selection, value: selection)
                }
            }
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

private struct SelectedSegmentBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

#if DEBUG
private struct RunControlStylesPreview: View {
    @State private var mode = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            RunSegmentedSwitch(
                segments: [.init(title: "Transcript", value: 0), .init(title: "Handoff", value: 1), .init(title: "Task", value: 2, isEnabled: false)],
                selection: $mode,
                label: "Show"
            )
            Button {} label: {
                HStack(spacing: 4) {
                    Image(systemName: "flag")
                    Text("Milestone Sign-Off")
                    RunBarChevron()
                }
                .foregroundStyle(.secondary)
                .runBarItem()
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

#Preview("Controls") { RunControlStylesPreview() }
#Preview("Controls, Dark") { RunControlStylesPreview().preferredColorScheme(.dark) }
#endif
