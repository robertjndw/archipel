import Foundation
import Observation
import Synchronization
import Testing
@testable import InspectorUI

@MainActor
final class FileTreeModelTests {
    let root: URL

    init() throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        root = URL(filePath: temp).appending(path: "FileTreeModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "Sources/App"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: ".git"), withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "Sources/App/main.swift"))
        try Data().write(to: root.appending(path: ".env"))
        try Data().write(to: root.appending(path: "README.md"))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func listsHiddenFilesButNotTheGitFolderAndFoldersFirst() async throws {
        let model = FileTreeModel(root: root)
        await model.refresh()
        let nodes = try #require(model.nodes(in: root))
        #expect(nodes.map(\.name) == ["Sources", ".env", "README.md"])
        #expect(nodes.map(\.isDirectory) == [true, false, false])
        #expect(model.rootError == nil)
    }

    @Test func aLinkBackUpTheTreeIsALeaf() async throws {
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Sources/loop"), withDestinationURL: root)
        let model = FileTreeModel(root: root)
        await model.load(root.appending(path: "Sources"))
        let loop = try #require(model.nodes(in: root.appending(path: "Sources"))?.first { $0.name == "loop" })
        #expect(!loop.isDirectory)
        #expect(!model.isDirectory(loop.url))
    }

    /// Folder URLs from a listing end in a slash, and `deletingLastPathComponent` adds one too.
    /// Whether one is there must not decide whether a folder is found.
    @Test func foldersAreFoundWithOrWithoutATrailingSlash() async throws {
        let model = FileTreeModel(root: root)
        await model.refresh()
        let sources = try #require(model.nodes(in: root)?.first { $0.name == "Sources" })
        #expect(sources.url.path().hasSuffix("/"))

        await model.load(sources.url)
        #expect(model.nodes(in: root.appending(path: "Sources")) != nil)
        #expect(model.nodes(in: URL(filePath: root.path + "/Sources/")) != nil)
        #expect(model.isDirectory(root.appending(path: "Sources")))
        #expect(model.isDirectory(sources.url))
        #expect(!model.isDirectory(root.appending(path: "README.md")))

        model.setExpanded(sources.url, false)
        model.setExpanded(root.appending(path: "Sources"), true)
        #expect(model.isExpanded(sources.url))
        model.setExpanded(sources.url, false)
        #expect(!model.isExpanded(root.appending(path: "Sources")))
    }

    @Test func anUnchangedListingDoesNotNotifyObservers() async throws {
        let model = FileTreeModel(root: root)
        await model.refresh()
        let notified = Mutex(false)
        withObservationTracking {
            _ = model.nodes(in: root)
            _ = model.rootError
        } onChange: {
            notified.withLock { $0 = true }
        }
        await model.refresh()
        #expect(!notified.withLock { $0 })

        try Data().write(to: root.appending(path: "new.txt"))
        await model.refresh()
        #expect(notified.withLock { $0 })
        #expect(model.nodes(in: root)?.contains { $0.name == "new.txt" } == true)
    }

    @Test func aRootThatCannotBeListedShowsAnErrorUntilItCanAgain() async throws {
        let missing = root.appending(path: "not-yet")
        let model = FileTreeModel(root: missing)
        await model.refresh()
        #expect(model.rootError != nil)
        #expect(model.nodes(in: missing) == nil)

        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        await model.refresh()
        #expect(model.rootError == nil)
        #expect(model.nodes(in: missing) == [])
    }

    @Test func aSubfolderThatVanishedListsAsEmpty() async throws {
        let model = FileTreeModel(root: root)
        let app = root.appending(path: "Sources/App")
        await model.load(app)
        #expect(model.nodes(in: app)?.count == 1)
        try FileManager.default.removeItem(at: app)
        await model.load(app)
        #expect(model.nodes(in: app) == [])
        #expect(model.rootError == nil)
    }

    @Test func aSubfolderThatCannotBeReadSaysSoUntilItCanAgain() async throws {
        let readable = Mutex(false)
        let root = URL(filePath: "/tree")
        let secrets = root.appending(path: "secrets")
        let model = FileTreeModel(root: root) { directory in
            if directory.lastPathComponent == "secrets", !readable.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
            return [FileNode(url: directory.appending(path: "file"), name: "file", isDirectory: false)]
        }
        await model.load(root)
        await model.load(secrets)
        // Nothing to list either way. The error is what tells this folder from an empty one.
        #expect(model.nodes(in: secrets) == [])
        #expect(model.listingError(in: secrets) != nil)
        #expect(model.listingError(in: root) == nil)
        #expect(model.rootError == nil)

        readable.withLock { $0 = true }
        await model.load(secrets)
        #expect(model.listingError(in: secrets) == nil)
        #expect(model.nodes(in: secrets)?.count == 1)
    }

    @Test func refreshReloadsOnlyFoldersThatCanBeSeen() async throws {
        let version = Mutex(1)
        let root = URL(filePath: "/tree")
        let sources = root.appending(path: "Sources")
        let app = sources.appending(path: "App")
        // Every folder holds one file named after the current version, plus the next folder down.
        let model = FileTreeModel(root: root) { directory in
            let current = version.withLock { $0 }
            var nodes = [FileNode(url: directory.appending(path: "v\(current)"), name: "v\(current)", isDirectory: false)]
            if directory.lastPathComponent == "tree" { nodes.insert(FileNode(url: sources, name: "Sources", isDirectory: true), at: 0) }
            if directory.lastPathComponent == "Sources" { nodes.insert(FileNode(url: app, name: "App", isDirectory: true), at: 0) }
            return nodes
        }
        // Expanding reloads the folder in its own task. Await both so neither lands on top of the
        // refresh below. Spelled with trailing slashes, the way folder URLs come out of a real listing.
        await model.setExpanded(URL(filePath: "/tree/Sources/"), true)?.value
        await model.setExpanded(URL(filePath: "/tree/Sources/App/"), true)?.value
        #expect(model.nodes(in: app)?.last?.name == "v1")

        version.withLock { $0 = 2 }
        await model.refresh()
        #expect(model.nodes(in: sources)?.last?.name == "v2")
        #expect(model.nodes(in: app)?.last?.name == "v2")

        // Collapsing Sources hides App, which stays expanded but is no longer worth listing.
        model.setExpanded(sources, false)
        version.withLock { $0 = 3 }
        await model.refresh()
        #expect(model.nodes(in: root)?.last?.name == "v3")
        #expect(model.isExpanded(app))
        #expect(model.nodes(in: app)?.last?.name == "v2")
    }

    @Test func forgetDropsTrashedFoldersAndWhatIsBelowThem() async throws {
        let root = URL(filePath: "/tree")
        let sources = root.appending(path: "Sources")
        let app = sources.appending(path: "App")
        let other = root.appending(path: "Other")
        let model = FileTreeModel(root: root) { directory in
            [FileNode(url: directory.appending(path: "x"), name: "x", isDirectory: true)]
        }
        for folder in [sources, app, other] { await model.setExpanded(folder, true)?.value }

        model.forget([sources])
        #expect(!model.isExpanded(sources))
        #expect(!model.isExpanded(app))
        #expect(model.nodes(in: sources) == nil)
        #expect(model.nodes(in: app) == nil)
        #expect(model.isExpanded(other))
        #expect(model.nodes(in: other) != nil)
    }

    @Test func trashSkipsWhatIsInsideAnotherTrashedFolder() {
        let urls = [
            URL(filePath: "/tree/Sources/", directoryHint: .isDirectory),
            URL(filePath: "/tree/Sources/App/main.swift"),
            URL(filePath: "/tree/SourcesExtra"),
            URL(filePath: "/tree/README.md"),
        ]
        #expect(FileActions.outermost(urls).map(\.pathKey) == ["/tree/Sources", "/tree/SourcesExtra", "/tree/README.md"])
    }

    @Test func aFileIsListedOnlyWhileEveryFolderAboveItIs() async throws {
        let model = FileTreeModel(root: root)
        let sources = root.appending(path: "Sources")
        let app = sources.appending(path: "App")
        let main = app.appending(path: "main.swift")
        await model.refresh()
        await model.load(sources)
        await model.load(app)
        #expect(model.isListed(main))
        #expect(model.isListed(root.appending(path: "README.md")))
        #expect(model.isListed(URL(filePath: app.path + "/")))
        #expect(!model.isListed(app.appending(path: "missing.swift")))
        #expect(!model.isListed(URL(filePath: "/elsewhere/main.swift")))

        try FileManager.default.removeItem(at: root.appending(path: "README.md"))
        // App's own listing is still cached; that Sources is gone from the root's is what counts.
        try FileManager.default.moveItem(at: sources, to: root.appending(path: "Moved"))
        await model.load(root)
        #expect(!model.isListed(root.appending(path: "README.md")))
        #expect(!model.isListed(main))
    }

    @Test func aListedFileIsFoundWithAnySpellingOfItsPath() async throws {
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: root.appending(path: "Sources"))
        try Data().write(to: root.appending(path: "caf\u{E9}"))
        let model = FileTreeModel(root: root)
        await model.refresh()
        await model.load(root.appending(path: "Sources"))
        for path in ["Sources", "Sources/", "Sources/App/", "Sources/../README.md", "./README.md", "link", "link/", "caf\u{E9}", "cafe\u{301}"] {
            #expect(model.isListed(URL(filePath: root.path + "/" + path)), "\(path)")
        }
        // The temporary folder is a symlink, so the listing has a longer path than the one used here.
        let other = root.path.hasPrefix("/private/") ? String(root.path.dropFirst("/private".count)) : "/private" + root.path
        #expect(model.isListed(URL(filePath: other + "/README.md")))
        #expect(model.isDirectory(URL(filePath: other + "/Sources")))
        // Not listed: a name from another folder, one below a symlink, which isn't followed, and one in a
        // different case, which counts as a different file here even if the disk ignores case.
        #expect(!model.isListed(root.appending(path: "Sources/README.md")))
        #expect(!model.isListed(root.appending(path: "link/App")))
        #expect(!model.isListed(root.appending(path: "readme.md")))
    }

    // MARK: Coming back to a worktree

    @Test func openFoldersAreStillOpenAtTheNextVisit() async throws {
        let store = FileTreeModelStore()
        let sources = root.appending(path: "Sources")
        let first = store.model(for: root)
        await first.refresh()
        #expect(store.isEmpty)
        await first.setExpanded(sources, true)?.value
        await first.setExpanded(sources.appending(path: "App"), true)?.value

        _ = store.model(for: root.appending(path: "elsewhere"))
        let second = store.model(for: root)
        #expect(second.isExpanded(sources) && second.isExpanded(sources.appending(path: "App")))
        // There at once, or the tree would open folder by folder.
        #expect(second.nodes(in: root) != nil)
        #expect(second.nodes(in: sources.appending(path: "App"))?.map(\.name) == ["main.swift"])
    }

    @Test func aTreeWithoutOpenFoldersIsNotKept() async throws {
        let store = FileTreeModelStore()
        let sources = root.appending(path: "Sources")
        let model = store.model(for: root)
        await model.setExpanded(sources, true)?.value
        #expect(!store.isEmpty)
        // Listed once, and closed again before the user leaves.
        await model.setExpanded(sources.appending(path: "App"), true)?.value
        model.setExpanded(sources.appending(path: "App"), false)
        _ = store.model(for: root.appending(path: "elsewhere"))
        #expect(model.nodes(in: sources.appending(path: "App")) == nil)
        #expect(model.nodes(in: sources) != nil)
        model.setExpanded(sources, false)
        #expect(store.isEmpty)
    }

    @Test func aRemovedWorktreeLeavesNoOpenFoldersToTheNextOne() {
        let store = FileTreeModelStore()
        store.model(for: root).setExpanded(root.appending(path: "Sources"), true)
        store.forget(except: [root.pathKey])
        #expect(!store.isEmpty)
        store.forget(except: [])
        #expect(store.isEmpty)
        #expect(!store.model(for: root).isExpanded(root.appending(path: "Sources")))
    }

    @Test func theLastSelectedFileLeftIsNotSelected() {
        #expect(Set([1, 2]).remaining { $0 == 1 } == [])
        #expect(Set([1, 2, 3]).remaining { $0 < 3 } == [1, 2])
        #expect(Set([1]).remaining { _ in false } == [])
        #expect(Set([1, 2]).remaining { _ in true } == nil)
    }
}
