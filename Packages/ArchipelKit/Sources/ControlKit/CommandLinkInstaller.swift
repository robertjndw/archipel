import Foundation

/// The `archipel` link in `~/.local/bin`, for terminals Archipel did not start. It points at the
/// app's stable link (`<support>/bin/archipel`) and not at the bundle, so it keeps working when the
/// app moves or updates.
public struct CommandLinkInstaller: Sendable {
    public enum Status: Equatable, Sendable {
        case notInstalled
        case installed
        /// A link to another Archipel build's stable link, such as the Dev build's. An explicit
        /// install may repoint it.
        case otherBuild(String)
        /// Something we did not create. Never replaced or removed.
        case occupied(String)
    }

    public struct Failure: LocalizedError, Equatable, Sendable {
        public var message: String
        public var errorDescription: String? { message }
    }

    public let home: URL
    /// The stable link the installed link must point at.
    public let target: URL

    public init(home: URL, target: URL) {
        self.home = home
        self.target = target
    }

    public var folder: URL { home.appending(path: ".local/bin", directoryHint: .isDirectory) }
    public var link: URL { folder.appending(path: "archipel") }

    public func status() -> Status {
        var info = stat()
        guard lstat(link.path, &info) == 0 else { return .notInstalled }
        guard info.st_mode & S_IFMT == S_IFLNK else {
            return .occupied(String(localized: "\(link.path) exists and is not a link."))
        }
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else {
            return .occupied(String(localized: "\(link.path) is a link that cannot be read."))
        }
        if destination == target.path { return .installed }
        if Self.isStableLink(destination) { return .otherBuild(destination) }
        return .occupied(String(localized: "\(link.path) points to \(destination)."))
    }

    /// Creates the folder if needed and places the link. Renaming a temporary link over the old one
    /// keeps the command from vanishing for a moment when repointing.
    public func install() throws {
        switch status() {
        case .installed: return
        case .occupied(let reason): throw Failure(message: reason)
        case .notInstalled, .otherBuild: break
        }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let temporary = folder.appending(path: ".archipel-\(UUID().uuidString)")
            try manager.createSymbolicLink(atPath: temporary.path, withDestinationPath: target.path)
            if rename(temporary.path, link.path) != 0 {
                let code = errno
                try? manager.removeItem(at: temporary)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        } catch {
            throw Failure(message: error.localizedDescription)
        }
    }

    /// Removes the link when it points at our stable link, and leaves anything else.
    public func uninstall() throws {
        switch status() {
        case .notInstalled: return
        case .installed: break
        case .otherBuild(let destination):
            throw Failure(message: String(localized: "\(link.path) belongs to another Archipel build (\(destination))."))
        case .occupied(let reason): throw Failure(message: reason)
        }
        do {
            try FileManager.default.removeItem(at: link)
        } catch {
            throw Failure(message: error.localizedDescription)
        }
    }

    /// Whether `~/.local/bin` is one of the entries of a PATH value.
    public func isOnPATH(_ path: String) -> Bool {
        let wanted = folder.standardizedFileURL.path
        return path.split(separator: ":").contains { entry in
            var entry = String(entry)
            if entry == "~" || entry.hasPrefix("~/") { entry = home.path + entry.dropFirst() }
            return URL(fileURLWithPath: entry).standardizedFileURL.path == wanted
        }
    }

    private static func isStableLink(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts.suffix(2) == ["bin", "archipel"] else { return false }
        return parts.dropLast(2).last?.hasPrefix("Archipel") == true
            && parts.dropLast(3).last == "Application Support"
    }
}
