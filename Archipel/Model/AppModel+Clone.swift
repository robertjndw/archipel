import ArchipelCore
import Foundation
import GitKit

/// What the Clone Repository sheet is open with.
struct CloneRequest: Identifiable {
    let id = UUID()
    /// Text to start the search field with, such as a URL dropped on the app.
    var prefill: String?
}

/// Whether the clone sheet can list the user's GitHub repositories, and if not, why.
enum GitHubAccess: Equatable {
    /// Not asked yet.
    case unknown
    /// The setting that lets the app ask gh is off.
    case turnedOff
    case notInstalled
    case signedOut
    case signedIn
    /// gh is signed in but the list could not be read.
    case failed(String)
}

extension WindowModel {
    func cloneRepository(prefill: String? = nil) {
        guard readyForSheet() else { return }
        cloneRequest = CloneRequest(prefill: prefill)
    }
}

extension AppModel {
    /// Lists the user's GitHub repositories again. Whatever was listed before stays on screen
    /// until the new list is in, so a reopened sheet never starts empty.
    func refreshGitHubRepositories() {
        guard gitHubRepositoryRefresh == nil else { return }
        // The same switch that keeps the sidebar from asking gh about pull requests.
        guard settings.showsPullRequests else {
            gitHubAccess = .turnedOff
            gitHubRepositories = nil
            return
        }
        gitHubRepositoryRefresh = Task { [weak self] in
            guard let path = await self?.toolSearchPATH() else { return }
            defer { self?.gitHubRepositoryRefresh = nil }
            guard let gitHub = GitHubClient(searchPATH: path) else {
                self?.gitHubAccess = .notInstalled
                self?.gitHubRepositories = nil
                return
            }
            async let cloneProtocol = gitHub.gitProtocol()
            guard await gitHub.isSignedIn() else {
                self?.gitHubAccess = .signedOut
                self?.gitHubRepositories = nil
                return
            }
            self?.gitHubCloneProtocol = await cloneProtocol
            do {
                let repositories = try await gitHub.repositories()
                self?.gitHubRepositories = repositories
                self?.gitHubAccess = .signedIn
            } catch {
                // A list from earlier is still better than none; say so only when there is nothing.
                if self?.gitHubRepositories == nil { self?.gitHubAccess = .failed(error.localizedDescription) }
            }
        }
    }

    /// The state of gh on this Mac: `.notInstalled`, `.signedOut` or `.signedIn`.
    func gitHubCLIAccess() async -> GitHubAccess {
        guard let gitHub = GitHubClient(searchPATH: await latestLoginPATH()) else { return .notInstalled }
        return await gitHub.isSignedIn() ? .signedIn : .signedOut
    }

    /// Why there are no pull requests to work on, in the words of the place that can change it.
    func gitHubUnavailableReason() async -> String? {
        guard settings.showsPullRequests else { return String(localized: "Pull requests and issues from GitHub are turned off above.") }
        #if DEBUG
        // Previews never ask gh.
        if chatAgents == nil { return nil }
        #endif
        return switch await gitHubCLIAccess() {
        case .notInstalled: String(localized: "Install the GitHub CLI (gh) to see pull requests.")
        case .signedOut: CodeHostProblem.signedOut.localizedDescription
        default: nil
        }
    }

    /// Reads the origin of every project not looked at yet. Once per project: a remote that is
    /// changed later only makes the sheet offer a clone of something already here, and the project
    /// menu link to the old repository until the next launch.
    func refreshProjectRemotes() {
        guard isGitAvailable else { return }
        let projects = workspace.islands.flatMap(\.projects).filter { !checkedProjectRemotes.contains($0.id) }
        guard !projects.isEmpty else { return }
        checkedProjectRemotes.formUnion(projects.map(\.id))
        let git = git
        Task { [weak self] in
            let found = await withTaskGroup(of: (Project.ID, GitRemote?).self) { group in
                for project in projects {
                    group.addTask {
                        let origin = await git.originURL(in: project.folderURL)
                        return (project.id, origin.flatMap(GitRemote.init(remoteURL:)))
                    }
                }
                var remotes: [Project.ID: GitRemote] = [:]
                for await (id, remote) in group {
                    if let remote { remotes[id] = remote }
                }
                return remotes
            }
            guard !found.isEmpty else { return }
            self?.projectRemotes.merge(found) { _, new in new }
        }
    }

    /// The project whose origin is `remote`. GitHub ignores case in owner and repository names.
    func project(cloneOf remote: GitHubRemote) -> Project? {
        let id = projectRemotes.first { GitHubRemote($0.value).map { Self.isSameRepository($0, remote) } ?? false }?.key
        return id.flatMap { workspace.project(id: $0) }
    }

    static func isSameRepository(_ lhs: GitHubRemote, _ rhs: GitHubRemote) -> Bool {
        lhs.owner.caseInsensitiveCompare(rhs.owner) == .orderedSame
            && lhs.repository.caseInsensitiveCompare(rhs.repository) == .orderedSame
    }

    func suggestedCloneParent(for island: Island) -> URL {
        CloneLocation.suggestedParent(for: island, in: workspace, worktreesRoot: settings.worktreesRoot)
    }

    /// Remembers where the clone went for the island's next one, and adds it as a project there,
    /// selected in `window`, the one the clone was started from.
    func finishClone(at folder: URL, island: Island.ID, in window: WindowPlace.ID) {
        mutate { $0.setCloneDirectory(folder.deletingLastPathComponent(), ofIsland: island) }
        addProjects(folders: [folder], to: island, in: window)
    }
}
