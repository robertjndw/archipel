import AppKit
import ArchipelCore
import SwiftUI
import UISupport
import UniformTypeIdentifiers

/// Lies over a pane's content and, while a tab is dragged, takes it: a side of the pane splits it,
/// the middle moves the tab in. The tab row above has its own drops.
struct PaneDropLayer: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let worktree: Worktree
    let pane: Pane
    @State private var drop: PaneDrop?

    var body: some View {
        let isDragging = model.tabDrag != nil
        PaneDropHighlight(drop: isDragging ? drop : nil, style: model.settings.paneStyle)
            // The terminal, the composer and web pages below take drags as AppKit views, and AppKit
            // asks the topmost one under the pointer, so a SwiftUI drop target around them would
            // never hear of the tab.
            .overlay {
                TabDropCatcher(isEnabled: isDragging, resolve: resolve, onChange: show, onDrop: perform)
            }
            .onChange(of: isDragging) { drop = nil }
    }

    private func resolve(x: CGFloat, width: CGFloat) -> PaneDrop? {
        // A tab of another window is in none of this worktree's panes and gets nil.
        guard let tab = model.tabDrag?.tab, let worktree = model.workspace.worktree(id: worktree.id) else { return nil }
        return PaneDrop.resolve(
            x: x,
            width: width,
            room: worktree.panes.compactMap { window.paneFrames[$0.id]?.width }.reduce(0, +),
            minimumPaneWidth: minimumPaneWidth,
            tab: tab,
            pane: pane.id,
            in: worktree,
            canSplit: model.canSplit(worktree.panes.first { $0.id == pane.id }, in: worktree.id)
        )
    }

    private func show(_ new: PaneDrop?) {
        guard new != drop else { return }
        if new != nil { Haptics.alignment() }
        drop = new
    }

    private func perform(_ drop: PaneDrop) {
        guard let tab = model.tabDrag?.tab else { return }
        // As in the tab row: the row the drag began in may go away with its last tab and then never
        // reports the end.
        model.tabDrag = nil
        // Once AppKit is done with the drop, since the view it is talking to goes away with it.
        DispatchQueue.main.async {
            switch drop {
            case .split(let side): model.split(tab: tab, beside: pane.id, on: side)
            case .move: model.move(tab: tab, toPane: pane.id)
            }
            window.focusFocusedTab()
            Haptics.alignment()
        }
    }
}

/// Where a dragged tab would go: half of the pane, or all of it. A terminal draws the same outline
/// for a file, see `TerminalDropOutline`.
struct PaneDropHighlight: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowCornerRadius) private var windowRadius
    let drop: PaneDrop?
    let style: AppSettings.PaneStyle

    /// As the sidebar's own drop outline.
    static let inset: CGFloat = 4
    static let lineWidth: CGFloat = 1.5
    static let fillOpacity = 0.12

    static func cornerRadius(style: AppSettings.PaneStyle, windowRadius: CGFloat) -> CGFloat {
        Chrome.concentricRadius(windowRadius, inset: Chrome.paneGap(for: style) + inset)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if let drop {
                    RoundedRectangle(
                        cornerRadius: Self.cornerRadius(style: style, windowRadius: windowRadius),
                        style: Chrome.paneCornerStyle
                    )
                    .fill(.tint.opacity(Self.fillOpacity))
                    .strokeBorder(.tint, lineWidth: Self.lineWidth)
                    .padding(Self.inset)
                    .frame(width: drop == .move ? proxy.size.width : proxy.size.width / 2)
                    .offset(x: drop == .split(.right) ? proxy.size.width / 2 : 0)
                    // One shape that slides, or with Reduce Motion one for each place.
                    .id(reduceMotion ? drop : nil)
                    .transition(.opacity.animation(Motion.hover))
                }
            }
            .animation(reduceMotion ? nil : Motion.selection, value: drop)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Registered for the app's own tab type only, so files and text go to what is below it, and only
/// during a tab drag.
///
/// The view itself stays. SwiftUI puts an AppKit view that is added later behind the ones already
/// there, where the terminal would get the drag (macOS 27.3).
private struct TabDropCatcher: NSViewRepresentable {
    let isEnabled: Bool
    let resolve: (_ x: CGFloat, _ width: CGFloat) -> PaneDrop?
    let onChange: (PaneDrop?) -> Void
    let onDrop: (PaneDrop) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.catcher = self
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.catcher = self
    }

    final class CatcherView: NSView {
        var catcher: TabDropCatcher? {
            didSet {
                guard catcher?.isEnabled != oldValue?.isEnabled else { return }
                if catcher?.isEnabled == true {
                    registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.archipelTab.identifier)])
                } else {
                    unregisterDraggedTypes()
                }
            }
        }

        // Drags find the view without it, and clicks and scrolling belong to the content.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { update(sender) }
        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { update(sender) }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { catcher?.onChange(nil) }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let drop = drop(for: sender) else { return false }
            catcher?.onDrop(drop)
            return true
        }

        private func update(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let drop = drop(for: sender)
            catcher?.onChange(drop)
            guard drop != nil else { return [] }
            // SwiftUI's drags only allow a copy unless told otherwise, and an operation the source
            // does not allow is refused.
            return sender.draggingSourceOperationMask.contains(.move) ? .move : .copy
        }

        private func drop(for sender: any NSDraggingInfo) -> PaneDrop? {
            catcher?.resolve(convert(sender.draggingLocation, from: nil).x, bounds.width)
        }
    }
}

// The UI test build has no sample chats, see `AppModel.chatPreview`.
#if DEBUG && !UITESTS
private func previewHighlight(_ drop: PaneDrop) -> some View {
    WorktreeContentView()
        .overlay {
            PaneDropHighlight(drop: drop, style: .comfortable)
                .padding(Chrome.paneGap)
                .padding(.top, PaneTabBar.height)
                .ignoresSafeArea(.container, edges: .top)
        }
        .previewEnvironment(AppModel.chatPreview())
        .frame(width: 560)
}

#Preview("Dropping a Tab") {
    HStack(spacing: 0) {
        previewHighlight(.split(.left))
        previewHighlight(.move)
        previewHighlight(.split(.right))
    }
    .frame(height: 460)
}
#endif
