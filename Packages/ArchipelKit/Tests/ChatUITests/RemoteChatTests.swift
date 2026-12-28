import ACPKit
import EditorUI
import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import ChatUI

struct RemoteChatTests {
    let decoy: RemoteDecoy

    init() throws { decoy = try RemoteDecoy() }

    @Test func noAgentStartsForARemoteFolder() throws {
        let before = try decoy.snapshot()
        let launch = ChatLaunch(executable: URL(filePath: "/usr/bin/touch"), arguments: ["touched"])
        #expect(throws: RemoteFolderError()) {
            try ChatAgentConnection.spawn(launch, workingDirectory: decoy.remote.path(percentEncoded: false))
        }
        #expect(try decoy.snapshot() == before)
    }

    @Test func aRemoteAgentsImageIsTakenFromItsDataAndNotFromThisDisk() throws {
        let named = decoy.local.appending(path: "decoy.png")
        try Data(RemoteDecoy.contents.utf8).write(to: named)
        let sent = Data("from the agent".utf8)
        let image = ToolCallImage(data: sent.base64EncodedString(), mimeType: "image/png", uri: named.absoluteString)

        // The decoy is a file the call does open for an agent on this Mac.
        #expect(ToolImageCache.fileURL(for: image, workingDirectory: decoy.local.path) == named)

        let opened = try #require(ToolImageCache.fileURL(for: image, workingDirectory: decoy.remote.path))
        defer { try? FileManager.default.removeItem(at: opened.deletingLastPathComponent()) }
        #expect(try Data(contentsOf: opened) == sent)
    }

    @Test func aFileThatIsNoImageIsNotOpenedForOne() throws {
        let files = FileManager.default
        // Not what another test sends: the copy's folder is named after its content, and removed.
        let sent = Data("instead of a file that is no image".utf8)
        let app = decoy.local.appending(path: "Preview.app", directoryHint: .isDirectory)
        try files.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        let folder = decoy.local.appending(path: "folder.png", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = decoy.local.appending(path: "setup.terminal")
        try sent.write(to: script)
        let executable = decoy.local.appending(path: "executable.png")
        try sent.write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let link = decoy.local.appending(path: "link.png")
        try files.createSymbolicLink(at: link, withDestinationURL: script)

        for named in [app, folder, script, executable, link, decoy.local.appending(path: RemoteDecoy.fileName)] {
            let image = ToolCallImage(data: sent.base64EncodedString(), mimeType: "image/png", uri: named.absoluteString)
            let opened = try #require(ToolImageCache.fileURL(for: image, workingDirectory: decoy.local.path))
            defer { try? files.removeItem(at: opened.deletingLastPathComponent()) }
            #expect(!opened.path.hasPrefix(decoy.local.path), "\(named.lastPathComponent)")
            #expect(opened.pathExtension == "png")
            #expect(try Data(contentsOf: opened) == sent)
        }
    }

    @MainActor
    @Test func pathsInARemoteAgentsRepliesAreNotLinkedToThisMac() {
        func session(in folder: URL) -> ChatSession {
            ChatSession(configuration: .init(
                agentName: "Test",
                workingDirectory: folder.path(percentEncoded: false),
                clientInfo: .init(name: "test", version: "1"),
                resolveLaunch: { _ in throw CancellationError() }
            ))
        }
        #expect(session(in: decoy.local).pathLinker != nil)
        #expect(session(in: decoy.remote).pathLinker == nil)
    }

    // MARK: Paths

    @Test func aPathIsTranslatedInBothDirections() throws {
        let machine = UUID()
        func remote(_ path: String) -> URL { RemotePath(machine: machine, absolutePath: path)!.url(isDirectory: false) }
        let folder = ChatFolder(RemotePath(machine: machine, absolutePath: "/home/me/repo")!.url(isDirectory: true).path(percentEncoded: false))
        #expect(folder.isRemote && folder.agentPath == "/home/me/repo")
        #expect(folder.url(ofAgentPath: "/home/me/repo/a b.swift") == remote("/home/me/repo/a b.swift"))
        #expect(folder.url(ofAgentPath: "src/./x/../a.swift") == remote("/home/me/repo/src/a.swift"))
        #expect(folder.url(ofAgentPath: "../../../../etc/passwd") == remote("/etc/passwd"))
        #expect(folder.url(ofAgentPath: "~/x") == nil && folder.url(ofAgentPath: "") == nil)
        #expect(folder.agentURI(of: remote("/home/me/repo/a b.swift")) == "file:///home/me/repo/a%20b.swift")
        #expect(folder.agentURI(of: URL(filePath: "/home/me/repo/a.swift")) == nil)
        #expect(folder.agentURI(of: RemotePath(machine: UUID(), absolutePath: "/a")!.url(isDirectory: false)) == nil)

        // Meant to be remote and unreadable: still nothing of this Mac.
        let broken = ChatFolder("/.archipel-remote/nonsense/tmp")
        #expect(broken.isRemote && broken.url.isRemote && broken.url(ofAgentPath: "/etc/hosts") == nil)
        #expect(ChatFolder("/repo").url(ofAgentPath: "/repo/a.swift") == URL(filePath: "/repo/a.swift"))
    }

    @Test func pathsAreShownRelativeToTheFolderOverThere() {
        let folder = RemotePath(machine: UUID(), absolutePath: "/home/me/repo")!.url(isDirectory: true).path(percentEncoded: false)
        #expect(displayPath("/home/me/repo/Sources/a.swift", relativeTo: folder) == "Sources/a.swift")
        #expect(displayPath("/home/me/repo", relativeTo: folder) == ".")
        // This Mac's home means nothing there.
        #expect(displayPath(NSHomeDirectory() + "/x", relativeTo: folder) == NSHomeDirectory() + "/x")
        let call = ToolCallLocation(path: "/home/me/repo/a.swift", line: 3)
        #expect(call.displayLabel(relativeTo: folder) == "a.swift:3")
        #expect(call.url(in: folder).flatMap(RemotePath.init)?.absolutePath == "/home/me/repo/a.swift")
    }

    @Test(arguments: [
        ("file:///home/me/repo/a%20b.swift#L12C3", "/home/me/repo/a b.swift", 12, 3), ("src/a.swift#L7", "/home/me/repo/src/a.swift", 7, nil),
        ("src/a.swift:9:2", "/home/me/repo/src/a.swift", 9, 2), ("/etc/hosts", "/etc/hosts", nil, nil),
        ("https://example.com/a", nil, nil, nil), ("file://server/share/a", nil, nil, nil), ("javascript:x", nil, nil, nil), ("ssh://x/y", nil, nil, nil),
    ] as [(String, String?, Int?, Int?)])
    func aLinkMeansAFileOverThere(_ link: String, _ path: String?, _ line: Int?, _ column: Int?) throws {
        let folder = ChatFolder(RemotePath(machine: UUID(), absolutePath: "/home/me/repo")!.url(isDirectory: true).path(percentEncoded: false))
        let found = ChatLinkPolicy.remoteFile(for: try #require(URL(string: link)), in: folder)
        #expect(found.flatMap { RemotePath($0.url) }?.absolutePath == path)
        #expect(found?.position == line.map { MarkdownFilePosition(line: $0, column: column) })
        #expect(ChatLinkPolicy.remoteFile(for: try #require(URL(string: link)), in: ChatFolder("/home/me/repo")) == nil)
    }

    @Test(arguments: [
        ("src/a.swift", ["/home/me/repo/src/a.swift"], nil), ("src/a.swift:42", ["/home/me/repo/src/a.swift:42", "/home/me/repo/src/a.swift"], 42),
        ("../x/a b.c:3:9", ["/home/me/x/a b.c:3:9", "/home/me/x/a b.c"], 3), ("/etc/hosts", ["/etc/hosts"], nil), ("~/x", [], nil), ("", [], nil),
    ] as [(String, [String], Int?)])
    func aPathInATerminalMeansAFileOverThere(_ text: String, _ paths: [String], _ line: Int?) {
        let folder = ChatFolder(RemotePath(machine: UUID(), absolutePath: "/home/me/repo")!.url(isDirectory: true).path(percentEncoded: false))
        let found = ChatLinkPolicy.remoteFiles(named: text, in: folder)
        #expect(found.compactMap { RemotePath($0.url)?.absolutePath } == paths)
        #expect(found.last?.position?.line == line)
        #expect(ChatLinkPolicy.remoteFiles(named: text, in: ChatFolder("/home/me/repo")).isEmpty)
    }

    @Test(arguments: ["file:///x/a%2F..%2F..%2F..%2Fevil.png", "file:///x/..", "file:///.zshrc", "%2F%2F", ""])
    func anImagesNameCannotLeadOutOfItsFolder(_ uri: String) throws {
        let image = ToolCallImage(data: Data("x\(uri)".utf8).base64EncodedString(), mimeType: "text/html", uri: uri)
        let opened = try #require(ToolImageCache.fileURL(for: image, workingDirectory: decoy.remote.path))
        defer { try? FileManager.default.removeItem(at: opened.deletingLastPathComponent()) }
        #expect(opened.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "ChatImages")
        #expect(opened.pathExtension == "png" && !opened.lastPathComponent.hasPrefix("."))
    }

    // MARK: Mentions

    @Test func filesOverThereAreMentionedUnderTheirNameThere() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("""
            mkdir -p repo/Sources repo/lib repo/.hidden repo/node_modules/x; cd repo
            touch Sources/a.swift 'b c.txt' .env .hidden/no node_modules/x/no
            """)
        let root = try machine.url("repo")
        let index = WorktreeFileIndex(root: root) { _ in throw CocoaError(.featureUnsupported) }
        let found = await index.matches(query: "")
        #expect(Set(found.map(\.path)) == ["Sources", "Sources/a.swift", "b c.txt", ".env"])

        // With git's list, and a submodule only its file over there tells of.
        try await machine.sh(#"printf '[submodule "lib"]\n path = lib\n' > repo/.gitmodules"#)
        let listed = WorktreeFileIndex(root: root) { folder in
            #expect(folder == root)
            return [".gitmodules", "lib", "Sources/a.swift"]
        }
        #expect(await listed.matches(query: "lib").first?.isDirectory == true)

        let file = try #require(found.first { $0.path == "b c.txt" })
        let url = FileMentions.resolved(file, in: root).url(in: root)
        #expect(RemotePath(url)?.absolutePath == machine.home + "/repo/b c.txt")
        #expect(FileMentions.id(of: url, in: root) == "b c.txt")
        let folder = ChatFolder(root.path(percentEncoded: false))
        let blocks = ChatSession.promptBlocks(text: "see", attachments: [url], acceptsImages: true, embedsText: true, in: folder)
        guard case let .resourceLink(link) = blocks.last else { Issue.record("\(blocks)"); return }
        #expect(link.uri == URL(filePath: machine.home + "/repo/b c.txt").absoluteString && link.name == "b c.txt")
        #expect(FileMentions.recentIDs(in: [.userMessage(ChatMessage(id: "1", text: "see", attachments: [.resourceLink(link)]))], root: root) == ["b c.txt"])
    }

    // MARK: Attachments

    @MainActor
    @Test func onlyWhatFitsIntoThePromptIsTakenFromThisMac() throws {
        func session(in folder: URL) -> ChatSession {
            ChatSession(configuration: .init(
                agentName: "Codex", workingDirectory: folder.path(percentEncoded: false), clientInfo: .init(name: "test", version: "1"),
                resolveLaunch: { _ in throw CancellationError() }
            ))
        }
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = decoy.local.appending(path: name)
            try data.write(to: url)
            return url
        }
        let text = try file("notes.txt", Data("hello".utf8)), image = try file("shot.png", Data([1, 2, 3])), binary = try file("a.pdf", Data([0, 0xFF]))
        let long = try file("long.txt", Data(repeating: 65, count: 200 << 10)), huge = try file("huge.png", Data(count: 11 << 20))
        let chat = session(in: decoy.remote)
        chat.addAttachments([text, image, decoy.remote.appending(path: "x.swift")])
        #expect(chat.attachments.count == 3 && chat.notice == nil)
        for (url, word) in [(binary, "a.pdf is on this Mac"), (long, "128 KB"), (huge, "10 MB"), (decoy.local, "is on this Mac")] {
            chat.addAttachments([url])
            #expect(chat.attachments.count == 3)
            #expect(chat.notice?.contains(word) == true, "\(chat.notice ?? "")")
        }
        let many = try (0..<5).map { try file("part\($0).txt", Data(repeating: 65, count: 120 << 10)) }
        chat.addAttachments(many)
        #expect(chat.attachments.count == 7 && chat.notice?.contains("too large together") == true)

        // On this Mac everything goes, as before, except for what is somewhere else.
        let local = session(in: decoy.local)
        local.addAttachments([text, image, binary, long, huge])
        #expect(local.attachments.count == 5 && local.notice == nil)
        local.addAttachments([decoy.remote])
        #expect(local.attachments.count == 5 && local.notice != nil)
    }

    @Test func aRemoteAgentLearnsNoPathOfThisMac() throws {
        let folder = ChatFolder(decoy.remote.path(percentEncoded: false))
        let image = decoy.local.appending(path: "shot 1.png"), gone = decoy.local.appending(path: "gone.txt")
        try Data([1, 2, 3]).write(to: image)
        let blocks = ChatSession.promptBlocks(
            text: "", attachments: [image, decoy.local.appending(path: RemoteDecoy.fileName), gone], acceptsImages: true, embedsText: true, in: folder
        )
        let wire = String(decoding: try JSONEncoder().encode(blocks), as: UTF8.self).replacing("\\/", with: "/")
        #expect(!wire.contains(decoy.local.path) && !wire.contains("file:"), "\(wire)")
        #expect(wire.contains(Data([1, 2, 3]).base64EncodedString()) && wire.contains("on this Mac") && wire.contains("shot%201.png"))
        #expect(blocks.count == 3 && blocks.last?.text?.contains("gone.txt") == true)
    }
}
