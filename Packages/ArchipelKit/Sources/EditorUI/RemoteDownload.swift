import AppKit
import Foundation

/// A copy of a file on another machine for Quick Look, which only shows files of this Mac. Gone with
/// the last reference to it.
///
/// Nobody vouches for the file, so the copy can't run, is in a folder only this user can open, and
/// is quarantined like anything a browser downloads.
final class RemoteDownload: Sendable {
    static let maximumSize = 50 << 20

    /// Keeps the name, whose extension is what Quick Look goes by.
    let file: URL
    private let folder: URL

    init(_ data: Data, name: String) throws {
        folder = Self.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        file = folder.appending(path: name, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try data.write(to: file, options: .withoutOverwriting)
            var values = URLResourceValues()
            values.quarantineProperties = [
                kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String, kLSQuarantineAgentNameKey as String: "Archipel",
            ]
            var file = file
            try file.setResourceValues(values)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path(percentEncoded: false))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private static let prefix = "ArchipelRemoteFiles-"

    /// One per process, so that a copy left by a crash can be told from one that another running
    /// Archipel still shows.
    private static let folder: URL = {
        let temporary = FileManager.default.temporaryDirectory
        removeLeftovers(in: temporary)
        let folder = temporary.appending(path: prefix + String(getpid()), directoryHint: .isDirectory)
        // Quitting ends the process without a `deinit`.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            try? FileManager.default.removeItem(at: folder)
        }
        return folder
    }()

    static func removeLeftovers(in temporary: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path(percentEncoded: false))) ?? [] {
            guard name.hasPrefix(prefix), let pid = pid_t(name.dropFirst(prefix.count)), pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: temporary.appending(path: name))
        }
    }
}
