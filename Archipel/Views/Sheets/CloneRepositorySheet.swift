import AppKit
import ArchipelCore
import GitKit
import SwiftUI
import UISupport

/// Clones a repository and adds it as a project, modeled on Xcode's Clone window: one field that
/// searches the user's GitHub repositories or takes a URL, and where the clone goes below it.
struct CloneRepositorySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var query: String
    /// The row picked with the arrows or the pointer. Nil follows the query: its best row, or
    /// nothing while the field is empty, so a stray Return on an untouched sheet clones nothing.
    @State private var selectionID: String?
    @FocusState private var queryFocused: Bool
    /// The island the sheet was opened on, which is where the project goes.
    @State private var islandID: Island.ID?
    @State private var parent: URL?
    @State private var name = ""
    @State private var destination = Destination.free
    @State private var isCloning = false
    @State private var progress: CloneProgress?
    /// Held so Cancel and closing the sheet stop git.
    @State private var cloneTask: Task<Void, Never>?
    @State private var failure: String?
    /// Off only for previews, which must not ask gh, git or GitHub's avatar server.
    private var asksGit = true

    init(prefill: String? = nil) {
        _query = State(initialValue: prefill ?? "")
    }

    var body: some View {
        // Built once per evaluation; the list, the fields and the toolbar all read the same rows.
        let typed = CloneSource(typed: query, gitHubProtocol: model.gitHubCloneProtocol)
        let rows = rows(typed: typed)
        let selected = selectedRow(in: rows)
        let source = selected.map(source(of:))
        return Form {
            Section {
                searchField(rows: rows)
                list(rows: rows, selected: selected)
            }
            // Name, then Where, in the order a save panel asks for them.
            Section {
                TextField("Name", text: $name)
                    .disabled(isCloning)
                    .accessibilityIdentifier("clone.name")
                locationPicker
            } footer: {
                footer(source: source)
            }
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: isCloning)
        .animation(reduceMotion ? nil : Motion.disclosure, value: failure != nil)
        .formStyle(.grouped)
        .scrollDisabled(true)
        .sheetTitle("Clone Repository")
        .frame(width: SheetLayout.wideWidth)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    cloneTask?.cancel()
                    dismiss()
                }
                .untinted()
                .accessibilityIdentifier("clone.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(action(for: source).title) { confirm(selected) }
                    .disabled(!canConfirm(source))
                    .accessibilityIdentifier("clone.confirm")
            }
        }
        .sheetButtons()
        .interactiveDismissDisabled(isCloning)
        .onAppear {
            let island = window.selectedIsland
            islandID = island?.id
            if parent == nil { parent = island.map(model.suggestedCloneParent(for:)) ?? Self.fallbackParent }
        }
        .task {
            guard asksGit else { return }
            model.refreshGitHubRepositories()
            model.refreshProjectRemotes()
        }
        // The user may have just signed in or installed gh in a terminal.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if asksGit, model.gitHubAccess != .signedIn { model.refreshGitHubRepositories() }
        }
        // The name follows the source until the user edits it, and starts over when the source
        // changes. Keyed by repository rather than URL: gh's protocol arriving late changes the URL.
        .onChange(of: source.map(Self.identity(of:)), initial: true) {
            if let source { name = source.folderName }
        }
        .task(id: DestinationCheck(folder: destinationURL, source: source?.url)) { await checkDestination(source: source) }
        .onDisappear { cloneTask?.cancel() }
        // The error is about the name and folder it was given, so changing either retires it.
        .onChange(of: name) { failure = nil }
        .onChange(of: parent) { failure = nil }
    }

    // MARK: Search

    private func searchField(rows: [Row]) -> some View {
        SheetSearchField(
            title: String(localized: "Repository"), prompt: String(localized: "Search or enter repository URL"), text: $query, isFocused: $queryFocused,
            identifier: "clone.field",
            onMove: { moveSelection($0, in: rows) }
        )
        .disabled(isCloning)
        .onChange(of: query) {
            selectionID = nil
            failure = nil
        }
    }

    private func list(rows: [Row], selected: Row?) -> some View {
        SheetSearchList(
            items: rows,
            selectedID: selected?.id,
            rowHeight: SheetLayout.tallSearchRowHeight,
            onSelect: { row in
                selectionID = row.id
                queryFocused = true
            },
            onConfirm: { row in cloneOnDoubleClick(row, selected: selected) }
        ) { row, isSelected in
            rowView(row, isSelected: isSelected)
                .accessibilityElement(children: .combine)
        } empty: {
            emptyState
        }
        .disabled(isCloning)
        .accessibilityIdentifier("clone.list")
    }

    private func rowView(_ row: Row, isSelected: Bool) -> some View {
        let inArchipel = source(of: row).gitHub.flatMap { model.project(cloneOf: $0) } != nil
        return switch row.kind {
        case .repository(let repository):
            RepositoryRow(
                title: .highlighting(repository.name, matches: row.matches, isSelected: isSelected),
                subtitle: [repository.owner, repository.description].compactMap { $0 }.joined(separator: " · "),
                icon: .avatar(asksGit ? GitHubRemote(remoteURL: repository.url.absoluteString)?.avatarURL(size: 64) : nil),
                isPrivate: repository.isPrivate,
                isInArchipel: inArchipel,
                updatedAt: repository.updatedAt,
                isSelected: isSelected
            )
        case .typed(let source):
            RepositoryRow(
                title: Text(source.gitHub.map { "\($0.owner)/\($0.repository)" } ?? source.url),
                subtitle: source.gitHub != nil ? "github.com" : nil,
                icon: source.gitHub.map { RepositoryRow.Icon.avatar(asksGit ? $0.avatarURL(size: 64) : nil) }
                    ?? .symbol(source.url.hasPrefix("/") || source.url.hasPrefix("file:") ? "folder" : "link"),
                isPrivate: false,
                isInArchipel: inArchipel,
                updatedAt: nil,
                isSelected: isSelected
            )
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, model.gitHubRepositories != nil {
            Text("No repositories match “\(trimmed)”.")
        } else {
            switch model.gitHubAccess {
            case .unknown:
                OrbitIndicator().controlSize(.small)
            case .turnedOff:
                SheetSearchUnavailable(
                    title: String(localized: "GitHub Is Turned Off"), symbol: "folder",
                    message: String(localized: "Enter a repository URL, or turn on pull requests and issues from GitHub to list your repositories here."),
                    action: (String(localized: "Turn On"), {
                        model.settings.showsPullRequests = true
                        listAgain()
                    })
                )
            case .notInstalled:
                SheetSearchUnavailable(
                    title: String(localized: "Command Line Tool Missing"), symbol: "terminal",
                    message: String(localized: "Enter a repository URL, or install the GitHub CLI (gh) to list your GitHub repositories here."),
                    action: tryAgain
                )
            case .signedOut:
                SheetSearchUnavailable(
                    title: String(localized: "Not Signed In to GitHub"), symbol: "person.crop.circle.badge.questionmark",
                    message: String(localized: "Enter a repository URL, or run “gh auth login” in Terminal to list your GitHub repositories here."),
                    action: tryAgain
                )
            case .failed(let message):
                SheetSearchUnavailable(
                    title: String(localized: "Repositories Couldn't Be Listed"), symbol: "exclamationmark.triangle",
                    message: message, action: tryAgain
                )
            case .signedIn:
                Text("Enter a repository URL. Your GitHub account has no repositories yet.")
            }
        }
    }

    private var tryAgain: (title: String, perform: () -> Void) { (String(localized: "Try Again"), listAgain) }

    private func listAgain() {
        model.gitHubAccess = .unknown
        model.refreshGitHubRepositories()
        queryFocused = true
    }

    // MARK: Location

    private enum LocationChoice: Hashable {
        case folder(URL)
        case other
    }

    /// A folder pop-up like the worktrees location in Settings: the current folder, the suggestion,
    /// the island's last choice, and Other… to pick any.
    private var locationPicker: some View {
        // Standardized like the options, or the tag would not match and the pop-up would show blank.
        let current = (parent ?? Self.fallbackParent).standardizedFileURL
        return Picker(selection: Binding<LocationChoice>(
            get: { .folder(current) },
            set: { choice in
                switch choice {
                case .folder(let url): parent = url
                case .other: chooseFolder()
                }
            }
        )) {
            ForEach(locationOptions(current: current), id: \.self) { url in
                Label {
                    Text(url.lastPathComponent)
                } icon: {
                    Image(nsImage: .menuIcon(forFolder: url))
                }
                .tag(LocationChoice.folder(url))
            }
            Divider()
            Text("Other…").tag(LocationChoice.other)
        } label: {
            Text("Where")
        }
        // A save panel's Where pop-up is plain; the accent stays with the Clone button.
        .untinted()
        .disabled(isCloning)
        .accessibilityIdentifier("clone.location")
    }

    private func locationOptions(current: URL) -> [URL] {
        let island = islandID.flatMap { model.workspace.island(id: $0) }
        let candidates = [current, island.map(model.suggestedCloneParent(for:)), island?.cloneDirectory].compactMap { $0 }
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder to clone the repository into.")
        panel.directoryURL = parent
        Task {
            // On the sheet's own window, so it slides down from the sheet rather than floating free.
            let response = if let window = NSApp.keyWindow {
                await panel.beginSheetModal(for: window)
            } else {
                panel.runModal()
            }
            if response == .OK, let url = panel.url { parent = url }
        }
    }

    /// A workspace always has a selected island, so this only keeps the type from being optional.
    private static var fallbackParent: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Developer", directoryHint: .isDirectory)
    }

    // MARK: Footer

    @ViewBuilder
    private func footer(source: CloneSource?) -> some View {
        if isCloning, let progress {
            progressView(progress)
        } else if let message = failure ?? (model.isGitAvailable ? nil : AppModel.gitMissingMessage) {
            SheetFailureLabel(message)
                .accessibilityIdentifier("clone.failure")
        } else if let source {
            sourceFooter(source)
        } else {
            Text("Pick a repository or enter its URL.")
        }
    }

    @ViewBuilder
    private func sourceFooter(_ source: CloneSource) -> some View {
        let folder = destinationURL
        switch action(for: source) {
        case .show(let project):
            Text("This repository is already in Archipel as \(project.name).")
        case .addExisting:
            Text("\(folder?.abbreviatedPath ?? name) is already a clone of this repository.")
        case .clone:
            if let problem = nameProblem {
                SheetFailureLabel(problem)
            } else if destination == .occupied, let folder {
                SheetFailureLabel(String(localized: "A folder named \(folder.lastPathComponent) already exists in \(folder.deletingLastPathComponent().abbreviatedPath)."))
            } else {
                Text("Clones into \(folder?.abbreviatedPath ?? "")")
            }
        }
    }

    private func progressView(_ progress: CloneProgress) -> some View {
        // Until data arrives the bar has nothing to measure; an empty determinate bar looks stuck.
        let measured = progress.phase != .connecting && progress.phase != .counting
        return VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: measured ? progress.fraction : Optional<Double>.none)
                .animation(.linear(duration: 0.1), value: progress.fraction)
            HStack {
                Text(Self.label(of: progress.phase))
                Spacer(minLength: 8)
                if measured {
                    Text(progress.fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("clone.progress")
    }

    private static func label(of phase: CloneProgress.Phase) -> String {
        switch phase {
        case .connecting, .counting: String(localized: "Connecting…")
        case .receiving: String(localized: "Receiving objects")
        case .resolving: String(localized: "Resolving deltas")
        case .checkingOut: String(localized: "Checking out files")
        }
    }

    // MARK: Rows

    struct Row: Identifiable {
        enum Kind {
            case repository(GitHubRepository)
            /// What was typed, when it is not one of the listed repositories.
            case typed(CloneSource)
        }

        var kind: Kind
        /// Matched characters of the repository's name, for highlighting.
        var matches: [Int] = []

        var id: String {
            switch kind {
            case .repository(let repository): "repository:\(repository.nameWithOwner.lowercased())"
            case .typed(let source): "typed:\(source.url)"
            }
        }
    }

    private func rows(typed: CloneSource?) -> [Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let repositories = model.gitHubRepositories ?? []
        guard !text.isEmpty else {
            // Archived repositories rarely get cloned; searching still finds them.
            return repositories.filter { !$0.isArchived }.map { Row(kind: .repository($0)) }
        }

        let listed = typed?.gitHub.flatMap { remote in
            repositories.first {
                $0.owner.caseInsensitiveCompare(remote.owner) == .orderedSame && $0.name.caseInsensitiveCompare(remote.repository) == .orderedSame
            }
        }
        let typedRow = listed.map { Row(kind: .repository($0)) } ?? typed.map { Row(kind: .typed($0)) }
        // A URL names one repository and nothing else is worth showing. `owner/name` shorthand
        // reads just like a search, so the matches stay below it.
        if let typedRow, !Self.isShorthand(text) { return [typedRow] }

        let ranked = FuzzyMatcher.rank(repositories, query: text, limit: 100) { $0.nameWithOwner }
        var matches = ranked.map { Row(kind: .repository($0.item), matches: Self.namePositions($0.match.positions, of: $0.item)) }
        let found = Set(ranked.map(\.item.nameWithOwner))
        matches += repositories
            .filter { !found.contains($0.nameWithOwner) && $0.description?.localizedCaseInsensitiveContains(text) == true }
            .map { Row(kind: .repository($0)) }
        guard let typedRow else { return matches }
        return [typedRow] + matches.filter { $0.id != typedRow.id }
    }

    private static func identity(of source: CloneSource) -> String {
        source.gitHub.map { "\($0.owner)/\($0.repository)".lowercased() } ?? source.url
    }

    private static func isShorthand(_ text: String) -> Bool {
        !text.contains("://") && !text.contains("@") && !text.hasPrefix("/") && !text.hasPrefix("~")
            && !text.lowercased().hasPrefix("github.com/")
    }

    /// The match ran over `owner/name`; the row shows the name on its own.
    private static func namePositions(_ positions: [Int], of repository: GitHubRepository) -> [Int] {
        let offset = repository.owner.count + 1
        return positions.filter { $0 >= offset }.map { $0 - offset }
    }

    private func selectedRow(in rows: [Row]) -> Row? {
        if let selectionID, let row = rows.first(where: { $0.id == selectionID }) { return row }
        return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rows.first
    }

    private func moveSelection(_ delta: Int, in rows: [Row]) {
        guard !rows.isEmpty else { return }
        let current = selectedRow(in: rows).flatMap { row in rows.firstIndex { $0.id == row.id } }
        let next = current.map { $0 + delta } ?? (delta > 0 ? 0 : rows.count - 1)
        selectionID = rows[min(max(next, 0), rows.count - 1)].id
    }

    private func source(of row: Row) -> CloneSource {
        switch row.kind {
        case .repository(let repository): CloneSource(repository: repository, gitHubProtocol: model.gitHubCloneProtocol)
        case .typed(let source): source
        }
    }

    // MARK: Destination

    private enum Destination: Equatable {
        case free
        /// Something is there, and it is still being looked at.
        case checking
        /// A clone of the same repository, which can be added as it is.
        case existingClone
        case occupied
    }

    private struct DestinationCheck: Hashable {
        var folder: URL?
        var source: String?
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var nameProblem: String? {
        if trimmedName.isEmpty { return String(localized: "Enter a name for the folder.") }
        if trimmedName.contains("/") { return String(localized: "A folder name can’t contain “/”.") }
        if trimmedName.hasPrefix(".") { return String(localized: "A folder name can’t start with a period.") }
        return nil
    }

    private var destinationURL: URL? {
        guard nameProblem == nil, let parent else { return nil }
        return parent.appending(path: trimmedName, directoryHint: .isDirectory)
    }

    private static func exists(_ url: URL) -> Bool {
        // attributesOfItem rather than fileExists, which follows a symlink and misses a dangling one.
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private func checkDestination(source: CloneSource?) async {
        guard let folder = destinationURL, Self.exists(folder) else {
            destination = .free
            return
        }
        // Only the root of a checkout: git asked in a plain folder inside some other repository
        // would answer with that repository's origin.
        guard asksGit, model.isGitAvailable, let source, Self.exists(folder.appending(path: ".git")) else {
            destination = .occupied
            return
        }
        destination = .checking
        let origin = await model.git.originURL(in: folder)
        guard !Task.isCancelled else { return }
        destination = origin.map { Self.isSameRemote($0, source.url) } == true ? .existingClone : .occupied
    }

    /// The same repository however it is spelled: https or ssh on GitHub, a trailing `.git` or slash elsewhere.
    private static func isSameRemote(_ lhs: String, _ rhs: String) -> Bool {
        if let left = GitHubRemote(remoteURL: lhs), let right = GitHubRemote(remoteURL: rhs) {
            return AppModel.isSameRepository(left, right)
        }
        func normalized(_ url: String) -> String {
            var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
            while text.hasSuffix("/") { text.removeLast() }
            if text.hasSuffix(".git") { text.removeLast(4) }
            return text
        }
        return normalized(lhs) == normalized(rhs)
    }

    // MARK: Confirming

    private enum Action {
        case clone
        /// Already a project here; the sheet only goes there.
        case show(Project)
        case addExisting

        var title: String {
            switch self {
            case .clone: String(localized: "Clone")
            case .show: String(localized: "Show")
            case .addExisting: String(localized: "Add Existing")
            }
        }
    }

    private func action(for source: CloneSource?) -> Action {
        if let remote = source?.gitHub, let project = model.project(cloneOf: remote) { return .show(project) }
        return destination == .existingClone ? .addExisting : .clone
    }

    private func canConfirm(_ source: CloneSource?) -> Bool {
        guard !isCloning, source != nil else { return false }
        switch action(for: source) {
        case .show: return true
        case .addExisting: return islandID != nil
        case .clone: return model.isGitAvailable && islandID != nil && destinationURL != nil && destination == .free
        }
    }

    /// The name and the destination check follow the selection a moment later, so a double click
    /// on a row that was not selected first takes that row's name and looks at the disk itself.
    private func cloneOnDoubleClick(_ row: Row, selected: Row?) {
        if row.id != selected?.id {
            selectionID = row.id
            name = source(of: row).folderName
        }
        confirm(row)
    }

    private func confirm(_ row: Row?) {
        guard let row, !isCloning else { return }
        let source = source(of: row)
        switch action(for: source) {
        case .show(let project):
            if let main = project.worktrees.first(where: \.isMain) ?? project.worktrees.first {
                window.select(worktree: main.id)
            }
            dismiss()
        case .addExisting:
            guard let folder = destinationURL, let islandID else { return }
            model.finishClone(at: folder, island: islandID, in: window.id)
            dismiss()
        case .clone:
            guard model.isGitAvailable, let folder = destinationURL, let islandID else { return }
            // The check may not have caught up with a row that was just picked.
            if Self.exists(folder) {
                if destination == .free { destination = .occupied }
                return
            }
            isCloning = true
            failure = nil
            progress = CloneProgress(phase: .connecting, fraction: 0)
            cloneTask = Task { await clone(source, into: folder, island: islandID) }
        }
    }

    private func clone(_ source: CloneSource, into folder: URL, island: Island.ID) async {
        // git reports every percent and object count from a background thread. Keeping only the
        // newest update and drawing at most ten a second keeps the sheet from redrawing per line.
        let (updates, continuation) = AsyncStream.makeStream(of: CloneProgress.self, bufferingPolicy: .bufferingNewest(1))
        let drawing = Task {
            for await update in updates {
                progress = update
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer {
            continuation.finish()
            drawing.cancel()
            isCloning = false
            progress = nil
        }
        do {
            try model.requireGit()
            try await model.git.clone(source.url, to: folder) { continuation.yield($0) }
            // Cancel came too late to stop git. The folder is the one git just made, so removing it
            // ends up where an earlier cancel would have.
            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            model.finishClone(at: folder, island: island, in: window.id)
            dismiss()
        } catch is CancellationError {
            // Cancel was pressed; git is stopped and its folder removed.
        } catch {
            failure = error.localizedDescription
        }
    }
}

// MARK: - Row

private struct RepositoryRow: View {
    enum Icon {
        /// Nil draws the placeholder, for a repository off GitHub or a preview.
        case avatar(URL?)
        case symbol(String)
    }

    let title: Text
    let subtitle: String?
    let icon: Icon
    let isPrivate: Bool
    let isInArchipel: Bool
    let updatedAt: Date?
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            iconView
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                title
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if isPrivate {
                    Image(systemName: "lock.fill")
                        .imageScale(.small)
                        .accessibilityLabel("Private")
                }
                if let updatedAt {
                    Text("Updated \(updatedAt, format: .relative(presentation: .named))")
                }
                if isInArchipel {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Already in Archipel")
                        .help("Already in Archipel")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize()
        }
        .searchRowSelection(isSelected)
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .avatar(let url):
            AsyncImage(url: url) { image in
                image.resizable().interpolation(.high)
            } placeholder: {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .foregroundStyle(.tertiary)
            }
            .clipShape(.circle)
        case .symbol(let name):
            Image(systemName: name)
                .font(.title3)
                .foregroundStyle(.secondary)
        }
    }
}

#if DEBUG
extension CloneRepositorySheet {
    fileprivate init(previewing query: String, cloning progress: CloneProgress? = nil, failure: String? = nil) {
        self.init(prefill: query)
        asksGit = false
        _isCloning = State(initialValue: progress != nil)
        _progress = State(initialValue: progress)
        _failure = State(initialValue: failure)
    }
}

private func previewRepository(_ owner: String, _ name: String, _ description: String?, daysAgo: Double, isPrivate: Bool = false, isArchived: Bool = false) -> GitHubRepository {
    GitHubRepository(
        owner: owner, name: name, nameWithOwner: "\(owner)/\(name)", description: description, isPrivate: isPrivate,
        isArchived: isArchived, updatedAt: .now.addingTimeInterval(-daysAgo * 86_400),
        url: URL(string: "https://github.com/\(owner)/\(name)")!, sshURL: "git@github.com:\(owner)/\(name).git"
    )
}

private let previewRepositories = [
    previewRepository("example", "orbit", "Offline-first sync for the Orbit apps", daysAgo: 0.1),
    previewRepository("example", "atlas", "Map tiles and the renderer that draws them", daysAgo: 2, isPrivate: true),
    previewRepository("alex", "dotfiles", nil, daysAgo: 9),
    previewRepository("example", "design-tokens", "Colors, type and spacing shared by every app", daysAgo: 30),
    previewRepository("alex", "advent-of-code", "Puzzles, mostly unfinished", daysAgo: 120),
    previewRepository("example", "legacy-api", "The old REST API", daysAgo: 800, isArchived: true),
]

@MainActor
private func previewModel(access: GitHubAccess = .signedIn, repositories: [GitHubRepository]? = previewRepositories) -> AppModel {
    let model = AppModel.preview()
    model.gitHubAccess = access
    model.gitHubRepositories = repositories
    model.projectRemotes = [PreviewFixtures.appProjectID: GitRemote(remoteURL: "https://github.com/example/orbit.git")!]
    return model
}

#Preview("List loaded") {
    CloneRepositorySheet(previewing: "")
        .previewEnvironment(previewModel())
}

#Preview("Searching") {
    CloneRepositorySheet(previewing: "atl")
        .previewEnvironment(previewModel())
}

#Preview("URL typed") {
    CloneRepositorySheet(previewing: "https://gitlab.com/acme/tools.git")
        .previewEnvironment(previewModel())
}

#Preview("Already in Archipel") {
    CloneRepositorySheet(previewing: "example/orbit")
        .previewEnvironment(previewModel())
}

#Preview("No gh") {
    CloneRepositorySheet(previewing: "")
        .previewEnvironment(previewModel(access: .notInstalled, repositories: nil))
}

#Preview("Signed out") {
    CloneRepositorySheet(previewing: "")
        .previewEnvironment(previewModel(access: .signedOut, repositories: nil))
}

#Preview("Turned off") {
    CloneRepositorySheet(previewing: "")
        .previewEnvironment(previewModel(access: .turnedOff, repositories: nil))
}

#Preview("Listing failed") {
    CloneRepositorySheet(previewing: "")
        .previewEnvironment(previewModel(access: .failed("Could not resolve host: api.github.com"), repositories: nil))
}

#Preview("Loading") {
    CloneRepositorySheet(previewing: "")
        .previewEnvironment(previewModel(access: .unknown, repositories: nil))
}

#Preview("Cloning") {
    CloneRepositorySheet(previewing: "example/atlas", cloning: CloneProgress(phase: .receiving, fraction: 0.42))
        .previewEnvironment(previewModel())
}

#Preview("Failure") {
    CloneRepositorySheet(
        previewing: "https://github.com/example/missing",
        failure: "remote: Repository not found.\nfatal: repository 'https://github.com/example/missing.git/' not found"
    )
    .previewEnvironment(previewModel())
}
#endif
