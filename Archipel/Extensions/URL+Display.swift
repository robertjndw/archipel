import Foundation
import Observation
import RemoteFolderKit

extension URL {
    /// The path with the home directory shortened to `~`, for showing to people. For a folder on
    /// another machine that is the path and the home over there.
    var abbreviatedPath: String {
        guard isRemote else { return (path as NSString).abbreviatingWithTildeInPath }
        guard let place = remotePlace else { return lastPathComponent }
        return RemoteHomes.shared.abbreviate(place)
    }

    /// The whole path as the machine it is on spells it, for copying. Never use `path` for that:
    /// a remote URL's names nothing anywhere.
    var pathOnItsMachine: String {
        guard isRemote else { return path }
        return remotePlace?.absolutePath ?? lastPathComponent
    }

    /// The machine the folder is on, nil for this Mac.
    var machineID: UUID? { isRemote ? remotePlace?.machine : nil }

    /// Also for a file URL that was made from a remote one's path.
    private var remotePlace: RemotePath? {
        RemotePath(self) ?? RemotePath(pathOfURL: path(percentEncoded: false))
    }
}

/// The home folders of the machines, as far as they are known. Views that show a path follow along
/// when one is learned.
@Observable
final class RemoteHomes {
    static let shared = RemoteHomes()
    private(set) var folders: [UUID: String] = [:]

    /// Asks a connected machine once. Without an answer paths are shown in full.
    func learn(on machine: UUID) async {
        guard folders[machine] == nil, let home = try? await RemoteFolderListing.resolve(on: machine) else { return }
        set(home)
    }

    func set(_ home: URL) {
        guard let place = RemotePath(home), folders[place.machine] != place.absolutePath else { return }
        folders[place.machine] = place.absolutePath
    }

    func abbreviate(_ place: RemotePath) -> String {
        let path = place.absolutePath
        // A service account can have the root folder for a home, which shortens nothing.
        guard let home = folders[place.machine], home != "/" else { return path }
        // Bytes, as in RemotePath: a name can start with a mark that merges with the slash before it.
        guard path.utf8.starts(with: home.utf8) else { return path }
        let rest = path.utf8.dropFirst(home.utf8.count)
        guard rest.isEmpty || rest.first == UInt8(ascii: "/") else { return path }
        return "~" + String(decoding: rest, as: UTF8.self)
    }
}
