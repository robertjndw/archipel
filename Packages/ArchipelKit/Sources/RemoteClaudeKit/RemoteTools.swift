import ACPKit
import Foundation
import Synchronization

/// Told to Claude as the result of the call, which it can act on.
struct ToolFailure: Error, Equatable {
    var message: String

    init(_ message: String) {
        self.message = message
    }
}

struct ToolResult: Sendable, Equatable {
    var text = ""
    var image: (type: String, data: Data)?
    var isError = false

    static func == (a: ToolResult, b: ToolResult) -> Bool {
        a.text == b.text && a.isError == b.isError && a.image?.type == b.image?.type && a.image?.data == b.image?.data
    }

    var json: JSONValue {
        let content: JSONValue = if let image {
            ["type": "image", "mimeType": .string(image.type), "data": .string(image.data.base64EncodedString())]
        } else {
            ["type": "text", "text": .string(text)]
        }
        return ["content": [content], "isError": .bool(isError)]
    }
}

/// The arguments of one call. Claude makes them, on the word of whatever it has read.
struct ToolArguments: Sendable {
    private let values: [String: JSONValue]

    init(_ value: JSONValue?, known: Set<String>) throws(ToolFailure) {
        values = (value?.objectValue ?? [:]).filter { !$0.value.isNull }
        if let unknown = values.keys.filter({ !known.contains($0) }).min() {
            throw ToolFailure("There is no argument \(ToolText.line(unknown, limit: 40)). The arguments are \(known.sorted().joined(separator: ", ")).")
        }
    }

    init(_ value: JSONValue?, for tool: RemoteTool) throws(ToolFailure) {
        let known = tool.definition(machine: "", folder: "")["inputSchema"]?["properties"]?.objectValue?.keys
        try self.init(value, known: Set(known ?? [:].keys))
    }

    func string(_ name: String) throws(ToolFailure) -> String {
        guard let text = try optionalString(name) else { throw ToolFailure("\(name) is missing.") }
        return text
    }

    func optionalString(_ name: String) throws(ToolFailure) -> String? {
        guard let value = values[name] else { return nil }
        guard let text = value.stringValue else { throw ToolFailure("\(name) has to be a string.") }
        return text
    }

    func int(_ name: String) throws(ToolFailure) -> Int? {
        guard let value = values[name] else { return nil }
        guard let number = value.intValue ?? value.stringValue.flatMap({ Int($0) }), (0...1_000_000_000).contains(number) else {
            throw ToolFailure("\(name) has to be a whole number, zero or more.")
        }
        return number
    }

    func bool(_ name: String) throws(ToolFailure) -> Bool? {
        guard let value = values[name] else { return nil }
        guard let flag = value.boolValue ?? value.stringValue.flatMap({ Bool($0) }) else { throw ToolFailure("\(name) has to be true or false.") }
        return flag
    }
}

/// Carries out the tools. Everything ends in a program on the machine; nothing in here opens a file.
final class RemoteTools: Sendable {
    /// Enough for a source file of any sane size. A file is held in memory a few times over.
    static let fileLimit = 8 << 20
    private static let readLimit = 100_000
    private static let imageLimit = 3 << 20
    private static let listLimit = 16 << 20

    let commands: any RemoteCommands
    let folder: String
    private let background: BackgroundCommands
    /// Checksum and size of the files Claude has seen, as the machine reported them.
    private let seen = Mutex<[String: String]>([:])

    init(commands: any RemoteCommands, folder: String) {
        self.commands = commands
        self.folder = folder
        background = BackgroundCommands(commands)
    }

    /// The ids of the commands that run in the background, with every change.
    var backgroundCommands: AsyncStream<[String]> { background.running }

    func stop() { background.stopAll() }

    /// `onProgress` gets the last line of a running command now and then.
    func call(_ name: String, _ arguments: JSONValue?, onProgress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> ToolResult {
        guard let tool = RemoteTool(rawValue: name) else { return ToolResult(text: "There is no tool \(ToolText.line(name, limit: 40)).", isError: true) }
        do {
            let arguments = try ToolArguments(arguments, for: tool)
            switch tool {
            case .bash: return try await bash(arguments, onProgress)
            case .read: return try await read(arguments)
            case .edit: return try await edit(arguments)
            case .write: return try await write(arguments)
            case .glob: return try await glob(arguments)
            case .grep: return try await grep(arguments)
            case .list: return try await list(arguments)
            case .taskOutput: return try await background.output(arguments)
            case .taskStop: return try background.stop(arguments)
            }
        } catch let failure as ToolFailure {
            return ToolResult(text: failure.message, isError: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return ToolResult(text: "The machine could not be asked, and it may or may not have done this: \(ToolText.line(error.localizedDescription))", isError: true)
        }
    }

    // MARK: Paths

    private func path(_ text: String) throws(ToolFailure) -> String {
        guard !text.isEmpty else { throw ToolFailure("The path is empty.") }
        guard !text.utf8.contains(0) else { throw ToolFailure("The path contains a NUL.") }
        if text.hasPrefix("/") || text == "~" || text.hasPrefix("~/") { return text }
        if text == "." { return folder }
        return (folder == "/" ? "" : folder) + "/" + text
    }

    /// Whether the call only concerns what is in the project folder, going by the path as it is written.
    /// Where links lead only the machine knows, and the scripts look at that.
    func staysInProject(_ tool: RemoteTool, _ arguments: JSONValue?) -> Bool {
        guard let arguments = try? ToolArguments(arguments, for: tool) else { return false }
        let place: String?
        switch tool {
        case .read, .edit, .write: place = try? path(arguments.string("file_path"))
        case .glob: place = try? globPlace(arguments).folder
        case .grep, .list: place = try? path(arguments.optionalString("path") ?? ".")
        case .taskOutput: return true
        case .bash, .taskStop: return false
        }
        return place.map(isInProject) ?? false
    }

    private func isInProject(_ path: String) -> Bool {
        // `~` can be anywhere.
        path.hasPrefix("/") && Self.parts(path).starts(with: Self.parts(folder))
    }

    private static func parts(_ path: String) -> [Substring] {
        path.split(separator: "/").reduce(into: []) { parts, name in
            switch name {
            case ".": break
            case "..": _ = parts.popLast()
            default: parts.append(name)
            }
        }
    }

    /// Whether an edit is in a place where it could make other programs run something, which Claude's own
    /// tools ask about in every mode.
    func touchesProtectedPlace(_ tool: RemoteTool, _ arguments: JSONValue?) -> Bool {
        guard let path = try? path(ToolArguments(arguments, for: tool).string("file_path")) else { return false }
        return isProtected(path)
    }

    private func isProtected(_ path: String) -> Bool {
        // A worktree can be in `.claude` itself.
        let names = Self.parts(path).dropFirst(isInProject(path) ? Self.parts(folder).count : 0)
        return names.contains { name in
            // A Mac takes `.GIT` for `.git`, and some other letters for those of ASCII, too.
            ToolScripts.protectedNames.contains(name.lowercased()) || name.hasPrefix(".") && !name.utf8.allSatisfy { $0 < 0x80 }
        }
    }

    /// The folder a script must not be led out of by a link, or nothing when the path itself says that it
    /// leads elsewhere.
    private func confinement(of path: String) -> String { isInProject(path) ? folder : "" }

    private func run(_ script: String, _ arguments: [String], stdin: Data = Data(), limit: Int) async throws -> (status: Int32, stdout: Data, stderr: String) {
        let output = Mutex((stdout: Data(), stderr: Data()))
        let status = try await commands.run(ToolScripts.argv(script, arguments), stdin: stdin) { stream, bytes in
            // The scripts keep to the limit by themselves. The machine may run something else.
            output.withLock { output in
                switch stream {
                case .stdout: output.stdout.append(bytes.prefix(limit + 4096 - output.stdout.count))
                case .stderr: output.stderr.append(bytes.prefix(4096 - output.stderr.count))
                }
            }
        }
        try Task.checkCancellation()
        let (stdout, stderr) = output.withLock { $0 }
        return (status, stdout, ToolText.line(String(decoding: stderr, as: UTF8.self), limit: 1000))
    }

    private func failure(_ status: Int32, _ stderr: String, _ path: String) -> ToolFailure {
        let name = ToolText.name(Data(path.utf8))
        return switch ToolScripts.Exit(rawValue: status) {
        case .missing: ToolFailure("\(name) does not exist on the machine. Relative paths start in \(folder).")
        case .folder: ToolFailure("\(name) is a folder.")
        case .special: ToolFailure("\(name) is not a regular file or not a folder, whichever this needs.")
        case .denied: ToolFailure("Permission denied: \(name)")
        case .unread: ToolFailure("\(name) already exists and has not been read yet. Read it first.")
        case .changed: ToolFailure("\(name) has changed since it was read. Read it again.")
        case .outside: ToolFailure("\(name) is a link, or behind one, that leads out of the project to \(stderr). Nothing was done. Give that path if you need it.")
        case .protected: ToolFailure("\(name) is a link, or behind one, that leads to \(stderr), where the user is asked about every change. Nothing was done. Give that path if you need it.")
        case .incomplete: ToolFailure("The content did not arrive completely, so \(name) was left as it was.")
        default: ToolFailure(stderr.isEmpty ? "Failed with exit code \(status): \(name)" : stderr)
        }
    }

    // MARK: Bash

    private func bash(_ arguments: ToolArguments, _ onProgress: @escaping @Sendable (String) async -> Void) async throws -> ToolResult {
        let command = try arguments.string("command")
        guard !command.utf8.contains(0) else { throw ToolFailure("The command contains a NUL.") }
        // Linux takes no argument longer than this, and the shell gets the command as one.
        guard command.utf8.count < 128 << 10 else { throw ToolFailure("The command is too long. Write a script with Write and run that.") }
        let folder = try path(try arguments.optionalString("cwd") ?? ".")
        let timeout = min(try arguments.int("timeout") ?? 120_000, 600_000)
        if try arguments.bool("run_in_background") == true {
            let id = try background.start(command, in: folder)
            return ToolResult(text: "Running in the background with the id \(id).")
        }

        let run = CommandRun()
        let progress = Task {
            while true {
                try await Task.sleep(for: .seconds(1))
                await onProgress(run.lastLine)
            }
        }
        defer { progress.cancel() }
        let isInTime = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await run.run(command, in: folder, with: self.commands)
                return true
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(timeout))
                return false
            }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        guard isInTime else { return ToolResult(text: "Stopped after \(timeout) ms.\n" + run.text, isError: true) }
        return run.result
    }

    // MARK: Files

    private func read(_ arguments: ToolArguments) async throws -> ToolResult {
        let path = try path(try arguments.string("file_path"))
        if Self.imageExtensions.contains((path as NSString).pathExtension.lowercased()) { return try await image(path) }
        let first = max(try arguments.int("offset") ?? 1, 1)
        let count = min(max(try arguments.int("limit") ?? 2000, 1), 2000)
        let answer = try await run(ToolScripts.read, [confinement(of: path), path, String(first), String(count), String(Self.readLimit + 1)], limit: Self.readLimit + 1)
        guard answer.status == 0 else { throw failure(answer.status, answer.stderr, path) }
        var (state, total, content) = try Self.header(answer.stdout)
        guard !content.contains(0) else { throw ToolFailure("\(ToolText.name(Data(path.utf8))) is a binary file. Look at it with a command that knows its format.") }
        remember(path, state)

        guard !state.hasSuffix(" 0") else { return ToolResult(text: "The file exists and is empty.") }
        guard !content.isEmpty else { return ToolResult(text: "The file has only \(total) lines, fewer than the offset.") }
        // One byte more than the limit came, so the last line is a part of one. It belongs to the next
        // page, unless there is nothing else to show.
        var isPart = content.count > Self.readLimit
        if isPart, let end = content.lastIndex(of: 0x0A) {
            content = content[...end]
            isPart = false
        }
        var lines = content.split(separator: 0x0A, omittingEmptySubsequences: false)
        if content.last == 0x0A { lines.removeLast() }

        var text = ""
        var shown = 0
        for line in lines {
            var visible = ToolText.visible(String(decoding: line.last == 0x0D ? line.dropLast() : line, as: UTF8.self))
            if visible.count > 2000 || isPart { visible = visible.prefix(2000) + "... [line cut here]" }
            let numbered = "\(first + shown)\t\(visible)\n"
            guard text.utf8.count + numbered.utf8.count <= Self.readLimit || shown == 0 else { break }
            text += numbered
            shown += 1
        }
        let next = first + shown
        if next <= total { text += "\n[Lines \(first) to \(next - 1) of \(total). Go on with offset \(next).]" }
        return ToolResult(text: text)
    }

    private static let imageExtensions: Set = ["png", "jpg", "jpeg", "gif", "webp"]

    /// By the content. The API refuses an image that is not what it is said to be.
    private static func imageType(_ content: Data) -> String? {
        if content.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if content.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if content.starts(with: "GIF8".utf8) { return "image/gif" }
        // Sound and video come in RIFF as well.
        if content.starts(with: "RIFF".utf8), content.dropFirst(8).starts(with: "WEBP".utf8) { return "image/webp" }
        return nil
    }

    private func image(_ path: String) async throws -> ToolResult {
        let content = try await fetch(path, limit: Self.imageLimit).content
        guard let type = Self.imageType(content) else { throw ToolFailure("\(ToolText.name(Data(path.utf8))) does not contain an image.") }
        return ToolResult(image: (type, content))
    }

    private func write(_ arguments: ToolArguments) async throws -> ToolResult {
        let path = try path(try arguments.string("file_path"))
        let content = Data(try arguments.string("content").utf8)
        let known = seen.withLock { $0[path] }
        try await store(content, at: path, over: known)
        return ToolResult(text: "\(known == nil ? "Created" : "Replaced") \(ToolText.name(Data(path.utf8))), \(content.count) bytes.")
    }

    private func edit(_ arguments: ToolArguments) async throws -> ToolResult {
        let path = try path(try arguments.string("file_path"))
        var old = Data(try arguments.string("old_string").utf8)
        var new = Data(try arguments.string("new_string").utf8)
        guard old != new else { throw ToolFailure("old_string and new_string are the same.") }
        guard !old.isEmpty else { throw ToolFailure("old_string is empty. Use Write to create a file.") }

        let file = try await fetch(path, limit: Self.fileLimit)
        // On bytes, so that a file in another encoding or with broken text comes through unchanged
        // everywhere else.
        var matches = Self.matches(of: old, in: file.content)
        if matches.isEmpty, file.content.contains(0x0D), old.contains(0x0A) || new.contains(0x0A) {
            // Read shows Windows line ends as plain ones.
            (old, new) = (Self.withWindowsBreaks(old), Self.withWindowsBreaks(new))
            matches = Self.matches(of: old, in: file.content)
        } else if new.contains(0x0A), !new.contains(0x0D), Self.hasOnlyWindowsBreaks(file.content) {
            new = Self.withWindowsBreaks(new)
        }
        let name = ToolText.name(Data(path.utf8))
        guard !matches.isEmpty else { throw ToolFailure("old_string is not in \(name). Nothing was changed. Read the file and copy the text exactly.") }
        guard try matches.count == 1 || arguments.bool("replace_all") == true else {
            throw ToolFailure("old_string is in \(name) \(matches.count) times. Nothing was changed. Give more of the text around the one you mean, or set replace_all.")
        }
        guard file.content.count + matches.count * (new.count - old.count) <= Self.fileLimit else { throw ToolFailure("The file would become too large.") }

        var result = Data()
        var position = file.content.startIndex
        for match in matches {
            result.append(file.content[position..<match.lowerBound])
            result.append(new)
            position = match.upperBound
        }
        result.append(file.content[position...])
        try await store(result, at: path, over: file.state)
        return ToolResult(text: matches.count == 1 ? "Edited \(name)." : "Edited \(name) in \(matches.count) places.")
    }

    private static func matches(of text: Data, in content: Data) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = content.startIndex
        while let match = content.range(of: text, in: start..<content.endIndex) {
            result.append(match)
            start = match.upperBound
        }
        return result
    }

    private static func withWindowsBreaks(_ text: Data) -> Data {
        var result = Data()
        var last: UInt8 = 0
        for byte in text {
            if byte == 0x0A, last != 0x0D { result.append(0x0D) }
            result.append(byte)
            last = byte
        }
        return result
    }

    private static func hasOnlyWindowsBreaks(_ content: Data) -> Bool {
        content.contains(0x0D) && withWindowsBreaks(content) == content
    }

    private func fetch(_ path: String, limit: Int) async throws -> (state: String, content: Data) {
        let answer = try await run(ToolScripts.fetch, [confinement(of: path), path, String(limit)], limit: limit)
        guard answer.status == 0 else { throw failure(answer.status, answer.stderr, path) }
        let (state, _, content) = try Self.header(answer.stdout)
        guard let size = state.split(separator: " ").last.flatMap({ Int($0) }), size <= limit else {
            throw ToolFailure("\(ToolText.name(Data(path.utf8))) is larger than \(limit >> 20) MB.")
        }
        guard content.count == size else { throw ToolFailure("\(ToolText.name(Data(path.utf8))) changed while it was read. Try again.") }
        return (state, content)
    }

    /// `state` nil: the file must not exist.
    private func store(_ content: Data, at path: String, over state: String?) async throws {
        guard content.count <= Self.fileLimit else { throw ToolFailure("The content is larger than \(Self.fileLimit >> 20) MB.") }
        guard !path.hasSuffix("/") else { throw ToolFailure("The path names a folder.") }
        let answer = try await run(ToolScripts.store, [confinement(of: path), path, String(content.count), state ?? "absent", isProtected(path) ? "" : "guarded"], stdin: content, limit: 100)
        guard answer.status == 0 else {
            if answer.status == ToolScripts.Exit.changed.rawValue { seen.withLock { $0[path] = nil } }
            throw failure(answer.status, answer.stderr, path)
        }
        remember(path, String(decoding: answer.stdout, as: UTF8.self))
    }

    private func remember(_ path: String, _ state: String) {
        seen.withLock { seen in
            if seen.count >= 5000 { seen.removeAll() }
            seen[path] = state
        }
    }

    /// The first line of `read` and `fetch`: checksum and size, and the number of lines.
    private static func header(_ output: Data) throws(ToolFailure) -> (state: String, lines: Int, content: Data) {
        guard let end = output.firstIndex(of: 0x0A) else { throw ToolFailure("The machine gave no usable answer.") }
        let numbers = String(decoding: output[..<end], as: UTF8.self).split(separator: " ")
        guard numbers.count == 3, numbers.allSatisfy({ UInt64($0) != nil }), let lines = Int(numbers[2]) else { throw ToolFailure("The machine gave no usable answer.") }
        return ("\(numbers[0]) \(numbers[1])", lines, Data(output[(end + 1)...]))
    }

    private func list(_ arguments: ToolArguments) async throws -> ToolResult {
        let path = try path(try arguments.optionalString("path") ?? ".")
        let limit = 1 << 20
        let answer = try await run(ToolScripts.list, [confinement(of: path), path], limit: limit)
        guard answer.status == 0 else { throw failure(answer.status, answer.stderr, path) }
        let entries = answer.stdout.split(separator: 0)
        guard !entries.isEmpty else { return ToolResult(text: "The folder is empty.") }
        let lines = entries.map { entry in
            let name = ToolText.name(Data(entry.dropFirst()))
            return switch entry.first {
            case UInt8(ascii: "d"): name + "/"
            case UInt8(ascii: "l"): name + "@"
            default: name
            }
        }
        return ToolResult(text: Self.fitting(lines.sorted(), note: "entries").text)
    }

    // MARK: Search

    /// Relative to `path`. Nil when that is a file.
    private func files(below path: String) async throws -> (names: [Data], isCut: Bool)? {
        let answer = try await run(ToolScripts.files, [confinement(of: path), path, String(Self.listLimit)], limit: Self.listLimit)
        if answer.status == ToolScripts.Exit.special.rawValue { return nil }
        guard answer.status == 0 else { throw failure(answer.status, answer.stderr, path) }
        let isCut = answer.stdout.count >= Self.listLimit
        var names = answer.stdout.split(separator: 0)
        if isCut { _ = names.popLast() }
        // During a merge git lists a file once for every side. A repository inside of this one it lists as
        // if it were a file, and the script again with a slash.
        var known = Set(names.filter { $0.last == UInt8(ascii: "/") }.flatMap { [Data($0), Data($0.dropLast())] })
        return (names.compactMap { name in
            let name = Data(name.starts(with: "./".utf8) ? name.dropFirst(2) : name)
            return known.insert(name).inserted ? name : nil
        }, isCut)
    }

    private func globPlace(_ arguments: ToolArguments) throws(ToolFailure) -> (folder: String, pattern: String) {
        var pattern = try arguments.string("pattern")
        var folder = try path(try arguments.optionalString("path") ?? ".")
        if pattern.hasPrefix("/") || pattern.hasPrefix("~/") {
            // The part without wildcards is the folder to search.
            let parts = pattern.split(separator: "/", omittingEmptySubsequences: false)
            let fixed = parts.dropLast().prefix { !$0.contains(where: { "*?[{\\".contains($0) }) }
            folder = fixed == [""] ? "/" : fixed.joined(separator: "/")
            pattern = "/" + parts[fixed.count...].joined(separator: "/")
        }
        return (folder, pattern)
    }

    private func glob(_ arguments: ToolArguments) async throws -> ToolResult {
        let (folder, pattern) = try globPlace(arguments)
        guard let glob = Glob(pattern) else { throw ToolFailure("The pattern has too many alternatives.") }
        guard let files = try await files(below: folder) else { throw ToolFailure("\(ToolText.name(Data(folder.utf8))) is a file. Give the folder to search.") }
        var found = files.names.filter { glob.matches(String(decoding: $0, as: UTF8.self)) }
        found = try await newestFirst(found, in: folder)
        guard !found.isEmpty else { return ToolResult(text: "No files found." + (files.isCut ? " " + Self.tooManyFiles : "")) }

        let prefix = prefix(for: folder)
        var text = Self.fitting(found.prefix(100).map { ToolText.name(prefix + $0) }, note: "files").text
        if found.count > 100 { text += "\n[The first 100 of \(found.count). Use a narrower pattern or path.]" }
        if files.isCut { text += "\n[\(Self.tooManyFiles)]" }
        return ToolResult(text: text)
    }

    /// Without the files that are gone, which git still lists. In the given order when there are so
    /// many that asking for their dates takes long.
    private func newestFirst(_ names: [Data], in folder: String) async throws -> [Data] {
        guard !names.isEmpty, names.count <= 20_000 else { return names }
        let input = names.reduce(into: Data()) { $0 += Data("./".utf8) + $1 + [0] }
        let answer = try await run(ToolScripts.times, [folder], stdin: input, limit: names.count * 24)
        var lines = answer.stdout.split(separator: 0x0A)[...]
        var dated: [(name: Data, time: Int)] = []
        var rest = names[...]
        while let flags = lines.popFirst(), flags.count <= min(rest.count, lines.count) {
            for flag in flags {
                guard let name = rest.popFirst(), let time = lines.popFirst().flatMap({ Int(String(decoding: $0, as: UTF8.self)) }) else { return names }
                if flag == UInt8(ascii: "+") { dated.append((name, time)) }
            }
        }
        guard rest.isEmpty else { return names }
        return dated.enumerated().sorted { ($1.element.time, $0.offset) < ($0.element.time, $1.offset) }.map(\.element.name)
    }

    private func grep(_ arguments: ToolArguments) async throws -> ToolResult {
        let pattern = try SearchPattern(try arguments.string("pattern"))
        let place = try path(try arguments.optionalString("path") ?? ".")
        let mode = try arguments.optionalString("output_mode") ?? "files_with_matches"
        var options = ["-E"]
        if try pattern.ignoresCase || arguments.bool("-i") == true { options.append("-i") }
        switch mode {
        case "files_with_matches": options.append("-l")
        case "count": options.append("-c")
        case "content":
            if try arguments.bool("-n") != false { options.append("-n") }
            for name in ["-A", "-B", "-C"] {
                if let count = try arguments.int(name) { options += [name, String(min(count, 1000))] }
            }
        default: throw ToolFailure("output_mode has to be content, files_with_matches or count.")
        }
        options += ["-e", pattern.text]

        var globs: [GlobList] = []
        if let text = try arguments.optionalString("glob") {
            guard let glob = GlobList(text) else { throw ToolFailure("The glob has too many alternatives.") }
            globs.append(glob)
        }
        if let type = try arguments.optionalString("type") {
            guard let text = FileType.globs[type], let glob = GlobList(text) else { throw ToolFailure("The type \(ToolText.line(type, limit: 40)) is not known. Use glob instead.") }
            globs.append(glob)
        }

        let limit = 4 << 20
        guard let (results, folder, isCut) = try await search(place, options, globs, limit: limit) else {
            return ToolResult(text: globs.isEmpty ? "There are no files to search." : "No files match the glob or type, so nothing was searched.")
        }
        let prefix = prefix(for: folder)
        // The last line may then be a part of one. When it is the only one it still is a match.
        let isFull = results.count >= limit
        let end = isFull ? results.lastIndex(of: 0x0A) : nil
        var lines = results[..<(end ?? results.endIndex)].split(separator: 0x0A)
        if mode == "count" { lines.removeAll { $0.suffix(2).elementsEqual(":0".utf8) } }
        guard !lines.isEmpty else { return ToolResult(text: "No matches found." + (isCut ? " " + Self.tooManyFiles : "")) }

        let offset = try arguments.int("offset") ?? 0
        guard offset < lines.count else {
            return ToolResult(text: isFull ? "The search takes in only the first \(lines.count) results, not more than the offset. Narrow it." : "There are only \(lines.count) results, not more than the offset.")
        }
        let asked = try arguments.int("head_limit") ?? 250
        let shown = lines[offset...].prefix(asked == 0 ? lines.count : asked).map { line -> String in
            guard !line.elementsEqual("--".utf8) else { return "--" }
            // As find gives the names. git and a list from here have none like that.
            let named = line.starts(with: "./".utf8) ? line.dropFirst(2) : line
            let text = ToolText.visible(String(decoding: prefix + named.prefix(4096), as: UTF8.self))
            return text.count > 500 || named.count > 4096 ? text.prefix(500) + "... [line cut here]" : text
        }
        var (text, count) = Self.fitting(shown, note: "results")
        if offset + count < lines.count {
            text += "\n[More results follow. Go on with offset \(offset + count) or narrow the search.]"
        } else if isFull {
            text += "\n[There are more results than a search takes in. Narrow it.]"
        }
        if isCut { text += "\n[\(Self.tooManyFiles)]" }
        return ToolResult(text: text)
    }

    /// What grep prints, and the folder its names are relative to. Nil when there are no files.
    ///
    /// The names only come here when they have to be filtered. In a large project they are megabytes,
    /// each way, and Claude searches all the time.
    private func search(_ place: String, _ options: [String], _ globs: [GlobList], limit: Int) async throws -> (results: Data, folder: String, isCut: Bool)? {
        func check(_ answer: (status: Int32, stdout: Data, stderr: String)) throws(ToolFailure) {
            guard answer.status != 0 else { return }
            if answer.status == ToolScripts.Exit.badPattern.rawValue { throw ToolFailure("The pattern was not understood: \(answer.stderr)") }
            throw failure(answer.status, answer.stderr, place)
        }
        var isFile = false
        if globs.isEmpty {
            let answer = try await run(ToolScripts.searchAll, [confinement(of: place), place, String(Self.listLimit), String(limit)] + options, limit: limit)
            isFile = answer.status == ToolScripts.Exit.special.rawValue
            if !isFile, answer.status != ToolScripts.Exit.unmerged.rawValue {
                try check(answer)
                guard let end = answer.stdout.firstIndex(of: 0x0A), let size = Int(String(decoding: answer.stdout[..<end], as: UTF8.self)) else {
                    throw ToolFailure("The machine gave no usable answer.")
                }
                return size > 0 ? (Data(answer.stdout[(end + 1)...]), place, size >= Self.listLimit) : nil
            }
        }

        let folder: String
        var names: [Data]
        var isCut = false
        var links = ""
        if !isFile, let files = try await files(below: place) {
            folder = place
            isCut = files.isCut
            names = files.names.filter { name in globs.allSatisfy { $0.matches(String(decoding: name, as: UTF8.self)) } }
        } else {
            // One file, which counts whatever the filters say.
            let end = place.lastIndex(of: "/")!
            folder = end == place.startIndex ? "/" : String(place[..<end])
            names = [Data(place[place.index(after: end)...].utf8)]
            links = "all"
        }
        guard !names.isEmpty else { return nil }
        names = names.map { $0 + [0] }
        let answer = try await run(ToolScripts.search, [folder, String(limit), links] + options, stdin: Data(names.joined()), limit: limit)
        try check(answer)
        return (answer.stdout, folder, isCut)
    }

    /// What goes before a name found in `folder` to make it a path that the other tools take.
    private func prefix(for folder: String) -> Data {
        if folder == self.folder { return Data() }
        let own = self.folder == "/" ? "/" : self.folder + "/"
        let path = folder.hasSuffix("/") ? folder : folder + "/"
        return Data((path.hasPrefix(own) ? String(path.dropFirst(own.count)) : path).utf8)
    }

    private static let tooManyFiles = "There are too many files to look at all of them, so give a path."

    /// `count` is how many of the lines are in the text.
    private static func fitting(_ lines: [String], note: String) -> (text: String, count: Int) {
        var size = 0
        let shown = lines.prefix { line in
            size += line.count + 1
            return size <= ToolText.limit
        }
        let text = shown.joined(separator: "\n")
        return (shown.count == lines.count ? text : text + "\n[Only the first \(shown.count) of \(lines.count) \(note) fit.]", shown.count)
    }
}
