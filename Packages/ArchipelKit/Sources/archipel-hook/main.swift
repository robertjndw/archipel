// Forwards one agent hook payload to the Archipel app over its Unix socket.
//
//   Claude Code: archipel-hook                      (payload on stdin)
//   Codex:       archipel-hook codex-notify <json>  (payload appended as the last argument; the
//                user's own `notify` program then gets the same payload)
//   Claude Code: archipel-hook statusline           (status line input on stdin)
//   Claude Code: archipel-hook user-settings <socket>  (entry in the user's own settings, stdin)
//   Any agent:   archipel-hook event <source>      (payload on stdin, sent with that source)
//
// As a hook this runs inside the agent's hook machinery, so it must never print to stdout (Claude
// parses hook stdout), never exit non-zero (exit 2 blocks Claude), and never hang. Every failure
// path therefore ends in a silent exit(0).
//
// As the status line, stdout is what Claude draws under the prompt. The rate limits and the context
// window go to the app, then the user's own status line command runs and its output is passed
// through untouched.

import Darwin
import Foundation

signal(SIGPIPE, SIG_IGN)

let arguments = CommandLine.arguments
let isStatusLine = arguments.count >= 2 && arguments[1] == "statusline"
// Keep these in step with ClaudeUserHooks in AgentKit; this target has no dependencies.
let isUserSettings = arguments.count >= 2 && arguments[1] == "user-settings"
let launchedByArchipelVariable = "ARCHIPEL_CLAUDE_HOOKS"

// Watchdog: whatever blocks (a stdin that never closes, a wedged socket, a slow status line
// script), the agent gets its exit 0. The user's status line gets more time, since it may run git.
// The tests ask for more: on a busy machine just getting started can take this long.
let timeLimit = ProcessInfo.processInfo.environment["ARCHIPEL_HOOK_TIME_LIMIT"].flatMap { Int($0) }
DispatchQueue.global().asyncAfter(deadline: .now() + Double(timeLimit ?? (isStatusLine ? 5 : 2))) { exit(0) }

/// The entry in the user's settings runs for every Claude on the Mac. It only reports for a
/// hand-started Claude in a tab of the Archipel that installed it.
func userSettingsMayReport() -> Bool {
    let environment = ProcessInfo.processInfo.environment
    // Archipel's own launches already report through --settings; a second copy would double every event.
    if let flag = environment[launchedByArchipelVariable], !flag.isEmpty { return false }
    guard arguments.count >= 3, let socket = environment["ARCHIPEL_SOCKET"] else { return true }
    // A tab of another Archipel build (Debug beside release) must not feed this one's socket.
    return socket == arguments[2]
}

/// Parent first, then up the tree, so the app can tell which process sent the hook and not mistake
/// a nested `claude -p` run by a tool for the Claude the user started. The chain is usually helper,
/// sh, claude, so a few levels are enough.
func ancestorPIDs(limit: Int = 6) -> [Int] {
    var result: [Int] = []
    var pid = getppid()
    while pid > 1, result.count < limit, !result.contains(Int(pid)) {
        result.append(Int(pid))
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
        pid = pid_t(info.pbi_ppid)
    }
    return result
}

func run() {
    if isUserSettings, !userSettingsMayReport() { return }
    let source: String
    let rawPayload: Data
    if arguments.count >= 3, arguments[1] == "codex-notify" {
        source = "codex"
        rawPayload = Data(arguments[arguments.count - 1].utf8)
    } else if arguments.count >= 3, arguments[1] == "event", !arguments[2].isEmpty {
        // The generic mode: the app's adapter for this source decides what the payload means, so a
        // new agent needs no new mode here.
        source = arguments[2]
        rawPayload = FileHandle.standardInput.readDataToEndOfFile()
    } else {
        source = isStatusLine ? "claude-statusline" : "claude"
        rawPayload = FileHandle.standardInput.readDataToEndOfFile()
    }
    let payload = try? JSONSerialization.jsonObject(with: rawPayload)

    if isStatusLine {
        // This runs on every redraw and the input has the whole session state in it. The app only
        // cares about the limits and the context window, so send just those, and nothing at all
        // when there are neither.
        let object = payload as? [String: Any] ?? [:]
        if object["rate_limits"] != nil || object["context_window"] != nil {
            let keys = ["rate_limits", "context_window", "model", "transcript_path"]
            forward(object.filter { keys.contains($0.key) }, source: source)
        }
    } else if let payload {
        forward(
            slimmed(payload, rawSize: rawPayload.count),
            source: source,
            origin: isUserSettings ? "user-settings" : nil,
            ancestors: isUserSettings ? ancestorPIDs() : nil
        )
    }

    if isStatusLine {
        runUserStatusLine(input: rawPayload, payload: payload as? [String: Any])
    } else if arguments.count >= 3, arguments[1] == "codex-notify" {
        runUserCodexNotify(payload: arguments[arguments.count - 1])
    }
}

/// The keys the app's adapters read, for every agent. Keep the two in step.
let decodedKeys = [
    "hook_event_name", "session_id", "agent_id", "tool_name", "notification_type", "message",
    "last_assistant_message", "type", "thread-id", "last-assistant-message", "source", "reason",
    "event", "opencodeSessionID", "requestID", "action", "transcript_path",
]

/// The parts of `tool_input` the app reads, as `ToolRequestSummary.detailKeys` in AgentKit lists them.
let summarisedInputKeys = ["command", "file_path", "notebook_path", "path", "url", "query", "pattern"]

/// The app drops anything over 4 MiB, and a permission request for a large Write carries the
/// whole file in `tool_input`, so the one event the user has to answer would be the one that gets
/// lost. A big payload is therefore cut down to what the app looks at. Small ones go through
/// whole, so a key the app starts reading tomorrow does not need a new helper for the usual case.
func slimmed(_ payload: Any, rawSize: Int) -> Any {
    // Far enough below the app's limit that JSON escaping cannot push the envelope over it.
    guard rawSize > 512 << 10, let object = payload as? [String: Any] else { return payload }
    // The messages only feed a notification and a row's subtitle, neither of which shows this much.
    let longestString = 64 << 10
    var slim: [String: Any] = [:]
    for key in decodedKeys {
        guard let value = object[key] else { continue }
        if let string = value as? String, string.utf8.count > longestString {
            slim[key] = String(String.UnicodeScalarView(string.unicodeScalars.prefix(longestString / 4)))
        } else if value is String {
            slim[key] = value
        }
    }
    // Not a string, so the loop above skips it. Each entry is capped by Claude, and without the
    // list the app could not tell that the agent left something running.
    if let tasks = object["background_tasks"] as? [Any] { slim["background_tasks"] = tasks }
    // What a permission request is for. Only the fields the app puts into its notification, cut
    // short: a Write has the whole file next to its path.
    if let input = object["tool_input"] as? [String: Any] {
        var slimInput: [String: Any] = [:]
        for key in summarisedInputKeys {
            if let string = input[key] as? String {
                slimInput[key] = String(string.prefix(2048))
            } else if let words = input[key] as? [String] {
                slimInput[key] = words.prefix(32).map { String($0.prefix(512)) }
            }
        }
        // Claude's own questions, of which the app shows the first.
        if let question = ((input["questions"] as? [[String: Any]])?.first?["question"] as? String) {
            slimInput["questions"] = [["question": String(question.prefix(2048))]]
        }
        if !slimInput.isEmpty { slim["tool_input"] = slimInput }
    }
    // Says which background task a call started, next to all of the call's output.
    if let response = object["tool_response"] as? [String: Any] {
        let ids = ["backgroundTaskId", "taskId"].compactMap { key in (response[key] as? String).map { (key, String($0.prefix(256))) } }
        if !ids.isEmpty { slim["tool_response"] = Dictionary(uniqueKeysWithValues: ids) }
    }
    for key in ["running", "is_interrupt"] {
        if let flag = object[key] as? Bool { slim[key] = flag }
    }
    // The app only titles a session from its start, so this keeps no more than it reads
    // (`TitlePrompt.maxLength` in ArchipelCore). A prompt with a large paste is what makes a
    // UserPromptSubmit big enough to get here.
    if let prompt = object["prompt"] as? String { slim["prompt"] = String(prompt.prefix(600)) }
    // OpenCode's permission request lists what it wants to touch, which is what makes the
    // payload big here. A few entries are plenty for a notification.
    if let resources = object["resources"] as? [String] {
        slim["resources"] = resources.prefix(5).map { String($0.prefix(1024)) }
    }
    return slim
}

func forward(_ payload: Any, source: String, origin: String? = nil, ancestors: [Int]? = nil) {
    let environment = ProcessInfo.processInfo.environment
    guard
        let session = environment["ARCHIPEL_SESSION_ID"], !session.isEmpty,
        let socketPath = environment["ARCHIPEL_SOCKET"], !socketPath.isEmpty
    else { return }

    // Re-serialising guarantees a single line, which is how the server frames messages.
    var message: [String: Any] = ["session": session, "source": source, "payload": payload]
    if let origin { message["origin"] = origin }
    if let ancestors { message["ancestorPIDs"] = ancestors }
    guard var envelope = try? JSONSerialization.data(withJSONObject: message) else { return }
    envelope.append(UInt8(ascii: "\n"))

    send(envelope, to: socketPath)
}

/// Archipel's `--settings` outranks the user's own settings, so their status line would vanish inside
/// Archipel. Look it up the way Claude would have without us and run it with the same input.
func runUserStatusLine(input: Data, payload: [String: Any]?) {
    let workspace = payload?["workspace"] as? [String: Any]
    let projectDirectory = (workspace?["project_dir"] as? String) ?? (payload?["cwd"] as? String)
    guard let command = userStatusLineCommand(projectDirectory: projectDirectory) else { return }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    // A folder that has gone away would make run() throw, and the user would lose their status line.
    var isDirectory: ObjCBool = false
    if let projectDirectory, FileManager.default.fileExists(atPath: projectDirectory, isDirectory: &isDirectory), isDirectory.boolValue {
        process.currentDirectoryURL = URL(fileURLWithPath: projectDirectory, isDirectory: true)
    }
    let stdin = Pipe()
    process.standardInput = stdin
    process.standardOutput = FileHandle.standardOutput
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return }
    try? stdin.fileHandleForWriting.write(contentsOf: input)
    try? stdin.fileHandleForWriting.close()
    process.waitUntilExit()
}

/// Same precedence as Claude: local project settings, shared project settings, then user settings.
func userStatusLineCommand(projectDirectory: String?) -> String? {
    let environment = ProcessInfo.processInfo.environment
    var files: [URL] = []
    if let projectDirectory {
        let claude = URL(fileURLWithPath: projectDirectory, isDirectory: true).appending(path: ".claude")
        files += [claude.appending(path: "settings.local.json"), claude.appending(path: "settings.json")]
    }
    let configDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        ?? URL.homeDirectory.appending(path: ".claude", directoryHint: .isDirectory)
    files.append(configDirectory.appending(path: "settings.json"))

    for file in files {
        guard
            let data = try? Data(contentsOf: file),
            let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let statusLine = settings["statusLine"] as? [String: Any]
        else { continue }
        // The first file that sets a status line decides, even when it is not a command we can run.
        guard
            statusLine["type"] as? String == "command",
            let command = statusLine["command"] as? String,
            !command.trimmingCharacters(in: .whitespaces).isEmpty,
            // Someone pasted ours into their own settings; running it again would loop.
            !command.contains("archipel-hook")
        else { return nil }
        return command
    }
    return nil
}

/// Codex keeps one `notify` program, and an array given with `-c` replaces the one from the user's
/// config.toml instead of adding to it, so Archipel's own would silently switch theirs off. Run it
/// the way Codex would have: the payload as one more argument, stdio closed, never waited for,
/// so a program that hangs or is missing costs the agent nothing.
///
/// Only the top-level `notify` of `$CODEX_HOME/config.toml` is looked at. One set in a profile or
/// in a project's `.codex/config.toml` is not found, and then nothing runs.
func runUserCodexNotify(payload: String) {
    let environment = ProcessInfo.processInfo.environment
    let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        ?? URL.homeDirectory.appending(path: ".codex", directoryHint: .isDirectory)
    guard
        let data = try? Data(contentsOf: home.appending(path: "config.toml")),
        let text = String(data: data, encoding: .utf8),
        let argv = topLevelStringArray(named: "notify", inTOML: text),
        let program = argv.first, !program.isEmpty,
        // Someone copied ours into their own config; running it again would report every turn twice.
        !argv.contains(where: { $0.contains("archipel-hook") }),
        let executable = executableURL(program, path: environment["PATH"])
    else { return }

    let process = Process()
    process.executableURL = executable
    process.arguments = Array(argv.dropFirst()) + [payload]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
}

/// A bare program name is looked up on PATH, as Codex does when it starts the program itself.
func executableURL(_ program: String, path: String?) -> URL? {
    if program.contains("/") {
        return FileManager.default.isExecutableFile(atPath: program) ? URL(fileURLWithPath: program) : nil
    }
    for directory in (path ?? "/usr/bin:/bin").split(separator: ":") where !directory.isEmpty {
        let candidate = URL(fileURLWithPath: String(directory), isDirectory: true).appending(path: program)
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
    }
    return nil
}

/// The array of strings at a top-level key of a TOML document, or nil when the key is missing, is
/// something else, or the document cannot be read up to it. Everything before the key is skipped
/// value by value rather than line by line, so a multi-line array or string elsewhere cannot be
/// mistaken for the key or for a table header.
func topLevelStringArray(named name: String, inTOML text: String) -> [String]? {
    var scanner = TOMLScanner(text)
    while true {
        scanner.skipBlank()
        guard let first = scanner.peek else { return nil }
        // Keys after the first table header belong to that table.
        if first == "[" { return nil }
        guard let key = scanner.key() else { return nil }
        scanner.skipSpaces()
        guard scanner.peek == "=" else { return nil }
        scanner.advance()
        scanner.skipSpaces()
        if key == [name] { return scanner.stringArray() }
        guard scanner.skipValue() else { return nil }
    }
}

/// Just enough TOML to find one key: comments, keys, strings, and skipping any other value.
struct TOMLScanner {
    private let scalars: [Unicode.Scalar]
    private var index = 0

    init(_ text: String) {
        scalars = Array(text.unicodeScalars)
    }

    var peek: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

    mutating func advance(_ count: Int = 1) { index += count }

    private func starts(with prefix: String) -> Bool {
        let prefix = Array(prefix.unicodeScalars)
        return index + prefix.count <= scalars.count && Array(scalars[index..<index + prefix.count]) == prefix
    }

    mutating func skipSpaces() {
        while peek == " " || peek == "\t" { advance() }
    }

    /// Spaces, line breaks and comments.
    mutating func skipBlank() {
        while let scalar = peek {
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" {
                advance()
            } else if scalar == "#" {
                while let next = peek, next != "\n" { advance() }
            } else {
                return
            }
        }
    }

    /// A dotted key as its parts: `a."b.c"` is `["a", "b.c"]`.
    mutating func key() -> [String]? {
        var parts: [String] = []
        while true {
            skipSpaces()
            if peek == "\"" || peek == "'" {
                guard !starts(with: "\"\"\"") && !starts(with: "'''"), let part = string() else { return nil }
                parts.append(part)
            } else {
                var part = ""
                while let scalar = peek, scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "_" || scalar == "-" {
                    part.unicodeScalars.append(scalar)
                    advance()
                }
                guard !part.isEmpty else { return nil }
                parts.append(part)
            }
            skipSpaces()
            guard peek == "." else { return parts }
            advance()
        }
    }

    /// A string of any of the four kinds. Multi-line strings come back undecoded, which is fine for
    /// skipping them and is why `stringArray` refuses them.
    mutating func string() -> String? {
        for quote in ["\"\"\"", "'''"] where starts(with: quote) {
            advance(3)
            let start = index
            while index < scalars.count {
                if quote == "\"\"\"", peek == "\\" { advance(2); continue }
                if starts(with: quote) {
                    // Up to two quotes may sit right before the closing three.
                    var end = index + 3
                    while end < scalars.count, scalars[end] == quote.unicodeScalars.first!, end - index < 5 { end += 1 }
                    let text = String(String.UnicodeScalarView(scalars[start..<end - 3]))
                    index = end
                    return text
                }
                advance()
            }
            return nil
        }
        if peek == "'" {
            advance()
            var result = ""
            while let scalar = peek, scalar != "'", scalar != "\n" {
                result.unicodeScalars.append(scalar)
                advance()
            }
            guard peek == "'" else { return nil }
            advance()
            return result
        }
        guard peek == "\"" else { return nil }
        advance()
        var result = ""
        while let scalar = peek, scalar != "\n" {
            advance()
            if scalar == "\"" { return result }
            guard scalar == "\\" else {
                result.unicodeScalars.append(scalar)
                continue
            }
            guard let escape = peek else { return nil }
            advance()
            switch escape {
            case "b": result += "\u{08}"
            case "t": result += "\t"
            case "n": result += "\n"
            case "f": result += "\u{0C}"
            case "r": result += "\r"
            case "e": result += "\u{1B}"
            case "\"": result += "\""
            case "\\": result += "\\"
            case "u", "U":
                let length = escape == "u" ? 4 : 8
                guard index + length <= scalars.count,
                      let value = UInt32(String(String.UnicodeScalarView(scalars[index..<index + length])), radix: 16),
                      let decoded = Unicode.Scalar(value)
                else { return nil }
                result.unicodeScalars.append(decoded)
                advance(length)
            default: return nil
            }
        }
        return nil
    }

    /// `["a", 'b', ]` with comments and line breaks anywhere between the items. Nil for anything
    /// else, multi-line strings included, so a value that is not understood is never run.
    mutating func stringArray() -> [String]? {
        guard peek == "[" else { return nil }
        advance()
        var items: [String] = []
        while true {
            skipBlank()
            if peek == "]" {
                advance()
                return items
            }
            guard !starts(with: "\"\"\""), !starts(with: "'''"), let item = string() else { return nil }
            items.append(item)
            skipBlank()
            if peek == "," {
                advance()
            } else if peek != "]" {
                return nil
            }
        }
    }

    /// Steps over one value of any kind: strings, arrays and inline tables with whatever they
    /// hold, or a number, date or boolean up to the end of its line.
    mutating func skipValue() -> Bool {
        guard let scalar = peek else { return false }
        if scalar == "\"" || scalar == "'" { return string() != nil }
        if scalar == "[" || scalar == "{" {
            var depth = 0
            while let current = peek {
                if current == "\"" || current == "'" {
                    guard string() != nil else { return false }
                    continue
                }
                if current == "#" {
                    skipBlank()
                    continue
                }
                if current == "[" || current == "{" { depth += 1 }
                if current == "]" || current == "}" { depth -= 1 }
                advance()
                if depth == 0 { return true }
            }
            return false
        }
        while let current = peek, current != "\n", current != "#" { advance() }
        return true
    }
}

func send(_ data: Data, to path: String) {
    var address = sockaddr_un()
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }

    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: timeLimit ?? 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return }

    data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return }
            offset += written
        }
    }
}

run()
exit(0)
