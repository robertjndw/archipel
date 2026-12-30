import AppKit
import ArchipelCore

/// Opening, closing and placing windows. Each window shows one place of the workspace; see
/// WindowModel for what it owns and `Workspace.windows` for the places themselves.
extension AppModel {
    // MARK: Opening

    /// Opens every saved window, once. Called from the menu bar's body, which is built before the
    /// scene opens its first window. Windows asked for there replace that one; asked for later,
    /// they would open on top of it.
    func restoreWindows() {
        guard !didRestoreWindows, let open = openWindowScene else { return }
        didRestoreWindows = true
        let active = workspace.activeWindowID
        for place in workspace.windows where place.id != active { open(place.id) }
        // Last, so it ends up in front.
        open(active)
    }

    /// New Window, and Open in New Window on an island or a worktree. A worktree is taken from the
    /// window that shows it. An island opens even when another window shows it already.
    func openNewWindow(on islandID: Island.ID? = nil, worktree worktreeID: Worktree.ID? = nil) {
        // With every window closed, New Window brings back the place the last one kept, as the Dock
        // does. A second place would sit there unseen until that one was opened.
        if islandID == nil, worktreeID == nil, !windowModels.contains(where: { $0.nsWindow != nil }) {
            activeWindow.bringForward()
            return
        }
        let source = activeWindow.nsWindow?.frame
        let before = Set(workspace.windows.map(\.id))
        changingSelection { $0.openWindow(on: islandID, worktree: worktreeID) }
        guard let id = workspace.windows.first(where: { !before.contains($0.id) })?.id else { return }
        windowFrameSources[id] = source
        // Now, without waiting for the window to become key: the menus should act on it already.
        setActiveWindow(id)
        openWindowScene?(id)
    }

    // MARK: Jumps

    /// Shows a session asked for from outside any window: a notification, the menu bar panel, Next
    /// Session Needing Attention. It goes to the window that shows its worktree, else one on its
    /// island, else the one last used, and that window comes forward, opened again if it was closed.
    func jump(to sessionID: Session.ID) {
        let worktreeID = (workspace.worktree(containing: sessionID) ?? workspace.worktree(containingRun: sessionID))?.id
        let target = worktreeID.flatMap { window(id: workspace.windowForJump(to: $0)) } ?? activeWindow
        target.select(session: sessionID)
        target.bringForward()
    }

    /// For a command on a worktree that another window shows. It acts there, since taking the worktree
    /// over would empty that window, and left in the back it would look like nothing happened.
    func bringForwardWindow(showing worktreeID: Worktree.ID) {
        guard let holder = workspace.window(holding: worktreeID)?.id, holder != activeWindowID else { return }
        window(id: holder)?.bringForward()
    }

    /// Brings Archipel and its active window forward. The app keeps running without a window while
    /// agents work, so the menu bar panel has to be able to bring one back.
    func showActiveWindow() {
        activeWindow.bringForward()
    }

    // MARK: Handing over

    /// A worktree that is about to move to another window.
    struct Handover {
        let worktreeID: Worktree.ID
        let source: WindowModel
        let destination: WindowPlace.ID
        let picture: WorktreePicture
    }

    func handover(from before: Workspace, to after: Workspace) -> Handover? {
        for place in after.windows {
            guard let worktreeID = after.openWorktreeID(in: place.id),
                  let holder = before.window(holding: worktreeID), holder.id != place.id,
                  // Not when the old window is closing: there is nothing on screen to fly from.
                  after.window(id: holder.id) != nil,
                  let source = window(id: holder.id), let picture = source.photographPanes()
            else { continue }
            return Handover(worktreeID: worktreeID, source: source, destination: place.id, picture: picture)
        }
        return nil
    }

    func complete(_ handover: Handover) {
        guard let destination = window(id: handover.destination) else { return }
        let trace = handover.picture.thumbnail().map { WorktreeTrace(worktreeID: handover.worktreeID, image: $0) }
        handover.source.trace = trace
        destination.trace = trace
        guard !skipsWorktreeFlight else { return }
        worktreeFlight.run(handover.picture, from: handover.source.isVisible ? handover.source : nil, to: destination)
    }

    /// For callers with an animation of their own.
    func withoutFlight(_ body: () -> Void) {
        skipsWorktreeFlight = true
        defer { skipsWorktreeFlight = false }
        body()
    }

    // MARK: Closing and frames

    /// The menu bar is about the key window, as its shortcuts are; see `watchSessionInteraction()`.
    private func activateKeyWindow(for menu: ObjectIdentifier?) {
        guard let menu, menu == NSApp.mainMenu.map(ObjectIdentifier.init), let window = window(for: NSApp.keyWindow) else { return }
        setActiveWindow(window.id)
    }

    /// Observed here and not from a view, since a window's views are torn down only after the
    /// window itself is gone.
    func observeWindows() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] notification in
            let closing = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, !self.isShuttingDown, let window = self.window(for: closing) else { return }
                self.saveFrame(of: window)
                // Not left to the window's release: until then New Window would take it for open.
                window.nsWindow = nil
                let id = window.id
                // A turn later. The window's views go right after this, and a window waiting for
                // the worktree this one showed must not mount the panes before they have.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    self.closeWindow(id)
                }
            }
        }
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] notification in
            // By identity, since a menu cannot be handed to the main actor from here.
            let menu = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.activateKeyWindow(for: menu) }
        }
        // A live resize is saved once it ends; the move after a drag comes once, at its end.
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let changed = notification.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let self, let window = self.window(for: changed), changed?.inLiveResize == false else { return }
                    self.saveFrame(of: window)
                }
            }
        }
    }

    /// Kept for every window, also on quit, so the next launch opens each where it was.
    func saveWindowFrames() {
        var frames = WindowFrames.saved ?? [:]
        for window in windowModels {
            if let descriptor = WindowFrames.descriptor(of: window) { frames[window.id.uuidString] = descriptor }
        }
        WindowFrames.store(frames, keeping: workspace.windows.map(\.id))
    }

    private func saveFrame(of window: WindowModel) {
        guard let descriptor = WindowFrames.descriptor(of: window) else { return }
        var frames = WindowFrames.saved ?? [:]
        frames[window.id.uuidString] = descriptor
        WindowFrames.store(frames, keeping: workspace.windows.map(\.id))
    }

    /// Puts a window that just opened where its place was last, or next to the window it was
    /// opened from. Without either it stays where SwiftUI put it.
    func placeFrame(of window: WindowModel) {
        guard let nsWindow = window.nsWindow else { return }
        // Before the frame is set, so the move it makes is saved.
        window.isFramePlaced = true
        // First launch with more than one window: AppKit kept the single window's frame under the
        // old scene's name. The same after an older version ran in between, which drops the
        // places, so the window comes back under a new id.
        let legacy = workspace.windows.count == 1 ? WindowFrames.legacyDescriptor : nil
        if let descriptor = WindowFrames.saved?[window.id.uuidString] ?? legacy {
            nsWindow.setFrame(from: descriptor)
            nsWindow.setFrame(WindowFrames.onScreen(nsWindow.frame), display: true)
        } else if let source = windowFrameSources.removeValue(forKey: window.id) {
            let screen = NSScreen.screens.max { $0.frame.intersection(source).area < $1.frame.intersection(source).area }
            let frame = source.offsetBy(dx: WindowFrames.cascadeOffset, dy: -WindowFrames.cascadeOffset)
            nsWindow.setFrame(WindowFrames.onScreen(frame, screen: screen), display: true)
        }
    }
}

/// Window frames in the defaults, one per place, as AppKit's frame descriptors.
private enum WindowFrames {
    static let key = "windowFrames"
    /// Offset of a new window from the one it was opened from, about a title bar's height like
    /// AppKit's cascade.
    static let cascadeOffset: CGFloat = 28

    /// Nil until the first frame was saved.
    static var saved: [String: String]? {
        UserDefaults.standard.dictionary(forKey: key) as? [String: String]
    }

    /// Where AppKit kept the frame of the single window Archipel had before, autosaved under the
    /// id of its scene.
    static var legacyDescriptor: String? {
        UserDefaults.standard.string(forKey: "NSWindow Frame \(AppModel.mainWindowID)")
    }

    /// Nil while there is nothing worth keeping: before the window was placed, it is where SwiftUI
    /// first put it, and full screen is not brought back.
    @MainActor
    static func descriptor(of window: WindowModel) -> String? {
        guard window.isFramePlaced, let nsWindow = window.nsWindow, !nsWindow.styleMask.contains(.fullScreen) else { return nil }
        return nsWindow.frameDescriptor
    }

    /// Frames of places that are gone are dropped along the way.
    static func store(_ frames: [String: String], keeping places: [WindowPlace.ID]) {
        let kept = Set(places.map(\.uuidString))
        UserDefaults.standard.set(frames.filter { kept.contains($0.key) }, forKey: key)
    }

    /// The frame, unless its title bar is on no screen (the display it was on is gone). Then it is
    /// moved onto `screen`, or the main screen, and shrunk to fit. With a `screen` it is always
    /// fitted onto that one.
    @MainActor
    static func onScreen(_ frame: NSRect, screen: NSScreen? = nil) -> NSRect {
        let titleBar = NSRect(x: frame.minX, y: frame.maxY - 28, width: frame.width, height: 28)
        if screen == nil, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(titleBar) }) { return frame }
        guard let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return frame }
        var fitted = frame
        fitted.size.width = min(frame.width, visible.width)
        fitted.size.height = min(frame.height, visible.height)
        fitted.origin.x = min(max(frame.minX, visible.minX), visible.maxX - fitted.width)
        fitted.origin.y = min(max(frame.minY, visible.minY), visible.maxY - fitted.height)
        return fitted
    }
}

private extension NSRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
