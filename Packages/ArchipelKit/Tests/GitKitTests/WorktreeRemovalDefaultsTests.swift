import Testing
@testable import GitKit

struct WorktreeRemovalDefaultsTests {
    private func defaults(
        _ pullRequest: GitPullRequest.State?,
        changedFiles: Int? = 0,
        isBusy: Bool = false,
        isPlaceholderBranch: Bool = false
    ) -> WorktreeRemovalDefaults {
        WorktreeRemovalDefaults(pullRequest: pullRequest, changedFiles: changedFiles, isBusy: isBusy, isPlaceholderBranch: isPlaceholderBranch)
    }

    @Test func mergedAndCleanDeletesFolderAndBranch() {
        #expect(defaults(.merged) == WorktreeRemovalDefaults(deleteFolder: true, deleteBranch: true))
    }

    @Test func nothingIsDeletedWhileWorkCouldBeLost() {
        #expect(!defaults(.merged, changedFiles: 3).deleteFolder)
        #expect(!defaults(.merged, changedFiles: nil).deleteFolder)
        #expect(!defaults(.merged, isBusy: true).deleteFolder)
    }

    @Test func unfinishedWorkKeepsEverything() {
        for state in [GitPullRequest.State.open, .closed, nil] {
            #expect(defaults(state) == .keepEverything)
        }
    }

    @Test func placeholderBranchGoesWithTheFolderOnceItIsTicked() {
        #expect(defaults(nil, isPlaceholderBranch: true) == WorktreeRemovalDefaults(deleteFolder: false, deleteBranch: true))
    }
}
