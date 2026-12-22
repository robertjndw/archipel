import Foundation
import RemoteFolderKit

/// Persists each run in its own file, `<root>/<run-id>/run.json`.
///
/// Runs are kept out of the workspace file for two reasons: a damaged run must never make the
/// workspace unreadable, and a run changes far more often than the workspace does.
public struct RunStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public enum LoadError: Error, Equatable {
        case missing
        /// Written by a newer version of the app. The file is left untouched, and must not be saved over.
        case newerFormat(Int)
        /// The file could not be decoded and was moved to `backup`, so the next save starts a new
        /// file without overwriting it.
        case damaged(backup: URL)
    }

    public func directory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func fileURL(for id: UUID) -> URL {
        directory(for: id).appendingPathComponent("run.json")
    }

    public func load(_ id: UUID) throws -> OrchestratorRun {
        let url = fileURL(for: id)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw LoadError.missing
        }

        do {
            let decoder = Self.makeDecoder()
            let version = try decoder.decode(Header.self, from: data).formatVersion
            // Decoding it anyway would drop whatever the newer version added, and the next save
            // would make that loss permanent.
            if version > OrchestratorRun.currentFormatVersion { throw LoadError.newerFormat(version) }
            var run = try decoder.decode(OrchestratorRun.self, from: data)
            run.formatVersion = OrchestratorRun.baseFormatVersion
            return run
        } catch is DecodingError {
            throw LoadError.damaged(backup: try quarantine(url))
        }
    }

    private struct Header: Decodable {
        var formatVersion: Int
    }

    public func save(_ run: OrchestratorRun) throws {
        var run = run
        // Decided at each save rather than stored, as with the workspace's.
        if run.workspaceRoot?.isRemote == true { run.formatVersion = max(run.formatVersion, OrchestratorRun.remoteFormatVersion) }
        let dir = directory(for: run.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.makeEncoder().encode(run).write(to: fileURL(for: run.id), options: .atomic)
    }

    public func delete(_ id: UUID) throws {
        do {
            try FileManager.default.removeItem(at: directory(for: id))
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    public func storedRunIDs() throws -> [UUID] {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return entries.compactMap { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            return UUID(uuidString: url.lastPathComponent)
        }
    }

    /// Removes run folders the workspace no longer refers to, and returns the IDs it removed.
    @discardableResult
    public func removeOrphans(keeping ids: Set<UUID>) throws -> [UUID] {
        var removed: [UUID] = []
        for id in try storedRunIDs() where !ids.contains(id) {
            try delete(id)
            removed.append(id)
        }
        return removed
    }

    // Moved rather than deleted: the next save would otherwise overwrite the user's only copy.
    private func quarantine(_ url: URL) throws -> URL {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let name = url.deletingPathExtension().lastPathComponent
        let target = url
            .deletingLastPathComponent()
            .appendingPathComponent("\(name).corrupt-\(stamp).\(url.pathExtension)")
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
