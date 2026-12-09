import AppKit
import SwiftUI

/// The button that hides and shows the sidebar. There is one for the whole window, laid over the
/// columns.
///
/// It sits at the end of the sidebar's header and moves with the sidebar's edge while the column
/// slides. Next to the window buttons it stops, and the first pane slides in under it. The sidebar
/// and the first pane used to have a button each, and a toggle looked like one icon going away
/// and another one showing up.
struct SidebarToggle: View {
    @Environment(AppModel.self) private var model
    @Environment(\.showsWindowButtons) private var showsWindowButtons
    let split: SidebarSplit
    let isCollapsed: Bool
    let action: () -> Void

    static let width = Chrome.controlHeight + 4
    /// From the sidebar's edge to the button's. Puts the glyph 10pt from the edge, like the rows
    /// below it.
    fileprivate static let trailingInset: CGFloat = 1.5

    /// Where the button stops, from the window's leading edge: after the window buttons, or just
    /// inside the first card in full screen, where there are none.
    static func restingMinX(for style: AppSettings.PaneStyle, showsWindowButtons: Bool) -> CGFloat {
        showsWindowButtons ? WindowButtons.trailingEdge(for: style) : WindowButtons.topInset(for: style) + 4
    }

    var body: some View {
        let style = model.settings.paneStyle
        SidebarToggleTrack(
            split: split,
            restingMinX: Self.restingMinX(for: style, showsWindowButtons: showsWindowButtons),
            isCollapsed: isCollapsed,
            action: action
        )
        .frame(height: PaneTabBar.height)
        .padding(.top, WindowButtons.topInset(for: style))
        .frame(maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
    }
}

private struct SidebarToggleButton: View {
    let isCollapsed: Bool
    let action: () -> Void

    var body: some View {
        Button(isCollapsed ? "Show Sidebar" : "Hide Sidebar", systemImage: "sidebar.left", action: action)
            .labelStyle(.iconOnly)
            // Smaller than the tab row's other buttons. In the sidebar's header a highlight of
            // their size touches the Add Project button and the first pane.
            .buttonStyle(GlyphButtonStyle(height: Chrome.controlHeight - 4))
            .foregroundStyle(.secondary)
            .help(isCollapsed ? "Show Sidebar" : "Hide Sidebar")
    }
}

/// Moves the button in AppKit, whenever the sidebar's frame changes. A position that went through
/// SwiftUI state would arrive a frame late, and the button would lag behind the edge.
private struct SidebarToggleTrack: NSViewRepresentable {
    let split: SidebarSplit
    let restingMinX: CGFloat
    let isCollapsed: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> Track {
        Track(split: split, button: SidebarToggleButton(isCollapsed: isCollapsed, action: action))
    }

    func updateNSView(_ view: Track, context: Context) {
        view.button.rootView = SidebarToggleButton(isCollapsed: isCollapsed, action: action)
        view.restingMinX = restingMinX
        view.place()
    }

    final class Track: NSView {
        let button: NSHostingView<SidebarToggleButton>
        var restingMinX: CGFloat = 0
        private let split: SidebarSplit
        private weak var sidebar: NSView?
        private var observers: [NSObjectProtocol] = []

        init(split: SidebarSplit, button: SidebarToggleButton) {
            self.split = split
            self.button = NSHostingView(rootView: button)
            super.init(frame: .zero)
            // Its frame is set by hand. Without this the hosting view adds size constraints of
            // its own.
            self.button.sizingOptions = []
            // It sits in the title bar's safe area, which would push the glyph down.
            self.button.safeAreaRegions = []
            addSubview(self.button)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        // The track spans the top line of the window. Clicks next to the button have to reach
        // what is under it: the tabs, the header's other buttons, the window drag.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            place()
        }

        override func layout() {
            super.layout()
            place()
        }

        func place() {
            observeSidebar()
            let size = NSSize(width: SidebarToggle.width, height: Chrome.controlHeight)
            let carried = sidebarEdge() - SidebarToggle.trailingInset - size.width
            let origin = NSPoint(x: max(restingMinX, carried), y: (bounds.height - size.height) / 2)
            let frame = backingAlignedRect(NSRect(origin: origin, size: size), options: .alignAllEdgesNearest)
            if button.frame != frame { button.frame = frame }
        }

        /// Where the sidebar ends, in this view's coordinates. 0 while it is hidden.
        private func sidebarEdge() -> CGFloat {
            guard let sidebar, sidebar.window != nil, !sidebar.isHiddenOrHasHiddenAncestor else { return 0 }
            return convert(sidebar.bounds, from: sidebar).maxX
        }

        /// The split view may not exist yet when this view lands in the window, so every placement
        /// tries again until the sidebar is found.
        private func observeSidebar() {
            guard sidebar == nil, let found = split.sidebarView else { return }
            sidebar = found
            // The slide does not change the frame of the sidebar's own view. It moves a container
            // a few levels up, the one the split view arranges, so every view on the way is watched.
            var moving: NSView? = found
            while let view = moving, !(view is NSSplitView) {
                view.postsFrameChangedNotifications = true
                // No queue: the button has to move in the layout pass that moved the sidebar.
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: view, queue: nil
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.place() }
                })
                moving = view.superview
            }
        }
    }
}
