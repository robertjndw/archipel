import Foundation

/// How a finished command looks on the terminal: plain text for people and agents, or the
/// result's own JSON for scripts.
public enum CommandOutput {
    // MARK: - JSON

    public static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private struct ErrorEnvelope: Encodable {
        var error: ControlError
    }

    public static func errorJSON(_ message: String, candidates: [String] = []) -> String {
        json(ErrorEnvelope(error: ControlError(message, candidates: candidates)))
    }

    // MARK: - Text

    /// Titles, paths and branches come from files and from other programs, so nothing in them may
    /// move the cursor or recolour the terminal.
    public static func clean(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control:
                result.append(scalar == "\n" || scalar == "\t" || scalar == "\r" ? " " : "?")
            default:
                // Bidirectional overrides can make a path read as another one.
                let isBidi = (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
                result.append(isBidi ? "?" : scalar)
            }
        }
        return String(result)
    }

    /// The message and candidates of a failure as they print on stderr.
    public static func errorText(_ message: String, candidates: [String] = []) -> String {
        var lines = ["archipel: " + clean(message)]
        lines += candidates.map { "  " + clean($0) }
        return lines.joined(separator: "\n")
    }

    public static func warningLines(_ result: ControlResult) -> [String] {
        (result.warnings ?? []).map { "archipel: warning: " + clean($0) }
    }

    public static func text(for result: ControlResult) -> String {
        var sections: [String] = []
        if let status = result.status { sections.append(statusText(status)) }
        if let worktrees = result.worktrees { sections.append(worktreeTable(worktrees)) }
        if let worktree = result.worktree { sections.append(createdWorktree(worktree)) }
        if let removed = result.removed { sections.append(removedText(removed)) }
        if let sessions = result.sessions { sections.append(sessionTable(sessions)) }
        if let session = result.session { sections.append(startedSession(session)) }
        if let opened = result.opened { sections.append("Opened " + clean(opened)) }
        return sections.joined(separator: "\n")
    }

    private static func statusText(_ status: ControlResult.Status) -> String {
        var rows: [[String]] = [["Archipel", clean(status.appVersion)]]
        if let project = status.project { rows.append(["Project", clean(project)]) }
        if let worktree = status.worktree {
            rows.append(["Worktree", clean(worktree.branch ?? "(detached)") + (worktree.isMain ? " *" : "")])
            rows.append(["Path", place(worktree.path, on: worktree.machine)])
        } else {
            rows.append(["Worktree", "none (the working directory is not in a tracked worktree)"])
        }
        let failed = status.failedSessions > 0 ? ", \(status.failedSessions) failed" : ""
        rows.append(["Sessions", "\(status.workingSessions) working, \(status.waitingSessions) waiting\(failed)"])
        var lines = labelled(rows)
        if !status.agents.isEmpty {
            lines.append("Agents:")
            for agent in status.agents {
                var line = "  " + clean(agent.id) + (agent.isDefault ? " (default)" : "")
                if !agent.presets.isEmpty { line += "  presets: " + agent.presets.map(clean).joined(separator: ", ") }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func worktreeTable(_ worktrees: [ControlResult.WorktreeInfo]) -> String {
        guard !worktrees.isEmpty else { return "No worktrees." }
        let showProject = Set(worktrees.map(\.project)).count > 1
        var header = [" ", "BRANCH", "SESSIONS", "CHANGES", "PATH"]
        if showProject { header.insert("PROJECT", at: 1) }
        var rows = [header]
        for worktree in worktrees {
            var row = [
                worktree.isMain ? "*" : " ", clean(worktree.branch ?? "(detached)"), String(worktree.sessions),
                worktree.changes.map(String.init) ?? "-", place(worktree.path, on: worktree.machine),
            ]
            if showProject { row.insert(clean(worktree.project), at: 1) }
            rows.append(row)
        }
        return table(rows).joined(separator: "\n")
    }

    private static func sessionTable(_ sessions: [ControlResult.SessionInfo]) -> String {
        guard !sessions.isEmpty else { return "No sessions." }
        let showDetail = sessions.contains { $0.detail != nil }
        var rows = [["STATE", "AGENT", "TITLE", "PATH"] + (showDetail ? ["DETAIL"] : [])]
        for session in sessions {
            let row = [session.state.rawValue, clean(session.agent), clean(session.title), place(session.worktreePath, on: session.machine)]
            rows.append(row + (showDetail ? [session.detail.map(clean) ?? "-"] : []))
        }
        return table(rows).joined(separator: "\n")
    }

    private static func createdWorktree(_ worktree: ControlResult.WorktreeInfo) -> String {
        var rows = [["path", place(worktree.path, on: worktree.machine)]]
        rows.append(["branch", clean(worktree.branch ?? "(detached)")])
        rows.append(["id", worktree.id.uuidString.lowercased()])
        return (["Created worktree"] + labelled(rows, indent: "  ")).joined(separator: "\n")
    }

    private static func startedSession(_ session: ControlResult.SessionInfo) -> String {
        let title = session.title.isEmpty ? "" : " " + "\"" + clean(session.title) + "\""
        let rows = [["path", place(session.worktreePath, on: session.machine)], ["id", session.id.uuidString.lowercased()]]
        return (["Started \(clean(session.agent)) session\(title) (\(session.state.rawValue))"] + labelled(rows, indent: "  "))
            .joined(separator: "\n")
    }

    private static func removedText(_ removed: ControlResult.Removed) -> String {
        var text = "Removed worktree " + place(removed.path, on: removed.machine)
        if let branch = removed.branch {
            text += removed.branchDeleted ? "\nDeleted branch " + clean(branch) : "\nKept branch " + clean(branch)
        }
        return text
    }

    /// A path with the machine it is on, unless that is this Mac.
    public static func place(_ path: String, on machine: String?) -> String {
        clean(path) + (machine.map { " (on \(clean($0)))" } ?? "")
    }

    /// Rows of label and value, with the values lined up.
    private static func labelled(_ rows: [[String]], indent: String = "") -> [String] {
        let width = rows.map { $0[0].count }.max() ?? 0
        return rows.map { row in
            let label = row[0] + (indent.isEmpty ? ":" : "")
            return indent + label.padding(toLength: width + (indent.isEmpty ? 1 : 0), withPad: " ", startingAt: 0) + "  " + row[1]
        }
    }

    /// Columns padded to their widest cell, the last one left ragged so lines end without spaces.
    static func table(_ rows: [[String]]) -> [String] {
        guard let columns = rows.first?.count else { return [] }
        var widths = [Int](repeating: 0, count: columns)
        for row in rows { for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) } }
        return rows.map { row in
            row.enumerated().map { index, cell in
                index == columns - 1 ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
    }

    // MARK: - Skill install

    public static func text(for report: SkillInstallReport) -> String {
        if let problem = report.problem { return errorText(problem) }
        return report.results.map { result in
            let who = result.agents.map(\.rawValue).joined(separator: " and ")
            switch result.status {
            case .installed: return "Installed the skill for \(who): \(clean(result.path))"
            case .updated: return "Updated the skill for \(who): \(clean(result.path))"
            case .upToDate: return "Already up to date for \(who): \(clean(result.path))"
            case .leftAlone: return "archipel: left alone for \(who): \(clean(result.detail ?? result.path))"
            case .failed: return "archipel: could not install for \(who): \(clean(result.detail ?? result.path))"
            }
        }.joined(separator: "\n")
    }
}

// MARK: - Running a command

/// Everything `archipel` reads from the outside, so a whole run can be tested in process.
public struct CommandRunEnvironment: Sendable {
    public var arguments: [String]
    public var workingDirectory: String
    public var homeDirectory: String
    public var environment: [String: String]
    /// The support folder name of this build: "Archipel", "Archipel Dev" or "Archipel UI Tests".
    public var supportFolder: String
    /// Of the app this command came with, nil when it is run from anywhere else.
    public var appVersion: String?
    public var readStandardInput: @Sendable () throws -> String
    public var pathKind: @Sendable (String) -> PathKind
    public var send: @Sendable (ControlRequest, String) throws -> ControlResponse

    public init(
        arguments: [String],
        workingDirectory: String,
        homeDirectory: String,
        environment: [String: String],
        supportFolder: String,
        appVersion: String? = nil,
        readStandardInput: @escaping @Sendable () throws -> String,
        pathKind: @escaping @Sendable (String) -> PathKind,
        send: @escaping @Sendable (ControlRequest, String) throws -> ControlResponse
    ) {
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.homeDirectory = homeDirectory
        self.environment = environment
        self.supportFolder = supportFolder
        self.appVersion = appVersion
        self.readStandardInput = readStandardInput
        self.pathKind = pathKind
        self.send = send
    }
}

public struct CommandOutcome: Equatable, Sendable {
    public var exitCode: Int32
    /// Ends with a newline when not empty.
    public var stdout: String
    public var stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum CommandRunner {
    /// The socket to talk to, or nil when this session's Archipel has none. An empty variable says
    /// exactly that, and must not fall back to some other build's socket.
    public static func socketPath(environment: [String: String], homeDirectory: String, supportFolder: String) -> String? {
        if let variable = environment[ControlProtocol.socketVariable] { return variable.isEmpty ? nil : variable }
        if let support = environment["ARCHIPEL_SUPPORT_DIR"], !support.isEmpty {
            return support + "/" + ControlProtocol.socketName
        }
        return homeDirectory + "/Library/Application Support/" + supportFolder + "/" + ControlProtocol.socketName
    }

    public static func run(_ run: CommandRunEnvironment) -> CommandOutcome {
        let context = CommandContext(
            workingDirectory: run.workingDirectory, homeDirectory: run.homeDirectory,
            readStandardInput: run.readStandardInput, pathKind: run.pathKind
        )
        let parsed: ParsedCommand
        do {
            parsed = try CommandLineParser.parse(run.arguments, context: context)
        } catch let error as UsageError {
            if error.json { return failure(2, error.message, json: true) }
            let text = CommandOutput.errorText(error.message) + (error.hint.map { "\n" + $0 } ?? "")
            return CommandOutcome(exitCode: 2, stdout: "", stderr: text + "\n")
        } catch {
            return failure(2, "\(error)", json: false)
        }

        switch parsed.invocation {
        case let .help(text):
            return CommandOutcome(exitCode: 0, stdout: text + "\n", stderr: "")
        case .version:
            return CommandOutcome(exitCode: 0, stdout: "archipel \(run.appVersion.map { $0 + " " } ?? "")(control protocol \(ControlProtocol.version))\n", stderr: "")
        case .guide:
            return CommandOutcome(exitCode: 0, stdout: CommandHelp.guide + "\n", stderr: "")
        case let .installSkill(agent):
            let home = URL(fileURLWithPath: run.homeDirectory, isDirectory: true)
            let report = SkillInstaller.install(agents: agent.map { [$0] }, home: home, environment: run.environment)
            if parsed.json { return CommandOutcome(exitCode: report.succeeded ? 0 : 1, stdout: CommandOutput.json(report) + "\n", stderr: "") }
            let text = CommandOutput.text(for: report) + "\n"
            // Lines that begin with "archipel:" are problems and belong on stderr.
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            let problems = lines.filter { $0.hasPrefix("archipel:") }
            let done = lines.filter { !$0.hasPrefix("archipel:") }
            return CommandOutcome(
                exitCode: report.succeeded ? 0 : 1,
                stdout: done.isEmpty ? "" : done.joined(separator: "\n") + "\n",
                stderr: problems.isEmpty ? "" : problems.joined(separator: "\n") + "\n"
            )
        case let .request(command):
            return send(command, parsed: parsed, run: run)
        }
    }

    private static func send(_ command: ControlCommand, parsed: ParsedCommand, run: CommandRunEnvironment) -> CommandOutcome {
        let json = parsed.json
        guard let socket = socketPath(environment: run.environment, homeDirectory: run.homeDirectory, supportFolder: run.supportFolder) else {
            return failure(3, unreachableMessage, json: json)
        }
        let request = ControlRequest(workingDirectory: run.workingDirectory, command: command)
        let response: ControlResponse
        do {
            response = try run.send(request, socket)
        } catch ControlClientError.unreachable {
            return failure(3, unreachableMessage, json: json)
        } catch ControlClientError.denied {
            return failure(3, "a sandbox blocked the connection to Archipel. Run the command again with permission to leave the sandbox.", json: json)
        } catch ControlClientError.disconnected {
            return failure(3, "Archipel closed the connection before answering, so whether the command took effect is unknown. Check with 'archipel worktree list' or 'archipel session list' before trying again.", json: json)
        } catch ControlClientError.unreadableReply {
            return failure(1, "Archipel's reply could not be read. The app and this command may be different versions.", json: json)
        } catch {
            return failure(1, "\(error)", json: json)
        }

        if let error = response.error { return failure(1, error.message, candidates: error.candidates, json: json) }
        guard let result = response.result else {
            return failure(1, "Archipel answered with neither a result nor an error.", json: json)
        }
        if json { return CommandOutcome(exitCode: 0, stdout: CommandOutput.json(result) + "\n", stderr: "") }
        let warnings = CommandOutput.warningLines(result)
        let text = CommandOutput.text(for: result)
        return CommandOutcome(
            exitCode: 0,
            stdout: text.isEmpty ? "" : text + "\n",
            stderr: warnings.isEmpty ? "" : warnings.joined(separator: "\n") + "\n"
        )
    }

    static let unreachableMessage = "Archipel isn't running, or its command line tool is turned off in Settings > General."

    private static func failure(_ code: Int32, _ message: String, candidates: [String] = [], json: Bool) -> CommandOutcome {
        if json {
            return CommandOutcome(exitCode: code, stdout: CommandOutput.errorJSON(message, candidates: candidates) + "\n", stderr: "")
        }
        return CommandOutcome(exitCode: code, stdout: "", stderr: CommandOutput.errorText(message, candidates: candidates) + "\n")
    }
}
