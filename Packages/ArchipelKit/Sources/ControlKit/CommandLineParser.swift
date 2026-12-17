import Foundation

/// What the user asked `archipel` to do. A request goes to the app; the rest is answered by the
/// command itself.
public enum CommandInvocation: Equatable, Sendable {
    case request(ControlCommand)
    case help(String)
    case version
    case guide
    case installSkill(agent: SkillAgent?)
}

public struct ParsedCommand: Equatable, Sendable {
    public var invocation: CommandInvocation
    public var json: Bool

    public init(invocation: CommandInvocation, json: Bool) {
        self.invocation = invocation
        self.json = json
    }
}

/// The command line is wrong. `hint` says where to read how it should have been written.
public struct UsageError: Error, Equatable, Sendable {
    public var message: String
    public var hint: String?
    /// Whether `--json` was given, so the error can be printed the way the caller asked for.
    public var json: Bool

    public init(_ message: String, hint: String? = nil, json: Bool = false) {
        self.message = message
        self.hint = hint
        self.json = json
    }
}

public enum PathKind: Sendable {
    case missing
    case file
    case directory
}

/// Everything the parser needs from the outside, so it stays a pure function in tests.
public struct CommandContext: Sendable {
    public var workingDirectory: String
    public var homeDirectory: String
    public var readStandardInput: @Sendable () throws -> String
    public var pathKind: @Sendable (String) -> PathKind

    public init(
        workingDirectory: String,
        homeDirectory: String,
        readStandardInput: @escaping @Sendable () throws -> String,
        pathKind: @escaping @Sendable (String) -> PathKind
    ) {
        self.workingDirectory = workingDirectory
        self.homeDirectory = homeDirectory
        self.readStandardInput = readStandardInput
        self.pathKind = pathKind
    }
}

public enum CommandLineParser {
    public static func parse(_ arguments: [String], context: CommandContext) throws -> ParsedCommand {
        let json = flagsBeforeTerminator(arguments).contains("--json")
        do {
            return try parseChecked(arguments, context: context)
        } catch var error as UsageError {
            error.json = json
            throw error
        }
    }

    // MARK: - Command tree

    private struct Leaf {
        var values: [String] = []
        var bools: [String] = []
        /// Flags whose value may start with a dash, since a prompt can say anything.
        var freeText: Set<String> = []
        var minPositionals = 0
        var maxPositionals = 0
        var missingPositional = ""
    }

    private static let leaves: [String: Leaf] = [
        "status": Leaf(),
        "guide": Leaf(),
        "worktree list": Leaf(values: ["--project"], bools: ["--all"]),
        "worktree create": Leaf(
            values: ["--project", "--agent", "--preset", "--prompt"], bools: ["--existing", "--focus"],
            freeText: ["--prompt"], maxPositionals: 1
        ),
        "worktree remove": Leaf(
            bools: ["--delete-branch", "--force"], minPositionals: 1, maxPositionals: 1,
            missingPositional: "missing the worktree to remove (a path, branch, name or id)"
        ),
        "session list": Leaf(values: ["--worktree"], bools: ["--all"]),
        "session start": Leaf(
            values: ["--worktree", "--agent", "--preset", "--prompt"], bools: ["--focus"], freeText: ["--prompt"]
        ),
        "open": Leaf(
            values: ["--worktree"], bools: ["--focus"], minPositionals: 1, maxPositionals: 1,
            missingPositional: "missing what to open (a file path, optionally with :line:column, or an http(s) address)"
        ),
        "skill install": Leaf(values: ["--agent"]),
    ]

    private static let groups: [String: [String]] = [
        "": ["status", "worktree", "session", "open", "guide", "skill", "help"],
        "worktree": ["list", "create", "remove"],
        "session": ["list", "start"],
        "skill": ["install"],
    ]

    private static let aliases = ["rm": "remove", "ls": "list"]

    private static func parseChecked(_ arguments: [String], context: CommandContext) throws -> ParsedCommand {
        var json = false
        var help = false
        var version = false
        var words: [String] = []
        var index = 0

        walk: while index < arguments.count {
            let token = arguments[index]
            switch token {
            case "--json": json = true
            case "-h", "--help": help = true
            case "--version" where words.isEmpty: version = true
            default:
                if token.hasPrefix("-") { break walk }
                let path = words.joined(separator: " ")
                guard let children = groups[path] else { break walk }
                guard let child = resolve(token, among: children, aliases: path == "worktree" || path == "session") else {
                    throw UsageError(
                        "unknown command '\(token)'" + suggestion(for: token, among: children),
                        hint: helpHint(path)
                    )
                }
                words.append(child)
            }
            index += 1
            if leaves[words.joined(separator: " ")] != nil || words == ["help"] { break }
        }
        let path = words.joined(separator: " ")
        let rest = Array(arguments[index...])

        if version, words.isEmpty, rest.isEmpty { return ParsedCommand(invocation: .version, json: json) }
        if words == ["help"] {
            let topic = rest.filter { $0 != "--json" }.map { aliases[$0] ?? $0 }.joined(separator: " ")
            guard let text = CommandHelp.text(for: topic) else {
                throw UsageError("no help for '\(topic)'", hint: helpHint(""))
            }
            return ParsedCommand(invocation: .help(text), json: json)
        }
        if help { return try helpResult(path: path, rest: rest, json: json) }
        if groups[path] != nil {
            if let first = rest.first, first != "--" {
                throw UsageError(unknownFlagMessage(first, path: path, known: []), hint: helpHint(path))
            }
            throw UsageError(path.isEmpty ? "missing command" : "missing a command after '\(path)'", hint: helpHint(path))
        }
        guard let leaf = leaves[path] else { throw UsageError("unknown command", hint: helpHint("")) }

        let flags = try parseFlags(rest, leaf: leaf, path: path)
        if flags.help { return ParsedCommand(invocation: .help(CommandHelp.text(for: path) ?? ""), json: json || flags.json) }
        let wantsJSON = json || flags.json
        let command = try build(path: path, flags: flags, context: context)
        return ParsedCommand(invocation: command, json: wantsJSON)
    }

    private static func helpResult(path: String, rest: [String], json: Bool) throws -> ParsedCommand {
        guard let text = CommandHelp.text(for: path) else { throw UsageError("no help for '\(path)'", hint: helpHint("")) }
        return ParsedCommand(invocation: .help(text), json: json)
    }

    // MARK: - Flags

    private struct Flags {
        var values: [String: String] = [:]
        var bools: Set<String> = []
        var positionals: [String] = []
        var json = false
        var help = false
    }

    private static func parseFlags(_ tokens: [String], leaf: Leaf, path: String) throws -> Flags {
        var flags = Flags()
        let known = leaf.values + leaf.bools + ["--json", "--help"]
        var index = 0
        var onlyPositionals = false
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if onlyPositionals || token == "-" || !token.hasPrefix("-") {
                flags.positionals.append(token)
                continue
            }
            if token == "--" {
                onlyPositionals = true
                continue
            }
            if token == "-h" || token == "--help" {
                flags.help = true
                continue
            }
            var name = token
            var inline: String?
            if token.hasPrefix("--"), let equals = token.firstIndex(of: "=") {
                name = String(token[..<equals])
                inline = String(token[token.index(after: equals)...])
            }
            if name == "--json" {
                guard inline == nil else { throw UsageError("--json does not take a value", hint: helpHint(path)) }
                flags.json = true
            } else if leaf.bools.contains(name) {
                guard inline == nil else { throw UsageError("\(name) does not take a value", hint: helpHint(path)) }
                guard flags.bools.insert(name).inserted else { throw UsageError("\(name) was given more than once", hint: helpHint(path)) }
            } else if leaf.values.contains(name) {
                guard flags.values[name] == nil else { throw UsageError("\(name) was given more than once", hint: helpHint(path)) }
                if let inline {
                    flags.values[name] = inline
                } else {
                    let next = index < tokens.count ? tokens[index] : nil
                    let usable = next.map { leaf.freeText.contains(name) || !$0.hasPrefix("-") || $0 == "-" } ?? false
                    guard let value = next, usable else { throw UsageError("\(name) needs a value", hint: helpHint(path)) }
                    flags.values[name] = value
                    index += 1
                }
            } else {
                throw UsageError(unknownFlagMessage(name, path: path, known: known), hint: helpHint(path))
            }
        }
        if flags.help { return flags }
        if flags.positionals.count < leaf.minPositionals {
            throw UsageError(leaf.missingPositional, hint: helpHint(path))
        }
        if flags.positionals.count > leaf.maxPositionals {
            let extra = flags.positionals[leaf.maxPositionals]
            throw UsageError("unexpected argument '\(extra)'", hint: helpHint(path))
        }
        return flags
    }

    private static func unknownFlagMessage(_ name: String, path: String, known: [String]) -> String {
        let command = path.isEmpty ? "archipel" : "archipel \(path)"
        return "unknown flag \(name) for '\(command)'" + suggestion(for: name, among: known.filter { $0 != "--json" })
    }

    private static func helpHint(_ path: String) -> String {
        path.isEmpty ? "Run 'archipel --help' for usage." : "Run 'archipel \(path) --help' for usage."
    }

    private static func flagsBeforeTerminator(_ arguments: [String]) -> [String] {
        Array(arguments.prefix { $0 != "--" })
    }

    // MARK: - Building requests

    private static func build(path: String, flags: Flags, context: CommandContext) throws -> CommandInvocation {
        let hint = helpHint(path)
        func value(_ name: String) throws -> String? {
            guard let raw = flags.values[name] else { return nil }
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw UsageError("\(name) cannot be empty", hint: hint)
            }
            return raw
        }
        func selector(_ name: String) throws -> String? {
            try value(name).map { resolveSelector($0, context: context) }
        }
        func launch() throws -> ControlCommand.AgentLaunch {
            ControlCommand.AgentLaunch(agent: try value("--agent"), preset: try value("--preset"), prompt: try prompt(flags, context: context, hint: hint))
        }

        switch path {
        case "status":
            return .request(.status)
        case "guide":
            return .guide
        case "worktree list":
            if flags.bools.contains("--all"), flags.values["--project"] != nil {
                throw UsageError("--project cannot be combined with --all", hint: hint)
            }
            return .request(.listWorktrees(.init(project: try selector("--project"), all: flags.bools.contains("--all"))))
        case "worktree create":
            let branch = flags.positionals.first
            if let branch, branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw UsageError("the branch name cannot be empty", hint: hint)
            }
            if flags.bools.contains("--existing"), branch == nil {
                throw UsageError("--existing needs the name of the branch to check out", hint: hint)
            }
            if flags.values["--agent"] == nil {
                for name in ["--preset", "--prompt"] where flags.values[name] != nil {
                    throw UsageError("\(name) only applies together with --agent", hint: hint)
                }
            }
            let agent: ControlCommand.AgentLaunch? = flags.values["--agent"] == nil ? nil : try launch()
            return .request(.createWorktree(.init(
                project: try selector("--project"), branch: branch, existing: flags.bools.contains("--existing"),
                agent: agent, focus: flags.bools.contains("--focus")
            )))
        case "worktree remove":
            let name = flags.positionals[0]
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw UsageError("the worktree to remove cannot be empty", hint: hint)
            }
            return .request(.removeWorktree(.init(
                worktree: resolveSelector(name, context: context),
                deleteBranch: flags.bools.contains("--delete-branch"), force: flags.bools.contains("--force")
            )))
        case "session list":
            if flags.bools.contains("--all"), flags.values["--worktree"] != nil {
                throw UsageError("--worktree cannot be combined with --all", hint: hint)
            }
            return .request(.listSessions(.init(worktree: try selector("--worktree"), all: flags.bools.contains("--all"))))
        case "session start":
            return .request(.startSession(.init(
                worktree: try selector("--worktree"), agent: try launch(), focus: flags.bools.contains("--focus")
            )))
        case "open":
            let target = try openTarget(flags.positionals[0], context: context)
            return .request(.open(.init(target: target, worktree: try selector("--worktree"), focus: flags.bools.contains("--focus"))))
        case "skill install":
            var agent: SkillAgent?
            if let name = try value("--agent") {
                guard let known = SkillAgent(rawValue: name.lowercased()) else {
                    throw UsageError("unknown agent '\(name)' for skill install (use claude, codex or opencode)", hint: hint)
                }
                agent = known
            }
            return .installSkill(agent: agent)
        default:
            throw UsageError("unknown command", hint: helpHint(""))
        }
    }

    private static func prompt(_ flags: Flags, context: CommandContext, hint: String) throws -> String? {
        guard var text = flags.values["--prompt"] else { return nil }
        if text == "-" {
            do {
                text = try context.readStandardInput()
            } catch let error as UsageError {
                throw error
            } catch {
                throw UsageError("could not read the prompt from standard input", hint: hint)
            }
            while let last = text.last, last.isNewline || last == " " || last == "\t" { text.removeLast() }
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UsageError("--prompt cannot be empty", hint: hint)
        }
        guard !text.utf8.contains(0) else { throw UsageError("--prompt cannot contain NUL bytes", hint: hint) }
        guard text.utf8.count <= ControlProtocol.maxPromptBytes else {
            throw UsageError("--prompt is \(text.utf8.count) bytes, over the limit of \(ControlProtocol.maxPromptBytes)", hint: hint)
        }
        return text
    }

    // MARK: - Paths and selectors

    /// A value written as a path becomes an absolute one, since the app does not share this
    /// process's working directory. Anything else is a name or id, for the app to match. That goes
    /// for a name that is also a folder here: taken as a path, `--worktree docs` would mean the
    /// worktree around that folder and not the one on the branch `docs`.
    static func resolveSelector(_ value: String, context: CommandContext) -> String {
        let isPath = [".", "..", "~"].contains(value) || ["/", "./", "../", "~/"].contains(where: value.hasPrefix)
        return isPath ? absolutePath(value, context: context) : value
    }

    static func absolutePath(_ value: String, context: CommandContext) -> String {
        var path = value
        if path == "~" {
            path = context.homeDirectory
        } else if path.hasPrefix("~/") {
            path = context.homeDirectory + "/" + path.dropFirst(2)
        }
        if !path.hasPrefix("/") { path = context.workingDirectory + "/" + path }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    private static func openTarget(_ raw: String, context: CommandContext) throws -> ControlCommand.Open.Target {
        let lowered = raw.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") { return .web(url: raw) }
        if let scheme = urlScheme(raw) {
            throw UsageError("cannot open '\(raw)': only http and https addresses and files can be opened, not \(scheme)://")
        }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UsageError("the file to open cannot be empty")
        }

        // A file whose name really ends in `:12` wins over the line number reading of it.
        let literal = absolutePath(raw, context: context)
        var path = literal
        var line: Int?
        var column: Int?
        if context.pathKind(literal) == .missing, let split = splitPosition(raw) {
            path = absolutePath(split.path, context: context)
            line = split.line
            column = split.column
            if line == 0 || column == 0 { throw UsageError("line and column numbers start at 1") }
        }
        switch context.pathKind(path) {
        case .file: return .file(path: path, line: line, column: column)
        case .directory: throw UsageError("\(path) is a folder, and only files can be opened")
        case .missing: throw UsageError("no such file: \(path)")
        }
    }

    private static func urlScheme(_ value: String) -> String? {
        guard let range = value.range(of: "://") else { return nil }
        let scheme = value[..<range.lowerBound]
        guard let first = scheme.first, first.isLetter, first.isASCII,
              scheme.allSatisfy({ ($0.isLetter || $0.isNumber || "+.-".contains($0)) && $0.isASCII }) else { return nil }
        return String(scheme)
    }

    private static func splitPosition(_ value: String) -> (path: String, line: Int, column: Int?)? {
        func trailingNumber(_ text: Substring) -> (rest: Substring, number: Int)? {
            guard let colon = text.lastIndex(of: ":") else { return nil }
            let digits = text[text.index(after: colon)...]
            guard !digits.isEmpty, digits.count < 10, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits) else { return nil }
            return (text[..<colon], number)
        }
        guard let last = trailingNumber(value[...]) else { return nil }
        if let before = trailingNumber(last.rest), !before.rest.isEmpty {
            return (String(before.rest), before.number, last.number)
        }
        guard !last.rest.isEmpty else { return nil }
        return (String(last.rest), last.number, nil)
    }

    // MARK: - Suggestions

    private static func resolve(_ token: String, among children: [String], aliases useAliases: Bool) -> String? {
        let name = useAliases ? (aliases[token] ?? token) : token
        return children.contains(name) ? name : nil
    }

    private static func suggestion(for token: String, among candidates: [String]) -> String {
        let typed = token.lowercased()
        let best = candidates
            .map { ($0, editDistance(typed, $0)) }
            .filter { $0.1 <= max(1, min(3, $0.0.count / 3)) || $0.0.hasPrefix(typed) && typed.count >= 3 }
            .min { $0.1 < $1.1 }
        return best.map { " (did you mean \($0.0)?)" } ?? ""
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var previous = row[0]
            row[0] = i
            for j in 1...b.count {
                let saved = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = saved
            }
        }
        return row[b.count]
    }
}
