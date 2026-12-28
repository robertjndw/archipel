import SwiftUI
import TerminalKit
import UISupport

/// Floats in the terminal's top trailing corner while Ghostty's scrollback search is open.
/// Return and Shift-Return step through the matches, Escape closes it and hands the keyboard back
/// to the terminal.
struct TerminalSearchBar: View {
    @Bindable var search: TerminalSearch
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if search.isActive {
                TerminalSearchField(
                    needle: $search.needle,
                    total: search.total,
                    selected: search.selected,
                    focusRequests: search.focusRequests,
                    takeFocusRequest: search.takeFocusRequest,
                    next: search.next,
                    previous: search.previous,
                    close: search.close
                )
                .transition(reduceMotion ? .crossfade : .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
            }
        }
        // Aligned in here rather than by the overlay outside, so that when the match count widens
        // the bar, its leading edge moves inside the animation below instead of jumping.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .animation(reduceMotion ? nil : Motion.disclosure, value: search.isActive)
        .animation(
            reduceMotion ? nil : Motion.disclosure,
            value: TerminalSearchField.count(needle: search.needle, total: search.total, selected: search.selected)
        )
    }
}

private struct TerminalSearchField: View {
    @Binding var needle: String
    let total: Int?
    let selected: Int?
    let focusRequests: Int
    /// Whether the search was asked for since a field last took the keyboard for it.
    let takeFocusRequest: () -> Bool
    let next: () -> Void
    let previous: () -> Void
    let close: () -> Void
    @FocusState private var isFocused: Bool

    private var count: String? {
        Self.count(needle: needle, total: total, selected: selected)
    }

    static func count(needle: String, total: Int?, selected: Int?) -> String? {
        guard !needle.isEmpty, let total else { return nil }
        if total == 0 { return String(localized: "No matches") }
        guard let selected else { return total == 1 ? String(localized: "1 match") : String(localized: "\(total) matches") }
        return String(localized: "\(selected + 1) of \(total)")
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find", text: $needle)
                .textFieldStyle(.plain)
                .frame(width: 150)
                .focused($isFocused)
                .accessibilityIdentifier("terminal.search.field")
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { previous() } else { next() }
                    return .handled
                }
                // Escape reaches a text field as cancelOperation:, not as a key press.
                .onExitCommand(perform: close)
            if let count {
                Text(count)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .contentTransition(.numericText())
            }
            Group {
                Button("Previous Match", systemImage: "chevron.up", action: previous)
                    .help("Previous Match (\u{21E7}\u{2318}G)")
                    .accessibilityIdentifier("terminal.search.previous")
                Button("Next Match", systemImage: "chevron.down", action: next)
                    .help("Next Match (\u{2318}G)")
                    .accessibilityIdentifier("terminal.search.next")
                Button("Close Find", systemImage: "xmark", action: close)
                    .help("Close Find (Esc)")
                    .accessibilityIdentifier("terminal.search.close")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: Chrome.controlHeight)
        .glassEffect(.regular, in: .capsule)
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal.search")
        // Not on every appearance: the bar comes back with its terminal for as long as the search
        // is open, and the keyboard belongs to the pane the user is in then.
        .onAppear(perform: takeKeyboardIfAsked)
        .onChange(of: focusRequests, takeKeyboardIfAsked)
    }

    private func takeKeyboardIfAsked() {
        guard takeFocusRequest() else { return }
        // Cmd-F reaches here from inside the terminal's own key handling, and the terminal is
        // first responder again once that event is through. A turn later the focus stays.
        DispatchQueue.main.async { isFocused = true }
    }
}

#if DEBUG
#Preview {
    @Previewable @State var empty = ""
    @Previewable @State var typed = "error"
    VStack(alignment: .trailing, spacing: 0) {
        TerminalSearchField(needle: $empty, total: nil, selected: nil, focusRequests: 0, takeFocusRequest: { false }, next: {}, previous: {}, close: {})
        TerminalSearchField(needle: $typed, total: 12, selected: 2, focusRequests: 0, takeFocusRequest: { false }, next: {}, previous: {}, close: {})
        TerminalSearchField(needle: $typed, total: 0, selected: nil, focusRequests: 0, takeFocusRequest: { false }, next: {}, previous: {}, close: {})
            .environment(\.colorScheme, .dark)
    }
    .frame(width: 420, alignment: .trailing)
    .padding()
    .background(Color.black.opacity(0.85))
}
#endif
