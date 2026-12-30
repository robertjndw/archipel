import Foundation

public struct WorkspaceStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public enum LoadError: Error, Equatable {
        /// The file could not be decoded and was moved to `backup`, so the next save starts a new
        /// file without overwriting it.
        case quarantined(backup: URL)
        /// Written by a newer version of the app. The file is left in place, and must not be saved over.
        case newerSchema(Int)
    }

    /// A missing file gives the default workspace. See `LoadError` for the two cases the caller has
    /// to tell the user about; anything else thrown means the file is still there but unread.
    public func load() throws -> Workspace {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Workspace()
        }

        do {
            let decoder = Self.makeDecoder()
            let version = try decoder.decode(Header.self, from: data).schemaVersion
            // Decoding it anyway would drop whatever the newer version added, and the next save
            // would make that loss permanent.
            if version > Workspace.currentSchemaVersion { throw LoadError.newerSchema(version) }
            if version == 1 {
                return try decoder.decode(LegacyWorkspaceV1.self, from: data).migrated()
            }
            var workspace = try decoder.decode(Workspace.self, from: data)
            workspace.schemaVersion = Workspace.baseSchemaVersion
            return workspace
        } catch is DecodingError {
            throw LoadError.quarantined(backup: try quarantineCorruptFile())
        }
    }

    private struct Header: Decodable {
        var schemaVersion: Int
    }

    public func save(_ workspace: Workspace) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Self.makeEncoder().encode(workspace).write(to: fileURL, options: .atomic)
    }

    /// Whether a damaged workspace file was set aside in the last week and is still there. The user may
    /// yet put it back, so what belongs to sessions missing from the current workspace has to stay.
    public func hasRecentBackup(now: Date = Date()) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)) ?? []
        let oldest = now.addingTimeInterval(-7 * 24 * 60 * 60)
        return names.contains { name in
            guard name.hasPrefix(backupPrefix), name.hasSuffix(".\(fileURL.pathExtension)"),
                  let stamp = Double(name.dropFirst(backupPrefix.count).dropLast(fileURL.pathExtension.count + 1))
            else { return false }
            return Date(timeIntervalSince1970: stamp / 1000) > oldest
        }
    }

    private var backupPrefix: String { fileURL.deletingPathExtension().lastPathComponent + ".corrupt-" }

    // Moved rather than deleted: the next save would otherwise overwrite the user's only copy.
    private func quarantineCorruptFile() throws -> URL {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let target = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(backupPrefix)\(stamp).\(fileURL.pathExtension)")
        try FileManager.default.moveItem(at: fileURL, to: target)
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
