import Foundation
import RemoteFolderKit

/// The folder a chat works in, which has two names when it is on another machine.
///
/// The app knows it by the path of its remote URL. That is what `Configuration.workingDirectory`
/// holds, what lists are keyed by, and what names nothing on this Mac when code forgets to look. The
/// agent only knows the path on its machine. Whatever goes to the agent or comes from it is
/// translated here.
public struct ChatFolder: Sendable, Equatable {
    /// As the app knows it.
    public let path: String
    private let place: RemotePath?

    public init(_ path: String) {
        self.path = path
        place = RemotePath(pathOfURL: path)
    }

    public static func == (first: ChatFolder, second: ChatFolder) -> Bool { first.path == second.path }

    /// True as well for a path that is meant to be remote and does not decode. Nothing is on this Mac.
    public var isRemote: Bool { RemotePath.isRemote(path: path) }
    public var machine: UUID? { place?.machine }

    /// For the protocol: `cwd` in requests, and what paths from the agent are compared with.
    public var agentPath: String { place?.absolutePath ?? path }

    public var url: URL {
        place?.url(isDirectory: true) ?? URL(filePath: path, directoryHint: .isDirectory)
    }

    public func isOnSameMachine(as other: ChatFolder) -> Bool {
        isRemote == other.isRemote && machine == other.machine
    }

    /// The file or folder on the agent's machine that it calls `path`. Nil when that says nothing over
    /// there. For another machine no disk is touched.
    public func url(ofAgentPath path: String, isDirectory: Bool = false) -> URL? {
        guard isRemote else { return URL(fileURLWithPath: path) }
        // `~` would have to be asked for.
        guard let place, !path.isEmpty, !path.hasPrefix("~") else { return nil }
        var names: [Substring] = []
        for name in (path.hasPrefix("/") ? path : place.absolutePath + "/" + path).split(separator: "/") {
            switch name {
            case ".": continue
            case "..": _ = names.popLast()
            default: names.append(name)
            }
        }
        return RemotePath(machine: place.machine, absolutePath: "/" + names.joined(separator: "/"))?.url(isDirectory: isDirectory)
    }

    /// What the agent calls `path`, relative to the folder when it is inside. Agents mostly name files
    /// that way, and some write them out in full.
    public func relativePath(ofAgentPath path: String) -> String {
        let prefix = agentPath.hasSuffix("/") ? agentPath : agentPath + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// `url` for the agent, as the `file:` address it would use itself. Nil for a file that is not on
    /// its machine.
    public func agentURI(of url: URL) -> String? {
        guard isRemote else { return url.isRemote ? nil : url.absoluteString }
        guard let place, let file = RemotePath(url), file.machine == place.machine else { return nil }
        return URL(filePath: file.absolutePath, directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory).absoluteString
    }

    /// The other way around, for addresses in the transcript.
    func url(ofAgentURI uri: String) -> URL? {
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        return isRemote ? self.url(ofAgentPath: url.path(percentEncoded: false), isDirectory: url.hasDirectoryPath) : url
    }
}

extension ChatSession.Configuration {
    /// `workingDirectory` with both of its names.
    public var folder: ChatFolder { ChatFolder(workingDirectory) }
}
