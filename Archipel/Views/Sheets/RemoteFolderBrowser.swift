import AppKit
import ArchipelCore
import RemoteFolderKit
import RemoteKit
import SwiftUI
import UISupport

/// Walks through the folders of one machine.
@Observable
final class RemoteFolderBrowser {
    struct Row: Identifiable {
        let folder: RemoteFolderListing.Folder
        var matches: [Int] = []
        var id: URL { folder.id }
    }

    struct Crumb: Identifiable, Equatable {
        /// Empty for the root folder, which goes by the machine's name.
        let name: String
        let path: String
        var id: String { path }
    }

    let machine: Machine.ID
    private(set) var listing: RemoteFolderListing?
    private(set) var rows: [Row] = []
    private(set) var selection: URL?
    /// Set once an answer takes long enough to say so.
    private(set) var isSlow = false
    private(set) var failure: String?
    /// Narrows the list down, or is a path to go to.
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            failure = nil
            updateRows()
        }
    }
    var showsHidden = false {
        didSet { updateRows() }
    }

    /// Where a project was last added from, for as long as the app runs.
    private static var lastFolders: [Machine.ID: String] = [:]
    /// Quick answers come and go without a sign of having been waited for.
    private static let slowAfter = Duration.milliseconds(300)

    private let isConnected: () -> Bool
    /// The latest request. Whatever an earlier one still brings is dropped.
    @ObservationIgnored private var request: Task<Void, Never>?
    private var isLoading = false
    private var requested = ""

    init(machine: Machine.ID, isConnected: @escaping () -> Bool) {
        self.machine = machine
        self.isConnected = isConnected
    }

    // MARK: Going places

    func start() {
        guard listing == nil, !isLoading else { return }
        Task { await RemoteHomes.shared.learn(on: machine) }
        // The folder from last time can be gone by now.
        if let last = Self.lastFolders[machine] { open(last, orElse: "") } else { open("") }
    }

    /// `path` as `RemoteFolderListing.list` takes it. What is shown stays until the answer is there,
    /// and also when it is an error.
    func open(_ path: String, orElse fallback: String? = nil) {
        let typed = query
        requested = path
        selection = nil
        perform { [self] in
            do {
                let new = try await answer { try await RemoteFolderListing.list(path, on: self.machine) }
                guard !Task.isCancelled else { return }
                listing = new
                if path.isEmpty { RemoteHomes.shared.set(new.folder) }
                // Only what led here. Something typed since is meant for the new folder.
                if query == typed { query = "" }
            } catch {
                guard !Task.isCancelled else { return }
                guard let fallback, isConnected() else { throw error }
                let new = try await answer { try await RemoteFolderListing.list(fallback, on: self.machine) }
                guard !Task.isCancelled else { return }
                listing = new
            }
        }
    }

    func openParent() {
        guard let crumbs = listing.map({ Self.crumbs(of: $0.folder) }), crumbs.count > 1 else { return }
        open(crumbs[crumbs.count - 2].path)
    }

    /// Return and a double click: goes to the path that was typed or into the selected folder.
    func enter() {
        if let typedPath {
            open(typedPath)
        } else if let path = selection.flatMap({ RemotePath($0) })?.absolutePath {
            open(path)
        }
    }

    /// Repeats what the lost connection got in the way of.
    func connectionReturned() {
        guard listing == nil || failure != nil else { return }
        retry()
    }

    func retry() {
        // Without a folder to stay in, the home folder is the way out.
        open(requested, orElse: listing == nil ? "" : nil)
    }

    func stop() {
        request?.cancel()
        isLoading = false
        isSlow = false
    }

    // MARK: The selection

    func select(_ id: URL?) {
        selection = id
        failure = nil
    }

    func move(by offset: Int) {
        guard !rows.isEmpty else { return }
        guard let index = rows.firstIndex(where: { $0.id == selection }) else {
            if offset > 0 { select(rows[0].id) }
            return
        }
        // Above the first row nothing is selected, which stands for the folder shown.
        guard index + offset >= 0 else { return select(query.isEmpty ? nil : rows[0].id) }
        select(rows[min(index + offset, rows.count - 1)].id)
    }

    /// The folder to add: the selected one, or the one shown. Nil while something is typed that
    /// names neither.
    var target: URL? { selection ?? (query.isEmpty ? listing?.folder : nil) }
    var canConfirm: Bool { target != nil && !isSlow }

    /// Hands over the target with its symlinks resolved, which is how git names it.
    func confirm(_ add: @escaping (URL) -> Void) {
        // The target is about to be another one.
        guard !isLoading, let target, let path = RemotePath(target)?.absolutePath else { return }
        perform { [self] in
            let folder = try await answer { try await RemoteFolderListing.resolve(path, on: self.machine) }
            guard !Task.isCancelled else { return }
            Self.lastFolders[machine] = Self.crumbs(of: target).dropLast().last?.path ?? "/"
            add(folder)
        }
    }

    // MARK: What is typed

    /// The query as a path. A relative one starts at the folder shown and not at the home folder.
    var typedPath: String? {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard text.contains("/") || text == "~" || text == ".." else { return nil }
        guard !text.hasPrefix("/"), text != "~", !text.hasPrefix("~/"), let folder = listing.flatMap({ RemotePath($0.folder) }) else { return text }
        return (folder.absolutePath == "/" ? "" : folder.absolutePath) + "/" + text
    }

    private func updateRows() {
        // The rows of the folder being left stay as they are until the next ones are there.
        guard !isLoading else { return }
        // Whoever types the dot means the hidden ones.
        let includesHidden = showsHidden || query.hasPrefix(".")
        let folders = (listing?.folders ?? []).filter { includesHidden || !$0.isHidden }
        if query.isEmpty || typedPath != nil {
            rows = folders.map { Row(folder: $0) }
            if !query.isEmpty || !rows.contains(where: { $0.id == selection }) { selection = nil }
        } else {
            rows = FuzzyMatcher.rank(folders, query: query, limit: folders.count) { $0.name }.map { Row(folder: $0, matches: Array($1.positions)) }
            selection = rows.first?.id
        }
    }

    // MARK: Asking

    private func perform(_ work: @escaping () async throws -> Void) {
        request?.cancel()
        failure = nil
        isLoading = true
        request = Task {
            let clock = Task {
                try? await Task.sleep(for: Self.slowAfter)
                if !Task.isCancelled { isSlow = true }
            }
            defer { clock.cancel() }
            var problem: String?
            do { try await work() } catch { problem = error.localizedDescription }
            guard !Task.isCancelled else { return }
            isLoading = false
            isSlow = false
            updateRows()
            failure = problem
        }
    }

    /// The connection is there a moment before the app has registered it for running commands.
    private func answer<Answer>(_ ask: () async throws -> Answer) async throws -> Answer {
        for _ in 0..<10 {
            do { return try await ask() } catch RemoteCommandError.notConnected where isConnected() {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        return try await ask()
    }

    static func crumbs(of folder: URL) -> [Crumb] {
        guard let path = RemotePath(folder)?.absolutePath else { return [] }
        var crumbs = [Crumb(name: "", path: "/")]
        // By bytes, as RemotePath takes a path apart.
        for name in path.utf8.split(separator: UInt8(ascii: "/")) {
            let name = String(decoding: name, as: UTF8.self)
            crumbs.append(Crumb(name: name, path: (crumbs.count == 1 ? "" : crumbs[crumbs.count - 1].path) + "/" + name))
        }
        return crumbs
    }
}

/// The step of the Add Remote Project sheet that picks the folder.
struct RemoteFolderBrowserView: View {
    @Bindable var browser: RemoteFolderBrowser
    let machineName: String
    let phase: RemoteMachine.Phase
    let connect: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFieldFocused: Bool
    @State private var isAway = false
    @State private var wasInterrupted = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    FolderCrumbs(machineName: machineName, crumbs: browser.listing.map { RemoteFolderBrowser.crumbs(of: $0.folder) } ?? []) {
                        browser.open($0)
                        isFieldFocused = true
                    }
                    Toggle("Show Hidden Folders", systemImage: browser.showsHidden ? "eye" : "eye.slash", isOn: $browser.showsHidden)
                        .toggleStyle(.button)
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        // As in the Finder.
                        .keyboardShortcut(".", modifiers: [.command, .shift])
                        .help("Show hidden folders (⇧⌘.)")
                        .accessibilityIdentifier("remoteProject.hidden")
                }
                SheetSearchField(
                    title: String(localized: "Folder"), prompt: String(localized: "Search or enter a path"), text: $browser.query,
                    isFocused: $isFieldFocused, identifier: "remoteProject.field",
                    recognizedSymbol: browser.typedPath == nil ? nil : "arrow.right",
                    onMove: browser.move(by:)
                ) {
                    // Keeps its room, so the text field does not change its width.
                    OrbitIndicator()
                        .controlSize(.small)
                        .opacity(browser.isSlow && browser.listing != nil ? 1 : 0)
                        .accessibilityHidden(!browser.isSlow)
                }
                .onSubmit { browser.enter() }
                list
            } footer: {
                footer
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .background { shortcuts }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
        .task(id: Reach(phase)) { await follow(Reach(phase)) }
        .onChange(of: browser.listing?.folder) { announce() }
    }

    // MARK: List

    private var list: some View {
        SheetSearchList(
            items: isAway ? [] : browser.rows,
            selectedID: browser.selection,
            onSelect: { row in
                browser.select(row.id)
                isFieldFocused = true
            },
            onConfirm: { row in
                browser.select(row.id)
                browser.enter()
            },
            onDeselect: { if browser.query.isEmpty { browser.select(nil) } }
        ) { row, isSelected in
            FolderRow(row: row, isSelected: isSelected)
        } empty: {
            emptyState
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: isAway)
        .accessibilityIdentifier("remoteProject.folders")
    }

    @ViewBuilder
    private var emptyState: some View {
        if isAway {
            awayState
        } else if browser.listing == nil {
            if let failure = browser.failure {
                SheetSearchUnavailable(
                    title: String(localized: "The folders can't be shown"), symbol: "folder.badge.questionmark", message: failure,
                    action: (String(localized: "Try Again"), browser.retry)
                )
            } else if browser.isSlow {
                OrbitIndicator().controlSize(.small)
            }
        } else if browser.query.isEmpty || browser.typedPath != nil {
            Text("No folders")
        } else {
            Text("No folders match “\(browser.query)”.")
        }
    }

    @ViewBuilder
    private var awayState: some View {
        switch phase {
        case .failed(let error):
            lostConnection(error.localizedDescription)
        case .waiting(_, let error):
            lostConnection(error.localizedDescription)
        case .idle:
            lostConnection(nil)
        case .connecting, .installing, .connected:
            VStack(spacing: 10) {
                OrbitIndicator()
                Text("Connecting to \(machineName)…")
            }
        }
    }

    private func lostConnection(_ reason: String?) -> some View {
        SheetSearchUnavailable(
            title: String(localized: "\(machineName) isn't connected"), symbol: RemoteMachinesFeaturePreview.symbolName, message: reason ?? "",
            action: (String(localized: "Connect"), connect)
        )
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let failure = browser.failure, browser.listing != nil, !isAway {
                SheetFailureLabel(failure)
                    .accessibilityIdentifier("remoteProject.failure")
            } else if let target = browser.target, !isAway {
                Text("Adds \(target.abbreviatedPath)", comment: "The folder that becomes a project")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(target.pathOnItsMachine)
                    .accessibilityIdentifier("remoteProject.target")
            }
            if browser.listing?.isCut == true, !isAway {
                Text("This folder holds more than Archipel can list. Enter the path of a folder that's missing.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Keyboard

    /// The Finder's keys for going up and into a folder. The path control and the rows are there
    /// for the pointer.
    private var shortcuts: some View {
        Group {
            Button("Enclosing Folder") { browser.openParent() }
                .keyboardShortcut(.upArrow, modifiers: .command)
            Button("Open Folder") { browser.enter() }
                .keyboardShortcut(.downArrow, modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func announce() {
        guard let listing = browser.listing else { return }
        // The list changes under the field, which keeps the focus.
        let name = RemoteFolderBrowser.crumbs(of: listing.folder).last.map { $0.name.isEmpty ? machineName : $0.name } ?? ""
        AccessibilityNotification.Announcement(String(localized: "\(name), \(browser.rows.count) folders")).post()
    }

    // MARK: Connection

    private enum Reach: Hashable {
        case connected, reconnecting, lost

        init(_ phase: RemoteMachine.Phase) {
            switch phase {
            case .connected: self = .connected
            case .failed: self = .lost
            case .idle, .connecting, .installing, .waiting: self = .reconnecting
            }
        }
    }

    private func follow(_ reach: Reach) async {
        switch reach {
        case .connected:
            isAway = false
            // Not when the view appears, which starts by itself.
            if wasInterrupted { browser.connectionReturned() }
            wasInterrupted = false
        case .lost:
            wasInterrupted = true
            isAway = true
        case .reconnecting:
            wasInterrupted = true
            guard (try? await Task.sleep(for: MachinePresence.grace)) != nil else { return }
            isAway = true
        }
    }
}

private struct FolderRow: View {
    let row: RemoteFolderBrowser.Row
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            // The sidebar's symbols for a checkout and for a plain folder.
            Image(systemName: row.folder.isRepository ? "arrow.triangle.branch" : "folder")
                .foregroundStyle(row.folder.isRepository ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 18)
            Text.highlighting(row.folder.name, matches: row.matches)
    /// Beside the machine and the menu.
    private static let mostShown = 6
    private static let mostListed = 30

                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .opacity(row.folder.isHidden ? 0.6 : 1)
        // Each candidate is laid out, and the machine decides how many folders there are.
        let fewestHidden = max(crumbs.count - 1 - Self.mostShown, 0)
        .searchRowSelection(isSelected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.folder.isRepository ? String(localized: "\(row.folder.name), repository") : row.folder.name)
    }
}

/// The way to the folder shown, from the machine down. Every step but the last goes there. In a
/// narrow place the middle moves into a menu.
private struct FolderCrumbs: View {
    let machineName: String
    let crumbs: [RemoteFolderBrowser.Crumb]
    let open: (String) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(hiding: 0)
            ForEach(1..<max(crumbs.count - 1, 1), id: \.self) { row(hiding: $0) }
            row(hiding: max(crumbs.count - 2, 0), truncates: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Path")
        .accessibilityIdentifier("remoteProject.path")
    }

    private func row(hiding count: Int, truncates: Bool = false) -> some View {
        let hidden = crumbs.dropFirst().prefix(count).suffix(Self.mostListed)
        return HStack(spacing: 5) {
            Label {
                name(of: crumbs.first ?? .init(name: "", path: "/"), isLast: crumbs.count < 2)
            } icon: {
                Image(systemName: RemoteMachinesFeaturePreview.symbolName)
                    .foregroundStyle(.secondary)
            }
            .labelStyle(.titleAndIcon)
            .fixedSize(horizontal: !truncates, vertical: false)
            if !hidden.isEmpty {
                separator
                Menu {
                    ForEach(hidden.reversed()) { crumb in
                        Button(crumb.name) { open(crumb.path) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More Folders")
            }
            ForEach(crumbs.dropFirst(count + 1)) { crumb in
                separator
                name(of: crumb, isLast: crumb == crumbs.last)
                    .fixedSize(horizontal: !truncates, vertical: false)
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }

    @ViewBuilder
    private func name(of crumb: RemoteFolderBrowser.Crumb, isLast: Bool) -> some View {
        let title = crumb.name.isEmpty ? machineName : crumb.name
        if isLast {
            Text(title)
                .accessibilityAddTraits(.isHeader)
        } else {
            Button(title) { open(crumb.path) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
        // As deep as a path can be.
        FolderCrumbs(machineName: "studio", crumbs: RemoteFolderBrowser.crumbs(
            of: RemotePath(machine: RemotePreview.studioID, absolutePath: String(repeating: "/a", count: 2048))!.url(isDirectory: true)
        )) { _ in }
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview("Crumbs") {
    let path = "/home/alex/Developer/client-projects/a-rather-long-folder-name-that-needs-room/services/backend"
    let crumbs = RemoteFolderBrowser.crumbs(of: RemotePath(machine: RemotePreview.studioID, absolutePath: path)!.url(isDirectory: true))
    return VStack(alignment: .leading, spacing: 16) {
        ForEach([700, 420, 220], id: \.self) { width in
            FolderCrumbs(machineName: "studio", crumbs: crumbs) { _ in }
                .frame(width: width)
        }
        FolderCrumbs(machineName: "studio", crumbs: Array(crumbs.prefix(1))) { _ in }
    }
    .padding()
}
#endif
