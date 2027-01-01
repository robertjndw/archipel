import Foundation

/// Saves images pasted into chats, since an attachment has to be a file.
///
/// They are kept with the app's data because the system clears the temporary folder after three days, and
/// a prompt can sit in the composer for longer. Only this account can read them.
public struct PastedImages: Sendable {
    let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// Nil when it can't be written.
    func add(_ png: Data) -> URL? {
        let files = FileManager.default
        let url = folder.appending(path: "Pasted Image \(UUID().uuidString.prefix(8)).png", directoryHint: .notDirectory)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return files.createFile(atPath: url.path(percentEncoded: false), contents: png, attributes: [.posixPermissions: 0o600]) ? url : nil
    }

    func remove(_ url: URL) {
        guard url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Sent images stay for a while: an agent that takes no images gets a link, and may open the file
    /// again later in the conversation.
    public static let shortestLife: TimeInterval = 3 * 24 * 60 * 60

    /// Deletes images that are not in `needed` and are older than `age`.
    public func removeOld(keeping needed: Set<URL>, age: TimeInterval = shortestLife, now: Date = Date()) {
        let kept = Set(needed.map(\.lastPathComponent))
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where !kept.contains(file.lastPathComponent) {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(date) > age
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
