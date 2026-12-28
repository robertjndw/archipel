import Foundation

/// Fits a list of changed files and a `git diff` into a character budget for a prompt.
enum ChangeSummary {
    static let maxListedFiles = 30

    /// The changed files first, since they are the cheapest strong signal, then as much diff as fits.
    /// The result is never longer than `budget`.
    static func text(files: [String], diff: String, budget: Int) -> String {
        guard budget > 0 else { return "" }
        var text = fileList(files, budget: budget)
        let diffHeader = text.isEmpty ? "Diff:\n" : "\n\nDiff:\n"
        let diffBudget = budget - text.count - diffHeader.count
        let trimmedDiff = trimmedDiff(diff, budget: diffBudget)
        if !trimmedDiff.isEmpty {
            text += diffHeader + trimmedDiff
        }
        return text
    }

    static func fileList(_ files: [String], budget: Int) -> String {
        let paths = files.filter { !$0.isEmpty }
        guard !paths.isEmpty else { return "" }
        // The list may take at most half the budget, so a sweeping rename still leaves room for some diff.
        let listBudget = budget / 2
        var text = "Changed files:"
        var listed = 0
        for path in paths.prefix(maxListedFiles) {
            let line = "\n- " + path
            // A path is only listed if the count of the ones left out still fits after it.
            let unlisted = paths.count - listed - 1
            let reserve = unlisted > 0 ? moreLine(unlisted).count : 0
            guard text.count + line.count + reserve <= listBudget else { break }
            text += line
            listed += 1
        }
        guard listed > 0 else { return "" }
        if listed < paths.count {
            text += moreLine(paths.count - listed)
        }
        return text
    }

    private static func moreLine(_ count: Int) -> String {
        "\n- and \(count) more"
    }

    /// A diff cut down to `budget` characters, shared fairly between files: every file gets an equal share,
    /// and what a small file does not use goes to the larger ones. That is round-robin over the files,
    /// computed up front, so one huge file cannot starve the rest. Within its share a file keeps whole
    /// hunks in order and cuts the first hunk that does not fit at a line boundary.
    static func trimmedDiff(_ diff: String, budget: Int) -> String {
        guard budget > 0 else { return "" }
        let files = fileDiffs(diff)
        guard !files.isEmpty else { return "" }
        // Files are joined by one newline each, which the shares have to leave room for.
        let separators = files.count - 1
        let shares = fairShares(sizes: files.map(\.count), budget: max(0, budget - separators))
        let parts = zip(files, shares).map { file, share in prefix(ofLines: file, maxLength: share) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Splits `git diff` output into one chunk per file at its `diff --git` header, without the `index`,
    /// `---` and `+++` lines, which repeat the path or are hashes and cost budget for nothing. Of a
    /// file that likely holds secrets only the header is kept, which names it.
    static func fileDiffs(_ diff: String) -> [String] {
        var files: [[Substring]] = []
        var inHeader = false
        var isSecret = false
        // isNewline rather than "\n": a CRLF line ending is one Character in Swift and never equals "\n".
        for line in diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("diff --git ") {
                files.append([line])
                inHeader = true
                isSecret = false
                continue
            }
            guard !files.isEmpty else { continue }
            if line.hasPrefix("@@") {
                if inHeader, isSecret { files[files.count - 1].append("(contents left out)") }
                inHeader = false
            } else if inHeader, line.hasPrefix("index ") || line.hasPrefix("--- ") || line.hasPrefix("+++ ") {
                // The `diff --git` line has both paths too, but no telling where the first one ends.
                if !line.hasPrefix("index "), LikelySecrets.isSecretFile(headerPath(line)) { isSecret = true }
                continue
            }
            if !inHeader, isSecret { continue }
            files[files.count - 1].append(line)
        }
        return files.map { lines in
            var lines = lines
            while let last = lines.last, last.isEmpty { lines.removeLast() }
            return lines.joined(separator: "\n")
        }
    }

    /// The path of a `---` or `+++` line. git puts one with unusual characters in quotes, and a tab
    /// after one with spaces.
    private static func headerPath(_ line: Substring) -> String {
        line.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: "\"\t"))
    }

    /// Max-min fair division: each size gets `min(size, share)` where `share` is as large as the budget allows.
    static func fairShares(sizes: [Int], budget: Int) -> [Int] {
        var shares = Array(repeating: 0, count: sizes.count)
        var remaining = max(0, budget)
        var open = Array(sizes.indices).sorted { sizes[$0] < sizes[$1] }
        while !open.isEmpty {
            let share = remaining / open.count
            let index = open[0]
            if sizes[index] <= share {
                shares[index] = sizes[index]
                remaining -= sizes[index]
                open.removeFirst()
            } else {
                // Every file left is larger than an equal share, so each gets exactly that.
                for index in open { shares[index] = share }
                break
            }
        }
        return shares
    }

    /// The longest run of whole lines from the start of `text` that fits in `maxLength`.
    static func prefix(ofLines text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        guard maxLength > 0 else { return "" }
        let cut = text.prefix(maxLength)
        if let newline = cut.lastIndex(where: \.isNewline) {
            return String(cut[..<newline])
        }
        return ""
    }
}
