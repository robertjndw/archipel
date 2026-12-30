import ArchipelCore
import Foundation
import Synchronization

/// Keeps what was typed and never sent in a file while the app is closed. Not in the workspace file,
/// and only this account can read it.
public final class UnsentPromptStore: Sendable {
    public struct Contents: Equatable, Sendable {
        public var prompts: [Session.ID: UnsentPrompt]
        /// Of orchestrator runs that have not started, by run.
        public var goals: [UUID: String]

        public init(prompts: [Session.ID: UnsentPrompt] = [:], goals: [UUID: String] = [:]) {
            self.prompts = prompts
            self.goals = goals
        }

        var isEmpty: Bool { prompts.isEmpty && goals.isEmpty }

        /// Without files that are gone, such as a pasted image the system has cleared away. One on
        /// another machine can't be looked up from here and stays.
        fileprivate var withoutLostFiles: Contents {
            var contents = self
            contents.prompts = prompts.compactMapValues { prompt in
                var prompt = prompt
                prompt.attachments.removeAll { !$0.isRemote && !FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
                return prompt.isEmpty ? nil : prompt
            }
            return contents
        }
    }

    /// Versioned so a later format can tell what it is reading. By string, since JSON has no other keys.
    private struct File: Codable {
        var version = UnsentPromptStore.version
        var prompts: [String: UnsentPrompt]
        var goals: [String: String]
    }

    private struct Header: Decodable {
        var version: Int
    }

    private static let version = 1

    /// What the file held when the store was made.
    public let loaded: Contents
    private let fileURL: URL?
    /// One write after the other, so that one still on its way can't replace what a quit wrote.
    private let queue = DispatchQueue(label: "archipel.unsent-prompts", qos: .utility)
    /// What the file holds now. Nil when that isn't known.
    private let saved: Mutex<Contents?>

    /// Without a file nothing is read or written. A damaged file counts as empty and is replaced at the
    /// next change. One of another version, or one that can't be read, is left alone.
    public init(fileURL: URL?) {
        var contents: Contents?
        var file = fileURL
        do {
            if let fileURL {
                let data = try Data(contentsOf: fileURL)
                if let header = try? JSONDecoder().decode(Header.self, from: data), header.version != Self.version {
                    file = nil
                } else if let kept = try? JSONDecoder().decode(File.self, from: data) {
                    contents = Contents(prompts: Self.byID(kept.prompts), goals: Self.byID(kept.goals))
                }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            contents = Contents()
        } catch {
            file = nil
        }
        self.fileURL = file
        loaded = contents?.withoutLostFiles ?? Contents()
        saved = Mutex(contents)
    }

    /// Writes `contents` in the background, if they are not what the file holds already.
    public func save(_ contents: Contents) {
        queue.async { self.write(contents) }
    }

    /// Returns once they are written, for when the app is about to quit. False when they couldn't be.
    @discardableResult
    public func saveNow(_ contents: Contents) -> Bool {
        queue.sync { write(contents) }
    }

    @discardableResult
    private func write(_ contents: Contents) -> Bool {
        guard let fileURL else { return false }
        let contents = contents.withoutLostFiles
        return saved.withLock { saved in
            guard contents != saved else { return true }
            // Not worth an alert. The next time tries again.
            saved = nil
            do {
                if contents.isEmpty {
                    if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
                } else {
                    try Self.replace(fileURL, with: contents)
                }
                saved = contents
                return true
            } catch {
                return false
            }
        }
    }

    private static func replace(_ url: URL, with contents: Contents) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(File(prompts: byString(contents.prompts), goals: byString(contents.goals)))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not `.atomic`, which makes a file others can read until its permissions are set.
        let new = url.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: new)
        guard FileManager.default.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(new.path, url.path) == 0
        else {
            try? FileManager.default.removeItem(at: new)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func byID<Value>(_ values: [String: Value]) -> [UUID: Value] {
        Dictionary(values.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
    }

    private static func byString<Value>(_ values: [UUID: Value]) -> [String: Value] {
        Dictionary(uniqueKeysWithValues: values.map { ($0.key.uuidString, $0.value) })
    }
}
