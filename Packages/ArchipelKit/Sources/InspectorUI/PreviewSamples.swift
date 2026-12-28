#if DEBUG
import GitKit
import SwiftUI

/// Sample data for the InspectorUI previews. Every path points into a folder that does not exist, and
/// the models made from it never run git or read the disk.
@MainActor
enum PreviewSamples {
    nonisolated static let root = URL(filePath: "/tmp/archipel-preview/archipel", directoryHint: .isDirectory)

    static let actions = InspectorActions(openFile: { _, _ in }, openDiff: { _, _, _ in }, switchBranch: {})

    // MARK: Status

    static let clean = GitStatus(branch: "main", staged: [], unstaged: [], upstream: "origin/main")

    /// Every kind of row: a partially staged file in both sections, a rename, a deletion, a conflict
    /// and an untracked file.
    static let mixed = GitStatus(
        branch: "feat/inspector-previews",
        staged: [
            GitFileChange(path: "Sources/App/AppModel.swift", kind: .modified),
            GitFileChange(path: "Sources/App/PreviewFixtures.swift", kind: .added),
            GitFileChange(path: "Docs/Guide.md", originalPath: "README-old.md", kind: .renamed),
        ],
        unstaged: [
            GitFileChange(path: "Sources/App/AppModel.swift", kind: .modified),
            GitFileChange(path: "Tests/LegacyTests.swift", kind: .deleted),
            GitFileChange(path: "Package.resolved", kind: .conflicted),
            GitFileChange(path: "notes/todo.md", kind: .untracked),
        ],
        upstream: "origin/feat/inspector-previews",
        ahead: 2,
        behind: 1
    )

    static let stagedOnly = GitStatus(
        branch: "main",
        staged: [GitFileChange(path: "Sources/App/AppModel.swift", kind: .modified)],
        unstaged: [],
        upstream: "origin/main"
    )

    static let unstagedOnly = GitStatus(
        branch: "main",
        staged: [],
        unstaged: [
            GitFileChange(path: "Sources/App/AppModel.swift", kind: .modified),
            GitFileChange(path: "notes/todo.md", kind: .untracked),
        ],
        upstream: "origin/main"
    )

    static func synced(ahead: Int = 0, behind: Int = 0, upstream: String? = "origin/main", branch: String? = "main") -> GitStatus {
        GitStatus(branch: branch, staged: [], unstaged: [], upstream: upstream, ahead: ahead, behind: behind)
    }

    static func pullRequest(
        _ state: GitPullRequest.State, isDraft: Bool = false, checks: [CICheck] = [], mergeability: GitPullRequest.Mergeability = .unknown,
        reviewDecision: GitPullRequest.ReviewDecision? = nil
    ) -> GitPullRequest {
        GitPullRequest(
            number: 42,
            url: URL(string: "https://example.invalid/pull/42")!,
            title: "Add previews to the inspector",
            state: state,
            isDraft: isDraft,
            headBranch: "feat/inspector-previews",
            baseBranch: "main",
            checks: checks,
            mergeability: mergeability,
            reviewDecision: reviewDecision
        )
    }

    static let noPullRequest = PullRequestLookup(branch: "feat/login", pullRequest: nil, checkedAt: .now)
    static let signedOut = PullRequestLookup(branch: "feat/login", pullRequest: nil, checkedAt: .now, failures: 1, problem: .signedOut)

    // MARK: Pull request

    /// `seconds` is how long the check took or has been running, nil if it hasn't started.
    private static func check(
        _ name: String, _ workflow: String?, _ status: CICheck.Status, _ seconds: TimeInterval? = nil, event: String? = nil
    ) -> CICheck {
        let started = seconds.map { Date.now.addingTimeInterval(-$0) }
        return CICheck(
            name: name, workflow: workflow, event: event, status: status, detailsURL: URL(string: "https://example.invalid/checks/\(name)"),
            startedAt: started, completedAt: status == .pending ? nil : started.map { _ in .now }
        )
    }

    static let failingChecks = [
        check("build", "CI", .passed, 194),
        check("unit-tests", "CI", .failed, 134),
        check("lint", "CI", .passed, 21),
        check("ui-tests", "CI", .failed, 742),
        check("docs", "Docs", .skipped),
        check("package", "Release", .pending, 83),
        check("ci/circleci", nil, .passed),
    ]

    static let runningChecks = [
        check("build", "CI", .passed, 194),
        check("unit-tests", "CI", .pending, 83),
        check("ui-tests", "CI", .pending),
    ]

    static let passingChecks = [
        check("build", "CI", .passed, 194),
        check("unit-tests", "CI", .passed, 134),
        check("docs", "Docs", .skipped),
    ]

    static let checksOfTwoEvents = [
        check("build", "CI", .failed, 194, event: "push"),
        check("build", "CI", .pending, 83, event: "pull_request"),
        check("docs", "Docs", .passed, 21),
    ]

    /// One pull request from its conflicts being resolved, through a new run of its checks, to the merge.
    static let liveRun: [GitPullRequest] = {
        let names = ["build", "unit-tests", "ui-tests", "lint"]
        let passed = names.map { check($0, "CI", .passed, 60) }
        return [
            pullRequest(.open, checks: passed, mergeability: .conflicting),
            pullRequest(.open, checks: passed, mergeability: .mergeable),
        ] + (0...names.count).map { done in
            pullRequest(.open, checks: names.enumerated().map { check($1, "CI", $0 < done ? .passed : .pending, 60) })
        } + [pullRequest(.merged, checks: passingChecks)]
    }()

    static let threads = [
        ReviewThread(id: "PRRT_1", path: "Sources/App/AppModel.swift", line: 128, comments: [
            .init(author: "octocat", body: "This runs on every keystroke. Could it be **debounced**, or moved off the main actor?", createdAt: .now.addingTimeInterval(-3_600 * 3)),
            .init(author: "robert", body: "Good point, looking into it."),
            .init(author: "octocat", body: "Thanks!"),
        ]),
        ReviewThread(id: "PRRT_2", path: "Packages/ArchipelKit/Sources/InspectorUI/Inspector/Some/Deeply/Nested/PullRequestTab.swift", line: 42, comments: [
            .init(author: "hubot", body: "Nit: `stateColor` duplicates the sidebar's badge colors.", createdAt: .now.addingTimeInterval(-86_400 * 2)),
            .init(author: "robert", body: "Kept apart on purpose."),
        ]),
        ReviewThread(id: "PRRT_3", path: "README.md", line: nil, comments: [
            .init(author: "octocat", body: "Please mention the new tab here.", createdAt: .now.addingTimeInterval(-600)),
        ]),
    ]

    static let outdatedThreads = threads.prefix(2).map { thread in
        var thread = thread
        thread.isOutdated = true
        return thread
    }

    static func threadSource(_ threads: [ReviewThread]) -> ReviewThreadSource {
        ReviewThreadSource(load: { _ in threads }, resolve: { _, _ in })
    }

    static let failingThreadSource = ReviewThreadSource(
        load: { _ in throw GitError(message: "gh: Could not resolve to a PullRequest with the number of 42.") },
        resolve: { _, _ in }
    )

    static let conflictingFiles = [
        "Sources/App/AppModel.swift",
        "Packages/ArchipelKit/Sources/InspectorUI/Inspector/Some/Deeply/Nested/PullRequestTab.swift",
        "Package.resolved",
    ]

    static func conflictSource(_ files: [String]) -> ConflictSource {
        ConflictSource(load: { _ in files })
    }

    static let failingConflictSource = ConflictSource(
        load: { _ in throw GitError(message: "Couldn't fetch main from origin. Check your network connection.") }
    )

    /// `resolvesConflicts` false leaves the host's Resolve Conflicts feature off.
    static func pullRequestActions(
        targets count: Int, archive: (@MainActor () -> Void)? = nil, remove: (@MainActor () -> Void)? = nil, resolvesConflicts: Bool = true
    ) -> PullRequestActions {
        let targets = [
            PullRequestAgentTarget(id: UUID(), title: "Claude Code", symbolName: "sparkle"),
            PullRequestAgentTarget(id: UUID(), title: "Codex", symbolName: "terminal"),
        ]
        var resolveConflicts: (@MainActor (PullRequestSendTarget) -> Void)?
        if resolvesConflicts { resolveConflicts = { _ in } }
        return PullRequestActions(
            agentTargets: Array(targets.prefix(count)), newSessionTitle: "New Claude Code Session", isSendingFeedback: false,
            send: { _, _, _ in }, openURL: { _ in }, openFileAtLine: { _, _ in }, archive: archive, remove: remove,
            resolveConflicts: resolveConflicts
        )
    }

    // MARK: Files

    private nonisolated static let tree: [String: [(String, Bool)]] = [
        "": [("Docs", true), ("Sources", true), ("Tests", true), (".gitignore", false), ("Package.swift", false), ("README.md", false)],
        "Sources": [("App", true), ("Resources", true)],
        "Sources/App": [("AppModel.swift", false), ("ContentView.swift", false), ("Settings.json", false)],
        "Sources/Resources": [("AppIcon.png", false), ("Localizable.xcstrings", false)],
        "Docs": [("Guide.md", false)],
        "Tests": [("AppModelTests.swift", false)],
    ]

    /// Lists the sample tree instead of the disk.
    static let listDirectory: @Sendable (URL) async throws -> [FileNode] = { directory in
        let relative = directory.path(percentEncoded: false)
            .replacingOccurrences(of: root.path(percentEncoded: false), with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (tree[relative] ?? []).map { name, isDirectory in
            FileNode(url: directory.appending(path: name, directoryHint: isDirectory ? .isDirectory : .notDirectory), name: name, isDirectory: isDirectory)
        }
    }

    static func fileTree(expanding folders: [String] = []) -> FileTreeModel {
        let model = FileTreeModel(root: root, listDirectory: listDirectory)
        for folder in folders {
            model.setExpanded(root.appending(path: folder, directoryHint: .isDirectory), true)
        }
        return model
    }
}

/// A caption above a variant, for previews that stack several states of one component.
struct PreviewVariant<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
            content
        }
    }
}
#endif
