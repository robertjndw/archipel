import Foundation

/// The folders inside a folder on another machine, for choosing one.
public struct RemoteFolderListing: Sendable, Equatable {
    public struct Folder: Identifiable, Sendable, Equatable {
        public var name: String
        public var url: URL
        /// The top of a repository or of one of its worktrees.
        public var isRepository: Bool

        public var isHidden: Bool { name.utf8.first == UInt8(ascii: ".") }
        /// Not the name: two spellings of an accent are equal strings and different folders on Linux.
        public var id: URL { url }
    }

    /// The folder itself, with every symlink in its path resolved.
    public var folder: URL
    public var isRepository: Bool
    /// Hidden ones too, in the order the Finder would have them. A symlink to a folder counts.
    public var folders: [Folder]
    /// There are more than `folders` holds. Which ones were left out is up to the machine's disk.
    public var isCut: Bool

    public enum Failure: Error, Equatable, Sendable, LocalizedError {
        case notFound(String)
        case notAFolder(String)
        case notReadable(String)
        /// The path is not text, which no URL here can hold, or longer than any system allows.
        case unusableName

        public var errorDescription: String? {
            switch self {
            case let .notFound(path): String(localized: "The folder \(path) doesn't exist on the machine.")
            case let .notAFolder(path): String(localized: "\(path) isn't a folder.")
            case let .notReadable(path): String(localized: "You don't have permission to open \(path) on the machine.")
            case .unusableName: String(localized: "The path of this folder is too long or contains characters Archipel can't work with.")
            }
        }
    }

    /// Lists `path`, which can be absolute, start with `~/`, or be relative to the home folder, and
    /// is the home folder when empty.
    public static func list(_ path: String = "", on machine: UUID, limit: Int = 5000) async throws -> RemoteFolderListing {
        let answer = try await ask("list", path, on: machine)
        var folders: [Folder] = []
        for field in answer.rest {
            // `r` or `-` for a repository, then the name.
            guard let kind = field.first, let name = String(validating: field.dropFirst(), as: UTF8.self), !name.isEmpty, !name.utf8.contains(UInt8(ascii: "/")),
                  let place = RemotePath(machine: machine, absolutePath: (answer.path == "/" ? "" : answer.path) + "/" + name)
            else { continue }
            folders.append(Folder(name: name, url: place.url(isDirectory: true), isRepository: kind == UInt8(ascii: "r")))
        }
        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return RemoteFolderListing(
            folder: answer.folder, isRepository: answer.isRepository, folders: Array(folders.prefix(limit)), isCut: answer.isCut || folders.count > limit
        )
    }

    /// The folder `path` names, spelled as `list` takes it, with every symlink resolved. The empty
    /// path gives the home folder.
    public static func resolve(_ path: String = "", on machine: UUID) async throws -> URL {
        try await ask("resolve", path, on: machine).folder
    }

    /// Those of `items` that exist, whatever they are, a symlink to nowhere included. All have to
    /// be on one machine.
    public static func existing(_ items: [URL]) async throws -> Set<URL> {
        try await those(of: items, where: #"[ -e "$p" ] || [ -L "$p" ]"#)
    }

    /// Those of `items` that are files, or symlinks to one: no folders, and nothing that blocks when it is
    /// read. All have to be on one machine.
    public static func existingFiles(_ items: [URL]) async throws -> Set<URL> {
        try await those(of: items, where: #"[ -f "$p" ]"#)
    }

    private static func those(of items: [URL], where condition: String) async throws -> Set<URL> {
        let places = try items.map { item in
            guard let place = RemotePath(item) else { throw RemoteFolderError() }
            return place
        }
        guard let machine = places.first?.machine else { return [] }
        guard places.allSatisfy({ $0.machine == machine }) else { throw RemoteFolderError() }
        let script = "for p; do if \(condition); then printf 1; else printf 0; fi; done"
        let output = try await RemoteCommandRunners.run(
            RemoteCommand(["/bin/sh", "-c", script, "archipel"] + places.map(\.absolutePath), timeout: timeout), on: machine
        )
        guard output.status == 0, output.stdout.count == items.count else { throw RemoteCommandError.unexpectedAnswer }
        return Set(zip(items, output.stdout).compactMap { $1 == UInt8(ascii: "1") ? $0 : nil })
    }

    private static let timeout = Duration.seconds(20)
    /// What the machine may send. Room for tens of thousands of folders.
    private static let answerLimit = 1 << 20

    private struct Answer {
        var path: String
        var folder: URL
        var isRepository: Bool
        var rest: ArraySlice<Data>
        var isCut: Bool
    }

    /// Everything ends in a zero, the one byte no path contains.
    ///
    /// - `find` and not a pattern: a pattern collects and sorts the whole folder first, and this one
    ///   can be cut off. `-prune` keeps it from going deeper where `-maxdepth` is unknown.
    /// - `head` cuts it off. The last field tells that it did not have to.
    /// - `find` also fails for a symlink that leads in circles. Only `ls` failing too means that the
    ///   folder can't be read, which macOS decides without a trace in the permissions.
    private static let script = #"""
        fail() { printf '%s\000' "$1"; exit 0; }
        p=$2
        case $p in
        '' | '~') p=$HOME ;;
        '~/'*) p=$HOME/${p#??} ;;
        /*) ;;
        *) p=$HOME/$p ;;
        esac
        if ! cd -P -- "$p" 2>/dev/null; then
          if [ -d "$p" ]; then fail denied; elif [ -e "$p" ]; then fail file; else fail missing; fi
        fi
        if [ -e .git ]; then k=r; else k=-; fi
        printf 'ok\000%s' "$k"
        pwd -P
        printf '\000'
        [ "$1" = list ] || exit 0
        {
          find -L . ! -name . -prune -type d -exec /bin/sh -c '
            for d; do if [ -e "$d/.git" ]; then printf "r%s\000" "${d#./}"; else printf -- "-%s\000" "${d#./}"; fi; done
          ' archipel {} + 2>/dev/null || ls . >/dev/null 2>&1 || fail denied
          printf 'end\000'
        } | head -c "$3"
        """#

    private static func ask(_ verb: String, _ path: String, on machine: UUID) async throws -> Answer {
        guard !path.utf8.contains(0) else { throw Failure.unusableName }
        let output = try await RemoteCommandRunners.run(
            RemoteCommand(
                // Bytes, whatever encoding the names are in. No CDPATH, which `cd` would search and report.
                ["/bin/sh", "-c", script, "archipel", verb, path, String(answerLimit)], environment: ["LC_ALL": "C", "CDPATH": nil],
                timeout: timeout, outputLimit: answerLimit + (64 << 10)
            ),
            on: machine
        ).stdout
        // What is behind the last zero is a name that was cut in two, or nothing.
        let fields = output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { Data($0) }
        let shown = path.isEmpty ? "~" : path
        func failure(_ word: Data?) -> (any Error)? {
            switch word.map({ String(decoding: $0, as: UTF8.self) }) {
            case "missing": Failure.notFound(shown)
            case "file": Failure.notAFolder(shown)
            case "denied": Failure.notReadable(shown)
            default: nil
            }
        }
        guard fields.count >= 2, fields[0] == Data("ok".utf8) else { throw failure(fields.first) ?? RemoteCommandError.unexpectedAnswer }
        // A kind, the path, and the line break `pwd` adds.
        guard let folder = String(validating: fields[1].dropFirst().dropLast(), as: UTF8.self), let place = RemotePath(machine: machine, absolutePath: folder)
        else { throw Failure.unusableName }
        if let last = fields.dropFirst(2).last, last.first != UInt8(ascii: "r"), last.first != UInt8(ascii: "-"), let error = failure(last) { throw error }
        let isWhole = fields.last == Data("end".utf8)
        return Answer(
            path: folder, folder: place.url(isDirectory: true), isRepository: fields[1].first == UInt8(ascii: "r"),
            rest: fields.dropFirst(2).dropLast(isWhole ? 1 : 0), isCut: verb == "list" && !isWhole
        )
    }
}
