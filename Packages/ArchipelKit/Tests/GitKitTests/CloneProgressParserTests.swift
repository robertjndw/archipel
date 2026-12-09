import Foundation
import Testing
@testable import GitKit

struct CloneProgressParserTests {
    /// Abridged from `git clone --progress` of a GitHub repository, padding included.
    static let captured = "Cloning into 'archipel'...\n"
        + "remote: Enumerating objects: 5342, done.        \n"
        + "remote: Counting objects:   0% (1/5342)        \rremote: Counting objects:  50% (2671/5342)        \r"
        + "remote: Counting objects: 100% (5342/5342), done.        \n"
        + "remote: Compressing objects:  50% (787/1573)        \rremote: Compressing objects: 100% (1573/1573), done.        \n"
        + "remote: Total 5342 (delta 3773), reused 5100 (delta 3600), pack-reused 0 (from 0)        \n"
        + "Receiving objects:   0% (1/5342)\rReceiving objects:  25% (1336/5342), 2.10 MiB | 4.00 MiB/s\r"
        + "Receiving objects:  50% (2671/5342), 5.03 MiB | 4.80 MiB/s\r"
        + "Receiving objects: 100% (5342/5342), 10.19 MiB | 5.10 MiB/s, done.\n"
        + "Resolving deltas:   0% (0/3773)\rResolving deltas:  50% (1887/3773)\rResolving deltas: 100% (3773/3773), done.\n"
        + "Updating files:  40% (200/500)\rUpdating files: 100% (500/500), done.\n"

    @Test func weightsPhasesIntoOneBar() {
        var parser = CloneProgressParser()
        let updates = Self.captured.utf8.compactMap { parser.feed(Data([$0])) }
        #expect(updates.first == CloneProgress(phase: .counting, fraction: 0))
        #expect(updates.contains { $0.phase == .receiving && abs($0.fraction - 0.4) < 1e-9 })
        #expect(updates.contains { $0.phase == .resolving && abs($0.fraction - 0.875) < 1e-9 })
        #expect(updates.last == CloneProgress(phase: .checkingOut, fraction: 1))
        #expect(zip(updates, updates.dropFirst()).allSatisfy { $0.fraction <= $1.fraction })
    }

    @Test func survivesChunksCutAnywhere() {
        let bytes = Array(Self.captured.utf8)
        var whole = CloneProgressParser()
        let expected = [whole.feed(Data(bytes))].compactMap { $0 }

        for size in [1, 2, 3, 7, 13, 64] {
            var parser = CloneProgressParser()
            var updates: [CloneProgress] = []
            for start in stride(from: 0, to: bytes.count, by: size) {
                if let update = parser.feed(Data(bytes[start..<min(start + size, bytes.count)])) { updates.append(update) }
            }
            #expect(updates.last == expected.last, "chunk size \(size)")
            #expect(zip(updates, updates.dropFirst()).allSatisfy { $0.fraction <= $1.fraction }, "chunk size \(size)")
            #expect(updates.contains { $0.phase == .resolving }, "chunk size \(size)")
        }
    }

    @Test func waitsForTheEndOfAnUpdate() {
        var parser = CloneProgressParser()
        #expect(parser.feed(Data("Receiving objects:  5".utf8)) == nil)
        let update = parser.feed(Data("0% (1/2)\r".utf8))
        #expect(update?.phase == .receiving)
        #expect(abs((update?.fraction ?? 0) - 0.4) < 1e-9)
        #expect(parser.feed(Data("Receiving objects:  50% (1/2)\r".utf8)) == nil)
    }

    @Test func neverMovesBack() {
        var parser = CloneProgressParser()
        _ = parser.feed(Data("Receiving objects:  50% (1/2)\r".utf8))
        #expect(parser.feed(Data("remote: Counting objects: 100% (2/2), done.\n".utf8)) == nil)
        #expect(parser.feed(Data("Receiving objects:  10% (1/2)\r".utf8)) == nil)
    }

    @Test func ignoresTextThatIsNotProgress() {
        for line in [
            "Cloning into 'x'...", "remote: Repository not found.", "fatal: repository 'x' not found",
            "remote: Receiving objects:  50% (1/2)", "Receiving objects: lots", "Receiving objects: 150% (3/2)",
            "warning: You appear to have cloned an empty repository.",
        ] {
            #expect(CloneProgressParser.progress(in: line) == nil, "\(line)")
        }
    }

    @Test func errorKeepsOnlyWhatWentWrong() {
        let stderr = "Cloning into 'y'...\nremote: Enumerating objects: 3, done.\nremote: Total 3 (delta 0)\n"
            + "Receiving objects:  33% (1/3)\rremote: Repository not found.\nfatal: repository 'https://github.com/o/y.git/' not found\n"
        let error = GitError(cloneFailure: GitProcess.Output(status: 128, stdout: "", stderr: stderr))
        #expect(error.message == "remote: Repository not found.\nfatal: repository 'https://github.com/o/y.git/' not found")

        let silent = GitError(cloneFailure: GitProcess.Output(status: 128, stdout: "", stderr: "Cloning into 'y'...\n"))
        #expect(silent.message == "git clone failed with exit code 128")
    }
}
