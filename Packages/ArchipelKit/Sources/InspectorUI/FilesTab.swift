import AppKit
import RemoteFolderKit
import SwiftUI
import UISupport

struct FileNode: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    var id: URL { url }
}

/// Whether the file tree should animate from one listing of a folder to the next, for the reasons
/// `ChangeListMotion` gives.
enum FileTreeMotion {
    /// Rows that come or go with a folder that is opened or closed.
    static let maxOpenedRows = 30

    /// `shown` is how many rows the tree has before the change. `old` is nil before the folder was
    /// listed, which for the root is the whole tree arriving and never animates.
    static func animates(from old: [FileNode]?, to new: [FileNode], isRoot: Bool, shown: Int) -> Bool {
        guard shown + max(0, new.count - (old?.count ?? 0)) <= ChangeListMotion.maxRows else { return false }
        guard let old else { return !isRoot && new.count <= maxOpenedRows }
        return ChangeListMotion.animates(from: old.map(\.id), to: new.map(\.id))
    }

    static func animates(opening rows: Int, shown: Int) -> Bool {
        rows <= maxOpenedRows && shown + rows <= ChangeListMotion.maxRows
    }
}

@MainActor @Observable
final class FileTreeModel {
    let root: URL
    /// Keyed by `URL.pathKey`, not URL: `deletingLastPathComponent` adds a trailing slash, and a
    /// listing may or may not have one, so equal folders would not find each other as URLs.
    private var children: [String: [FileNode]] = [:]
    private(set) var rootError: String?
    /// Why a folder below the root could not be listed, by path key. It lists as empty, and
    /// without this an unreadable folder would look the same as one with nothing in it.
    private var listingErrors: [String: String] = [:]
    /// Path key to the URL to list.
    private var expanded: [String: URL] = [:] {
        didSet { if expanded.isEmpty != oldValue.isEmpty { store?.openFoldersChanged(in: self) } }
    }
    /// Keeps the model while it has open folders. Nil for a model that isn't kept between visits.
    @ObservationIgnored fileprivate weak var store: FileTreeModelStore?
    /// Folders with more in them than is listed, by path key.
    private var cutFolders: Set<String> = []
    /// What the machine is told so that it doesn't send a folder again that is as it is shown, by path key.
    @ObservationIgnored private var digests: [String: String] = [:]
    /// Why the machine the folder is on doesn't answer. What was listed before stays.
    private(set) var connectionProblem: String?
    @ObservationIgnored private let check = RemoteCheck()
    private let listDirectory: @Sendable (URL) async throws -> [FileNode]

    /// `listDirectory` is only replaced by previews, which must not read the disk.
    init(root: URL, listDirectory: @escaping @Sendable (URL) async throws -> [FileNode] = { try await FileTreeModel.contents(of: $0) }) {
        self.root = root
        self.listDirectory = listDirectory
    }

    /// Nil until the folder has been listed once.
    func nodes(in directory: URL) -> [FileNode]? {
        children[directory.pathKey]
    }

    func listingError(in directory: URL) -> String? {
        listingErrors[directory.pathKey]
    }

    func isCut(_ directory: URL) -> Bool {
        cutFolders.contains(directory.pathKey)
    }

    /// Whether a listed URL is a folder, from the listings already loaded rather than another stat.
    func isDirectory(_ url: URL) -> Bool {
        listedNode(at: url)?.isDirectory ?? false
    }

    /// The entry for `url` in its folder's listing.
    private func listedNode(at url: URL) -> FileNode? {
        guard let nodes = children[url.deletingLastPathComponent().pathKey] else { return nil }
        let key = url.pathKey
        let name = url.lastPathComponent
        // Path keys are slow to build and a folder can have thousands of entries, so compare names first.
        // The path key still decides: on Linux two files can have names that Swift considers equal.
        return nodes.first { $0.name == name && $0.url.pathKey == key } ?? nodes.first { $0.url.pathKey == key }
    }

    /// Whether `url` is in the loaded tree: in its folder's listing, and that folder in its
    /// parent's, up to the root. A deleted folder's own listing stays cached, so its files alone
    /// say nothing.
    func isListed(_ url: URL) -> Bool {
        let rootKey = root.pathKey
        var current = url
        while current.pathKey != rootKey {
            guard listedNode(at: current) != nil else { return false }
            current = current.deletingLastPathComponent()
        }
        return true
    }

    func isExpanded(_ directory: URL) -> Bool {
        expanded[directory.pathKey] != nil
    }

    /// Hands back the reload so tests can await it.
    @discardableResult
    func setExpanded(_ directory: URL, _ isExpanded: Bool) -> Task<Void, Never>? {
        if isExpanded {
            expanded[directory.pathKey] = directory
            // Cached children show immediately; the reload catches anything that changed while collapsed.
            return Task { root.isRemote ? await look(isUrgent: true) : await load(directory) }
        } else {
            expanded[directory.pathKey] = nil
            return nil
        }
    }

    /// `setExpanded` for Return and a double click, which have none of the disclosure triangle's own
    /// animation.
    func toggle(_ directory: URL) {
        let opens = !isExpanded(directory)
        let count = rows(in: directory)
        // The rows of a folder that closes are among the shown ones already.
        let animates = FileTreeMotion.animates(opening: count, shown: opens ? shownRows : shownRows - count)
        withAnimation(Self.animation(animates)) {
            _ = setExpanded(directory, opens)
        }
    }

    /// At least as many rows as the folder has below it while it is open.
    private func rows(in directory: URL) -> Int {
        let key = directory.pathKey
        return expanded.keys.filter { $0 != key && $0.isAtOrBelow(key) }
            .reduce(children[key]?.count ?? 0) { $0 + (children[$1]?.count ?? 0) }
    }

    private var shownRows: Int {
        expanded.values.filter { $0.pathKey != root.pathKey && isVisible($0) }
            .reduce(children[root.pathKey]?.count ?? 0) { $0 + (children[$1.pathKey]?.count ?? 0) }
    }

    /// Nil under Reduce Motion as well.
    private static func animation(_ animates: Bool) -> Animation? {
        animates && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? Motion.disclosure : nil
    }

    /// Reloads only folders the user can currently see, so expansion state survives and collapsed
    /// subtrees cost nothing.
    func refresh() async {
        if root.isRemote { return await look(isUrgent: true) }
        await load(root)
        for directory in expanded.values where isVisible(directory) {
            await load(directory)
        }
    }

    /// The regular look while the tab shows. On another machine it is left out when the last ones failed.
    func poll() async {
        if root.isRemote { await look(isUrgent: false) } else { await refresh() }
    }

    private func look(isUrgent: Bool) async {
        await check.run(isUrgent: isUrgent) { try await self.loadFromMachine() }
    }

    /// Everything the user can see in one round trip.
    private func loadFromMachine() async throws {
        let folders = [root] + expanded.values.filter { $0.pathKey != root.pathKey && isVisible($0) }
        let listings: [URL: Result<RemoteFolder, any Error>]
        do {
            listings = try await Self.contents(of: folders, unless: digests)
        } catch {
            if connectionProblem != error.localizedDescription { connectionProblem = error.localizedDescription }
            throw error
        }
        if connectionProblem != nil { connectionProblem = nil }
        for (folder, listing) in listings {
            let key = folder.pathKey
            let found = try? listing.get()
            digests[key] = found?.digest
            let isCut = found?.isCut == true
            if cutFolders.contains(key) != isCut { if isCut { cutFolders.insert(key) } else { cutFolders.remove(key) } }
            show(listing.map(\.nodes), in: folder)
        }
    }

    /// Otherwise a refresh keeps listing folders that no longer exist.
    func forget(_ urls: [URL]) {
        let keys = urls.map(\.pathKey)
        func isTrashed(_ key: String) -> Bool {
            keys.contains { key.isAtOrBelow($0) }
        }
        expanded = expanded.filter { !isTrashed($0.key) }
        children = children.filter { !isTrashed($0.key) }
        listingErrors = listingErrors.filter { !isTrashed($0.key) }
        cutFolders = cutFolders.filter { !isTrashed($0) }
        digests = digests.filter { !isTrashed($0.key) }
    }

    func relativePath(of url: URL) -> String {
        let base = root.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.starts(with: base) else { return url.shownPath }
        return components.dropFirst(base.count).joined(separator: "/")
    }

    /// Every row reads `children`, so an assignment of an unchanged listing would re-render each
    /// expanded folder once per folder refreshed. Only real changes are written.
    func load(_ directory: URL) async {
        do {
            show(.success(try await listDirectory(directory)), in: directory)
        } catch {
            show(.failure(error), in: directory)
        }
    }

    private func show(_ listing: Result<[FileNode], any Error>, in directory: URL) {
        let key = directory.pathKey
        let isRoot = key == root.pathKey
        switch listing {
        case .success(let nodes):
            if children[key] != nodes {
                // Decided here, where both listings are at hand, rather than by comparing the whole
                // tree whenever the view updates.
                let animates = FileTreeMotion.animates(from: children[key], to: nodes, isRoot: isRoot, shown: shownRows)
                withAnimation(Self.animation(animates)) { children[key] = nodes }
            }
            if isRoot, rootError != nil { rootError = nil }
            if listingErrors[key] != nil { listingErrors[key] = nil }
        case .failure(let error):
            let message = error.localizedDescription
            if isRoot {
                if rootError != message { rootError = message }
            } else {
                if children[key] != [] { children[key] = [] }
                if listingErrors[key] != message { listingErrors[key] = message }
            }
        }
    }

    var hasOpenFolders: Bool { !expanded.isEmpty }

    /// Drops the listings of closed folders once the tree is off screen. A folder can have thousands of
    /// entries.
    fileprivate func trim() {
        let open = Set(expanded.keys).union([root.pathKey])
        guard !children.keys.allSatisfy(open.contains) else { return }
        children = children.filter { open.contains($0.key) }
        digests = digests.filter { open.contains($0.key) }
    }

    private func isVisible(_ directory: URL) -> Bool {
        var parent = directory.deletingLastPathComponent()
        while parent.pathComponents.count > root.pathComponents.count {
            guard expanded[parent.pathKey] != nil else { return false }
            parent = parent.deletingLastPathComponent()
        }
        return true
    }

    /// Symlinks report as non-directories here (the key is read on the link itself), so a link back up
    /// the tree is shown as a leaf instead of an endless outline.
    @concurrent
    nonisolated static func contents(of directory: URL) async throws -> [FileNode] {
        try directory.requireLocal()
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        return sorted(urls
            .filter { $0.lastPathComponent != ".git" }
            .map { url in
                let isDirectory = (try? url.resourceValues(forKeys: Set(keys)).isDirectory) ?? false
                return FileNode(url: url, name: url.lastPathComponent, isDirectory: isDirectory)
            })
    }

    private struct RemoteFolder: Sendable {
        var nodes: [FileNode]
        var isCut: Bool
        var digest: String?
    }

    /// Without the folders that are still like `digests` says. Sorting thousands of names takes long
    /// enough to drop frames.
    @concurrent
    private nonisolated static func contents(of folders: [URL], unless digests: [String: String]) async throws -> [URL: Result<RemoteFolder, any Error>] {
        let known = Dictionary(folders.compactMap { folder in digests[folder.pathKey].map { (folder, $0) } }) { first, _ in first }
        return try await RemoteFiles.list(folders, unless: known).mapValues { listing in
            listing.map { RemoteFolder(nodes: nodes($0), isCut: $0.isCut, digest: $0.digest) }.mapError { $0 }
        }
    }

    /// Shows the same as `contents`, a link to a folder as a leaf included.
    private nonisolated static func nodes(_ listing: RemoteFiles.Listing) -> [FileNode] {
        sorted(listing.entries.filter { $0.name != ".git" }.map {
            FileNode(url: $0.url, name: $0.name, isDirectory: $0.kind == .folder && !$0.isSymlink)
        })
    }

    private nonisolated static func sorted(_ nodes: [FileNode]) -> [FileNode] {
        nodes.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

/// Keeps file trees with open folders for as long as the app runs. The inspector builds new models for
/// every worktree it shows, so without this all folders would be closed when the user comes back.
@MainActor
final class FileTreeModelStore {
    static let shared = FileTreeModelStore()

    private var kept: [String: FileTreeModel] = [:]

    /// A kept model shows the listing from the last visit until the tab's first refresh, which runs at once.
    func model(for root: URL) -> FileTreeModel {
        for (key, model) in kept where key != root.pathKey { model.trim() }
        if let model = kept[root.pathKey] { return model }
        let model = FileTreeModel(root: root)
        model.store = self
        return model
    }

    fileprivate func openFoldersChanged(in model: FileTreeModel) {
        let key = model.root.pathKey
        if model.hasOpenFolders { kept[key] = model } else if kept[key] === model { kept[key] = nil }
    }

    func forget(except roots: Set<String>) {
        kept = kept.filter { roots.contains($0.key) }
    }

    var isEmpty: Bool { kept.isEmpty }
}

extension URL {
    /// The standardized path without a trailing slash, so `/a/b` and `/a/b/` compare equal.
    ///
    /// Escaped for another machine: Linux tells two spellings of an accent apart, and strings don't.
    var pathKey: String {
        var path = isRemote ? path(percentEncoded: true) : standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

extension URL {
    /// The path as the machine it is on spells it, for showing and copying.
    var shownPath: String { RemotePath(self)?.absolutePath ?? path }
}

extension String {
    /// Compares whole components, so `/a/foobar` isn't inside `/a/foo`.
    func isAtOrBelow(_ ancestor: String) -> Bool {
        self == ancestor || hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/")
    }
}

struct FilesTab: View {
    let model: FileTreeModel
    let actions: InspectorActions
    @State private var selection: Set<URL> = []

    var body: some View {
        VStack(spacing: 0) {
            InspectorHeader(refresh: refresh) {
                Label(model.root.lastPathComponent, systemImage: FileIcon.folder)
            } accessory: {
                // Over a list that is still there. Without one the whole tab says it.
                if let problem = model.connectionProblem, model.nodes(in: model.root) != nil {
                    Label("Can't Reach the Machine", systemImage: "network.slash")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .help(problem)
                }
            }
            list
        }
        // Slower than the Changes tab: this lists folders rather than asking git, and an unchanged
        // listing writes nothing, so the poll is only there to pick up files an agent creates.
        .refreshing(every: .seconds(5), inBackground: .seconds(10)) {
            await model.poll()
            dropUnlistedSelection()
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteFiles.didChange)) { change in
            if RemoteFiles.isAbout(change, model.root) { refresh() }
        }
    }

    /// A file that was deleted and comes back would otherwise come back selected, and a click on
    /// it would select nothing new.
    private func dropUnlistedSelection() {
        if let remaining = selection.remaining(where: model.isListed) { selection = remaining }
    }

    private var list: some View {
        Group {
            if let error = model.rootError {
                ContentUnavailableView("Can't Read Folder", systemImage: "exclamationmark.triangle", description: Text(error))
                    .frame(maxHeight: .infinity)
            } else if model.root.isRemote, model.nodes(in: model.root) == nil {
                if let problem = model.connectionProblem {
                    ContentUnavailableView(
                        "Can't Reach the Machine", systemImage: "network.slash",
                        description: Text("\(problem) The files show up here once the machine answers.")
                    )
                } else {
                    LateOrbitIndicator()
                }
            } else {
                List(selection: $selection) {
                    FileTreeRows(directory: model.root, model: model)
                }
                .listStyle(.sidebar)
                .compactRows()
                .scrollEdgeFade()
                .contextMenu(forSelectionType: URL.self) { urls in
                    contextMenu(for: urls)
                } primaryAction: { urls in
                    open(urls)
                }
                // The context menu's shortcut only fires while the menu is open, hence this.
                // Command is required so a bare Delete can't trash anything. The Delete key sends
                // U+007F, which `.delete` (U+0008) doesn't match, and Caps Lock shouldn't matter.
                .onKeyPress(keys: [.delete, KeyEquivalent("\u{7F}")], phases: .down) { press in
                    guard press.modifiers.intersection([.command, .option, .control, .shift]) == .command,
                          !selection.isEmpty, canTrash else { return .ignored }
                    trash(selection)
                    return .handled
                }
                .onChange(of: selection) { preview() }
                // The file's tab may have been closed or covered by another since.
                .onSelectedRowClick { preview() }
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// Clicking or arrowing onto a file previews it; folders only expand and collapse.
    private func preview() {
        guard selection.count == 1, let url = selection.first, !model.isDirectory(url) else { return }
        actions.openFile(url, true)
    }

    /// Double click or Return: files open for keeps, folders toggle.
    private func open(_ urls: Set<URL>) {
        for url in urls.sorted(by: { $0.path < $1.path }) {
            if model.isDirectory(url) {
                model.toggle(url)
            } else {
                actions.openFile(url, false)
            }
        }
    }

    @ViewBuilder
    private func contextMenu(for urls: Set<URL>) -> some View {
        if !urls.isEmpty {
            let urls = urls.sorted { $0.path < $1.path }
            let files = urls.filter { !model.isDirectory($0) }
            Button("Open File", systemImage: "doc") { files.forEach { actions.openFile($0, false) } }
                .disabled(files.isEmpty)
            if !model.root.isRemote {
                Button("Open in Default App", systemImage: "arrow.up.forward.app") { FileActions.open(urls) }
                Button("Show in Finder", systemImage: "folder") { FileActions.reveal(urls) }
            }
            Divider()
            Button("Copy Path", systemImage: "document.on.document") { FileActions.copy(urls.map(\.shownPath)) }
            Button("Copy Relative Path", systemImage: "document.on.document") { FileActions.copy(urls.map(model.relativePath(of:))) }
            if canTrash {
                Divider()
                Button("Move to Trash", systemImage: "trash") { trash(Set(urls)) }
                    .keyboardShortcut(.delete, modifiers: .command)
            }
        }
    }

    private var canTrash: Bool { !model.root.isRemote || actions.trashRemotely != nil }

    private func trash(_ urls: Set<URL>) {
        let urls = urls.sorted { $0.path < $1.path }
        if model.root.isRemote {
            guard let trash = actions.trashRemotely else { return }
            Task { finishTrashing(await FileActions.trashRemotely(urls, with: { try await trash($0, model.root) })) }
        } else {
            finishTrashing(FileActions.trash(urls))
        }
    }

    private func finishTrashing(_ result: (trashed: [URL], failures: [String])) {
        if !result.trashed.isEmpty {
            model.forget(result.trashed)
            let keys = result.trashed.map(\.pathKey)
            let remaining = selection.remaining { url in
                let key = url.pathKey
                return !keys.contains { key.isAtOrBelow($0) }
            }
            if let remaining { selection = remaining }
            actions.didTrash(result.trashed)
            refresh()
        }
        if !result.failures.isEmpty {
            // A machine that didn't answer may have done some of it.
            if model.root.isRemote { refresh() }
            actions.reportProblem(String(localized: "Not everything could be moved to the Trash. ") + result.failures.joined(separator: " "))
        }
    }

    private func refresh() {
        Task { await model.refresh() }
    }
}

private struct FileTreeRows: View {
    let directory: URL
    let model: FileTreeModel

    var body: some View {
        if let error = model.listingError(in: directory) {
            Label("Can't read this folder", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .help(error)
        } else if let nodes = model.nodes(in: directory) {
            ForEach(nodes) { node in
                // Keep the HStacks, for the same reason as in the Changes tab: List has to know that an entry is
                // one row without building it. Without them, reopening a folder with a thousand files froze the
                // app for about a second. The drag modifier has to stay outside, or List doesn't see it and
                // dragging several selected files only takes one of them.
                if node.isDirectory {
                    DisclosureGroup(isExpanded: expansion(of: node.url)) {
                        FileTreeRows(directory: node.url, model: model)
                    } label: {
                        HStack { FileRow(node: node) }
                            .modifier(FileDragModifier(url: node.url))
                    }
                    .tag(node.url)
                } else {
                    HStack { FileRow(node: node) }
                        .modifier(FileDragModifier(url: node.url))
                        .tag(node.url)
                }
            }
            if model.isCut(directory) {
                Text("Not everything in this folder is shown")
                    .foregroundStyle(.secondary)
            }
        } else if directory != model.root {
            LateOrbitIndicator()
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func expansion(of url: URL) -> Binding<Bool> {
        Binding { model.isExpanded(url) } set: { model.setExpanded(url, $0) }
    }
}

private struct FileRow: View {
    let node: FileNode

    var body: some View {
        Label {
            Text(node.name)
                .lineLimit(1)
                .truncationMode(.middle)
                // Dimmed like hidden files in Finder.
                .foregroundStyle(node.name.hasPrefix(".") ? .secondary : .primary)
        } icon: {
            if node.isDirectory {
                Image(systemName: FileIcon.folder)
            } else {
                Image(systemName: FileIcon.symbol(for: node.name))
                    .foregroundStyle(.secondary)
            }
        }
        .help(node.url.shownPath)
    }
}

#if DEBUG
#Preview("Expanded") {
    FilesTab(model: PreviewSamples.fileTree(expanding: ["Sources", "Sources/App"]), actions: PreviewSamples.actions)
        .frame(width: 300, height: 480)
        .background(Color.inspectorBackground)
}

#Preview("Expanded, Dark") {
    FilesTab(model: PreviewSamples.fileTree(expanding: ["Sources", "Sources/App", "Sources/Resources"]), actions: PreviewSamples.actions)
        .frame(width: 300, height: 480)
        .background(Color.inspectorBackground)
        .preferredColorScheme(.dark)
}

#Preview("Collapsed") {
    FilesTab(model: PreviewSamples.fileTree(), actions: PreviewSamples.actions)
        .frame(width: 300, height: 320)
        .background(Color.inspectorBackground)
}

#Preview("Can't Read Subfolder") {
    let model = FileTreeModel(root: PreviewSamples.root) { directory in
        if directory.lastPathComponent == "Sources" { throw CocoaError(.fileReadNoPermission) }
        return try await PreviewSamples.listDirectory(directory)
    }
    model.setExpanded(PreviewSamples.root.appending(path: "Sources", directoryHint: .isDirectory), true)
    return FilesTab(model: model, actions: PreviewSamples.actions)
        .frame(width: 300, height: 320)
        .background(Color.inspectorBackground)
}

#Preview("Can't Read Folder") {
    let model = FileTreeModel(root: PreviewSamples.root) { _ in
        throw CocoaError(.fileReadNoPermission)
    }
    FilesTab(model: model, actions: PreviewSamples.actions)
        .frame(width: 300, height: 320)
        .background(Color.inspectorBackground)
}
#endif
