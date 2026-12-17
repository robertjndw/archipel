import Foundation

/// An issue as `gh issue list` and `gh issue view` print it with `--json`.
struct StubIssue: Encodable {
    var number: Int
    var title: String
    var body: String
    var updatedAt = "2026-01-01T00:00:00Z"
    var url: String { "https://github.com/acme/fixture/issues/\(number)" }

    private enum CodingKeys: String, CodingKey { case number, title, body, updatedAt, url }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(number, forKey: .number)
        try container.encode(title, forKey: .title)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(url, forKey: .url)
        // The list leaves bodies out, which is why the app reads an issue again before using it.
        if encoder.userInfo[Self.listKey] as? Bool != true { try container.encode(body, forKey: .body) }
    }

    fileprivate static let listKey = CodingUserInfoKey(rawValue: "list")!
}

/// What the stand-in `gh` wrote down. One line per call, the arguments separated by spaces.
struct GitHubStubRecord {
    fileprivate let calls: URL
    fileprivate let unexpected: URL

    /// Every call the app made, oldest first.
    func recorded() throws -> [String] {
        guard FileManager.default.fileExists(atPath: calls.path) else { return [] }
        return try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// The calls whose arguments start with `prefix`, such as "issue view 7".
    func calls(startingWith prefix: String) throws -> [String] {
        try recorded().filter { $0.hasPrefix(prefix) }
    }

    /// The calls the stub refused. Nothing but issues and a pull request lookup is ever expected.
    func refused() throws -> [String] {
        guard FileManager.default.fileExists(atPath: unexpected.path) else { return [] }
        return try String(contentsOf: unexpected, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}

extension Sandbox {
    /// Puts a `gh` first on the PATH of the app's sessions, so the real one and the network are
    /// never reached. It answers `issue list` with `issues` (without bodies, as gh does) and
    /// `issue view N` with the issue of that number, or gh's "could not resolve" error for any
    /// other. `pr view`, which the sidebar asks about every branch once pull requests are on,
    /// says there is none. Anything else is recorded as refused and fails with status 64, so a
    /// call the stub does not know about shows up in a test instead of being answered.
    ///
    /// `unlisted` are only found by number, as closed issues are.
    ///
    /// With `failure`, `issue list` and `issue view` print its message and exit with its status,
    /// as gh does for a missing sign-in (status 4).
    ///
    /// The answers are files the script prints, not text in the script: an issue body with quotes
    /// and `$(...)` in it would need escaping a shell script gets wrong.
    func installGitHubStub(issues: [StubIssue], unlisted: [StubIssue] = [], failure: (status: Int32, message: String)? = nil) throws -> GitHubStubRecord {
        let folder = root.appending(path: "gh-answers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let listEncoder = JSONEncoder()
        listEncoder.userInfo[StubIssue.listKey] = true
        try listEncoder.encode(issues).write(to: folder.appending(path: "list.json"))
        for issue in issues + unlisted {
            try JSONEncoder().encode(issue).write(to: folder.appending(path: "view-\(issue.number).json"))
        }
        let record = GitHubStubRecord(calls: root.appending(path: "gh-calls.txt"), unexpected: root.appending(path: "gh-refused.txt"))
        let failing = failure.map { failure in
            """
            if [ "$1 $2" = "issue list" ] || [ "$1 $2" = "issue view" ]; then
              echo '\(failure.message)' >&2
              exit \(failure.status)
            fi
            """
        } ?? ""
        let script = """
            #!/bin/sh
            echo "$*" >> '\(record.calls.path)'
            \(failing)
            case "$1 $2" in
              "issue list") exec cat '\(folder.path)/list.json' ;;
              "issue view")
                if [ -f '\(folder.path)'"/view-$3.json" ]; then exec cat '\(folder.path)'"/view-$3.json"; fi
                echo "GraphQL: Could not resolve to an issue or pull request with the number of $3. (repository.issue)" >&2
                exit 1 ;;
              "pr view")
                echo 'no pull requests found for branch' >&2
                exit 1 ;;
            esac
            echo "$*" >> '\(record.unexpected.path)'
            echo "gh stub: unexpected command: $*" >&2
            exit 64

            """
        let executable = bin.appending(path: "gh")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return record
    }
}
