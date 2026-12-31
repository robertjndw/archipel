import AppKit
import ArchipelCore
import QuartzCore
import SwiftUI
import UISupport

/// The island picker at the bottom of the sidebar. Built like the inspector's Files/Changes
/// switcher: one glass capsule with a tinted fill under the selected island, which shows its name
/// while the others show only their icon.
///
/// The selection is a plain fill because glass inside the glass capsule renders badly. With a
/// single island there is nothing to pick, so only its name is shown, as a button that still has
/// the context menu.
///
/// If the longest name does not fit (narrow sidebar, many islands), the selected island shows only
/// its icon too. The longest, not its own: otherwise only the islands with short names would get
/// one. The row scrolls only when the icons alone do not fit.
struct IslandSwitcher: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @State private var editor: IslandEditor.Mode?
    @State private var deleting: Island?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether the longest island name fits. Measured rather than left to ViewThatFits, so
    /// the name can fold away with an animation instead of the row being swapped for another one.
    @State private var showsName = false
    /// The room between the gutters, and what the row needs with the longest island name.
    /// Kept by reference: the room changes on every frame while the sidebar is resized, and as
    /// state it would evaluate the switcher again each time. Only `showsName` needs to be state.
    @State private var widths = Widths()
    /// The island the row draws as selected. It follows the real selection a moment later.
    ///
    /// A switch mounts the new island's panes, which blocks the main thread. An animation started
    /// together with the switch froze for that time and then jumped to its end. Started after the
    /// main thread is free again, the name animates over its full length.
    ///
    /// The highlight follows this too. Sent off with the lists, it got to the new island while
    /// the row still showed the old one as selected.
    @State private var drawnID: Island.ID?

    private final class Widths {
        var available: CGFloat = 0
        var withName: CGFloat = 0
        var fitsName: Bool { withName > 0 && withName <= available }
    }

    /// Room for the new island button on the trailing side.
    private static let trailingGutter: CGFloat = 32
    /// Just enough to keep the capsule off the sidebar's edge. Mirroring the trailing gutter would
    /// center the capsule but leaves too little room for the islands in a narrow sidebar.
    private static let leadingGutter: CGFloat = 8

    var body: some View {
        let islands = model.workspace.islands
        let selectedID = window.selectedIsland?.id
        // After its island is deleted there is nothing left to draw, so the row moves on at once.
        let drawnID = drawnID.flatMap { model.workspace.island(id: $0) }?.id ?? selectedID
        let summaries = model.islandSummaries()
        let isSwitching = islands.count > 1

        // ViewThatFits takes the plain row while it fits, so the capsule hugs and centers the islands;
        // only when it does not does the scrolling variant take the full width.
        ViewThatFits(in: .horizontal) {
            row(islands, selectedID: drawnID, summaries: summaries, showsName: showsName)
                .background {
                    if isSwitching { highlight(islands, selectedID: drawnID, showsName: showsName) }
                }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    row(islands, selectedID: drawnID, summaries: summaries, showsName: false)
                        .background(alignment: .leading) {
                            if isSwitching { highlight(islands, selectedID: drawnID, showsName: false) }
                        }
                }
                // .hidden still shows a scroller when the system is set to always show them.
                .scrollIndicators(.never)
                // At once when the row appears, which is at launch or when a narrowing sidebar
                // swaps it in: animated, it would slide over from the first island every time.
                .onAppear {
                    if let selectedID { proxy.scrollTo(selectedID, anchor: .center) }
                }
                // With the names and the highlight, for the reason at `drawnID`.
                .onChange(of: drawnID) {
                    guard let drawnID else { return }
                    withAnimation(reduceMotion ? nil : Motion.page) { proxy.scrollTo(drawnID, anchor: .center) }
                }
            }
        }
        // The highlight is at its final place at once while the row around it still grows.
        .clipShape(.capsule)
        .glassEffect(isSwitching ? .regular : .identity, in: .capsule)
        .background {
            // The row as it would be with the longest name, laid out on its own and never shown.
            outline(of: islands, selectedID: drawnID, showsName: true, sizingNames: Set(islands.map(\.name)).sorted())
                .fixedSize()
                .hidden()
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    widths.withName = $0
                    updateShowsName()
                }
        }
        .frame(maxWidth: .infinity)
        .background {
            Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                widths.available = $0
                updateShowsName()
            }
        }
        .padding(.leading, Self.leadingGutter)
        .padding(.trailing, Self.trailingGutter)
        .overlay(alignment: .trailing) {
            Button("New Island", systemImage: "plus") { editor = .create }
                .labelStyle(.iconOnly)
                .buttonStyle(GlyphButtonStyle(height: Chrome.bottomControlHeight))
                .foregroundStyle(.secondary)
                .help("New Island")
                .frame(width: Self.trailingGutter)
        }
        .animation(reduceMotion ? nil : Motion.selection, value: showsName)
        // The bottom line runs through the middle of this, as it does through the status bar.
        .frame(height: 2 * Chrome.bottomLineInset)
        .animation(reduceMotion ? nil : Motion.page, value: drawnID)
        // A set, because a drag along the strip already animates the order.
        .animation(reduceMotion ? nil : Motion.page, value: Set(islands.map(\.id)))
        .onChange(of: selectedID, initial: true) { _, id in
            // Two run loop turns, because the first one can still be part of the mount.
            DispatchQueue.main.async {
                DispatchQueue.main.async { self.drawnID = id }
            }
        }
        .sheet(item: $editor) { mode in
            IslandEditor(mode: mode)
        }
        .confirmationDialog(
            "Delete the island “\(deleting?.name ?? "")”?",
            item: $deleting
        ) { island in
            Button("Delete Island", role: .destructive) { model.removeIsland(island.id) }
        } message: { island in
            Text(model.deletionMessage(for: island))
        }
    }

    private func updateShowsName() {
        if showsName != widths.fitsName { showsName = widths.fitsName }
    }

    private func row(_ islands: [Island], selectedID: Island.ID?, summaries: [Island.ID: AttentionSummary], showsName: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(islands.enumerated()), id: \.element.id) { index, island in
                IslandButton(
                    id: island.id,
                    name: island.name,
                    symbol: island.symbol,
                    tint: island.tint.color,
                    isSelected: island.id == selectedID,
                    showsName: showsName,
                    summary: summaries[island.id] ?? .zero,
                    pulse: model.islandPulses[island.id],
                    shortcutIndex: index < 9 ? index + 1 : nil
                )
                .id(island.id)
                .contextMenu { IslandMenu(island: island, editor: $editor, deleting: $deleting) }
                .accessibilityActions { orderActions(for: island) }
                // A deleted one goes at once. It would keep drawing where it was, under the
                // neighbours that close up over it.
                .motionTransition(
                    .asymmetric(insertion: .scale(scale: 0.6).combined(with: .opacity), removal: .identity), reduced: .fadeIn
                )
            }
            // Dragging an island along the strip reorders it, which is also what ⌃1 to ⌃9 follow.
            .reorderable()
        }
        // Same problem as in the tab row: without its own accessibility element, the first island reports the
        // frame of the whole strip, and a click on its center hits another island.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Islands")
        .reorderContainer(for: Island.self, isEnabled: islands.count > 1) { difference in
            for id in difference.sources {
                switch difference.destination.position {
                case .before(let target): model.moveIsland(id, before: target)
                case .end: model.moveIsland(id, before: nil)
                }
            }
        }
        // Same setup as the tab row. Without these two the sidebar's folder drop gets the drag
        // and rejects it. The destination is empty because the reorder container does the move.
        .dragContainer(for: IslandDragItem.self) { ids in ids.map(IslandDragItem.init) }
        .dropDestination(for: IslandDragItem.self) { _, _ in }
        .padding(2)
    }

    /// An invisible copy of the row, with only what decides the width of its buttons. The switcher
    /// lays it out to learn how much room the row needs and where a button comes to rest. With real
    /// buttons, everything else they show would be built again for each copy.
    private func outline(of islands: [Island], selectedID: Island.ID?, showsName: Bool, sizingNames: [String] = []) -> some View {
        HStack(spacing: 2) {
            ForEach(islands) { island in
                let isSelected = island.id == selectedID
                HStack(spacing: 0) {
                    Color.clear.frame(width: IslandButton.iconWidth)
                    IslandName(name: island.name, sizingNames: sizingNames, isShown: isSelected && showsName)
                }
                .islandButtonFrame(isNamed: isSelected && showsName)
                .anchorPreference(key: SelectedIslandBounds.self, value: .bounds) { isSelected ? $0 : nil }
            }
        }
        .padding(2)
    }

    /// Only the moves that can happen; a disabled action is just noise in the rotor.
    @ViewBuilder
    private func orderActions(for island: Island) -> some View {
        if model.canMoveIsland(island.id, by: -1) {
            Button("Move Left") { model.moveIsland(island.id, by: -1) }
        }
        if model.canMoveIsland(island.id, by: 1) {
            Button("Move Right") { model.moveIsland(island.id, by: 1) }
        }
    }

    /// The fill under the island the row draws as selected.
    ///
    /// It needs to know where that island's button ends up, and the row cannot say: its buttons
    /// change width over the animation, so their frames arrive a frame at a time. So the row is
    /// laid out a second time, as an outline, as it will be once the switch is done and without any
    /// animation, and the fill is placed on the selected button of that one. Both rows are laid
    /// out the same way in the same place, so that is where the visible button comes to rest.
    ///
    /// One fill behind the whole row rather than a matchedGeometryEffect, which would be declared
    /// twice here, once in each ViewThatFits variant, with the two sources fighting over the frame.
    private func highlight(_ islands: [Island], selectedID: Island.ID?, showsName: Bool) -> some View {
        let tint = islands.first { $0.id == selectedID }?.tint.color
        return outline(of: islands, selectedID: selectedID, showsName: showsName)
            .opacity(0)
            .backgroundPreferenceValue(SelectedIslandBounds.self) { anchor in
                GeometryReader { proxy in
                    if let anchor, let tint, let selectedID {
                        // A fill and nothing else, like the Files/Changes switcher's.
                        IslandPill(frame: proxy[anchor], color: tint.opacity(0.18), island: selectedID, slides: !reduceMotion)
                    }
                }
            }
            .fixedSize()
            .transaction {
                $0.animation = nil
                $0.disablesAnimations = true
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// An island's context menu. A separate view, so that what only the menu needs isn't read for every
/// island each time the workspace changes.
private struct IslandMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let island: Island
    @Binding var editor: IslandEditor.Mode?
    @Binding var deleting: Island?

    var body: some View {
        Button("Open in New Window", systemImage: "macwindow.badge.plus") { model.openNewWindow(on: island.id) }
        Divider()
        Button("Edit Island…", systemImage: "pencil") { editor = .edit(island) }
        Button("New Island…", systemImage: "plus") { editor = .create }
        if model.workspace.islands.count > 1 {
            Divider()
            // Dragging does the same; these work without a pointer.
            Button("Move Left", systemImage: "arrow.left") { model.moveIsland(island.id, by: -1) }
                .disabled(!model.canMoveIsland(island.id, by: -1))
            Button("Move Right", systemImage: "arrow.right") { model.moveIsland(island.id, by: 1) }
                .disabled(!model.canMoveIsland(island.id, by: 1))
        }
        Divider()
        Button("Archive Island", systemImage: "archivebox") { model.requestArchive(of: island, in: window) }
            .disabled(!model.canArchive(island))
        // The ellipsis promises a confirmation, which an empty island does not get.
        Button(island.projects.isEmpty ? "Delete Island" : "Delete Island…", systemImage: "trash", role: .destructive) {
            // An empty island has nothing to lose, so it goes without asking.
            if island.projects.isEmpty { model.removeIsland(island.id) } else { deleting = island }
        }
        .disabled(model.workspace.islands.count < 2)
        if !model.archiveEntries.isEmpty {
            Divider()
            Button("Show Archive…", systemImage: "archivebox") { model.showArchive() }
        }
    }
}

/// Takes only what it draws. The `Island` changes with every tab in it, and a closure with every
/// update of the switcher, so either would draw all the buttons again each time.
private struct IslandButton: View {
    static let iconWidth: CGFloat = 16

    let id: Island.ID
    let name: String
    let symbol: String
    let tint: Color
    let isSelected: Bool
    /// Off when the switcher is too narrow for it; the island is then marked by the fill alone.
    let showsName: Bool
    let summary: AttentionSummary
    /// The glows of the island's worktrees while it is not the one on screen.
    let pulse: StatusPulseCount?
    let shortcutIndex: Int?
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    /// Only bumped on selection. Keying the bounce on isSelected would also bounce the island you leave.
    @State private var arrivals = 0

    var body: some View {
        let isNamed = isSelected && showsName
        Button {
            // Felt here, not on every switch: shortcuts and jumps are not under the trackpad,
            // and a swipe has its own tick at halfway.
            if !isSelected { Haptics.levelChange() }
            window.select(island: id, holdingPane: true)
        } label: {
            HStack(spacing: 0) {
                // Two images faded against each other instead of switching symbolVariant. Swapping
                // the variant leaves the old glyph drawn at its old position while the row reflows.
                ZStack {
                    // Breathing on an island you are not looking at says agents are busy there. That
                    // hosts the image in a view of its own, which animations from out here do not
                    // reach: so the bounce is inside, the fade outside, and the color, which would
                    // jump on a switch, is the one it has whenever it shows.
                    Image(systemName: symbol)
                        .foregroundStyle(.secondary)
                        .bounceOnArrival(of: summary.needsAttention)
                        .breathing(isActive: summary.working > 0 && !isSelected && appearsActive)
                        // The button names the island. A hosted view would add its symbol to that.
                        .accessibilityHidden(true)
                        .opacity(isSelected ? 0 : 1)
                    Image(systemName: symbol)
                        .symbolVariant(.fill)
                        .bounceOnArrival(of: summary.needsAttention)
                        .opacity(isSelected ? 1 : 0)
                }
                // A small dip and settle on the island you switch to: it happens on every switch, so
                // it stays quiet. Plain scale keyframes rather than .symbolEffect(.bounce) to stay
                // clear of symbol effect rendering mid-reflow.
                .keyframeAnimator(initialValue: 1.0, trigger: arrivals) { content, scale in
                    content.scaleEffect(scale)
                } keyframes: { _ in
                    SpringKeyframe(0.88, duration: 0.1, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.3, spring: .snappy(extraBounce: 0.1))
                }
                .frame(width: Self.iconWidth)
                .statusSpot(pulse, diameter: 26)
                .overlay(alignment: .topTrailing) {
                    StatusDot(summary: summary)
                        .offset(x: 3, y: -2)
                }
                IslandName(name: name, isShown: isNamed)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
            .islandButtonFrame(isNamed: isNamed)
            // Needed on top of the switcher's animation. On a mouse click the clicked button
            // otherwise skips it, so its name pops open at once and the next island slides over it.
            .animation(reduceMotion ? nil : Motion.page, value: isSelected)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : Motion.status, value: summary)
        .onChange(of: isSelected) {
            if isSelected && !reduceMotion { arrivals += 1 }
        }
        .help(help)
        .accessibilityLabel(name)
        .accessibilityValue(summary.accessibilityDescription)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var help: String {
        let shortcut = shortcutIndex.map { " (⌃\($0))" } ?? ""
        let state = summary.accessibilityDescription
        return state.isEmpty ? name + shortcut : "\(name)\(shortcut): \(state)"
    }
}

/// An island's name beside its icon.
///
/// Always in the tree and unrolled by width instead of inserted with a transition: a removed view keeps
/// drawing at its old spot while the stack closes up, so the outgoing name would slide over its
/// neighbours' icons.
private struct IslandName: View {
    let name: String
    /// Only set in the outline that measures. Makes the name as wide as the longest of these.
    var sizingNames: [String] = []
    let isShown: Bool

    var body: some View {
        ZStack {
            Text(name)
            ForEach(sizingNames, id: \.self) { Text($0).hidden() }
        }
        .lineLimit(1)
        .truncationMode(.tail)
        // Capped, but never wider than the name: a bare maxWidth would take all 96pt.
        .frame(maxWidth: 96)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, 4)
        .opacity(isShown ? 1 : 0)
        .blur(radius: isShown ? 0 : 3)
        .modifier(HorizontalReveal(progress: isShown ? 1 : 0))
        .accessibilityHidden(true)
    }
}

extension View {
    /// Shared by an island's button and its outline, so that both come out the same size.
    fileprivate func islandButtonFrame(isNamed: Bool) -> some View {
        font(.subheadline.weight(.semibold))
            .padding(.horizontal, isNamed ? 8 : 5)
            // Inside the row's 2pt inset, so the capsule is a small control: the strip under the
            // cards has no room for more.
            .frame(height: Chrome.bottomControlHeight - 4)
    }
}

/// What is going on inside an island, as a dot on the corner of its icon: orange while something
/// waits for you, red for a failure, green for a result you have not seen, the colors the sidebar uses
/// for the same states. No count: at this size a number covers the icon, and the tooltip, VoiceOver
/// and the Dock badge carry it. The ring is cut out in the surface's color so the dot sits on the
/// icon instead of running into its strokes.
struct StatusDot: View {
    let summary: AttentionSummary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        ZStack {
            if let color {
                StatusDotShape(state: summary.next, differs: differentiateWithoutColor)
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .background {
                        StatusDotShape(state: summary.next, differs: differentiateWithoutColor)
                            .fill(Chrome.windowSurface)
                            .padding(-1.5)
                    }
                    .transition(reduceMotion ? .crossfade : .scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : Motion.status, value: color)
        .accessibilityHidden(true)
    }

    /// Not `dominant`: the dot has no way to say "working", and an unread result should not go
    /// unmarked because something else is still running.
    private var color: Color? {
        switch summary.next {
        case .needsUser: StatusPulse.needsInput.color
        case .failed: StatusPulse.failed.color
        case .unread: StatusPulse.finished.color
        case .working, nil: nil
        }
    }
}

/// A circle, or a shape for each state when color alone must not tell them apart: a square for waiting
/// and a triangle for a failure.
struct StatusDotShape: Shape {
    let state: SessionActivity.Attention?
    let differs: Bool

    nonisolated func path(in rect: CGRect) -> Path {
        switch state {
        case .needsUser where differs:
            return Path(roundedRect: rect, cornerRadius: 1.5)
        case .failed where differs:
            return Path { path in
                path.move(to: CGPoint(x: rect.midX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.closeSubpath()
            }
        default:
            return Path(ellipseIn: rect)
        }
    }
}

/// The switcher's highlight as a layer. Its slide from one island to the next is handed to Core
/// Animation with the spring the row's names use, so it keeps moving if the app is still busy
/// with the switch. Any other change of its frame, like a sidebar being resized, is followed at
/// once.
private struct IslandPill: NSViewRepresentable {
    let frame: CGRect
    let color: Color
    let island: Island.ID
    let slides: Bool

    func makeNSView(context: Context) -> PillView { PillView() }

    func updateNSView(_ view: PillView, context: Context) {
        view.show(frame: frame, color: NSColor(color), island: island, slides: slides)
    }

    final class PillView: NSView {
        private let pill = CALayer()
        private var target = CGRect.zero
        private var island: Island.ID?
        /// The island and the place in the window the pill was last laid out for.
        private var shown: (island: Island.ID, frame: CGRect)?
        private var slides = false
        private var nextKey = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(pill)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var isFlipped: Bool { true }

        // It sits behind the buttons and must never take a click.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(frame: CGRect, color: NSColor, island: Island.ID, slides: Bool) {
            target = frame
            self.island = island
            self.slides = slides
            // Its own appearance, so a dynamic color resolves for this view's light or dark mode.
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let resolved = color.cgColor
                guard pill.backgroundColor != resolved else { return }
                if shown != nil, slides {
                    let fade = CABasicAnimation(keyPath: "backgroundColor")
                    fade.fromValue = pill.presentation()?.backgroundColor ?? pill.backgroundColor
                    fade.duration = 0.2
                    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    pill.add(fade, forKey: "color")
                }
                pill.backgroundColor = resolved
            }
            needsLayout = true
        }

        /// In layout, where this view's own place in the window is settled: the row it belongs to
        /// is re-centered when the names change width, and the slide has to start from where the
        /// pill is on screen, not from where it was inside this view.
        override func layout() {
            super.layout()
            guard let island, window != nil else { return }
            var frame = convert(target, to: nil)
            // The row this sits in is centered on one whose width is still animating, which moves
            // it back and forth by a fraction of a point until that is done. Not followed.
            if let shown, shown.island == island, shown.frame.isWithinAPoint(of: frame) { frame = shown.frame }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            if let shown, shown.island != island, slides {
                // Where it is on screen, the springs still running included.
                let running = pill.presentation().map { ($0.position.x - pill.position.x, $0.bounds.width - pill.bounds.width) } ?? (0, 0)
                let from = (x: shown.frame.midX + running.0, width: shown.frame.width + running.1)
                add(distance: from.x - frame.midX, to: "position.x")
                add(distance: from.width - frame.width, to: "bounds.size.width")
            }
            pill.frame = convert(frame, from: nil)
            pill.cornerRadius = frame.height / 2
            shown = (island, frame)
        }

        private func add(distance: Double, to keyPath: String) {
            let spring = PageSpring(position: distance, response: IslandSwipeState.switchResponse, damping: IslandSwipeState.damping)
            guard !spring.isSettled else { return }
            pill.add(CAKeyframeAnimation(keyPath: keyPath, adding: spring), forKey: "spring-\(nextKey)")
            nextKey += 1
        }
    }
}

extension CGRect {
    fileprivate func isWithinAPoint(of other: CGRect) -> Bool {
        abs(minX - other.minX) < 1 && abs(minY - other.minY) < 1 && abs(width - other.width) < 1 && abs(height - other.height) < 1
    }
}

private struct SelectedIslandBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Lays its content out at full width but only claims, and shows, a share of it. Animating the share
/// grows a label out from under the icon and collapses it again without anything overlapping.
private struct HorizontalReveal: ViewModifier, Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        RevealLayout(progress: progress) { content }
            .clipped()
    }
}

private struct RevealLayout: Layout {
    var progress: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(.unspecified) else { return .zero }
        return CGSize(width: size.width * min(max(progress, 0), 1), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let size = subview.sizeThatFits(.unspecified)
        subview.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
    }
}

struct IslandEditor: View {
    enum Mode: Identifiable {
        case create
        case edit(Island)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let island): island.id.uuidString
            }
        }
    }

    static let symbols = [
        "square.stack.3d.up", "house", "briefcase", "building.2", "person.2", "heart",
        "globe", "leaf", "flask", "hammer", "book", "gamecontroller",
        "music.note", "paintbrush", "shippingbox", "star", "bolt", "cloud",
        "terminal", "cpu", "graduationcap", "camera", "cart", "airplane",
    ]

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let mode: Mode
    @State private var name = ""
    @State private var symbol = IslandEditor.symbols[0]
    @State private var tint = Tint.blue
    @State private var boundary = Boundary.fullAccess

    var body: some View {
        VStack(spacing: 0) {
            preview
                .padding(.top, 24)
                .padding(.bottom, 8)
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("Island Name"))
                }
                Section("Color") {
                    swatches
                }
                Section("Icon") {
                    SymbolPicker(
                        selection: $symbol,
                        suggestions: Self.symbols,
                        tint: tint.color,
                        includesFillVariants: false,
                        // The suggestions' three rows, and half of a fourth so that search results
                        // show that they scroll.
                        fixedGridHeight: 142
                    )
                }
                // As in the project settings: hidden while the experimental setting is off, and the
                // stored choice is saved back untouched.
                if model.settings.worktreeBoundariesEnabled {
                    Section {
                        Picker("File access", selection: $boundary) {
                            ForEach(Boundary.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    } header: {
                        Text("Access")
                    } footer: {
                        Text(accessFooter)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
        }
        .frame(width: SheetLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .untinted()
            }
            ToolbarItem(placement: .confirmationAction) {
                // The island's own color, as it is being chosen, rather than the selected island's.
                Button(isEditing ? "Save" : "Create") { commit() }
                    .disabled(trimmedName.isEmpty)
                    .tint(tint.color)
            }
        }
        .sheetButtons()
        .onAppear {
            if case .edit(let island) = mode {
                name = island.name
                symbol = island.symbol
                tint = island.tint
                boundary = island.boundary
            }
        }
    }

    private var preview: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .symbolVariant(.fill)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.legible(on: tint.color))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 60, height: 60)
                // The icon tile proportion `ProjectIconTile` uses (size * 0.26), so an island's
                // tile reads like a project's.
                .background(tint.color.gradient, in: .rect(cornerRadius: 60 * 0.26, style: .continuous))
                .animation(reduceMotion ? nil : Motion.change, value: tint)
                .animation(reduceMotion ? nil : Motion.change, value: symbol)
            Text(trimmedName.isEmpty ? (isEditing ? "Island" : "New Island") : trimmedName)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(trimmedName.isEmpty ? .secondary : .primary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }

    /// Worded so both choices take about the same room: the sheet sizes to its form and would jump
    /// as the choice changes. A new island has no sessions yet, so only an edit mentions them.
    private var accessFooter: String {
        let effect = switch boundary {
        case .fullAccess:
            String(localized: "Agents, shells and scripts in this island can change files anywhere you can, unless a project's settings say otherwise.")
        case .worktreeOnly:
            String(localized: "Agents, shells and scripts in this island can change files only in their own worktree, unless a project's settings say otherwise.")
        }
        var sentences = [effect]
        if boundary == .worktreeOnly, hasRemoteProjects { sentences.append(Boundary.noneOnOtherMachines) }
        if isEditing { sentences.append(Boundary.appliesFromNowOn) }
        return sentences.joined(separator: " ")
    }

    private var swatches: some View {
        TintSwatchPicker(selection: Binding<Tint?>(get: { tint }, set: { if let newTint = $0 { tint = newTint } }))
    }

    private var hasRemoteProjects: Bool {
        if case .edit(let island) = mode { island.projects.contains(where: \.folderURL.isRemote) } else { false }
    }

    private var isEditing: Bool {
        if case .edit = mode { true } else { false }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit() {
        switch mode {
        case .create: model.addIsland(name: trimmedName, symbol: symbol, tint: tint, boundary: boundary)
        case .edit(let island): model.updateIsland(island.id, name: trimmedName, symbol: symbol, tint: tint, boundary: boundary)
        }
        dismiss()
    }
}

#if DEBUG
private extension AppModel {
    /// Personal is selected, so the Work island shows its attention badge.
    static func previewPersonalIsland() -> AppModel {
        var workspace = PreviewFixtures.workspace
        workspace.selectedIslandID = PreviewFixtures.personalIslandID
        return AppModel(preview: workspace, activities: PreviewFixtures.activities)
    }

    static func previewManyIslands() -> AppModel {
        var workspace = PreviewFixtures.workspace
        workspace.islands += [
            Island(name: "Open Source", symbol: "star", tint: .yellow),
            Island(name: "Experiments", symbol: "flask", tint: .purple),
            Island(name: "Clients", symbol: "building.2", tint: .red),
            Island(name: "Games", symbol: "gamecontroller", tint: .pink),
            Island(name: "Music", symbol: "music.note", tint: .teal),
        ]
        workspace.selectedIslandID = workspace.islands[3].id
        return AppModel(preview: workspace, activities: PreviewFixtures.activities)
    }
}

private func previewIslandSwitchers() -> some View {
    VStack(spacing: 4) {
        IslandSwitcher().previewEnvironment(AppModel.preview())
        IslandSwitcher().previewEnvironment(AppModel.previewPersonalIsland())
        IslandSwitcher().previewEnvironment(AppModel.previewManyIslands())
        IslandSwitcher().previewEnvironment(AppModel.emptyPreview())
    }
    .frame(width: 280)
    .padding(.vertical)
    .background(.background)
}

#Preview("Switcher") {
    HStack(spacing: 0) {
        previewIslandSwitchers()
        previewIslandSwitchers()
            .environment(\.colorScheme, .dark)
    }
}

#Preview("Status Dots") {
    Grid(horizontalSpacing: 20, verticalSpacing: 12) {
        GridRow {
            ForEach(["Waiting", "Error", "Finished"], id: \.self) { Text($0).font(.caption) }
        }
        ForEach([false, true], id: \.self) { differs in
            GridRow {
                StatusDotShape(state: .needsUser, differs: differs).fill(StatusPulse.needsInput.color).frame(width: 6, height: 6)
                StatusDotShape(state: .failed, differs: differs).fill(StatusPulse.failed.color).frame(width: 6, height: 6)
                StatusDotShape(state: .unread, differs: differs).fill(StatusPulse.finished.color).frame(width: 6, height: 6)
            }
        }
    }
    .scaleEffect(2)
    .frame(width: 360, height: 140)
}

#Preview("New Island") {
    IslandEditor(mode: .create)
        .environment(AppModel.emptyPreview())
}

#Preview("Edit Island") {
    IslandEditor(mode: .edit(PreviewFixtures.workIsland))
        .environment(AppModel.preview())
}

#Preview("Edit Island, this worktree only") {
    var island = PreviewFixtures.workIsland
    island.boundary = .worktreeOnly
    let model = AppModel.preview()
    model.settings.worktreeBoundariesEnabled = true
    return IslandEditor(mode: .edit(island))
        .environment(model)
}

#Preview("Edit Island, projects on other machines") {
    let model = AppModel.remotePreview()
    var island = model.workspace.islands[0]
    island.boundary = .worktreeOnly
    return IslandEditor(mode: .edit(island))
        .environment(model)
}
#endif
