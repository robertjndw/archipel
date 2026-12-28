import Foundation
import RemoteFolderKit

extension GitClient {
    /// A path that `git restore` is about to write to.
    struct RestoredPath {
        var path: String
        /// Whether something is there already that was not part of what the user looked at: the file
        /// was deleted or renamed away, so whatever has its name now is another one.
        var expectsNothing: Bool
        /// Whether a folder can be there. Not for what status calls modified, which is a file on disk.
        var mayBeReplaced: Bool
        /// The new name of a rename. Where the file system ignores case it can be the same file.
        var renamedTo: String?
        /// A submodule's folder is left as it is.
        var isSubmodule: Bool

        init(_ change: GitFileChange) {
            path = change.path
            expectsNothing = change.kind == .deleted
            mayBeReplaced = change.kind != .modified
            isSubmodule = change.submodule != nil
        }

        init(oldNameOf change: GitFileChange, _ original: String) {
            path = original
            expectsNothing = true
            mayBeReplaced = true
            renamedTo = change.path
            isSubmodule = false
        }
    }

    /// What is on disk where a path would be restored.
    enum Occupant: Equatable {
        case nothing
        /// The file or link at the path, or in place of one of the folders on the way to it.
        case item(String)
        /// A folder, with everything in it that is not a folder.
        case folder([String])
    }

    /// The paths where `git restore` would replace something git has no copy of, which it does without
    /// a word, whole folders included. What is in `trashed` is out of the way by then.
    func overwrites(restoring restored: [RestoredPath], trashed: [String], in folder: URL) async throws -> [(path: String, error: GitError)] {
        guard !restored.isEmpty else { return [] }
        let occupants: [Occupant]
        if folder.isRemote {
            occupants = try await machineOccupants(of: restored, in: folder)
        } else {
            let top = try await topLevel(of: folder)
            occupants = restored.map { Self.occupant(of: $0, in: top) }
        }
        let trashed = Set(trashed)
        return zip(restored, occupants).compactMap { target, occupant in
            switch occupant {
            case .nothing: return nil
            case .item(let path):
                if trashed.contains(path) || (path == target.path && !target.expectsNothing) { return nil }
                return (target.path, GitError(message: String(localized: "Nothing was discarded: \(path) is in the way and would be overwritten. Move it away first.")))
            case .folder(let files):
                if target.isSubmodule || files.allSatisfy(trashed.contains) { return nil }
                return (target.path, GitError(message: String(localized: "Nothing was discarded: \(target.path) is a folder now, and bringing the file back would delete what is in it. Move the folder away first.")))
            }
        }
    }

    /// `restored` without what would now overwrite one of `leftovers`, which were meant for the Trash
    /// and are still in place.
    func dropping(overwritesOf leftovers: [String], from restored: [RestoredPath], in folder: URL) async throws -> [RestoredPath] {
        guard !leftovers.isEmpty else { return restored }
        // A file renamed only in case is in its own way now.
        let targets = restored.map { path in
            var path = path
            path.renamedTo = nil
            return path
        }
        let blocked = Set(try await overwrites(restoring: targets, trashed: [], in: folder).map(\.path))
        return restored.filter { !blocked.contains($0.path) }
    }

    private static func occupant(of target: RestoredPath, in top: URL) -> Occupant {
        func attributes(_ path: String) -> [FileAttributeKey: Any]? {
            // Not followed: a link is an item of its own, also one that leads to a folder.
            try? FileManager.default.attributesOfItem(atPath: top.appending(path: path).path)
        }
        func isFolder(_ attributes: [FileAttributeKey: Any]) -> Bool { attributes[.type] as? FileAttributeType == .typeDirectory }

        let names = target.path.split(separator: "/")
        for count in 1..<max(names.count, 1) {
            let parent = names.prefix(count).joined(separator: "/")
            guard let found = attributes(parent) else { return .nothing }
            if !isFolder(found) { return .item(parent) }
        }
        guard let found = attributes(target.path) else { return .nothing }
        if isFolder(found) {
            let folder = top.appending(path: target.path).path
            let inside = FileManager.default.enumerator(atPath: folder)
            var files: [String] = []
            while let name = inside?.nextObject() as? String {
                if inside?.fileAttributes?[.type] as? FileAttributeType != .typeDirectory { files.append(target.path + "/" + name) }
            }
            return .folder(files)
        }
        if let renamed = target.renamedTo.flatMap(attributes),
           let file = found[.systemFileNumber] as? NSNumber, file == renamed[.systemFileNumber] as? NSNumber { return .nothing }
        return .item(target.path)
    }

    private func machineOccupants(of restored: [RestoredPath], in folder: URL) async throws -> [Occupant] {
        // For every path a letter and what it is about, ended by an empty field. A `find` that fails
        // ends it all, or the folder would look empty.
        let script = #"""
            top || exit
            while [ $# -gt 1 ]; do
              path=$1 renamed=$2 parent= rest=$1 item=
              shift 2
              while :; do
                case $rest in */*) ;; *) break ;; esac
                parent=$parent${rest%%/*} rest=${rest#*/}
                if [ -L "./$parent" ] || { [ -e "./$parent" ] && [ ! -d "./$parent" ]; }; then item=$parent; break; fi
                parent=$parent/
              done
              if [ -n "$item" ]; then printf 'i\000%s\000' "$item"
              elif [ -L "./$path" ]; then printf 'i\000%s\000' "$path"
              elif [ -d "./$path" ]; then printf 'f\000'; find "./$path" ! -type d -print0 || exit
              elif [ -e "./$path" ] && ! { [ -n "$renamed" ] && [ "./$path" -ef "./$renamed" ]; }; then printf 'i\000%s\000' "$path"
              else printf 'n\000'; fi
              printf '\000'
            done
            """#
        var occupants: [Occupant] = []
        var start = restored.startIndex
        // Smaller, since the helper over there takes a command of 256 KB at most.
        for batch in Self.batches(restored.map { $0.path + ($0.renamedTo ?? "") }, byteLimit: 96 * 1024) {
            let targets = restored[start..<start + batch.count]
            start += batch.count
            let output = try await self.script(script, targets.flatMap { [$0.path, $0.renamedTo ?? ""] }, in: folder)
            let fields = output.unicodeScalars.split(separator: "\0", omittingEmptySubsequences: false).map { GitParser.string($0) }
            let answers = fields.dropLast().split(separator: "", omittingEmptySubsequences: false).dropLast()
            guard answers.count == targets.count else { throw RemoteCommandError.unexpectedAnswer }
            for answer in answers {
                let items = answer.dropFirst()
                switch (answer.first, items.count) {
                case ("n", 0): occupants.append(.nothing)
                case ("i", 1): occupants.append(.item(items[items.startIndex]))
                case ("f", _): occupants.append(.folder(items.map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 }))
                default: throw RemoteCommandError.unexpectedAnswer
                }
            }
        }
        return occupants
    }
}
