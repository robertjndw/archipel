import AppKit
import Foundation
import Testing
@testable import TerminalKit

/// One after another, since a process can only have one `TerminalApp`.
@Suite(.serialized) enum TerminalAppTests {
    /// The Ghostty config of someone who lets every program read the clipboard. Ghostty looks where
    /// configs are only once, so this comes before the first `TerminalApp`, whichever test makes it.
    static let useConfig: Void = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "TerminalAppTests-config")
        try? FileManager.default.createDirectory(at: folder.appending(path: "ghostty"), withIntermediateDirectories: true)
        try? Data("clipboard-read = allow\nclipboard-paste-protection = false\n".utf8).write(to: folder.appending(path: "ghostty/config"))
        setenv("XDG_CONFIG_HOME", folder.path(percentEncoded: false), 1)
    }()
}

extension TerminalAppTests {
    /// Sessions that show another machine, in real surfaces without a window.
    @MainActor @Suite(.timeLimit(.minutes(1)))
    struct RemoteSessionTests {
        private let folder: URL
        private let app: TerminalApp

        init() throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "RemoteSessionTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            TerminalAppTests.useConfig
            TerminalApp.clipboard = NSPasteboard.withUniqueName()
            app = try TerminalApp()
        }

        private func finish(_ session: TerminalSession) {
            session.close()
            TerminalApp.clipboard.releaseGlobally()
            TerminalApp.clipboard = .general
            try? FileManager.default.removeItem(at: folder)
        }

        /// Runs `script`, in which `$out` is a file for what it finds out.
        private func start(_ script: String, isRemote: Bool = true) throws -> TerminalSession {
            try app.makeSession(.init(
                workingDirectory: folder, command: "stty raw -echo\n" + script,
                environment: ["out": folder.appending(path: "out").path(percentEncoded: false)], isRemote: isRemote
            ))
        }

        private func output(_ isComplete: (String) -> Bool) async throws -> String {
            let end = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < end {
                if let text = try? String(contentsOf: folder.appending(path: "out"), encoding: .utf8), isComplete(text) { return text }
                try await Task.sleep(for: .milliseconds(5))
            }
            return (try? String(contentsOf: folder.appending(path: "out"), encoding: .utf8)) ?? "nothing"
        }

        private func copy(_ text: String) {
            TerminalApp.clipboard.clearContents()
            TerminalApp.clipboard.setString(text, forType: .string)
        }

        private static let read52 = #"printf '\033]52;c;?\033\\'; dd bs=1024 count=1 of="$out" 2>/dev/null"#
        /// Asks for the text and for the list of types.
        private static let read5522 = #"printf '\033]5522;type=read;Lg==\033\\\033]5522;type=read;dGV4dC9wbGFpbg==\033\\'; dd bs=1 count=\#(count) of="$out" 2>/dev/null"#
        private static let denied = "\u{1B}]5522;type=read:status=EPERM\u{1B}\\"
        private static let count = denied.utf8.count * 2

        @Test func aProgramOverThereCannotReadTheClipboard() async throws {
            copy("secret")
            let session = try start(Self.read52)
            defer { finish(session) }
            #expect(try await output { !$0.isEmpty } == "\u{1B}]52;c;\u{1B}\\")
        }

        @Test func norWithTheOtherProtocol() async throws {
            copy("secret")
            let session = try start(Self.read5522)
            defer { finish(session) }
            #expect(try await output { $0.utf8.count == Self.count } == Self.denied + Self.denied)
        }

        /// Shows that the config above is in effect, and that nothing changed for local sessions.
        @Test func aLocalOneStillCan() async throws {
            copy("secret")
            let session = try start(Self.read52, isRemote: false)
            defer { finish(session) }
            #expect(try await output { !$0.isEmpty } == "\u{1B}]52;c;c2VjcmV0\u{1B}\\")
        }

        @Test func theUserCanStillPaste() async throws {
            copy("pasted")
            // The second time the program wants paste events, which would need it to read the clipboard.
            let session = try start(#"echo >"$out.ready"; dd bs=1 count=6 of="$out" 2>/dev/null; printf '\033[?5522h\033]2;ready\007'; dd bs=1 count=6 >>"$out" 2>/dev/null"#)
            defer { finish(session) }
            try await until { FileManager.default.fileExists(atPath: folder.path + "/out.ready") }
            session.surfaceView.performBinding("paste_from_clipboard")
            #expect(try await output { $0.count == 6 } == "pasted")
            try await until { session.title == "ready" }
            session.surfaceView.performBinding("paste_from_clipboard")
            #expect(try await output { $0.count == 12 } == "pastedpasted")
        }

        @Test func filesAreHandedOverInsteadOfPasted() async throws {
            let file = folder.appending(path: "a file")
            try Data().write(to: file)
            let session = try start(#"echo >"$out.ready"; dd bs=1 count=4 of="$out" 2>/dev/null"#)
            defer { finish(session) }
            try await until { FileManager.default.fileExists(atPath: folder.path + "/out.ready") }
            TerminalApp.clipboard.clearContents()
            TerminalApp.clipboard.writeObjects([file as NSURL])
            let drag = Drag(TerminalApp.clipboard)

            // Nobody wants them.
            #expect(session.surfaceView.draggingEntered(drag) == [])
            session.pasteFileURLs([file])
            session.surfaceView.performBinding("paste_from_clipboard")

            var handed: [[String]] = []
            session.onFilesForRemote = { handed.append($0.map(\.lastPathComponent)) }
            #expect(session.surfaceView.draggingEntered(drag) == .copy)
            #expect(session.surfaceView.performDragOperation(drag))
            session.pasteFileURLs([file])
            session.surfaceView.performBinding("paste_from_clipboard")
            try await until { handed.count >= 3 }
            session.paste("text")
            #expect(try await output { $0.count == 4 } == "text")
            // The first paste was still on its way when somebody began to listen.
            #expect(handed.allSatisfy { $0 == ["a file"] } && (3...4).contains(handed.count))
        }

        @Test func aFolderOverThereIsNoFolderHere() async throws {
            let session = try start(#"printf '\033]7;file://localhost/tmp\007\033]7;file://%s/tmp\007\033]2;done\007' "$(hostname)"; pwd >"$out"; exit 5"#)
            defer { finish(session) }
            var folders: [String] = []
            for await event in session.events {
                if case let .workingDirectoryChanged(path) = event { folders.append(path) }
                if case let .childExited(code) = event {
                    #expect(code == 5)
                    break
                }
            }
            #expect(session.title == "done" && folders.isEmpty)
            #expect(session.workingDirectory == nil && session.linkBaseDirectory == nil)
            #expect(try await output { !$0.isEmpty }.contains(folder.lastPathComponent))
        }

        @Test func aPathOverThereIsNoLinkHere() {
            for text in ["/etc/hosts", "file:///etc/hosts", "hosts", "~", "/etc/hosts:3"] {
                #expect(TerminalLink(text, relativeTo: URL(filePath: "/etc"), isRemote: true) == nil)
            }
            #expect(TerminalLink("https://example.com/a", relativeTo: nil, isRemote: true) == .web(URL(string: "https://example.com/a")!))
            #expect(TerminalLink("/etc/hosts", relativeTo: nil) != nil)
            try? FileManager.default.removeItem(at: folder)
        }

        private func until(_ isTrue: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(20)
            while !isTrue() {
                try #require(ContinuousClock.now < end)
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}

/// Only its pasteboard matters.
private final class Drag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    @MainActor init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
