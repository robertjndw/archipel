import AppKit
import ArchipelCore
import WebKit

/// What a page of a web tab asks with `alert`, `confirm`, `prompt` and file fields, as sheets on the
/// window that shows it. WebKit answers every one of them with Cancel when nobody presents them.
@MainActor
final class WebPageDialogs: WebPage.DialogPresenting {
    /// The window with the tab on screen. Nil while the tab is behind another one, and the page then
    /// gets the answer it would have got from Cancel: a sheet about a page nobody sees would come up
    /// over something else.
    private let window: () -> NSWindow?
    /// On this page, until it is reloaded or gives way to another.
    private var shown = 0
    private var isSilenced = false
    private var address: URL?

    init(window: @escaping () -> NSWindow?) {
        self.window = window
    }

    func pageReloaded() {
        shown = 0
        isSilenced = false
    }

    /// Another page than the one that was silenced gets to ask again. A link to a place within the
    /// same page doesn't count.
    func pageOpens(_ url: URL) {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.fragment = nil
        guard let opened = parts?.url, opened != address else { return }
        address = opened
        pageReloaded()
    }

    func handleJavaScriptAlert(message: String, initiatedBy frame: WebPage.FrameInfo) async {
        _ = await ask(message, of: frame, canCancel: false)
    }

    func handleJavaScriptConfirm(message: String, initiatedBy frame: WebPage.FrameInfo) async -> WebPage.JavaScriptConfirmResult {
        await ask(message, of: frame, canCancel: true) ? .ok : .cancel
    }

    func handleJavaScriptPrompt(message: String, defaultText: String?, initiatedBy frame: WebPage.FrameInfo) async -> WebPage.JavaScriptPromptResult {
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 230, height: 24)
        return await ask(message, of: frame, canCancel: true, field: field) ? .ok(field.stringValue) : .cancel
    }

    func handleFileInputPrompt(parameters: WKOpenPanelParameters, initiatedBy frame: WebPage.FrameInfo) async -> WebPage.FileInputPromptResult {
        guard let window = window() else { return .cancel }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return await panel.beginSheetModal(for: window) == .OK ? .selected(panel.urls) : .cancel
    }

    private func ask(_ message: String, of frame: WebPage.FrameInfo, canCancel: Bool, field: NSTextField? = nil) async -> Bool {
        guard !isSilenced, let window = window() else { return false }
        let origin = frame.securityOrigin
        let alert = NSAlert()
        // Named after the page, or its text could pass for a question of the app itself.
        let site = origin.port > 0 ? "\(origin.host):\(origin.port)" : origin.host
        alert.messageText = site.isEmpty ? String(localized: "This page says") : String(localized: "\(site) says")
        // The page decides how long it is, and an alert has no scroller.
        alert.informativeText = String(message.prefix(1500))
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        if canCancel { alert.addButton(withTitle: String(localized: "Cancel")) }
        shown += 1
        // The window can't do anything else while a sheet is up, so a page that keeps asking would
        // hold on to it.
        if shown > 1 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Don't show more messages from this page")
        }
        if let field { alert.window.initialFirstResponder = field }
        let response = await alert.beginSheetModal(for: window)
        if alert.suppressionButton?.state == .on { isSilenced = true }
        return response == .alertFirstButtonReturn
    }
}
