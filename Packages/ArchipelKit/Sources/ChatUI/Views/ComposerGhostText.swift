import SwiftUI
import UISupport

/// Text drawn after the draft as if it were still to be typed: a command's argument hint, say.
/// Laid over the composer's text view, not in it, so it never becomes part of the draft, is
/// never sent, and leaves the cursor and the undo history alone.
///
/// `caret` is where the text ends, from `ComposerTextView.onEndOfTextChange`. The text view
/// measured it with its own layout, which is the only one that knows where its last glyph went;
/// measuring the draft again in SwiftUI would drift from it by kerning and a trailing space.
/// `accessory` follows the text on its line, such as a key that accepts a suggestion.
struct ComposerGhostText<Accessory: View>: View {
    let text: String
    let caret: CGRect
    @ViewBuilder var accessory: Accessory

    init(text: String, caret: CGRect, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.text = text
        self.caret = caret
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: text)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            accessory
        }
        // Starts where the line the text ends on starts, which is where the text view draws
        // that line's glyphs with the same font.
        .padding(.leading, caret.minX)
        .padding(.top, caret.minY)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
