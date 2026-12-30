import Foundation

/// Something an agent left running when its turn ended, other than a subagent: those report
/// themselves and are in `SubagentRoster`.
public struct BackgroundTask: Equatable, Sendable, Identifiable, Codable {
    public enum Kind: String, Equatable, Sendable, Codable {
        /// A shell or a monitor. May never end, so it only holds back its own session's result, not
        /// another tab's, and doesn't keep the Mac awake.
        case command
        /// Ends on its own, like a workflow. Counts as working, the same as a subagent.
        case job
        /// Listed for the whole session, so it can't hold anything back.
        case standing
    }

    public var id: String
    public var kind: Kind
    /// The command line, used to find its processes.
    public var command: String?

    public init(id: String, kind: Kind = .command, command: String? = nil) {
        self.id = id
        self.kind = kind
        self.command = command
    }
}

/// A background task or subagent that ended, as recorded in the transcript.
public struct TaskEnd: Hashable, Sendable {
    public var id: String
    public var date: Date
    /// Stopped by the user or the agent rather than ending on its own.
    public var wasStopped: Bool

    public init(id: String, date: Date, wasStopped: Bool) {
        self.id = id
        self.date = date
        self.wasStopped = wasStopped
    }

    /// How long the agent may take to start its next turn after a task ended.
    public static let pickupTime: TimeInterval = 10

    /// Whether no turn is expected for this any more.
    public func isOver(at now: Date) -> Bool {
        wasStopped || now.timeIntervalSince(date) >= Self.pickupTime
    }
}

/// Tells servers from other background commands. Claude lists both the same way, but a server never
/// ends and must not hold a result back.
public enum BackgroundServer {
    /// Whether a command with an open port looks like a server. The port alone isn't enough: test
    /// runs, training jobs and notebooks open ports too. A command that doesn't look like one or the
    /// other is a server once it has kept a port open for a while, as `go run .` does.
    public static func isServer(command: String, openFor duration: TimeInterval = 0) -> Bool {
        let words = Set(words(of: command))
        return words.isDisjoint(with: finiteWords) && (!words.isDisjoint(with: servingWords) || duration >= servingTime)
    }

    /// Whether to look at the ports of a command at all.
    public static func canServe(command: String) -> Bool {
        isServer(command: command, openFor: .infinity)
    }

    /// Longer than most builds and scripts use a port for.
    static let servingTime: TimeInterval = 60

    /// The same without knowing of a port, as for a command on another machine. Words that finite
    /// commands use as well, as in `gh run watch` or `deploy.sh dev`, only count after a program that
    /// runs a project's scripts. Reads just the start of a long command, which can come from someone
    /// who means harm.
    static func isServerByName(command: String) -> Bool {
        let words = Set(words(of: String(command.prefix(2000))))
        guard words.isDisjoint(with: finiteWords) else { return false }
        return !words.isDisjoint(with: servingWords.subtracting(commonWords))
            || !words.isDisjoint(with: scriptRunners) && !words.isDisjoint(with: ["dev", "start", "up"])
    }

    private static let commonWords: Set<String> = ["dev", "start", "http", "port", "watch", "listen", "next", "up"]
    private static let scriptRunners: Set<String> = ["npm", "pnpm", "yarn", "bun", "deno", "npx", "next", "make", "just", "rails", "docker", "podman"]

    /// Leaves out folder names, since a project can be called "test-app".
    private static func words(of command: String) -> [String] {
        command.lowercased().split { "&;|\n".contains($0) }
            .map { $0.split(whereSeparator: \.isWhitespace) }
            .filter { $0.first != "cd" }
            .flatMap(withoutRedirections)
            .flatMap { ($0.split(separator: "/").last ?? "").split { !($0.isLetter || $0.isNumber) } }
            .map(String.init)
    }

    /// Leaves out log file names.
    private static func withoutRedirections(_ words: [Substring]) -> [Substring] {
        var isTarget = false
        return words.compactMap { word in
            defer { isTarget = word.hasSuffix(">") }
            guard !isTarget else { return nil }
            return word.prefix { $0 != ">" }
        }
    }

    private static let servingWords: Set<String> = [
        "dev", "serve", "server", "start", "preview", "http", "runserver", "listen", "port", "watch", "storybook",
        "vite", "next", "uvicorn", "gunicorn", "hypercorn", "flask", "puma", "caddy", "nginx", "hugo", "jekyll", "nodemon", "up",
    ]

    private static let finiteWords: Set<String> = [
        "test", "tests", "testing", "e2e", "spec", "specs", "playwright", "cypress", "vitest", "jest", "pytest", "mocha",
        "check", "checks", "verify", "ci", "lint", "bench", "benchmark", "xcodebuild",
        "train", "training", "torchrun", "nbconvert",
    ]

    /// The shell the agent started for `command` and everything below it. Empty when not found.
    ///
    /// Claude wraps the command in a longer script and quotes it, so quotes, backslashes and spaces
    /// are ignored when comparing.
    public static func processes(
        of command: String, under roots: Set<Int32>, in table: [ProcessEntry], arguments: (Int32) -> [String]
    ) -> Set<Int32> {
        let wanted = bare(clipped(command))
        guard !wanted.isEmpty else { return [] }
        let children = Dictionary(grouping: table, by: \.parentPID)
        var found: Set<Int32> = []
        for child in roots.flatMap({ children[$0] ?? [] }) where !roots.contains(child.pid) {
            guard bare(arguments(child.pid).joined()).contains(wanted) else { continue }
            var queue = [child.pid]
            while let pid = queue.popLast() {
                guard found.insert(pid).inserted else { continue }
                queue += (children[pid] ?? []).map(\.pid)
            }
        }
        return found
    }

    /// Claude shortens long commands and adds a marker at the end.
    private static func clipped(_ command: String) -> String {
        command.range(of: "… [+", options: .backwards).map { String(command[..<$0.lowerBound]) } ?? command
    }

    private static func bare(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !dropped.contains($0) }))
    }

    private static let dropped = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\"\\"))
}
