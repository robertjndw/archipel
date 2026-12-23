import AppKit
import RemoteFolderKit
import UISupport

/// The one piece of `FileActions` the app target reaches, so `UISupport` need not be linked there.
public enum InspectorFileOpen {
    @MainActor
    public static func openOrReveal(_ urls: [URL]) {
        ExternalFileOpen.openOrReveal(urls)
    }
}

@MainActor
enum FileActions {
    /// Files that would run when opened, such as scripts, apps and installers, are shown in
    /// Finder instead; the worktree may be a clone nobody has read.
    static func open(_ urls: [URL]) {
        ExternalFileOpen.openOrReveal(urls)
    }

    static func reveal(_ urls: [URL]) {
        ExternalFileOpen.reveal(urls)
    }

    static func copy(_ strings: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(strings.joined(separator: "\n"), forType: .string)
    }

    /// Uses the Trash instead of deleting so it can be undone, same as Finder.
    static func trash(_ urls: [URL]) -> (trashed: [URL], failures: [String]) {
        var trashed: [URL] = []
        var failures: [String] = []
        for url in outermost(urls) {
            do {
                try url.requireLocal()
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                trashed.append(url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return (trashed, failures)
    }

    /// `trash` returns what it left behind. When it throws, some of it can be gone all the same, which
    /// the next listing shows.
    static func trashRemotely(_ urls: [URL], with trash: ([URL]) async throws -> [URL]) async -> (trashed: [URL], failures: [String]) {
        let items = outermost(urls)
        do {
            let left = Set(try await trash(items).map(\.pathKey))
            return (items.filter { !left.contains($0.pathKey) }, items.filter { left.contains($0.pathKey) }.map { String(localized: "\($0.lastPathComponent) is still there.") })
        } catch {
            return ([], [error.localizedDescription])
        }
    }

    /// Trashing a folder takes its contents with it, so trashing those afterwards would fail.
    nonisolated static func outermost(_ urls: [URL]) -> [URL] {
        let keys = urls.map(\.pathKey)
        return urls.filter { url in
            let key = url.pathKey
            return !keys.contains { $0 != key && key.isAtOrBelow($0) }
        }
    }
}
