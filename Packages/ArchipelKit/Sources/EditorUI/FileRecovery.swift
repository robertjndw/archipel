import CryptoKit
import Foundation

/// Copies of the unsaved text of open files, in case of a crash or a power loss. One small file per open
/// file, readable only by this account.
///
/// A copy is written after a pause in typing and removed when the file is saved, discarded or closed.
/// `FileDocumentStore.restoreUnsaved` opens the ones that are still there at the next start.
public final class FileRecovery: Sendable {
    struct Copy: Codable, Equatable, Sendable {
        /// Versioned so a later format can tell what it is reading.
        private(set) var version = 1
        /// The path the file was opened by, and the file it led to.
        var url: URL
        var fileURL: URL
        var text: String
        /// Of the version the edits were made to, nil when there was none to compare with.
        var originalDigest: String?
        private var encoding: UInt
        private var hasBOM: Bool
        private var lineEnding: TextFileFormat.LineEnding

        /// How a save would write the text.
        var format: TextFileFormat {
            TextFileFormat(encoding: String.Encoding(rawValue: encoding), hasBOM: hasBOM, lineEnding: lineEnding)
        }

        init(url: URL, fileURL: URL, text: String, originalDigest: String? = nil, format: TextFileFormat) {
            self.url = url
            self.fileURL = fileURL
            self.text = text
            self.originalDigest = originalDigest
            encoding = format.encoding.rawValue
            hasBOM = format.hasBOM
            lineEnding = format.lineEnding
        }
    }

    private let folder: URL
    /// Serial, so that a copy that is still being written can't come back after its removal.
    private let queue = DispatchQueue(label: "archipel.file-recovery", qos: .utility)

    public init(folder: URL) {
        self.folder = folder
    }

    /// Hashes the bytes, because equal strings can still differ in how an accent is written.
    static func digest(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `original` is the version the edits were made to. Its digest is computed here, off the main thread.
    func keep(_ copy: Copy, original: String? = nil) {
        queue.async { self.write(copy, original: original) }
    }

    /// Waits for the write and returns whether it worked. For use right before the file itself is overwritten.
    func keepNow(_ copy: Copy, original: String? = nil) -> Bool {
        queue.sync { write(copy, original: original) }
    }

    func remove(_ fileURL: URL) {
        queue.async { try? FileManager.default.removeItem(at: self.location(of: fileURL)) }
    }

    /// Waits for all earlier writes and removals.
    func finish() {
        queue.sync {}
    }

    /// The copies an earlier run left behind. One that can't be read is left where it is.
    func copies() -> [Copy] {
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.pathExtension == "json" }.compactMap { file in
                guard let data = try? Data(contentsOf: file), let copy = try? JSONDecoder().decode(Copy.self, from: data), copy.version == 1 else { return nil }
                return copy
            }.sorted { $0.fileURL.absoluteString < $1.fileURL.absoluteString }
        }
    }

    private func location(of fileURL: URL) -> URL {
        folder.appending(path: Self.digest(of: fileURL.absoluteString) + ".json")
    }

    /// Fails silently, since an error about the copy would only interrupt someone who is typing.
    @discardableResult
    private func write(_ copy: Copy, original: String?) -> Bool {
        var copy = copy
        if let original { copy.originalDigest = Self.digest(of: original) }
        guard let data = try? JSONEncoder().encode(copy) else { return false }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Not `.atomic`, which makes a file others can read until its permissions are set.
        let location = location(of: copy.fileURL)
        let new = location.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: new)
        guard FileManager.default.createFile(atPath: new.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
        do {
            let file = try FileHandle(forWritingTo: new)
            defer { try? file.close() }
            try file.write(contentsOf: data)
            // Without this, a power loss could leave an empty file under the new name.
            try file.synchronize()
            guard rename(new.path, location.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            try? FileManager.default.removeItem(at: new)
            return false
        }
    }
}
