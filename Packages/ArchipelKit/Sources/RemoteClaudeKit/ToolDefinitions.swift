import ACPKit

/// The tools as Claude sees them. Names, arguments and the form of the results are those of Claude
/// Code's own tools, which is what the models know how to use.
enum RemoteTool: String, CaseIterable, Sendable {
    case bash = "Bash", read = "Read", edit = "Edit", write = "Write", glob = "Glob", grep = "Grep", list = "LS"
    case taskOutput = "TaskOutput", taskStop = "TaskStop"

    /// Whether it changes nothing on the machine. In the project folder it then runs without a question,
    /// see `ToolApprovals`.
    var isReadOnly: Bool {
        switch self {
        case .read, .glob, .grep, .list, .taskOutput: true
        // Only ends what a command the user agreed to has started, but it does end it.
        case .bash, .edit, .write, .taskStop: false
        }
    }

    func definition(machine: String, folder: String) -> JSONValue {
        let (text, properties, required) = details(machine: machine, folder: folder)
        return [
            "name": .string(rawValue),
            "description": .string(text),
            "inputSchema": [
                "type": "object",
                "properties": .object(properties),
                "required": .array(required.map { .string($0) }),
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": .bool(isReadOnly),
                "destructiveHint": .bool(!isReadOnly),
                "openWorldHint": .bool(self == .bash),
            ],
            "_meta": ["anthropic/alwaysLoad": true, "anthropic/maxResultSizeChars": 200_000],
        ]
    }

    private func details(machine: String, folder: String) -> (String, [String: JSONValue], [String]) {
        func string(_ text: String) -> JSONValue { ["type": "string", "description": .string(text)] }
        func integer(_ text: String) -> JSONValue { ["type": "integer", "minimum": 0, "description": .string(text)] }
        func bool(_ text: String) -> JSONValue { ["type": "boolean", "description": .string(text)] }
        let path = "Absolute, or relative to the project folder \(folder)"

        switch self {
        case .bash:
            return (
                """
                Runs a command on \(machine) and returns its output. Every command starts in the project folder in a new login shell: neither the working directory nor variables carry over, so use cwd or cd inside of the command. Nothing can be typed into it. Prefer Read, Edit, Write, Glob and Grep over cat, sed, find and grep.
                Long output is cut in the middle. With run_in_background the command keeps running while you go on. You are not told when it ends; ask with TaskOutput. Those commands end with this session or when the connection to the machine is lost. Start servers that way and not with &: what a command leaves running with & is ended with it.
                """,
                [
                    "command": string("The command"),
                    "description": string("What the command does, in a few words, for the user"),
                    "timeout": integer("In milliseconds, at most 600000. Default 120000"),
                    "cwd": string("Folder to run it in instead. \(path)"),
                    "run_in_background": bool("Return at once with an id for TaskOutput and TaskStop"),
                ],
                ["command"]
            )
        case .read:
            return (
                "Reads a file on \(machine), up to 2000 lines at once, each with its number and a tab in front. Shows PNG, JPEG, GIF and WebP images. Not for folders, use LS.",
                [
                    "file_path": string(path),
                    "offset": integer("The line to start at, counted from 1"),
                    "limit": integer("How many lines to read"),
                ],
                ["file_path"]
            )
        case .edit:
            return (
                """
                Replaces exact text in a file on \(machine). old_string has to be in the file exactly as given, whitespace included and without the line numbers Read adds, and only once. Otherwise nothing is changed: give more of the text around it, or set replace_all.
                """,
                [
                    "file_path": string(path),
                    "old_string": string("The text to replace"),
                    "new_string": string("The text to put there"),
                    "replace_all": bool("Replace every occurrence. Default false"),
                ],
                ["file_path", "old_string", "new_string"]
            )
        case .write:
            return (
                "Creates or replaces a file on \(machine), with missing folders. A file that exists has to be read with Read first. Use Edit to change a part of one.",
                ["file_path": string(path), "content": string("All of the new content")],
                ["file_path", "content"]
            )
        case .glob:
            return (
                "Finds files on \(machine) by name, such as **/*.ts or src/**/*.{c,h}. Newest first, at most 100. Leaves out what git ignores.",
                ["pattern": string("The pattern"), "path": string("The folder to search instead of the project. \(path)")],
                ["pattern"]
            )
        case .grep:
            return (
                """
                Searches the contents of files on \(machine) line by line for a regular expression, such as log.*Error or function\\s+\\w+. Write \\{ for a brace. No lookaround and no matches across lines. Leaves out what git ignores, unless path names it.
                """,
                [
                    "pattern": string("The regular expression"),
                    "path": string("A file or folder to search instead of the project. \(path)"),
                    "glob": string("Only files that match, such as *.js or *.{ts,tsx}"),
                    "type": string("Only files of a language, such as js, py, rust, go or java"),
                    "output_mode": [
                        "type": "string", "enum": ["content", "files_with_matches", "count"],
                        "description": "content shows the lines, files_with_matches only the files, count the number of lines per file. Default files_with_matches",
                    ],
                    "-i": bool("Ignore case"),
                    "-n": bool("Show line numbers, with content. Default true"),
                    "-A": integer("Lines to show after each match, with content"),
                    "-B": integer("Lines to show before each match, with content"),
                    "-C": integer("Lines to show before and after each match, with content"),
                    "head_limit": integer("Show only the first of the results. Default 250, 0 for as many as fit"),
                    "offset": integer("Skip this many results first"),
                ],
                ["pattern"]
            )
        case .list:
            return ("Lists a folder on \(machine).", ["path": string("The folder. \(path). Default the project folder")], [])
        case .taskOutput:
            return (
                "The output so far, and whether it still runs, of a command started with run_in_background.",
                [
                    "task_id": string("The id Bash returned"),
                    "block": bool("Wait for the command to end. Default true"),
                    "timeout": integer("How long to wait, in milliseconds, at most 600000. Default 30000"),
                ],
                ["task_id"]
            )
        case .taskStop:
            return ("Stops a command started with run_in_background.", ["task_id": string("The id Bash returned")], ["task_id"])
        }
    }
}
