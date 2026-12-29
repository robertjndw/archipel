import AppKit
import ArchipelCore
import EditorUI
import TerminalKit
import UISupport
import WebKit

/// The keyboard is in one window at a time, so these act on the window they are asked of.
extension WindowModel {
    // MARK: Keyboard focus

    /// Moves the focus to the next (1) or previous (-1) pane and puts the keyboard into the tab it
    /// shows. Does nothing with a single pane.
    func focusAdjacentPane(offset: Int) {
        guard let pane = openWorktree?.paneID(adjacentToFocused: offset) else { return }
        focus(pane: pane)
        focusFocusedTab()
    }

    /// Gives the keyboard to whatever the focused tab shows, so the user can type without clicking
    /// first. Every way to a tab ends here; `moveKeyboard(_:)` decides whether it should.
    ///
    /// Whoever has the keyboard loses it at once. The tab may not be on screen yet, and keys pressed
    /// until then must not reach the terminal the user just left. A terminal or a chat that mounts
    /// later, even one that first has to start, takes the keyboard by itself as long as it is free.
    func focusFocusedTab() {
        // The palette's own field has it, and the palette hands it on when it closes.
        guard !isOverlayPresented else { return }
        nsWindow?.makeFirstResponder(nil)
        keyboardHandover?.cancel()
        keyboardHandover = Task { @MainActor [weak self] in
            // A diff loads first, and a worktree taken from another window mounts here only once
            // that window has let go of its views.
            for attempt in 0..<40 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
                guard !Task.isCancelled, let self, !isOverlayPresented, let window = nsWindow,
                      attempt == 0 || window.isKeyboardFree(), !handKeyboardToFocusedTab(in: window)
                else { return }
            }
        }
    }

    /// False while the tab is not ready to take it.
    private func handKeyboardToFocusedTab(in window: NSWindow) -> Bool {
        guard let pane = openWorktree?.focusedPane, let tab = pane.selectedTab else { return true }
        guard mountedPanes.contains(pane.id) else { return false }
        switch tab.content {
        case .session(let id):
            if let terminal = focusedTerminal {
                // Focusing one that is still in the window that showed it would move the keyboard there.
                guard terminal.view.window === window else { return false }
                terminal.focus()
            } else {
                app.chat(of: id)?.requestComposerFocus()
            }
        case .orchestrator:
            if let chat = focusedRunChat {
                chat.requestComposerFocus()
            } else {
                focusedRunID.flatMap { app.orchestrator.entry(for: $0) }?.viewState.requestGoalFocus()
            }
        case .file(let url):
            EditorFocus.request(url)
        case .diff:
            return focusFocusedDiff(in: window)
        case .web:
            // Not there while the page can't be shown, which has nothing to type into either.
            return focusedPageView.map(window.makeFirstResponder) ?? false
        }
        return true
    }

    /// The terminal the focused tab shows, which for a chat is the one it signs in with.
    private var focusedTerminal: TerminalSession? {
        focusedSessionID.flatMap { app.signIn(of: $0)?.terminal ?? app.terminal(of: $0) }
    }

    /// Called after the focused tab or pane may have changed. `tab` is the one that had the focus before.
    func moveKeyboard(_ move: KeyboardMove, from tab: Tab.ID?) {
        guard !isOverlayPresented, move.takesKeyboard(from: keyboardHolder(cameFrom: tab)) else { return }
        focusFocusedTab()
    }

    /// The user clicked into another pane. A terminal or an editor takes the keyboard with the
    /// click, but the tab bar or a chat's transcript does not, and typing would go on in the pane left
    /// behind.
    func enteredPane() {
        Task { @MainActor [weak self] in
            // Not in the middle of a drag, which may be selecting text to copy.
            repeat { try? await Task.sleep(for: .milliseconds(20)) } while NSEvent.pressedMouseButtons & 1 != 0
            guard let self else { return }
            moveKeyboard(.enteredPane, from: focusedTab?.id)
        }
    }

    private func keyboardHolder(cameFrom tab: Tab.ID?) -> KeyboardHolder {
        guard let window = nsWindow, !window.isKeyboardFree() else { return .nobody }
        guard let view = window.firstResponder as? NSView, let content = window.contentView else { return .list }
        // The visible part of a view that does not clip, like a chat's selectable text, is larger than the view.
        let frame = view.convert(view.visibleRect.intersection(view.bounds), to: nil)
        // Pane frames have their origin at the top left, AppKit's window at the bottom left.
        let center = CGPoint(x: frame.midX, y: content.bounds.height - frame.midY)
        // A pane that was just closed is still among them, until SwiftUI's next update.
        guard let pane = paneFrames.first(where: { $0.value.contains(center) }) else { return view is NSText ? .textField : .list }
        // Only the hosting view around the panes covers a whole one. It is left with the keyboard
        // when the SwiftUI view that had the focus goes.
        if frame.width >= pane.value.width, frame.height >= pane.value.height { return .nobody }
        return pane.key == openWorktree?.focusedPaneID && tab == focusedTab?.id ? .shownTab : .otherTab
    }

    /// Gives the keyboard to the diff the focused pane shows. The pane is on screen already, so
    /// where it reported its frame is where the diff is.
    private func focusFocusedDiff(in window: NSWindow) -> Bool {
        focusedPaneRect(in: window).map { DiffFocus.focusDiff(in: window, within: $0) } ?? false
    }

    private func focusedPaneRect(in window: NSWindow) -> NSRect? {
        guard let pane = openWorktree?.focusedPaneID, let frame = paneFrames[pane], let content = window.contentView else { return nil }
        // Pane frames have their origin at the top left, AppKit's window at the bottom left.
        return NSRect(x: frame.minX, y: content.bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    // MARK: Web pages

    /// The view of the page in the focused tab. `WebPage` offers neither the keyboard nor zoom nor
    /// the steps of its find bar, so those go through the view WebKit puts on screen for it.
    var focusedPageView: WKWebView? {
        guard case .web? = focusedTab?.content, let window = nsWindow, let content = window.contentView,
              let rect = focusedPaneRect(in: window)
        else { return nil }
        func find(in view: NSView) -> WKWebView? {
            if view.isHidden { return nil }
            if let page = view as? WKWebView {
                // By its middle: the panes have a gap between them, but a page can reach into it.
                let frame = page.convert(page.bounds, to: nil)
                return rect.contains(CGPoint(x: frame.midX, y: frame.midY)) ? page : nil
            }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(in: content)
    }

    /// Opens the find bar of the page in the focused tab, or puts the cursor back into it. False when
    /// the tab shows no page.
    func startPageFind() -> Bool {
        guard let window = nsWindow, NSApp.keyWindow === window, let tab = focusedTab?.id, let page = focusedPageView else { return false }
        if !Self.perform(.showFindInterface, inFindBarOf: page) { app.webPages.setFinding(true, in: tab) }
        return true
    }

    /// Steps through what the page's find bar found, or opens the bar first.
    func stepPageFind(forward: Bool) -> Bool {
        guard let window = nsWindow, NSApp.keyWindow === window, let page = focusedPageView else { return false }
        return Self.perform(forward ? .nextMatch : .previousMatch, inFindBarOf: page) || startPageFind()
    }

    /// The bar sits next to the page and is not in its responder chain, so with the keyboard in the
    /// page the menu's actions would never get to it. It is the only view there that knows them.
    private static func perform(_ action: NSTextFinder.Action, inFindBarOf page: WKWebView) -> Bool {
        let selector = #selector(NSResponder.performTextFinderAction(_:))
        guard let bar = page.superview?.subviews.first(where: { $0 !== page && $0.responds(to: selector) }) else { return false }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        return bar.tryToPerform(selector, with: sender)
    }

    // MARK: Find

    /// Hands the keyboard to the diff in front, for a Find that nothing with the keyboard took.
    func focusDiffForFind() -> Bool {
        guard let window = nsWindow, NSApp.keyWindow === window, window.attachedSheet == nil, !isOverlayPresented else { return false }
        return focusFocusedDiff(in: window)
    }

    /// Steps through the matches of the focused terminal's scrollback search, for the Find menu.
    /// False when that terminal has no search open, and the menu's action belongs to whoever has
    /// the keyboard.
    func stepTerminalSearch(forward: Bool) -> Bool {
        guard let window = nsWindow, NSApp.keyWindow === window, let id = focusedSessionID,
              let search = app.terminal(of: id)?.search, search.isActive
        else { return false }
        if forward { search.next() } else { search.previous() }
        return true
    }

    /// Opens the search of the focused terminal, whatever has the keyboard: the sidebar has it after
    /// a click on the selected worktree. False when the focused tab shows no terminal.
    func startTerminalSearch() -> Bool {
        guard let window = nsWindow, NSApp.keyWindow === window, let terminal = focusedTerminal else { return false }
        terminal.startSearch()
        return true
    }
}

extension AppModel {
    // MARK: Widths

    /// One share of the width per pane of the selected worktree, as the divider was just left.
    func setPaneWidthShares(_ shares: [Double], in worktreeID: Worktree.ID) {
        guard let current = workspace.worktree(id: worktreeID)?.paneWidthShares, current.count == shares.count else { return }
        let total = shares.reduce(0, +)
        // A drag that ends where it began, or a split that only just evened itself out, is no
        // reason to write the workspace.
        guard total > 0, zip(current, shares).contains(where: { abs($0 - $1 / total) > 0.002 }) else { return }
        mutate { $0.setPaneWidthShares(shares, in: worktreeID) }
    }
}
