import Foundation
import RemoteFolderKit

/// A real folder on this Mac, and the URL of the folder at the same path on another machine. Code
/// that drops the machine from the URL finds the real one, which is the mistake to test for.
public final class RemoteDecoy: Sendable {
    public let local: URL
    public let remote: URL
    /// `local` holds this file.
    public static let fileName = "decoy.txt"
    public static let contents = "on this Mac\n"

    public init() throws {
        // git and FSEvents report real paths, so the temp folder is resolved up front.
        let temporary = realpath(FileManager.default.temporaryDirectory.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? NSTemporaryDirectory()
        local = URL(filePath: temporary, directoryHint: .isDirectory)
            .appending(path: "RemoteDecoy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try Data(Self.contents.utf8).write(to: local.appending(path: Self.fileName))
        guard let path = RemotePath(machine: UUID(), absolutePath: local.path(percentEncoded: false)) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        remote = path.url(isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: local)
    }

    /// Every item in the folder with its inode, times and contents. Equal before and after means
    /// nothing in it was written, replaced, added or removed.
    public func snapshot() throws -> [String] {
        let path = local.path(percentEncoded: false)
        return try ([""] + FileManager.default.subpathsOfDirectory(atPath: path).sorted()).map { name in
            var info = stat()
            guard lstat(path + name, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            let data = FileManager.default.contents(atPath: path + name)?.base64EncodedString() ?? ""
            return "\(name) \(info.st_ino) \(info.st_size) \(info.st_mtimespec) \(info.st_ctimespec) \(data)"
        }
    }
}
