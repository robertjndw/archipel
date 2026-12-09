import Testing
@testable import SuggestionKit

/// `git diff` output for one file with `hunks` hunks of `linesPerHunk` added lines each.
func fileDiff(_ path: String, hunks: Int = 1, linesPerHunk: Int = 3, lineLength: Int = 20) -> String {
    var lines = [
        "diff --git a/\(path) b/\(path)",
        "index 1234567..89abcde 100644",
        "--- a/\(path)",
        "+++ b/\(path)",
    ]
    for hunk in 0..<hunks {
        lines.append("@@ -\(hunk * 10 + 1),0 +\(hunk * 10 + 1),\(linesPerHunk) @@")
        for line in 0..<linesPerHunk {
            let text = "\(path) h\(hunk) l\(line) "
            lines.append("+" + text + String(repeating: "x", count: max(0, lineLength - text.count)))
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

struct ChangeSummarySplitTests {
    @Test func aDiffIsSplitPerFileWithoutRedundantHeaderLines() {
        let diff = fileDiff("a.swift") + fileDiff("b.swift")
        let files = ChangeSummary.fileDiffs(diff)
        #expect(files.count == 2)
        #expect(files[0].hasPrefix("diff --git a/a.swift b/a.swift\n@@"))
        #expect(files[1].hasPrefix("diff --git a/b.swift b/b.swift\n@@"))
        for file in files {
            #expect(!file.contains("\nindex "))
            #expect(!file.contains("\n--- a/"))
            #expect(!file.contains("\n+++ b/"))
            #expect(!file.hasSuffix("\n"))
        }
    }

    @Test func removedAndAddedLinesThatLookLikeHeadersAreKept() {
        let diff = """
            diff --git a/a.md b/a.md
            index 1..2 100644
            --- a/a.md
            +++ b/a.md
            @@ -1 +1 @@
            --- old rule
            +++ new rule
            """
        let file = ChangeSummary.fileDiffs(diff)[0]
        #expect(file.hasSuffix("@@ -1 +1 @@\n--- old rule\n+++ new rule"))
    }

    @Test func crlfLinesAreSplit() {
        let diff = "diff --git a/a b/a\r\n@@ -1 +1 @@\r\n+one\r\ndiff --git a/b b/b\r\n@@ -1 +1 @@\r\n+two\r\n"
        #expect(ChangeSummary.fileDiffs(diff) == ["diff --git a/a b/a\n@@ -1 +1 @@\n+one", "diff --git a/b b/b\n@@ -1 +1 @@\n+two"])
    }

    @Test func textBeforeTheFirstHeaderIsIgnored() {
        #expect(ChangeSummary.fileDiffs("warning: something\n" + fileDiff("a")).count == 1)
        #expect(ChangeSummary.fileDiffs("").isEmpty)
        #expect(ChangeSummary.fileDiffs("no diff here").isEmpty)
    }
}

struct ChangeSummaryTrimTests {
    @Test func aDiffThatFitsIsKeptWhole() {
        let diff = fileDiff("a.swift") + fileDiff("b.swift")
        let trimmed = ChangeSummary.trimmedDiff(diff, budget: 10_000)
        #expect(trimmed == ChangeSummary.fileDiffs(diff).joined(separator: "\n"))
    }

    @Test(arguments: [0, 1, 50, 200, 333, 1000, 4000])
    func theBudgetIsNeverExceeded(budget: Int) {
        let diff = fileDiff("big.swift", hunks: 20, linesPerHunk: 30) + fileDiff("small.swift") + fileDiff("mid.swift", hunks: 4)
        let files = ["big.swift", "small.swift", "mid.swift"]
        #expect(ChangeSummary.trimmedDiff(diff, budget: budget).count <= budget)
        #expect(ChangeSummary.text(files: files, diff: diff, budget: budget).count <= budget)
    }

    @Test func oneHugeFileDoesNotStarveTheOthers() {
        let diff = fileDiff("huge.swift", hunks: 50, linesPerHunk: 100) + fileDiff("one.swift") + fileDiff("two.swift")
        let trimmed = ChangeSummary.trimmedDiff(diff, budget: 2000)
        #expect(trimmed.contains("one.swift h0 l2"))
        #expect(trimmed.contains("two.swift h0 l2"))
        #expect(trimmed.contains("huge.swift h0 l0"))
        #expect(!trimmed.contains("huge.swift h1 "))
    }

    @Test func largeFilesShareTheBudgetEvenly() {
        let diff = fileDiff("a", hunks: 10, linesPerHunk: 20) + fileDiff("b", hunks: 10, linesPerHunk: 20)
        let parts = ChangeSummary.trimmedDiff(diff, budget: 1500).components(separatedBy: "\ndiff --git")
        #expect(parts.count == 2)
        // Each file cuts at a line boundary inside an equal share, so the parts differ by less than a line.
        #expect(abs(parts[0].count - parts[1].count) < 40)
    }

    @Test func laterHunksOfASmallFileAreKeptWhileAHugeFileIsCut() {
        let diff = fileDiff("huge", hunks: 30, linesPerHunk: 30) + fileDiff("small", hunks: 3)
        let trimmed = ChangeSummary.trimmedDiff(diff, budget: 1500)
        #expect(trimmed.contains("small h2 l2"))
    }

    @Test func aSingleHugeFileIsCutAtALineBoundary() {
        let diff = fileDiff("only.swift", hunks: 40, linesPerHunk: 40)
        let trimmed = ChangeSummary.trimmedDiff(diff, budget: 500)
        #expect(trimmed.count <= 500)
        #expect(trimmed.hasPrefix("diff --git a/only.swift"))
        let lastLine = trimmed.split(separator: "\n").last.map(String.init) ?? ""
        #expect(lastLine.hasPrefix("+only.swift ") && lastLine.hasSuffix("x"))
    }

    @Test func noDiffGivesOnlyTheFileList() {
        #expect(ChangeSummary.trimmedDiff("", budget: 1000).isEmpty)
        #expect(ChangeSummary.text(files: ["a.swift", "b.swift"], diff: "", budget: 1000) == "Changed files:\n- a.swift\n- b.swift")
        #expect(ChangeSummary.text(files: [], diff: "", budget: 1000).isEmpty)
    }

    @Test func theFileListComesFirstAndIsCapped() {
        let files = (0..<100).map { "Sources/File\($0).swift" }
        let text = ChangeSummary.text(files: files, diff: fileDiff("Sources/File0.swift"), budget: 6000)
        #expect(text.hasPrefix("Changed files:\n- Sources/File0.swift\n"))
        #expect(text.contains("- Sources/File29.swift\n"))
        #expect(!text.contains("- Sources/File30.swift"))
        #expect(text.contains("- and 70 more"))
        #expect(text.contains("\n\nDiff:\ndiff --git a/Sources/File0.swift"))
    }

    @Test func theFileListLeavesRoomForTheDiff() {
        let files = (0..<30).map { "Sources/Some/Deeply/Nested/Folder/File\($0).swift" }
        let diff = fileDiff("Sources/Some/Deeply/Nested/Folder/File0.swift")
        let text = ChangeSummary.text(files: files, diff: diff, budget: 1000)
        #expect(text.count <= 1000)
        #expect(text.contains("Diff:\n"))
        #expect(text.contains("- and "))
    }

    @Test func fairSharesFillSmallFilesFirst() {
        #expect(ChangeSummary.fairShares(sizes: [10, 1000, 1000], budget: 310) == [10, 150, 150])
        #expect(ChangeSummary.fairShares(sizes: [10, 20], budget: 1000) == [10, 20])
        #expect(ChangeSummary.fairShares(sizes: [500, 5], budget: 100) == [95, 5])
        #expect(ChangeSummary.fairShares(sizes: [], budget: 100) == [])
        #expect(ChangeSummary.fairShares(sizes: [10], budget: -5) == [0])
    }

    @Test func prefixKeepsWholeLines() {
        #expect(ChangeSummary.prefix(ofLines: "one\ntwo\nthree", maxLength: 9) == "one\ntwo")
        #expect(ChangeSummary.prefix(ofLines: "one\ntwo", maxLength: 7) == "one\ntwo")
        #expect(ChangeSummary.prefix(ofLines: "onetwothree", maxLength: 5) == "")
    }
}
