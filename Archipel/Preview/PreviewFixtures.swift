#if DEBUG
import AgentKit
import ArchipelCore
import ChatUI
import Foundation
import GitKit
import SwiftUI

/// Sample data for SwiftUI previews. Paths point nowhere real on purpose, so a preview never reads
/// or writes a repository on the machine it runs on.
enum PreviewFixtures {
    // Fixed ids so previews that need to point at one specific session or worktree can.
    static let claudeSessionID = UUID(uuidString: "00000000-0000-0000-0000-00000000C1A0")!
    static let codexSessionID = UUID(uuidString: "00000000-0000-0000-0000-00000000C0DE")!
    static let shellSessionID = UUID(uuidString: "00000000-0000-0000-0000-00000000005E")!
    static let reviewSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000000AE")!
    static let idleSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000001D1")!

    static let mainWorktreeID = UUID(uuidString: "00000000-0000-0000-0000-0000000A0001")!
    static let featureWorktreeID = UUID(uuidString: "00000000-0000-0000-0000-0000000A0002")!
    static let fixWorktreeID = UUID(uuidString: "00000000-0000-0000-0000-0000000A0003")!
    static let blogWorktreeID = UUID(uuidString: "00000000-0000-0000-0000-0000000A0004")!

    static let appProjectID = UUID(uuidString: "00000000-0000-0000-0000-0000000B0001")!
    static let blogProjectID = UUID(uuidString: "00000000-0000-0000-0000-0000000B0002")!
    static let workIslandID = UUID(uuidString: "00000000-0000-0000-0000-0000000D0001")!
    static let personalIslandID = UUID(uuidString: "00000000-0000-0000-0000-0000000D0002")!

    static let root = URL(fileURLWithPath: "/tmp/archipel-preview", isDirectory: true)

    static let mainWorktree = Worktree(
        id: mainWorktreeID,
        path: root.appending(path: "orbit", directoryHint: .isDirectory),
        branch: "main",
        isMain: true,
        sessions: [
            Session(id: claudeSessionID, title: "Claude Code", agentTitle: "Refactor sync engine", agent: .claude),
            Session(id: shellSessionID, title: "Shell", agent: .shell),
        ]
    )

    static let featureWorktree = Worktree(
        id: featureWorktreeID,
        path: root.appending(path: "orbit-worktrees/feat-offline-mode", directoryHint: .isDirectory),
        branch: "feat/offline-mode",
        sessions: [
            Session(id: codexSessionID, title: "Codex", agentTitle: "Cache API responses", agent: .codex),
            Session(id: reviewSessionID, title: "Review", hasCustomTitle: true, agent: .claude),
        ]
    )

    static let fixWorktree = Worktree(
        id: fixWorktreeID,
        path: root.appending(path: "orbit-worktrees/fix-login-crash", directoryHint: .isDirectory),
        branch: "fix/login-crash-on-cold-start-when-keychain-is-locked",
        sessions: [Session(id: idleSessionID, title: "Claude Code", agent: .claude)]
    )

    static let blogWorktree = Worktree(
        id: blogWorktreeID,
        path: root.appending(path: "blog", directoryHint: .isDirectory),
        branch: "main",
        isMain: true
    )

    static let appProject = Project(
        id: appProjectID,
        name: "Orbit",
        folderURL: mainWorktree.path,
        worktrees: [mainWorktree, featureWorktree, fixWorktree],
        scripts: ProjectScripts(setup: "npm install", run: "npm run dev"),
        icon: .symbol("globe.europe.africa.fill")
    )

    static let blogProject = Project(
        id: blogProjectID,
        name: "Blog",
        folderURL: blogWorktree.path,
        worktrees: [blogWorktree],
        tint: .orange
    )

    static let workIsland = Island(id: workIslandID, name: "Work", symbol: "briefcase.fill", tint: .blue, projects: [appProject])
    static let personalIsland = Island(id: personalIslandID, name: "Personal", symbol: "person.crop.circle", tint: .green, projects: [blogProject])

    /// Two islands, the first with a three-worktree project and the main worktree selected.
    static let workspace = Workspace(
        islands: [workIsland, personalIsland],
        selectedIslandID: workIslandID,
        selectedWorktreeIDByIsland: [workIslandID: mainWorktreeID, personalIslandID: blogWorktreeID]
    )

    /// The Work island with Orbit at full access and Blog kept to its worktrees. Orbit's Review
    /// session was started by a bounded session, so it is bounded on its own.
    static let boundaryWorkspace: Workspace = {
        var blog = blogProject
        blog.boundary = .worktreeOnly
        var work = workIsland
        work.projects.append(blog)
        var workspace = Workspace(
            islands: [work, Island(id: personalIslandID, name: "Personal", symbol: "person.crop.circle", tint: .green)],
            selectedIslandID: workIslandID,
            selectedWorktreeIDByIsland: [workIslandID: featureWorktreeID]
        )
        workspace.updateSession(id: reviewSessionID) { $0.boundary = .worktreeOnly }
        return workspace
    }()

    /// What a fresh install shows: one island, no projects.
    static let emptyWorkspace = Workspace()

    /// One session in every interesting state.
    static let activities: [Session.ID: SessionActivity] = [
        claudeSessionID: SessionActivity(status: .working, lastMessage: "Running the test suite"),
        codexSessionID: SessionActivity(status: .needsAttention(.permission), unread: true, lastMessage: "Allow `rm -rf build`?"),
        reviewSessionID: SessionActivity(status: .finished, unread: true, lastMessage: "Left 4 comments on SyncEngine.swift", completedTurn: true),
        shellSessionID: SessionActivity(status: .exited(code: 1)),
        idleSessionID: SessionActivity(status: .notStarted),
    ]

    static let gitSummaries: [Worktree.ID: GitSummary] = [
        mainWorktreeID: GitSummary(branch: "main", upstream: "origin/main", ahead: 0, behind: 2, changedFiles: 0),
        featureWorktreeID: GitSummary(
            branch: "feat/offline-mode", upstream: "origin/feat/offline-mode", ahead: 3, behind: 0, changedFiles: 7,
            diffStat: GitDiffStat(insertions: 214, deletions: 38)
        ),
        fixWorktreeID: GitSummary(branch: "fix/login-crash-on-cold-start-when-keychain-is-locked", upstream: nil, ahead: 1, behind: 0, changedFiles: 1),
    ]

    static let pullRequests: [Worktree.ID: PullRequestLookup] = [
        featureWorktreeID: PullRequestLookup(
            branch: "feat/offline-mode",
            pullRequest: GitPullRequest(
                number: 128, url: URL(string: "https://github.com/example/orbit/pull/128")!,
                title: "Offline mode", state: .open, isDraft: false,
                checks: [CICheck(name: "build", status: .failed), CICheck(name: "test", status: .passed)]
            ),
            checkedAt: .now
        ),
        fixWorktreeID: PullRequestLookup(
            branch: "fix/login-crash-on-cold-start-when-keychain-is-locked",
            pullRequest: GitPullRequest(
                number: 131, url: URL(string: "https://github.com/example/orbit/pull/131")!,
                title: "Fix login crash", state: .open, isDraft: true,
                checks: [CICheck(name: "build", status: .pending), CICheck(name: "test", status: .passed)]
            ),
            checkedAt: .now
        ),
    ]

    static let usage: [UsageProvider: ProviderUsage] = [
        ClaudeAdapter.usageProvider: ProviderUsage(
            provider: ClaudeAdapter.usageProvider,
            windows: [
                UsageWindow(usedPercent: 42, windowMinutes: 300, resetsAt: .now.addingTimeInterval(2 * 3600)),
                UsageWindow(usedPercent: 87, windowMinutes: 7 * 24 * 60, resetsAt: .now.addingTimeInterval(3 * 86400)),
            ],
            updatedAt: .now
        ),
        CodexAdapter.usageProvider: ProviderUsage(
            provider: CodexAdapter.usageProvider,
            windows: [UsageWindow(usedPercent: 12, windowMinutes: 300, resetsAt: .now.addingTimeInterval(4 * 3600))],
            updatedAt: .now
        ),
    ]

    static let sessionContexts: [Session.ID: SessionContext] = [
        claudeSessionID: SessionContext(
            usedTokens: 122_000, windowSize: 200_000, usedPercent: 61,
            transcriptPath: nil, model: "Opus 4.5"
        ),
        reviewSessionID: SessionContext(
            usedTokens: 168_000, windowSize: 200_000, usedPercent: 84,
            transcriptPath: nil, model: "Sonnet 4.5"
        ),
        idleSessionID: SessionContext(
            usedTokens: 41_000, windowSize: 1_000_000, usedPercent: 4.1,
            transcriptPath: nil, model: "Sonnet 4.5"
        ),
    ]

    static let promptCaches: [Session.ID: PromptCacheState] = [
        claudeSessionID: PromptCacheState(lastRequestAt: .now.addingTimeInterval(-20), ttl: 3600),
        reviewSessionID: PromptCacheState(lastRequestAt: .now.addingTimeInterval(-12 * 60), ttl: 3600),
        idleSessionID: PromptCacheState(lastRequestAt: .now.addingTimeInterval(-3 * 3600), ttl: 300),
    ]
}

extension AppModel {
    /// The fully populated sample: two islands, sessions in every state, git status, a PR and usage.
    static func preview() -> AppModel {
        let model = AppModel(preview: PreviewFixtures.workspace, activities: PreviewFixtures.activities)
        model.showGitForPreview(PreviewFixtures.gitSummaries, pullRequests: PreviewFixtures.pullRequests)
        model.usage = PreviewFixtures.usage
        for (id, context) in PreviewFixtures.sessionContexts { model.ensureLive(id).context = context }
        for (id, cache) in PreviewFixtures.promptCaches { model.ensureLive(id).promptCache = cache }
        return model
    }

    /// Like `preview()`, but the main worktree's Claude session failed to start.
    static func launchFailurePreview() -> AppModel {
        let model = AppModel(
            preview: PreviewFixtures.workspace,
            activities: PreviewFixtures.activities,
            launchFailures: [PreviewFixtures.claudeSessionID: "Could not find `claude` on your PATH."]
        )
        model.showGitForPreview(PreviewFixtures.gitSummaries)
        return model
    }

    // Xcode builds packages for release in every configuration but Debug, so the build that ArchipelTests
    // and the UI tests use has no sample chats although it has DEBUG itself.
    #if !UITESTS
    /// Like `preview()`, but the main worktree's Claude session is a chat showing `state`.
    static func chatPreview(_ state: ChatSession.PreviewState = .finished) -> AppModel {
        var workspace = PreviewFixtures.workspace
        workspace.updateSession(id: PreviewFixtures.claudeSessionID) { $0.interface = .acp }
        let model = AppModel(preview: workspace, activities: PreviewFixtures.activities)
        model.ensureLive(PreviewFixtures.claudeSessionID).process.chat = .preview(state)
        model.showGitForPreview(PreviewFixtures.gitSummaries, pullRequests: PreviewFixtures.pullRequests)
        return model
    }
    #endif

    /// Like `preview()`, over `PreviewFixtures.boundaryWorkspace`, with Worktree Boundaries on.
    static func boundaryPreview() -> AppModel {
        let model = AppModel(preview: PreviewFixtures.boundaryWorkspace, activities: PreviewFixtures.activities)
        model.settings.worktreeBoundariesEnabled = true
        model.showGitForPreview(PreviewFixtures.gitSummaries, pullRequests: PreviewFixtures.pullRequests)
        for (id, context) in PreviewFixtures.sessionContexts { model.ensureLive(id).context = context }
        return model
    }

    /// A fresh install: one empty island and nothing running.
    static func emptyPreview() -> AppModel {
        let model = AppModel(preview: PreviewFixtures.emptyWorkspace)
        // Otherwise the stored default would show this Mac's real usage.
        model.usage = [:]
        return model
    }
}
extension View {
    /// The model and its active window, as a view inside a window finds them. The environment is
    /// what keeps the model alive, since the window only refers to it.
    func previewEnvironment(_ model: AppModel) -> some View {
        environment(model).environment(model.activeWindow)
    }
}
#endif
