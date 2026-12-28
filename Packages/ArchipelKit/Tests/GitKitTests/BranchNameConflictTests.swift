import Testing
@testable import GitKit

struct BranchNameConflictTests {
    private let existing: Set<String> = ["main", "rj/quiet-harbor", "feature"]

    @Test func anExistingNameConflicts() {
        #expect(GitClient.branchNameConflicts("main", with: existing))
        #expect(GitClient.branchNameConflicts("rj/quiet-harbor", with: existing))
    }

    @Test func aNameUnderAnExistingBranchConflicts() {
        // `feature` is a file in refs/heads, so `feature/login` has no folder to go in.
        #expect(GitClient.branchNameConflicts("feature/login", with: existing))
        #expect(GitClient.branchNameConflicts("feature/a/b", with: existing))
    }

    @Test func aNameAboveAnExistingBranchConflicts() {
        // `rj` is a folder in refs/heads, so it cannot also be a branch.
        #expect(GitClient.branchNameConflicts("rj", with: existing))
    }

    @Test func neighboursDoNotConflict() {
        #expect(!GitClient.branchNameConflicts("rj/quiet-harbor-2", with: existing))
        #expect(!GitClient.branchNameConflicts("rj/other", with: existing))
        #expect(!GitClient.branchNameConflicts("features", with: existing))
        #expect(!GitClient.branchNameConflicts("mai", with: existing))
    }

    @Test func numberedNamesStartWithTheBaseAndStopAtAHundred() {
        let names = Array(GitClient.numberedBranchNames("42-fix-login"))
        #expect(names.prefix(3) == ["42-fix-login", "42-fix-login-2", "42-fix-login-3"])
        #expect(names.last == "42-fix-login-100")
        #expect(names.count == 100)
    }

    @Test func theFirstFreeNumberedNameSkipsConflicts() {
        let taken: Set<String> = ["42-fix-login", "42-fix-login-2/old"]
        let free = GitClient.numberedBranchNames("42-fix-login").first { !GitClient.branchNameConflicts($0, with: taken) }
        #expect(free == "42-fix-login-3")
    }

    @Test func aSuggestedNameIsNumberedUntilTheBranchItMakesIsFree() {
        let prefixed = { (typed: String) -> String? in "rj/" + typed }
        #expect(GitClient.freeBranchName("fix-login", existing: ["main", "fix-login"], name: prefixed) == "fix-login")
        #expect(GitClient.freeBranchName("fix-login", existing: ["rj/fix-login", "rj/fix-login-2"], name: prefixed) == "fix-login-3")
        #expect(GitClient.freeBranchName("fix-login", existing: ["rj"], name: prefixed) == nil)
        #expect(GitClient.freeBranchName("fix-login", existing: [], name: { _ in nil }) == nil)
    }
}
