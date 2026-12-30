import ACPKit
import Foundation

extension ToolKind {
    var symbolName: String {
        switch self {
        case .read: "doc.text"
        case .edit: "pencil"
        case .delete: "trash"
        case .move: "arrow.right.doc.on.clipboard"
        case .search: "magnifyingglass"
        case .execute: "terminal"
        case .think: "brain"
        case .fetch: "globe"
        case .switchMode: "checklist"
        case .other: "wrench.and.screwdriver"
        }
    }

    /// What the agent is asking for, to follow its name: "Claude Code wants to edit a file".
    var permissionPhrase: String {
        switch self {
        case .read: String(localized: "wants to read a file")
        case .edit: String(localized: "wants to edit a file")
        case .delete: String(localized: "wants to delete a file")
        case .move: String(localized: "wants to move a file")
        case .search: String(localized: "wants to search")
        case .execute: String(localized: "wants to run a command")
        case .fetch: String(localized: "wants to fetch from the web")
        case .switchMode: String(localized: "has a plan ready")
        case .think, .other: String(localized: "wants to use a tool")
        }
    }

    fileprivate var fallbackTitle: String {
        switch self {
        case .read: String(localized: "Read")
        case .edit: String(localized: "Edit")
        case .delete: String(localized: "Delete")
        case .move: String(localized: "Move")
        case .search: String(localized: "Search")
        case .execute: String(localized: "Run Command")
        case .think: String(localized: "Think")
        case .fetch: String(localized: "Fetch")
        case .switchMode: String(localized: "Plan")
        case .other: String(localized: "Tool")
        }
    }
}

extension ToolCallStatus {
    /// For VoiceOver, after the title: "Read README.md, completed".
    var spokenName: String {
        switch self {
        case .pending: String(localized: "waiting")
        case .inProgress: String(localized: "running")
        case .completed: String(localized: "completed")
        case .failed: String(localized: "failed")
        case .cancelled: String(localized: "canceled")
        }
    }
}

/// A proposed or applied edit of one file.
struct ToolCallDiff: Equatable, Identifiable {
    /// The edit's place in its call. The path is no identity: agents send a diff per hunk, all
    /// with the path of the one file.
    var id: Int
    var path: String
    var oldText: HeldText?
    var newText: HeldText

    var texts: DiffCache.Key { DiffCache.Key(oldText: oldText, newText: newText) }

    var fileName: String { (path as NSString).lastPathComponent }
}

extension ToolCall {
    /// The first line of the agent's title. Some titles are whole commands with line breaks.
    ///
    /// OpenCode titles a call with the bare tool name ("read") and only says what it touches in
    /// the locations or the raw input, so such a title is rebuilt from those.
    func displayTitle(relativeTo workingDirectory: String? = nil) -> String {
        let firstLine = title.split(whereSeparator: \.isNewline).first.map(LineDiff.shown)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        // A lone lowercase identifier is a tool's name, not a description of the call.
        let isBareToolName = !firstLine.isEmpty && firstLine.allSatisfy { $0.isLowercase || $0 == "_" }
        guard firstLine.isEmpty || isBareToolName else {
            // "Read /abs/path/file.swift". A command keeps its text: its arguments are what runs.
            guard kind != .execute, let workingDirectory else { return firstLine }
            return firstLine.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("/") ? displayPath(String($0), relativeTo: workingDirectory) : String($0) }
                .joined(separator: " ")
        }
        if kind == .execute, let line = command?.split(whereSeparator: \.isNewline).first {
            return LineDiff.shown(line).trimmingCharacters(in: .whitespaces)
        }
        if let path = locations.first?.path, !path.isEmpty {
            return "\(kind.fallbackTitle) \((path as NSString).lastPathComponent)"
        }
        // The tool's own name says more than its kind, above all for the many filed as "other".
        if firstLine.isEmpty, let toolName = toolName?.trimmingCharacters(in: .whitespaces), !toolName.isEmpty {
            return toolName
        }
        return firstLine.isEmpty || kind != .other ? kind.fallbackTitle : firstLine
    }

    /// The diffs that go on to another file than the one before them. Not the first, whose file
    /// is the one the call is named after.
    var diffsStartingAnotherFile: Set<Int> {
        let diffs = diffs
        return Set(zip(diffs, diffs.dropFirst()).filter { $0.path != $1.path }.map(\.1.id))
    }

    var diffs: [ToolCallDiff] {
        content.enumerated().compactMap { index, item in
            switch item {
            case let .diff(path, oldText, newText):
                ToolCallDiff(id: index, path: path, oldText: oldText.map(HeldText.whole), newText: .whole(newText))
            case let .stored(content):
                if case let .diff(path, oldText) = content.kind {
                    ToolCallDiff(id: index, path: path, oldText: oldText.map(HeldText.stored), newText: .stored(content.text))
                } else {
                    nil
                }
            default:
                nil
            }
        }
    }

    /// The edited file's name when the title does not already say it. Codex titles an edit
    /// "Edit file" and leaves the path to the diff.
    var diffFileNameMissingFromTitle: String? {
        guard let name = diffs.first?.fileName, !name.isEmpty, !title.contains(name) else { return nil }
        return name
    }

    /// The shell command, when the raw input has one. Claude sends a string, Codex an argument
    /// list whose last element is the script.
    var command: String? {
        guard let value = rawInput?["command"] else { return nil }
        if let text = value.stringValue { return text.isEmpty ? nil : text }
        if let arguments = value.arrayValue?.compactMap(\.stringValue), !arguments.isEmpty {
            if arguments.count == 3, arguments[1].hasPrefix("-"), arguments[1].contains("c") { return arguments[2] }
            return arguments.joined(separator: " ")
        }
        return nil
    }

    /// The text blocks of the content, in order. Reads the ones that are on disk.
    var textContent: [String] {
        content.compactMap { item in
            let text: String? = switch item {
            case let .content(.text(text)): text
            case let .stored(content) where content.kind == .text: content.text.load()
            default: nil
            }
            return text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
    }

    /// Whether `textContent` has anything. Rows ask on every update, so this doesn't read the disk.
    var hasTextContent: Bool {
        content.contains { item in
            switch item {
            case let .content(.text(text)): text.contains { !$0.isWhitespace }
            case let .stored(content): content.kind == .text
            default: false
            }
        }
    }

    /// The image blocks of the content, in order.
    var images: [ToolCallImage] {
        content.compactMap { item in
            switch item {
            case let .content(.image(data, mimeType, uri)) where !data.isEmpty:
                ToolCallImage(data: data, mimeType: mimeType, uri: uri)
            case let .stored(content):
                if case let .image(mimeType, uri) = content.kind {
                    ToolCallImage(data: .stored(content.text), mimeType: mimeType, uri: uri)
                } else {
                    nil
                }
            default:
                nil
            }
        }
    }

    /// Whether expanding the row would show anything.
    var hasDetails: Bool {
        !locations.isEmpty || hasTextContent || !diffs.isEmpty || !images.isEmpty
            || !(terminalOutput ?? "").isEmpty || (terminalExitCode ?? 0) != 0 || commandDiffersFromTitle
            || !sessionReferences.isEmpty
    }

    /// The places an opened row lists: each once, and only the first few, since a search can
    /// turn up hundreds and the first ones say where it looked. `more` counts the ones left out.
    /// Find reads the same list, so it never steps to a place that is not on screen.
    var listedLocations: (shown: [ToolCallLocation], more: Int) {
        let unique = locations.reduce(into: [ToolCallLocation]()) { result, location in
            if !result.contains(location) { result.append(location) }
        }
        let shown = Array(unique.prefix(6))
        return (shown, unique.count - shown.count)
    }

    var commandDiffersFromTitle: Bool {
        guard let command else { return false }
        return command != title
    }

    func accessibilityLabel(relativeTo workingDirectory: String? = nil) -> String {
        "\(displayTitle(relativeTo: workingDirectory)), \(isRunningInBackground ? String(localized: "running in the background") : status.spokenName)"
    }

    /// A subagent has a symbol of its own. Claude files the call under thinking, which would
    /// make it look like a thought.
    var symbolName: String {
        startsSubagent ? "arrow.triangle.branch" : kind.symbolName
    }

    /// The call, or what it left in the background, is not over yet.
    var isStillWorking: Bool {
        !status.isFinished || isRunningInBackground
    }

    /// One line on what a permission request is about: the command, or the file.
    func permissionSummary(relativeTo workingDirectory: String? = nil) -> String? {
        if kind == .switchMode { return nil }
        if let command { return command.split(whereSeparator: \.isNewline).first.map(String.init) }
        if let path = diffs.first?.path ?? locations.first?.path {
            return displayPath(path, relativeTo: workingDirectory ?? "")
        }
        return displayTitle(relativeTo: workingDirectory)
    }
}

extension ToolCallLocation {
    /// The file, on the machine of the agent that named it. Nil when the path names none there.
    func url(in workingDirectory: String?) -> URL? {
        ChatFolder(workingDirectory ?? "/").url(ofAgentPath: path)
    }

    /// "LoginViewModel.swift:18".
    var displayName: String {
        let name = (path as NSString).lastPathComponent
        return line.map { "\(name):\($0)" } ?? name
    }

    /// "Sources/Login/LoginViewModel.swift:18", the path as `displayPath` shows it.
    func displayLabel(relativeTo workingDirectory: String?) -> String {
        let shown = displayPath(path, relativeTo: workingDirectory ?? "")
        return line.map { "\(shown):\($0)" } ?? shown
    }
}
