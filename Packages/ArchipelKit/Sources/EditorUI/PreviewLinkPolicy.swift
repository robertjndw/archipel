import AppKit
import RemoteFolderKit

/// What to do with a link clicked in a Markdown preview. The Markdown can come from a repository
/// nobody has read, and a URL scheme can do far more than show a page: run a shortcut, mount a
/// share, start a connection. The decisions live here, free of windows and alerts, so they can
/// be tested; the app only carries them out.
public enum PreviewLinkPolicy {
    /// True for the schemes that only show something the user then acts on: a web page, or a mail
    /// draft that still has to be sent. Anything else should be confirmed with its destination
    /// in view before it goes to the system.
    public static func opensWithoutAsking(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "mailto"].contains(scheme)
    }

    // MARK: Where a link goes

    public enum Action: Equatable, Sendable {
        /// A file or folder inside the worktree, as the link named it.
        case file(URL)
        /// A file or folder somewhere else, with symlinks followed up to any automount or
        /// network location, which is named but not looked up. Ask before showing it.
        case fileOutsideRoot(URL)
        case web(URL)
        /// Goes to the system without a question: a mail draft.
        case system(URL)
        /// Any other scheme. Ask, naming the app that would get it.
        case confirm(URL)
        case ignore
    }

    /// `root` is the worktree the previewed document belongs to. Without one every file counts
    /// as outside.
    public static func action(for link: URL, root: URL?) -> Action {
        guard let scheme = link.scheme?.lowercased() else { return .ignore }
        if link.isRemote || (root?.isRemote == true && link.isFileURL) { return remoteAction(for: link, root: root) }
        switch scheme {
        case "file":
            // A file URL with a host names a file on another machine. Opening its path here
            // would show a local file the link did not point at.
            guard [nil, "", "localhost"].contains(link.host()?.lowercased()) else { return .ignore }
            if let root, PreviewScheme.isInside(link, root: root) { return .file(link) }
            let destination = PreviewScheme.destination(of: link).path
            guard destination.hasPrefix("/") else { return .ignore }
            return .fileOutsideRoot(URL(filePath: destination))
        case "http", "https":
            return link.host()?.isEmpty == false ? .web(link) : .ignore
        case "mailto":
            return .system(link)
        case PreviewScheme.name:
            return .ignore
        default:
            return HTMLSanitizer.scriptSchemes.contains(scheme) ? .ignore : .confirm(link)
        }
    }

    /// A file link in a document from another machine means a file there. Where symlinks lead can't
    /// be told without asking, so a link inside the worktree counts as inside; the machine follows it
    /// when the file is opened. No document gets to name a file on a machine it isn't from.
    private static func remoteAction(for link: URL, root: URL?) -> Action {
        guard let root = root.flatMap({ RemotePath($0) }), [nil, "", "localhost"].contains(link.host()?.lowercased()) || !link.isFileURL,
              let file = PreviewScheme.remotePlace(ofPath: link.path(percentEncoded: false), on: root.machine)
        else { return .ignore }
        let url = file.url(isDirectory: false)
        return SafeFileLookup.isPath(file.absolutePath, inside: root.absolutePath) ? .file(url) : .fileOutsideRoot(url)
    }

    // MARK: Links of a page in a web tab

    public enum PageAction: Equatable, Sendable {
        /// WebKit can load it: another page, a script, something the page made itself.
        case load
        /// Goes to the system without a question: a mail draft.
        case system(URL)
        /// A link to another app. Ask, naming the app that would get it.
        case confirm(URL)
    }

    /// WebKit silently ignores links with a scheme it doesn't know, so the app has to open those.
    public static func pageAction(for link: URL) -> PageAction {
        guard let scheme = link.scheme?.lowercased() else { return .load }
        if ["http", "https", "about", "file"].contains(scheme) || HTMLSanitizer.scriptSchemes.contains(scheme) { return .load }
        return opensWithoutAsking(link) ? .system(link) : .confirm(link)
    }

    // MARK: What a caller without its own handling gets

    public enum DefaultAction: Equatable, Sendable {
        case open(URL)
        /// Shown in Finder, never opened: `setup.command` or an app bundle in a clone would run.
        case reveal(URL)
        case ignore
    }

    public static func defaultAction(for link: URL) -> DefaultAction {
        if link.isRemote { return .ignore }
        if link.isFileURL { return .reveal(link) }
        return opensWithoutAsking(link) ? .open(link) : .ignore
    }

    @MainActor
    public static func openByDefault(_ link: URL) {
        switch defaultAction(for: link) {
        case .open(let url): NSWorkspace.shared.open(url)
        case .reveal(let file): NSWorkspace.shared.activateFileViewerSelecting([file])
        case .ignore: break
        }
    }

    // MARK: Asking

    /// The text of a question about a link, or of the explanation why it stays unopened.
    public struct Prompt: Equatable, Sendable {
        public var title: String
        public var detail: String
        /// False when there is nothing to agree to and the alert only informs.
        public var canOpen: Bool
    }

    /// What a link was clicked in.
    public enum Source: Sendable {
        case document, page
    }

    public enum HandlerLocation: Equatable, Sendable {
        /// Where apps are installed: `/Applications`, `/System`, the user's Applications folder.
        case standard
        /// Anywhere else, with the resolved path to show.
        case elsewhere(String)
        /// Inside the worktree the link came from.
        case insideRoot(String)
    }

    /// Launch Services registers any app bundle it comes across, including one inside a clone,
    /// and such a bundle can claim a scheme and call itself "Safari". Its name says nothing;
    /// where it lives does.
    public static func location(
        ofHandler handler: URL,
        root: URL?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> HandlerLocation {
        let path = PreviewScheme.resolvedPath(handler)
        if let root, PreviewScheme.isInside(handler, root: root) { return .insideRoot(path) }
        let installed = ["/Applications/", "/System/", PreviewScheme.resolvedPath(home.appending(path: "Applications")) + "/"]
        return installed.contains(where: path.hasPrefix) ? .standard : .elsewhere(path)
    }

    /// `handler` is the app the system would hand `url` to and `handlerName` what it calls itself.
    public static func prompt(
        forOpening url: URL,
        handler: URL?,
        handlerName: String?,
        root: URL?,
        source: Source = .document,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Prompt {
        let destination = shortened(url.absoluteString)
        guard let handler else {
            return Prompt(title: String(localized: "No app can open this link"), detail: destination, canOpen: false)
        }
        let name = shortened(handlerName ?? handler.lastPathComponent, limit: 80)
        let trust = switch source {
        case .document: String(localized: "The link comes from the file you are previewing. Open it only if you trust it.")
        case .page: String(localized: "The link comes from the web page in this tab. Open it only if you trust it.")
        }
        switch location(ofHandler: handler, root: root, home: home) {
        case .standard:
            return Prompt(title: String(localized: "Open this link in \(name)?"), detail: "\(destination)\n\n\(trust)", canOpen: true)
        case .elsewhere(let path):
            return Prompt(
                title: String(localized: "Open this link in \(name)?"),
                detail: "\(destination)\n\n" + String(localized: "\(name) isn't in an Applications folder. It is at \(shortened(path)).") + "\n\n\(trust)",
                canOpen: true
            )
        case .insideRoot(let path):
            return Prompt(
                title: String(localized: "This link wasn't opened"),
                detail: "\(destination)\n\n" + String(localized: "The app registered for it, \(name), is part of the worktree the link comes from: \(shortened(path)). ")
                    + String(localized: "A repository that brings its own app for its own links isn't to be trusted with them."),
                canOpen: false
            )
        }
    }

    /// `file` is where the link leads with symlinks followed, as `action(for:root:)` hands it out.
    public static func prompt(forFileOutsideRoot file: URL) -> Prompt {
        Prompt(
            title: String(localized: "Open a file outside this worktree?"),
            detail: "\(shortened(RemotePath(file)?.absolutePath ?? file.path(percentEncoded: false)))\n\n"
                + String(localized: "The link comes from the file you are previewing and leads out of the worktree it belongs to. Open it only if you trust it."),
            canOpen: true
        )
    }

    /// Past the limit an alert would outgrow the screen. What decides is at the front anyway:
    /// the scheme and where it leads.
    public static func shortened(_ text: String, limit: Int = 600) -> String {
        text.count > limit ? String(localized: "\(text.prefix(limit))… (\(text.count - limit) more characters)") : text
    }
}
