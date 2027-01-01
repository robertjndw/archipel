import AppKit
import GhosttyKit

/// One terminal surface and its child process.
///
/// The process starts in `TerminalApp.makeSession` and keeps running whether
/// or not `view` is in a window. The session, not the view hierarchy, owns
/// the surface: it lives until `close()` is called or the session is released.
@MainActor
public final class TerminalSession: Identifiable {
    public struct Configuration: Sendable {
        public var workingDirectory: URL
        /// Run through the user's shell. nil starts the user's default login shell.
        public var command: String?
        /// Added to the inherited environment.
        public var environment: [String: String]
        /// Keep the surface open after the command exits so output stays
        /// readable. Ghostty forces this on whenever `command` is set.
        public var waitAfterCommand: Bool
        /// The command only passes on what a program on another machine shows. `workingDirectory` is
        /// then no more than where the command starts, no path in the output is looked up on this
        /// Mac, and the program can't read the clipboard, whatever the user's Ghostty config allows.
        /// It can only write to it while the user is in this terminal.
        public var isRemote: Bool

        public init(
            workingDirectory: URL,
            command: String? = nil,
            environment: [String: String] = [:],
            waitAfterCommand: Bool = true,
            isRemote: Bool = false
        ) {
            self.workingDirectory = workingDirectory
            self.command = command
            self.environment = environment
            self.waitAfterCommand = waitAfterCommand
            self.isRemote = isRemote
        }
    }

    public let id = UUID()

    /// The surface view. It can be moved between superviews at will; mount it
    /// through `TerminalView` or add it to an AppKit hierarchy directly.
    public let view: NSView

    /// Events in the order Ghostty reported them. The stream supports a single
    /// consumer, buffers without limit until read, and finishes on `close()`.
    public let events: AsyncStream<TerminalEvent>

    public private(set) var title: String = ""
    /// What the program reported. Always nil for a remote session, whose folder is not on this Mac.
    public private(set) var workingDirectory: String?
    private var spawnDirectory: URL?
    public private(set) var isRemote = false

    /// Where relative paths in terminal output are most likely relative to:
    /// the program's reported pwd, else the directory it was started in.
    var linkBaseDirectory: URL? {
        guard let pwd = workingDirectory, !pwd.isEmpty else { return spawnDirectory }
        // OSC 7 sends a file URL, but some programs send a bare path.
        if let url = URL(string: pwd), url.isFileURL { return url }
        return pwd.hasPrefix("/") ? URL(filePath: pwd) : spawnDirectory
    }
    public private(set) var hasExited = false

    /// Scrollback search. Ghostty opens it on its `start_search` binding
    /// (Cmd-F by default); the host shows a field for it while it is active.
    public let search: TerminalSearch

    /// Run when Return is pressed in the terminal after the child exited.
    /// Ghostty turns any key on an exited surface into a close request, so
    /// without this the key does nothing unless the host closes on request.
    public var onReturnAfterExit: (() -> Void)?

    /// Run with everything the user types, pastes or drops.
    public var onInput: ((TerminalInput) -> Void)?

    /// Run when files, links or text were dropped on the terminal, which has the keyboard by then. The
    /// host sees no click that would tell it so.
    public var onDrop: (() -> Void)?

    /// Run with the files that were dropped, pasted or passed to `pasteFileURLs` in a remote session.
    /// Their paths mean nothing over there, so nothing is pasted, and without this they are ignored.
    public var onFilesForRemote: (([URL]) -> Void)?

    let key: UInt
    let surfaceView: SurfaceView
    private let app: TerminalApp
    private let continuation: AsyncStream<TerminalEvent>.Continuation
    /// Ghostty's state for a paste awaiting the user's answer. It must be
    /// completed or denied exactly once, including when the session closes.
    private var pendingPaste: UnsafeMutableRawPointer?
    /// Where the command wrapper records the real exit status; see `wrap`.
    private var exitStatusFile: URL?

    var surface: ghostty_surface_t? { surfaceView.surface }

    init(app: TerminalApp, key: UInt) {
        self.app = app
        self.key = key
        // Ghostty sizes its first grid from the view, so it needs a nonzero
        // frame even when the session starts unmounted.
        self.surfaceView = SurfaceView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        self.view = surfaceView
        search = TerminalSearch(view: surfaceView)
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        surfaceView.acceptsDroppedText = { [weak app] text in app?.acceptsDroppedText?(text) ?? true }
        surfaceView.takesFiles = { [weak self] in self.map { !$0.isRemote || $0.onFilesForRemote != nil } ?? false }
        surfaceView.takeRemoteFiles = { [weak self] urls in self?.takeRemoteFiles(urls) ?? false }
        surfaceView.onInput = { [weak self] input in self?.onInput?(input) }
        surfaceView.onDrop = { [weak self] in self?.onDrop?() }
        surfaceView.returnAfterExit = { [weak self] in
            guard let self, self.hasExited, let action = self.onReturnAfterExit else { return false }
            action()
            return true
        }
    }

    isolated deinit {
        close()
    }

    func start(_ configuration: Configuration) throws {
        // Ghostty starts the shell somewhere else when it cannot enter the folder, so a remote one
        // would end up running its command on this Mac. The second check is for a file URL made
        // from a remote one's path; ArchipelKit's `RemotePath` puts that name there.
        let folder = configuration.workingDirectory
        guard folder.isFileURL, folder.pathComponents.dropFirst().first != ".archipel-remote" else {
            throw TerminalError.folderOnAnotherMachine
        }
        isRemote = configuration.isRemote
        var surfaceConfig = ghostty_surface_config_new()
        surfaceConfig.platform_tag = GHOSTTY_PLATFORM_MACOS
        surfaceConfig.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(surfaceView).toOpaque()))
        surfaceConfig.userdata = UnsafeMutableRawPointer(bitPattern: key)
        surfaceConfig.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        surfaceConfig.wait_after_command = configuration.waitAfterCommand
        surfaceConfig.context = GHOSTTY_SURFACE_CONTEXT_WINDOW

        let env = configuration.environment.map { (strdup($0.key)!, strdup($0.value)!) }
        defer {
            for (k, v) in env {
                free(k)
                free(v)
            }
        }
        var cEnv = env.map { ghostty_env_var_s(key: UnsafePointer($0.0), value: UnsafePointer($0.1)) }

        // Ghostty treats an empty command as "default shell"; so do we.
        let command = configuration.command.flatMap { $0.isEmpty ? nil : $0 }.map { command in
            let statusFile = FileManager.default.temporaryDirectory
                .appending(path: "terminalkit-\(UUID().uuidString).status")
            // The wrapper only ever fills in a file that exists, so removing it is final. See `wrap`.
            FileManager.default.createFile(atPath: statusFile.path(percentEncoded: false), contents: nil)
            exitStatusFile = statusFile
            return Self.wrap(command, statusFile: statusFile)
        }

        spawnDirectory = isRemote ? nil : configuration.workingDirectory
        let surface: ghostty_surface_t? = configuration.workingDirectory.path(percentEncoded: false).withCString { cwd in
            surfaceConfig.working_directory = cwd
            return withOptionalCString(command) { command in
                surfaceConfig.command = command
                return cEnv.withUnsafeMutableBufferPointer { buffer in
                    surfaceConfig.env_vars = buffer.baseAddress
                    surfaceConfig.env_var_count = buffer.count
                    return ghostty_surface_new(app.app, &surfaceConfig)
                }
            }
        }
        guard let surface else {
            removeExitStatusFile()
            throw TerminalError.surfaceCreationFailed
        }
        surfaceView.attach(surface)
    }

    /// On macOS Ghostty launches every command through `login(1)`, which
    /// always exits 0, so Ghostty reports 0 whatever the command returned.
    /// The wrapper records the real status in a file from an EXIT trap, which
    /// also covers a bare `exit N` in the command. login only exits after the
    /// wrapper, so the file is complete when Ghostty sees the exit.
    ///
    /// The session creates the file and the trap only writes when it is still
    /// there. Closing a session hangs up the pty, and the trap then runs some
    /// time after `close()` has removed the file; writing unconditionally
    /// would bring it back with nobody left to delete it.
    ///
    /// INT and QUIT are caught, not ignored: caught signals reset to default
    /// in the command, so Ctrl-C still reaches it, while the wrapper outlives
    /// a Ctrl-C the command chooses to survive (agents cancel, not quit).
    ///
    /// Ghostty runs the result as `exec -l <string>` in bash. Going through
    /// env keeps the login-shell dash on env's argv[0] instead of making sh a
    /// login shell that would source profile files the bare command never saw.
    private static func wrap(_ command: String, statusFile: URL) -> String {
        let script = """
        __terminalkit_status=\(shellQuote(statusFile.path(percentEncoded: false)))
        trap '__terminalkit_code=$?; [ -e "$__terminalkit_status" ] && printf %s "$__terminalkit_code" > "$__terminalkit_status"' EXIT
        trap : INT QUIT
        \(command)
        """
        return "/usr/bin/env /bin/sh -c \(shellQuote(script))"
    }

    private static func shellQuote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func readExitStatus(fallback: UInt32) -> UInt32 {
        guard let exitStatusFile,
              let text = try? String(contentsOf: exitStatusFile, encoding: .utf8),
              let status = UInt32(text) else { return fallback }
        removeExitStatusFile()
        return status
    }

    private func removeExitStatusFile() {
        guard let exitStatusFile else { return }
        try? FileManager.default.removeItem(at: exitStatusFile)
        self.exitStatusFile = nil
    }

    /// The process group in the foreground of the pty, nil once the surface is gone or nothing
    /// holds the terminal. Any member's `getsid` leads to the terminal's whole Unix session. In a
    /// remote session these are only the processes that pass things on.
    public var foregroundProcessID: pid_t? {
        guard let surface else { return nil }
        let pid = ghostty_surface_foreground_pid(surface)
        return pid > 0 && pid <= UInt64(Int32.max) ? pid_t(pid) : nil
    }

    /// Ghostty's answer to whether closing the surface could lose something: false once the child
    /// has exited, or while the cursor sits at a prompt that shell integration marked, and true
    /// otherwise. It follows the user's `confirm-close-surface`. Without shell integration Ghostty
    /// cannot see a prompt, so an idle shell reads as true as well and the host has to look at
    /// `foregroundProcessID` to tell. Says nothing useful about a remote session, which goes on
    /// after its surface is closed.
    public var needsCloseConfirmation: Bool {
        guard let surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
    }

    public func setOccluded(_ occluded: Bool) {
        surfaceView.setHostOccluded(occluded)
    }

    /// Makes the view first responder. Does nothing while it is not in a window.
    public func focus() {
        guard let window = surfaceView.window else { return }
        window.makeFirstResponder(surfaceView)
    }

    /// Opens the scrollback search, or puts the cursor back into its field. Works without the
    /// terminal having the keyboard.
    public func startSearch() {
        surfaceView.performBinding("start_search")
    }

    public enum FontSizeChange: Sendable {
        case increase, decrease, reset
    }

    /// Makes the terminal's text larger or smaller by a point, or puts it back to the configured
    /// size. What Ghostty binds to ⌘+, ⌘- and ⌘0, for a host whose menu owns those keys.
    public func changeFontSize(_ change: FontSizeChange) {
        switch change {
        case .increase: surfaceView.performBinding("increase_font_size:1")
        case .decrease: surfaceView.performBinding("decrease_font_size:1")
        case .reset: surfaceView.performBinding("reset_font_size")
        }
    }

    /// Sends text to the child with paste semantics: bracketed paste is applied
    /// when the program enabled it, and "\n" arrives as a carriage return.
    public func sendText(_ text: String) {
        guard let surface, !text.isEmpty else { return }
        let utf8 = Array(text.utf8)
        utf8.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { chars in
                ghostty_surface_text(surface, chars.baseAddress, UInt(chars.count))
            }
        }
    }

    /// Pastes `text` as if it came from the clipboard. Unlike `sendText`,
    /// Ghostty's paste protection applies, so text that would run commands in
    /// a shell is confirmed first.
    public func paste(_ text: String) {
        surfaceView.paste(text)
    }

    /// Pastes the paths shell-escaped and space-separated, exactly what
    /// dropping the same files on the terminal produces. A remote session hands them to
    /// `onFilesForRemote` instead.
    public func pasteFileURLs(_ urls: [URL]) {
        guard !takeRemoteFiles(urls) else { return }
        surfaceView.paste(SurfaceView.droppedText(forFiles: urls))
    }

    /// True when the session is remote, and so the files must not be pasted.
    func takeRemoteFiles(_ urls: [URL]) -> Bool {
        guard isRemote else { return false }
        if !urls.isEmpty { onFilesForRemote?(urls) }
        return true
    }

    /// The text currently in the viewport (not the scrollback). If the user scrolled back, this is
    /// the older text they are looking at, not what the program last drew.
    public func readVisibleText() -> String {
        readText(GHOSTTY_POINT_VIEWPORT) ?? ""
    }

    /// The bottom of the live grid, the rows the program is drawing into right now, wherever the
    /// user has scrolled. Anything deciding which key to press has to look here: the viewport can
    /// show an old, already answered prompt. Nil when the surface is gone or the read fails, so
    /// callers can tell "nothing there" from "could not look".
    public func readActiveScreenText() -> String? {
        readText(GHOSTTY_POINT_ACTIVE)
    }

    private func readText(_ area: ghostty_point_tag_e) -> String? {
        guard let surface else { return nil }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: area, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: area, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        // An empty grid reads back as no buffer; that is a successful read of nothing.
        guard let ptr = text.text else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(text.text_len)), as: UTF8.self)
    }

    /// Frees the surface, which hangs up the child's pty. Safe to call twice.
    public func close() {
        guard let surface else { return }
        if let pendingPaste {
            self.pendingPaste = nil
            ghostty_surface_deny_clipboard_request(surface, pendingPaste)
        }
        app.unregister(key)
        surfaceView.detach()
        ghostty_surface_free(surface)
        removeExitStatusFile()
        hasExited = true
        continuation.finish()
    }

    func emit(_ event: TerminalEvent) {
        var event = event
        switch event {
        case .titleChanged(let title): self.title = title
        case .workingDirectoryChanged(let pwd):
            // Ghostty drops the folder of another host, but the machine can have this Mac's name or
            // say "localhost".
            guard !isRemote else { return }
            workingDirectory = pwd
        case .childExited(let code):
            hasExited = true
            event = .childExited(exitCode: readExitStatus(fallback: code))
        default: break
        }
        continuation.yield(event)
    }

    /// Ghostty's paste protection flagged the clipboard (for example it
    /// contains a newline that would run a command). Ask before pasting.
    func requestPasteConfirmation(contents: [ClipboardContent], available: [String], state: UnsafeMutableRawPointer?) {
        guard let surface else { return }
        // One question at a time. Replacing the pending request instead would leave its alert up
        // with nothing to answer, and the new one queued behind it looking the same.
        guard pendingPaste == nil else {
            ghostty_surface_deny_clipboard_request(surface, state)
            return
        }
        pendingPaste = state

        let alert = NSAlert()
        alert.messageText = String(localized: "Paste into the terminal?")
        alert.informativeText = String(localized: "The clipboard looks like it may run commands when pasted.") + "\n\n"
            + (contents.first { $0.mime == "text/plain" }.flatMap { String(data: $0.data, encoding: .utf8) }?
                .prefix(1_000).description ?? "")
        alert.addButton(withTitle: String(localized: "Paste"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            // The session may have closed while the alert was up; Ghostty's
            // state is then already resolved.
            guard let self, let surface = self.surface, let pending = self.pendingPaste, pending == state else { return }
            self.pendingPaste = nil
            if response == .alertFirstButtonReturn {
                TerminalApp.completeClipboardRequest(
                    surface, contents: contents, available: available, state: pending, confirmed: true)
            } else {
                ghostty_surface_deny_clipboard_request(surface, pending)
            }
        }

        // Deferred so no modal loop runs inside the libghostty callback.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                if let window = self?.surfaceView.window {
                    alert.beginSheetModal(for: window) { response in
                        MainActor.assumeIsolated { finish(response) }
                    }
                } else {
                    finish(alert.runModal())
                }
            }
        }
    }
}

private func withOptionalCString<T>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    guard let string else { return body(nil) }
    return string.withCString(body)
}
