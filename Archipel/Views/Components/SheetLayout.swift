import SwiftUI
import UISupport

/// Shared measurements and parts of the sheets, so they open at the same sizes with their fields,
/// lists and messages in the same places.
enum SheetLayout {
    /// A question or a few fields: renaming, removing, adding a server.
    static let width: CGFloat = 460
    /// A sheet built around a list or pages: the search sheets and a project's settings.
    static let wideWidth: CGFloat = 520
    /// Height of the result list of a search sheet: eight one-line rows or six two-line ones.
    static let searchListHeight: CGFloat = 240
    /// A result with a title and a detail on one line.
    static let searchRowHeight: CGFloat = 30
    /// A result with a subtitle under its title.
    static let tallSearchRowHeight: CGFloat = 40
}

/// The field at the top of a search sheet. It keeps the keyboard while the arrows move through
/// the list below, like Spotlight.
struct SheetSearchField<Accessory: View>: View {
    /// The accessibility label. Only the prompt is visible.
    let title: String
    let prompt: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var identifier = ""
    /// Replaces the magnifying glass when the text means something specific, like an issue.
    var recognizedSymbol: String?
    /// Called with 1 for the down arrow and -1 for the up arrow.
    let onMove: (Int) -> Void
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: recognizedSymbol ?? "magnifyingglass")
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(recognizedSymbol == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                // Fixed, so a wider symbol does not push the text while someone types.
                .frame(width: 18)
                .motion(Motion.crossfade, value: recognizedSymbol)
                .accessibilityHidden(true)
            TextField(title, text: $text, prompt: Text(prompt))
                .labelsHidden()
                .focused(isFocused)
                .onKeyPress(.downArrow) { onMove(1); return .handled }
                .onKeyPress(.upArrow) { onMove(-1); return .handled }
                .onAppear { isFocused.wrappedValue = true }
                .accessibilityIdentifier(identifier)
            accessory
        }
    }
}

extension SheetSearchField where Accessory == EmptyView {
    init(
        title: String,
        prompt: String,
        text: Binding<String>,
        isFocused: FocusState<Bool>.Binding,
        identifier: String = "",
        onMove: @escaping (Int) -> Void
    ) {
        self.init(title: title, prompt: prompt, text: text, isFocused: isFocused, identifier: identifier, onMove: onMove) { EmptyView() }
    }
}

/// The results under a search sheet's field. One click selects a row, two confirm it.
struct SheetSearchList<Item: Identifiable, Row: View, Empty: View>: View {
    let items: [Item]
    let selectedID: Item.ID?
    var rowHeight = SheetLayout.searchRowHeight
    /// The headings of a grouped list, by the first item of each group.
    var headings: [Item.ID: String] = [:]
    /// The one item that isn't held to `rowHeight`.
    var expandedID: Item.ID?
    let onSelect: (Item) -> Void
    let onConfirm: (Item) -> Void
    /// A click below the last row. Nil where something is always selected.
    var onDeselect: (() -> Void)?
    @ViewBuilder let row: (Item, _ isSelected: Bool) -> Row
    /// Shown in place of the rows when there are none.
    @ViewBuilder let empty: Empty

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        let isSelected = item.id == selectedID
                        // One view per item, so scrolling to a group's first row shows its heading too.
                        VStack(spacing: 0) {
                            if let heading = headings[item.id] {
                                Text(heading)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 12)
                                    .padding(.bottom, 4)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            row(item, isSelected)
                                .frame(height: item.id == expandedID ? nil : rowHeight)
                                .contentShape(.rect)
                                .onTapGesture(count: 2) { onConfirm(item) }
                                .onTapGesture { onSelect(item) }
                                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                        }
                    }
                }
                .frame(minHeight: onDeselect == nil ? nil : SheetLayout.searchListHeight, alignment: .top)
                .contentShape(.rect)
                .onTapGesture { onDeselect?() }
            }
            // A form that hugs its content turns scrolling off, and that reaches nested scroll
            // views through the environment.
            .scrollDisabled(false)
            // Fixed so the sheet never changes height while typing or filtering; macOS keeps sheets
            // vertically centred, so any resize would move the field away from the pointer.
            .frame(height: SheetLayout.searchListHeight)
            .overlay {
                if items.isEmpty {
                    empty
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
            .onChange(of: selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}

/// Shown when a search sheet can't list anything, with a button if there is something to do about it.
struct SheetSearchUnavailable: View {
    let title: String
    let symbol: String
    let message: String
    var action: (title: String, perform: () -> Void)?

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(message)
                .textSelection(.enabled)
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.link)
                    // Otherwise the link inherits the secondary color of the empty state.
                    .foregroundStyle(.tint)
                    .padding(.top, 4)
            }
        }
    }
}

/// An error in a sheet's footer or form. Selectable, since it is often git's own output and
/// worth pasting into a search.
struct SheetFailureLabel: View {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
            .textSelection(.enabled)
    }
}

extension View {
    /// The sheet's title above its content. macOS only draws a navigation title in a window, so a
    /// sheet has to show its own. Apply it before the sheet's width, or the title widens it. Leave
    /// it out where a step names itself, as `MachineStep` does.
    func sheetTitle(_ title: LocalizedStringKey) -> some View {
        sheetTitle(Text(title))
    }

    func sheetTitle(_ title: Text) -> some View {
        VStack(spacing: 0) {
            title
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The text of a grouped form's section headers starts here too.
                .padding(.horizontal, 30)
                .padding(.top, 20)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("sheet.title")
            self
        }
        // VoiceOver reads this one when the sheet opens.
        .navigationTitle(title)
    }

    /// Capsule buttons, like the app's other action buttons. Apply it after the sheet's `toolbar`,
    /// or it does not reach Cancel and the confirming button. Bordered buttons in the form follow.
    func sheetButtons() -> some View {
        capsuleButtons()
    }

    /// Gives every bordered button in here the shape of the app's action buttons. Pop-ups, segmented
    /// controls and buttons that are only a glyph keep their own.
    func capsuleButtons() -> some View {
        buttonBorderShape(.capsule)
    }

    /// The inset and the selection fill of a row in a search sheet's list.
    func searchRowSelection(_ isSelected: Bool) -> some View {
        padding(.horizontal, 8)
            .frame(maxHeight: .infinity)
            .background {
                if isSelected {
                    // The same soft accent as the command palette. A solid fill needs white text,
                    // which is unreadable on a light accent such as yellow.
                    RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous).fill(.tint.opacity(0.22))
                }
            }
    }
}
