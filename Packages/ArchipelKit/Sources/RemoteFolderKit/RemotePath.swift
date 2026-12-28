import Foundation

/// Where a file or folder on another machine is.
///
/// The rest of the app passes folders around as URLs, so a remote one travels as
/// `archipel-remote://<machine>/.archipel-remote/<machine>/home/me/repo`. The machine is in the path
/// a second time on purpose: code that forgets to check and takes the URL's `.path` gets one that
/// names nothing on this Mac, and never the user's own folder at the same place. Every key made
/// from a path also tells two machines apart that way.
///
/// This type is the only way to the path on the other machine. Never read it from the URL.
public struct RemotePath: Sendable {
    static let scheme = "archipel-remote"
    private static let marker = "/.archipel-remote"
    private static let slash = UInt8(ascii: "/")
    /// The longest path Linux takes. Paths come from the machine, and one of a megabyte would keep
    /// everything busy that goes through its folders one by one.
    private static let limit = 4096

    public let machine: UUID
    /// As the other machine spells it, without a trailing slash.
    public let absolutePath: String

    /// Nil for a path that is relative, longer than any system allows or not in its plainest form. `a/../b` and `a//b` would be
    /// second names for a folder, and nothing in the app would notice that they are the same one.
    public init?(machine: UUID, absolutePath: String) {
        // Bytes and not characters: a name that starts with a combining mark merges with the slash
        // before it into one character that is no longer a slash.
        var bytes = Array(absolutePath.utf8.prefix(Self.limit + 2))
        if bytes.count > 1, bytes.last == Self.slash { bytes.removeLast() }
        guard bytes.first == Self.slash, bytes.count <= Self.limit, !bytes.contains(0) else { return nil }
        let names = bytes.dropFirst().split(separator: Self.slash, omittingEmptySubsequences: false)
        guard bytes.count == 1 || names.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }) else { return nil }
        self.machine = machine
        self.absolutePath = String(decoding: bytes, as: UTF8.self)
    }

    /// Nil for anything but a URL spelled exactly as `url(isDirectory:)` spells it.
    public init?(_ url: URL) {
        guard url.scheme == Self.scheme, let host = url.host(), let machine = UUID(uuidString: host) else { return nil }
        let path = url.path(percentEncoded: false).utf8
        let root = Self.root(of: machine).utf8
        guard path.starts(with: root),
              let decoded = RemotePath(machine: machine, absolutePath: String(decoding: path.dropFirst(root.count), as: UTF8.self)),
              // Catches whatever else could give one place two URLs or hide something in one: an
              // uppercase machine, a needless escape, an escaped slash, a port, a query.
              [true, false].contains(where: { decoded.url(isDirectory: $0).absoluteString == url.absoluteString })
        else { return nil }
        self = decoded
    }

    /// The place that `path` names, which was taken from a remote URL and has lost the rest of it.
    public init?(pathOfURL path: String) {
        let names = path.utf8.dropFirst(Self.marker.utf8.count + 1)
        // `URL.path` drops the slash at the end, which is all there is of the root folder.
        let end = names.firstIndex(of: Self.slash) ?? names.endIndex
        let rest = end == names.endIndex ? "/" : String(decoding: names[end...], as: UTF8.self)
        guard Self.isRemote(path: path), let id = String(names[..<end]), let machine = UUID(uuidString: id), machine.uuidString.lowercased() == id,
              let decoded = RemotePath(machine: machine, absolutePath: rest)
        else { return nil }
        self = decoded
    }

    public func url(isDirectory: Bool) -> URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = machine.uuidString.lowercased()
        let endsInSlash = absolutePath.utf8.last == Self.slash
        components.path = Self.root(of: machine) + absolutePath + (isDirectory && !endsInSlash ? "/" : "")
        // Only fails for a path that does not start with a slash.
        return components.url!
    }

    private static func root(of machine: UUID) -> String {
        marker + "/" + machine.uuidString.lowercased()
    }

    /// Whether `path` was taken from a remote URL, for code that was only handed the string.
    public static func isRemote(path: String) -> Bool {
        path.utf8.elementsEqual(marker.utf8) || path.utf8.starts(with: (marker + "/").utf8)
    }

    public static func requireLocal(path: String) throws(RemoteFolderError) {
        if isRemote(path: path) { throw RemoteFolderError() }
    }

    /// `argument` for a program that runs on `machine`: a path taken from a remote URL as that machine
    /// spells it, anything else as it is. Throws for a path on another machine.
    public static func argument(_ argument: String, on machine: UUID) throws(RemoteFolderError) -> String {
        guard isRemote(path: argument) else { return argument }
        guard let place = RemotePath(pathOfURL: argument), place.machine == machine else { throw RemoteFolderError() }
        return place.absolutePath
    }

    /// Whether both are on this Mac, or both on the same other machine.
    public static func areOnSameMachine(_ first: URL, _ second: URL) -> Bool {
        guard first.isRemote || second.isRemote else { return true }
        guard let first = RemotePath(first), let second = RemotePath(second) else { return false }
        return first.machine == second.machine
    }

    /// The folder a program that ran in `base` reported as `path`, which is on the machine it ran
    /// on. Nil when that is another machine and `path` cannot be a folder there.
    public static func folder(at path: String, sameMachineAs base: URL) -> URL? {
        guard base.isRemote else { return URL(filePath: path, directoryHint: .isDirectory) }
        guard let base = RemotePath(base) else { return nil }
        return RemotePath(machine: base.machine, absolutePath: path)?.url(isDirectory: true)
    }
}

/// What everything that needs the file on this Mac throws for one on another machine.
public struct RemoteFolderError: Error, Equatable, Sendable, LocalizedError {
    public init() {}

    public var errorDescription: String? {
        String(localized: "This folder is on another machine, and Archipel can't work with it from this Mac yet.")
    }
}

extension URL {
    /// Whether this is a file or folder on another machine. True as well for a remote URL that does
    /// not decode, and for a file URL made from a remote one's path: neither names anything here.
    public var isRemote: Bool {
        if isFileURL { return RemotePath.isRemote(path: path(percentEncoded: false)) }
        return scheme?.lowercased() == RemotePath.scheme
    }

    public func requireLocal() throws(RemoteFolderError) {
        if isRemote { throw RemoteFolderError() }
    }
}
