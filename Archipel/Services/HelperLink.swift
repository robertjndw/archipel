import Foundation

/// A stable path to one of the bundled helpers, in the support directory's `bin` folder.
///
/// Anything that stores a helper's path, or a hash of it, needs one that survives moving or
/// updating the app: hook entries in a config the user owns (`AgentAdapter.userSettingsHooks`),
/// the trust an agent records for a hook by its command line (`hookTrustToken(link:)`), and a
/// link to the `archipel` command that the user keeps on their own PATH.
nonisolated struct HelperLink {
    static let hookName = "archipel-hook"
    /// What users type. The helper in the bundle has another name, see the `archipel-cli` target.
    static let commandLineName = "archipel"

    let url: URL
    let bundledHelper: URL

    init(supportDirectory: URL, bundledHelper: URL, name: String = HelperLink.hookName) {
        url = Self.binDirectory(in: supportDirectory).appending(path: name)
        self.bundledHelper = bundledHelper
    }

    static func binDirectory(in supportDirectory: URL) -> URL {
        supportDirectory.appending(path: "bin", directoryHint: .isDirectory)
    }

    /// Creates or repoints the link. Renaming a temporary link over it is atomic, so an agent that
    /// is running a hook never finds the helper missing.
    func refresh() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? manager.destinationOfSymbolicLink(atPath: url.path)) == bundledHelper.path { return }

        let temporary = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString)")
        try manager.createSymbolicLink(atPath: temporary.path, withDestinationPath: bundledHelper.path)
        if rename(temporary.path, url.path) != 0 {
            let code = errno
            try? manager.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
