import Foundation

/// A conversation as an agent's own files describe it.
public struct LocalConversation: Equatable, Sendable {
    /// The id the agent's CLI resumes it by.
    public var id: String
    /// Nil when the files give it no name.
    public var title: String?
    public var updatedAt: Date?

    public init(id: String, title: String?, updatedAt: Date?) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
    }
}

/// Lists an agent's conversations from where its CLI keeps them, without starting anything, so
/// someone who only ever uses the CLI needs nothing installed to see what they did before.
public struct LocalConversations: Sendable {
    /// The conversations started in `folder`, in no particular order, or nil when the files cannot
    /// say and the agent has to be asked instead. `environment` is the user's login shell
    /// environment laid over the app's own, since the agent's folder can be set there. Reads
    /// files, so keep it off the main actor.
    public var list: @Sendable (_ folder: String, _ environment: [String: String], _ home: URL) -> [LocalConversation]?

    /// The file of the conversation `id` started in `folder`, or nil when there is none.
    public var file: @Sendable (_ id: String, _ folder: String, _ environment: [String: String], _ home: URL) -> URL?

    public init(
        list: @escaping @Sendable (_ folder: String, _ environment: [String: String], _ home: URL) -> [LocalConversation]?,
        file: @escaping @Sendable (_ id: String, _ folder: String, _ environment: [String: String], _ home: URL) -> URL? = { _, _, _, _ in nil }
    ) {
        self.list = list
        self.file = file
    }
}

/// Claude Code's conversations, read from its transcripts: one JSONL file per conversation, named
/// after the conversation's id, in a folder per project under `projects` in Claude's config
/// directory. None of this is documented, so everything here is read leniently: a file that
/// stopped making sense is still a conversation, only without a title.
enum ClaudeConversations {
    static let reader = LocalConversations(
        list: { folder, environment, home in
            list(folder: folder, configDirectory: environment[ClaudeUserHooks.configDirectoryVariable], home: home)
        },
        file: { id, folder, environment, home in
            guard AgentSessionID.isUUID(id) else { return nil }
            return directories(folder: folder, configDirectory: environment[ClaudeUserHooks.configDirectoryVariable], home: home)?
                .lazy.map { $0.appending(path: id + ".jsonl") }
                .first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        }
    )

    /// Claude cuts longer folder names short and ends them in a hash of the path, which is not
    /// worth guessing at.
    static let longestFolderName = 200
    /// Transcripts run to many megabytes. The title is written again as the conversation goes on,
    /// so it is near the end, and the first prompt, the fallback, is near the start.
    static let scannedBytes = 256 << 10
    static let longestTitle = 200

    static func list(folder: String, configDirectory: String?, home: URL) -> [LocalConversation]? {
        guard let directories = directories(folder: folder, configDirectory: configDirectory, home: home) else { return nil }
        var found: [String: LocalConversation] = [:]
        for directory in directories {
            for conversation in conversations(in: directory) where found[conversation.id] == nil {
                found[conversation.id] = conversation
            }
        }
        return Array(found.values)
    }

    /// The folders Claude may keep `folder`'s conversations in, or nil when the name can't be
    /// worked out.
    private static func directories(folder: String, configDirectory: String?, home: URL) -> [URL]? {
        let root = configDirectory.flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
            ?? home.appending(path: ".claude", directoryHint: .isDirectory)
        // Claude files a conversation under the folder as it sees it, with symlinks resolved,
        // which is not always how the worktree is spelled here (`/tmp` and `/private/tmp`).
        let spellings = Set([folder, URL(filePath: folder).resolvingSymlinksInPath().path(percentEncoded: false)])
        var directories: [URL] = []
        for spelling in spellings {
            guard let name = projectFolderName(for: spelling) else { return nil }
            directories.append(root.appending(path: "projects").appending(path: name, directoryHint: .isDirectory))
        }
        return directories
    }

    /// The folder's path with everything but ASCII letters and digits turned into a hyphen. Nil
    /// for a path long enough that Claude names its folder some other way.
    static func projectFolderName(for folder: String) -> String? {
        let trimmed = folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        let name = String(trimmed.unicodeScalars.map { scalar -> Character in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9": Character(scalar)
            default: "-"
            }
        })
        return name.utf16.count <= longestFolderName ? name : nil
    }

    private static func conversations(in directory: URL) -> [LocalConversation] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return [] }
        return files.compactMap { file in
            let id = file.deletingPathExtension().lastPathComponent
            // Subagents get transcripts of their own next to the conversations', under other names.
            guard file.pathExtension == "jsonl", AgentSessionID.isUUID(id) else { return nil }
            let values = try? file.resourceValues(forKeys: keys)
            let stamp = Stamp(size: values?.fileSize ?? 0, modified: values?.contentModificationDate)
            return LocalConversation(id: id, title: titles.title(of: file, stamp: stamp), updatedAt: stamp.modified)
        }
    }

    // MARK: Titles

    /// The name the user gave the conversation, else the one Claude wrote for it, else its first
    /// prompt, which is the order Claude's own list goes by.
    static func title(inTail tail: Data, head: Data) -> String? {
        var generated: String?
        // Newest first. A read can start mid-line; that line fails to parse and is skipped.
        for line in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            // Cheap check first: most lines are messages and some are huge.
            guard line.range(of: Data(#"-title""#.utf8)) != nil,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            switch object["type"] as? String {
            case "custom-title":
                if let title = cleaned(object["customTitle"] as? String) { return title }
            case "ai-title":
                if generated == nil { generated = cleaned(object["aiTitle"] as? String) }
            default:
                break
            }
        }
        return generated ?? firstPrompt(inHead: head)
    }

    private static func firstPrompt(inHead head: Data) -> String? {
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: Data(#""type":"user""#.utf8)) != nil,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "user",
                  object["isSidechain"] as? Bool != true,
                  // The body of a slash command or a skill, which the user never typed.
                  object["isMeta"] as? Bool != true,
                  let message = object["message"] as? [String: Any]
            else { continue }
            let texts: [String] = if let text = message["content"] as? String {
                [text]
            } else {
                (message["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            }
            for text in texts {
                // A slash command is written as tags around its name, and so is what it printed.
                if let command = text.firstMatch(of: /<command-name>([^<]+)<\/command-name>/) {
                    if let title = cleaned(String(command.1)) { return title }
                } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<"), let title = cleaned(text) {
                    return title
                }
            }
        }
        return nil
    }

    /// One line of sensible length, or nil when nothing is left of it.
    private static func cleaned(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > longestTitle ? String(line.prefix(longestTitle)) + "\u{2026}" : line
    }

    // MARK: Reading

    struct Stamp: Equatable {
        var size: Int
        var modified: Date?
    }

    /// Transcripts only change while their conversation runs, and a project can hold hundreds, so
    /// a file is read again only when it has changed since the last look.
    private static let titles = TitleCache()

    final class TitleCache: @unchecked Sendable {
        private let lock = NSLock()
        private var known: [String: (stamp: Stamp, title: String?)] = [:]

        func title(of file: URL, stamp: Stamp) -> String? {
            let path = file.path(percentEncoded: false)
            lock.lock()
            let cached = known[path]
            lock.unlock()
            if let cached, cached.stamp == stamp { return cached.title }
            let title = ClaudeConversations.readTitle(of: file)
            lock.lock()
            known[path] = (stamp, title)
            lock.unlock()
            return title
        }
    }

    static func readTitle(of file: URL) -> String? {
        guard let tail = FileTail.read(of: file, maxBytes: scannedBytes) else { return nil }
        // A file that fits in the tail was read whole.
        let head = tail.count < scannedBytes ? tail : (fileHead(of: file) ?? Data())
        return title(inTail: tail, head: head)
    }

    private static func fileHead(of file: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: scannedBytes)
    }
}
