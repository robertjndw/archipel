import AppKit
import ArchipelCore
import SwiftUI
import UISupport

/// Scrolls the sidebar to a worktree's row, through the table under each list like the project drag.
/// A `ScrollViewReader` can't tell whether the list already has the row it should go to.
@MainActor
final class SidebarRowRevealer {
    /// The list of each island, and under nil the "Needs Me" list.
    private var lists: [Island.ID?: ProjectListAnchor] = [:]
    private var pending: Task<Void, Never>?

    fileprivate func add(_ list: ProjectListAnchor, of island: Island.ID?) {
        lists[island] = list
    }

    /// A page of the pager may show up for an island before the one it replaces goes away.
    fileprivate func remove(_ list: ProjectListAnchor, of island: Island.ID?) {
        if lists[island] === list { lists[island] = nil }
    }

    /// Right away, for the peek: its popover is attached to the row.
    func reveal(_ id: Worktree.ID, in window: WindowModel) {
        pending?.cancel()
        _ = scroll(to: id, in: window, animated: false)
    }

    /// Once the list has the row. A project that opens for it, or the page of another island, takes a
    /// few turns to get there.
    func revealSoon(_ id: Worktree.ID, in window: WindowModel) {
        pending?.cancel()
        pending = Task { [weak self, weak window] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled, let self, let window else { return }
                if scroll(to: id, in: window, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { return }
            }
        }
    }

    /// False while the list isn't there or doesn't have the rows it is about to have.
    private func scroll(to id: Worktree.ID, in window: WindowModel, animated: Bool) -> Bool {
        let rows = window.sidebarListRows
        guard let row = rows.firstIndex(of: id) else { return true }
        let island = window.showsOnlyNeedsMe ? nil : window.selectedIsland?.id
        guard let table = lists[island]?.table, table.numberOfRows == rows.count,
              let scrollView = table.enclosingScrollView
        else { return false }
        let clip = scrollView.contentView
        let from = clip.bounds.origin
        // The table only guesses the height of rows it has not shown, and learns them on the way
        // there, which moves the row. None of this is drawn until the turn is over.
        for _ in 0..<8 {
            table.layoutSubtreeIfNeeded()
            guard let origin = Self.origin(showing: row, of: table, in: clip) else { break }
            clip.scroll(to: origin)
        }
        let to = clip.bounds.origin
        defer { scrollView.reflectScrolledClipView(clip) }
        // Further than that it would only be a blur, through rows that change their height.
        guard animated, abs(to.y - from.y) > 0.5, abs(to.y - from.y) <= clip.bounds.height else { return true }
        clip.scroll(to: from)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.revealScrollDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            clip.animator().setBoundsOrigin(to)
        } completionHandler: {
            MainActor.assumeIsolated { scrollView.reflectScrolledClipView(clip) }
        }
        return true
    }

    /// Where the list has to be scrolled to for the row to show, nil when it does.
    private static func origin(showing row: Int, of table: NSTableView, in clip: NSClipView) -> NSPoint? {
        let rect = table.rect(ofRow: row), insets = clip.contentInsets
        let top = clip.bounds.minY + insets.top
        guard let start = RowReveal.start(showing: rect.minY...rect.maxY, visible: top...max(top, clip.bounds.maxY - insets.bottom)) else { return nil }
        var bounds = clip.bounds
        bounds.origin.y = start - insets.top
        return clip.constrainBoundsRect(bounds).origin
    }
}

extension View {
    /// Lets `revealer` scroll this list, an island's or with nil the "Needs Me" one.
    func revealsRows(of island: Island.ID?, with revealer: SidebarRowRevealer) -> some View {
        modifier(RevealableRows(island: island, revealer: revealer))
    }
}

private struct RevealableRows: ViewModifier {
    let island: Island.ID?
    let revealer: SidebarRowRevealer
    @State private var anchor = ProjectListAnchor()

    func body(content: Content) -> some View {
        content
            .background { ProjectListAnchorView(anchor: anchor) }
            .onAppear { revealer.add(anchor, of: island) }
            .onChange(of: island) { old, new in
                revealer.remove(anchor, of: old)
                revealer.add(anchor, of: new)
            }
            .onDisappear { revealer.remove(anchor, of: island) }
    }
}
