import CryptoKit
import Foundation

/// Lists, reads and writes files on other machines, each in one round trip.
///
/// Only the programs every Linux and macOS has are used, in a script for `sh`. Contents travel over
/// stdin and stdout: an argument shows up in the machine's process list.
public enum RemoteFiles {
    public enum Kind: Sendable, Equatable { case file, folder, other, missing }

    /// What a file was like when it was looked at, to tell later whether it still is.
    public struct Fingerprint: Sendable, Equatable {
        public var kind: Kind
        public var size: Int64 = 0
        /// Size, inode and times in the words of the machine's `stat`. Good for comparing only.
        var stamp = ""
        /// Some file systems and BusyBox count whole seconds, so a second write right after the first
        /// leaves the stamp as it was. Only once the file has been left alone for a moment does an
        /// equal stamp mean equal contents.
        var isSettled = false
        /// Of the contents that arrived here, so it describes exactly what the user was shown. Nil
        /// when they were not read.
        var sha256: String?

        public static let missing = Fingerprint(kind: .missing)
    }

    public enum Reading: Sendable {
        case contents(Data, Fingerprint)
        /// Over the limit. `head` is the first few kilobytes, enough to tell text from the rest.
        case tooLarge(head: Data, Fingerprint)
        /// A folder, a device, or nothing at all.
        case notAFile(Fingerprint)
        /// Still what the caller knows. The fingerprint can be newer and replaces the old one.
        case unchanged(Fingerprint)
    }

    public struct Entry: Sendable, Equatable {
        public var name: String
        public var url: URL
        /// Of what a symlink leads to. One that leads nowhere is `other`.
        public var kind: Kind
        public var isSymlink: Bool
        /// These two are a symlink's own, and nil when the machine can't tell.
        public var size: Int64?
        public var modified: Date?
    }

    public struct Listing: Sendable, Equatable {
        /// Hidden ones too, in no order. A name that isn't text is left out, since no URL can hold it.
        public var entries: [Entry]
        /// There are more than `entries` holds. Which were left out is up to the machine's disk.
        public var isCut: Bool
    }

    public enum Failure: Error, Equatable, Sendable, LocalizedError {
        case notFound(String)
        case notAFolder(String)
        case notReadable(String)
        /// The path leads out of the folder it has to stay in.
        case outside
        /// It got shorter while it was read, so what arrived is no version of it.
        case changedWhileReading
        /// Nothing was written: the file is no longer the one the caller expected.
        case changed
        case readOnly(String)
        case folderMissing(String)
        case folderNotWritable(String)
        case notAFile(String)
        case diskFull
        case notWritten(String)
        /// The connection was lost, or the answer. The file is either the old or the new one, whole.
        case unconfirmed(String)

        public var errorDescription: String? {
            switch self {
            case let .notFound(path): String(localized: "\(path) doesn't exist on the machine.")
            case let .notAFolder(path): String(localized: "\(path) isn't a folder.")
            case let .notReadable(path): String(localized: "You don't have permission to open \(path) on the machine.")
            case .outside: String(localized: "The file is outside this folder.")
            case .changedWhileReading: String(localized: "The file changed while it was being read.")
            case .changed: String(localized: "The file changed on the machine.")
            case let .readOnly(path): String(localized: "\(path) is read-only.")
            case let .folderMissing(path): String(localized: "The folder of \(path) doesn't exist on the machine.")
            case let .folderNotWritable(path): String(localized: "You don't have permission to save in the folder of \(path) on the machine.")
            case let .notAFile(path): String(localized: "\(path) isn't a file.")
            case .diskFull: String(localized: "There is no space left on the machine.")
            case let .notWritten(detail): String(localized: "The machine couldn't write the file. \(detail)")
            case let .unconfirmed(reason): String(localized: "The machine didn't confirm that the file was saved. \(reason)")
            }
        }
    }

    // MARK: Listing

    /// All of `folders`, which have to be on one machine, with one round trip for every few.
    public static func list(_ folders: [URL], limit: Int = 5000) async throws -> [URL: Result<Listing, Failure>] {
        let (machine, places) = try places(folders)
        var result: [URL: Result<Listing, Failure>] = [:]
        for start in stride(from: 0, to: folders.count, by: foldersAtOnce) {
            let range = start..<min(start + foldersAtOnce, folders.count)
            let output = try await run(listScript, [String(listingLimit)] + places[range].map(\.absolutePath), on: machine, answer: listingLimit * range.count)
            var sections = output.split(separator: 0, omittingEmptySubsequences: false).split(separator: Data("/".utf8), omittingEmptySubsequences: false)
            // What is behind the last mark.
            sections.removeLast()
            guard sections.count == range.count else { throw RemoteCommandError.unexpectedAnswer }
            for (index, section) in zip(range, sections) {
                // Before the mark is a name that was cut in two, or nothing.
                result[folders[index]] = listing(of: section.dropLast(), in: places[index], limit: limit)
            }
        }
        return result
    }

    public static func list(_ folder: URL, limit: Int = 5000) async throws -> Listing {
        guard let result = try await list([folder], limit: limit)[folder] else { throw RemoteCommandError.unexpectedAnswer }
        return try result.get()
    }

    private static let foldersAtOnce = 16
    /// What the machine may send for one folder. Room for tens of thousands of names.
    private static let listingLimit = 1 << 20

    private static func listing(of fields: ArraySlice<Data>, in folder: RemotePath, limit: Int) -> Result<Listing, Failure> {
        let parent = folder.absolutePath == "/" ? "" : folder.absolutePath
        var entries: [Entry] = []
        var batch: [Entry?] = []
        for field in fields {
            switch field.first {
            case UInt8(ascii: "m"): return .failure(.notFound(folder.absolutePath))
            case UInt8(ascii: "n"): return .failure(.notAFolder(folder.absolutePath))
            case UInt8(ascii: "d"): return .failure(.notReadable(folder.absolutePath))
            case UInt8(ascii: "="):
                let lines = field.dropFirst().split(separator: UInt8(ascii: "\n"))
                for (index, entry) in batch.enumerated() {
                    guard var entry else { continue }
                    // One line for each, or one of them went away and there is no telling which.
                    if lines.count == batch.count {
                        let numbers = String(decoding: lines[index], as: UTF8.self).split(separator: " ").map { Int64($0) }
                        if numbers.count == 2, let size = numbers[0], let modified = numbers[1] {
                            entry.size = size
                            entry.modified = Date(timeIntervalSince1970: TimeInterval(modified))
                        }
                    }
                    entries.append(entry)
                }
                batch = []
            case UInt8(ascii: "-"), UInt8(ascii: "l"): batch.append(entry(field, below: parent, on: folder.machine))
            default: break
            }
        }
        // Names whose numbers were cut off.
        entries += batch.compactMap(\.self)
        let isWhole = fields.last == Data("end".utf8)
        return .success(Listing(entries: Array(entries.prefix(limit)), isCut: !isWhole || entries.count > limit))
    }

    /// Whether it is a symlink, what it leads to, and the name.
    private static func entry(_ field: Data, below parent: String, on machine: UUID) -> Entry? {
        guard let name = String(validating: field.dropFirst(2), as: UTF8.self), !name.isEmpty, !name.utf8.contains(UInt8(ascii: "/")),
              let place = RemotePath(machine: machine, absolutePath: parent + "/" + name)
        else { return nil }
        let kind: Kind = switch field.dropFirst().first {
        case UInt8(ascii: "d"): .folder
        case UInt8(ascii: "f"): .file
        default: .other
        }
        let isSymlink = field.first == UInt8(ascii: "l")
        return Entry(name: name, url: place.url(isDirectory: kind == .folder && !isSymlink), kind: kind, isSymlink: isSymlink)
    }

    /// For each folder the entries, then a mark no name can be. `find` and `head` as in
    /// `RemoteFolderListing`: it can be cut off, and only `ls` failing too means that the folder
    /// can't be read.
    private static let listScript = shared + #"""
        n=$1; shift
        for p; do
          (
            if ! cd -P -- "$p" 2>/dev/null; then
              if [ -d "$p" ]; then say denied; elif [ -e "$p" ]; then say notafolder; else say missing; fi
              exit
            fi
            {
              find . ! -name . -prune -exec /bin/sh -c '
                for f; do
                  if [ -L "$f" ]; then l=l; else l=-; fi
                  if [ -d "$f" ]; then t=d; elif [ -f "$f" ]; then t=f; else t=o; fi
                  printf "%s%s\000" "$l$t" "${f#./}"
                done
                printf =
                if stat -c %s / >/dev/null 2>&1; then stat -c "%s %Y" "$@"; else stat -f "%z %m" "$@"; fi 2>/dev/null
                printf "\000"
              ' archipel {} + 2>/dev/null || ls . >/dev/null 2>&1 || say denied
              say end
            } | head -c "$n"
          )
          printf '\000/\000'
    // MARK: Walking

    private static let skippedFolders = ["node_modules", ".build", "DerivedData"]

    /// The files below `root` as paths relative to it, for a list to search in. `listed` asks git, which
    /// knows what is ignored. Where that is no use, because the folder is no repository or git isn't
    /// there, all files count but those in hidden folders and build output, `limit` at most.
    public static func paths(below root: URL, limit: Int, listed: @Sendable () async throws -> [String]) async throws -> [String] {
        do {
            return try await listed()
        } catch let error where error is CancellationError || error as? RemoteCommandError == .timedOut {
            throw error
        } catch {
            // Anything else that is wrong with the machine or the folder, this runs into as well.
            return try await walk(root, limit: limit)
        }
    }

    /// In one round trip. `find` goes through one folder after the other, so what the machine cuts off
    /// is cut anywhere, and only what arrived can be cut by depth.
    public static func walk(_ root: URL, limit: Int) async throws -> [String] {
        let (machine, places) = try places([root])
        let bytes = 4 << 20
        let output = try await run(walkScript, [places[0].absolutePath, String(bytes)] + skippedFolders.flatMap { ["-o", "-name", $0] }, on: machine, answer: bytes)
        var fields = output.split(separator: 0, omittingEmptySubsequences: false)[...]
        switch fields.popFirst().map({ String(decoding: $0, as: UTF8.self) }) {
        case "ok": break
        case "missing": throw Failure.notFound(places[0].absolutePath)
        case "denied": throw Failure.notReadable(places[0].absolutePath)
        default: throw RemoteCommandError.unexpectedAnswer
        }
        // Behind the last zero is a name that was cut in two, or nothing.
        let files = fields.dropLast().compactMap { String(validating: $0.dropFirst(2), as: UTF8.self) }.filter { !$0.isEmpty }
        guard files.count > limit else { return files.sorted() }
        func depth(_ path: String) -> Int { path.utf8.count { $0 == UInt8(ascii: "/") } }
        return files.map { (depth($0), $0) }.sorted { $0 < $1 }.prefix(limit).map(\.1).sorted()
    }

    /// The folder, how much it may send, and what else not to look into, as words for `find`.
    private static let walkScript = shared + #"""
        cd -P -- "$1" 2>/dev/null || { if [ -e "$1" ]; then say denied; else say missing; fi; exit 0; }
        n=$2; shift 2
        say ok
        find . ! -name . -type d \( -name '.*' "$@" \) -prune -o ! -type d -print0 2>/dev/null | head -c "$n"
        """#

        done
        """#

    // MARK: Stamps

    /// The state of an item itself, not of what a symlink leads to.
    public struct Stamp: Sendable, Equatable {
        public var kind: Kind
        var text: String?
    }

    /// Enough to notice that something was done to one of `items`, without reading any.
    public static func stamps(of items: [URL]) async throws -> [URL: Stamp] {
        guard !items.isEmpty else { return [:] }
        let (machine, places) = try places(items)
        var result: [URL: Stamp] = [:]
        for start in stride(from: 0, to: items.count, by: 500) {
            let range = start..<min(start + 500, items.count)
            let output = try await run(stampScript, places[range].map(\.absolutePath), on: machine, answer: range.count * 256)
            guard output.count > range.count, output[output.startIndex + range.count] == UInt8(ascii: "=") else { throw RemoteCommandError.unexpectedAnswer }
            var lines = output.dropFirst(range.count + 1).split(separator: UInt8(ascii: "\n"))[...]
            let kinds = output.prefix(range.count)
            let isMatching = lines.count == kinds.count { $0 != UInt8(ascii: "m") }
            for (index, letter) in zip(range, kinds) {
                let kind: Kind = switch letter {
                case UInt8(ascii: "m"): .missing
                case UInt8(ascii: "d"): .folder
                case UInt8(ascii: "f"): .file
                default: .other
                }
                if kind == .missing {
                    result[items[index]] = Stamp(kind: kind)
                } else {
                    // An item that came or went between the two looks shifts the lines.
                    guard isMatching, let line = lines.popFirst() else { throw Failure.changedWhileReading }
                    result[items[index]] = Stamp(kind: kind, text: String(decoding: line, as: UTF8.self))
                }
            }
        }
        return result
    }

    private static let stampScript = #"""
        for f; do
          if [ -L "$f" ]; then printf l; elif [ -d "$f" ]; then printf d; elif [ -f "$f" ]; then printf f; elif [ -e "$f" ]; then printf o; else printf m; fi
        done
        printf =
        if stat -c %s / >/dev/null 2>&1; then stat -c '%s %i %y %z' "$@"; else stat -f '%z %i %Fm %Fc' "$@"; fi 2>/dev/null
        exit 0
        """#

    // MARK: Reading

    /// Reads `file` unless it is larger than `limit` or still the one `known` describes. With `root`
    /// the file has to be inside that folder once every symlink is followed.
    public static func read(_ file: URL, limit: Int, unless known: Fingerprint? = nil, inside root: URL? = nil) async throws -> Reading {
        let (machine, places) = try places([file] + (root.map { [$0] } ?? []))
        let path = places[0].absolutePath
        let output = try await run(
            readScript,
            [path, String(limit), known?.stamp ?? "", known?.isSettled == true ? "1" : "0", known?.sha256 ?? "", root == nil ? "" : places[1].absolutePath],
            on: machine, answer: limit
        )
        var rest = output[...]
        switch nextField(&rest) {
        case "missing": return notAFile(.missing, known)
        case "folder": return notAFile(Fingerprint(kind: .folder), known)
        case "other": return notAFile(Fingerprint(kind: .other), known)
        case "denied": throw Failure.notReadable(path)
        case "outside": throw Failure.outside
        case "same":
            guard var print = fingerprint(&rest) else { throw RemoteCommandError.unexpectedAnswer }
            print.sha256 = known?.sha256
            return .unchanged(print)
        case "large":
            guard let print = fingerprint(&rest) else { throw RemoteCommandError.unexpectedAnswer }
            return .tooLarge(head: Data(rest), print)
        case "file":
            guard var print = fingerprint(&rest) else { throw RemoteCommandError.unexpectedAnswer }
            // It grew since it was measured.
            if rest.count > limit { return .tooLarge(head: Data(rest.prefix(headLength)), print) }
            guard rest.count >= print.size else { throw Failure.changedWhileReading }
            let data = Data(rest)
            print.sha256 = hash(data)
            return .contents(data, print)
        default: throw RemoteCommandError.unexpectedAnswer
        }
    }

    private static let headLength = 8000

    private static func notAFile(_ print: Fingerprint, _ known: Fingerprint?) -> Reading {
        known?.kind == print.kind ? .unchanged(print) : .notAFile(print)
    }

    /// The path, the limit, what is known (stamp, whether it is settled, hash), and the folder to stay in.
    private static let readScript = shared + #"""
        f=$1
        follow
        if [ -n "$6" ]; then
          r=$(real "$6"); r=${r%?x}; e=$(real "${f%/*}/"); e=${e%?x}
          [ -n "$r" ] && [ -n "$e" ] || { hidden && say denied || say missing; exit 0; }
          [ "$r" != / ] || r=
          case $e/ in "$r"/*) ;; *) say outside; exit 0 ;; esac
        fi
        if [ -d "$f" ]; then say folder; exit 0; fi
        if [ ! -e "$f" ]; then if hidden; then say denied; else say missing; fi; exit 0; fi
        if [ ! -f "$f" ]; then say other; exit 0; fi
        # Only opening it tells: macOS denies without a trace in the permissions.
        ( : < "$f" ) 2>/dev/null || { say denied; exit 0; }
        look "$f"
        [ -n "$s" ] || { say missing; exit 0; }
        now=$(date +%s)
        if { [ "$s" = "$3" ] && [ "$4" = 1 ]; } || { [ -n "$5" ] && [ "${s%% *}" = "${3%% *}" ] && [ "$(sha "$f")" = "$5" ]; }; then
          say same "$s" "$now"
        elif [ "${s%% *}" -gt "$2" ]; then
          say large "$s" "$now"
          head -c 8000 < "$f"
        else
          say file "$s" "$now"
          head -c "$(($2 + 1))" < "$f"
        fi
        """#

    // MARK: Writing

    /// Replaces `file` in one step, if it is still the one `expected` describes, and creates it when
    /// that is `missing`. Follows a symlink to its target and keeps the permissions.
    ///
    /// Whatever it throws, the file is whole. After `unconfirmed` it can be the new one; after
    /// anything else it is the old one.
    public static func write(_ data: Data, to file: URL, expecting expected: Fingerprint) async throws -> Fingerprint {
        let (machine, places) = try places([file])
        let path = places[0].absolutePath
        let output: Data
        do {
            output = try await run(
                writeScript,
                [path, UUID().uuidString.lowercased(), String(data.count), expected.kind == .missing ? "missing" : "file", expected.stamp, expected.sha256 ?? ""],
                on: machine, stdin: data, answer: 0
            )
        } catch let error as RemoteCommandError where error == .notConnected || error == .programNotFound("/bin/sh") || error == .folderNotFound("~") {
            // These come before the command starts.
            throw error
        } catch {
            throw Failure.unconfirmed(error.localizedDescription)
        }
        var rest = output[...]
        switch nextField(&rest) {
        case "ok":
            guard var print = fingerprint(&rest) else { throw Failure.unconfirmed(RemoteCommandError.unexpectedAnswer.localizedDescription) }
            print.sha256 = hash(data)
            return print
        case "changed": throw Failure.changed
        case "readonly": throw Failure.readOnly(path)
        case "nofolder": throw Failure.folderMissing(path)
        case "folder": throw Failure.folderNotWritable(path)
        case "notafile": throw Failure.notAFile(path)
        case "full": throw Failure.diskFull
        case "failed": throw Failure.notWritten(plain(nextField(&rest) ?? ""))
        default: throw Failure.unconfirmed(RemoteCommandError.unexpectedAnswer.localizedDescription)
        }
    }

    /// The path, a word for the temporary file, how much is coming, and what is expected (kind, stamp, hash).
    ///
    /// - The temporary file starts out as a copy of the old one, which is the one way to take over
    ///   its permissions, owner and access list that every system has.
    /// - What arrived is counted: to `cat` a connection that broke looks like the end.
    /// - Nothing locks a file against an agent. The last look comes right before the rename, so
    ///   what is left is the moment between two system calls.
    private static let writeScript = shared + #"""
        fail() { say "$@"; exit 0; }
        because() {
          case $1 in
          *'o space left'* | *uota*) fail full ;;
          *ermission* | *'ead-only'* | *'not permitted'*) fail folder ;;
          *) fail failed "$1" ;;
          esac
        }
        u=$(umask)
        umask 077
        f=$1
        follow
        d=${f%/*}
        [ -d "${d:-/}" ] || { if hidden; then fail folder; else fail nofolder; fi; }
        if [ -e "$f" ]; then
          [ -f "$f" ] || fail notafile
          [ -w "$f" ] || fail readonly
        fi
        t=$d/.archipel-save.$2
        trap 'rm -f "$t"' EXIT
        trap 'exit 1' HUP INT TERM PIPE
        # Left by a save that was killed before it could clean up.
        find "${d:-}/." ! -name . -prune -type f -name '.archipel-save.*' -mtime +0 -exec rm -f {} + 2>/dev/null
        e=$( (set -C; : > "$t") 2>&1) || because "$e"
        if [ -f "$f" ]; then
          e=$(cp -p "$f" "$t" 2>&1) || because "$e"
        fi
        e=$( { cat > "$t"; } 2>&1) || because "$e"
        [ "$(($(wc -c < "$t")))" -eq "$3" ] || fail failed 'Not all of it arrived.'
        # Without a "who" it leaves out what the user's own umask does.
        if [ "$4" = missing ]; then umask "$u"; chmod +rw "$t"; fi
        p=$f; f=$1
        follow
        [ "$f" = "$p" ] || fail changed
        if [ "$4" = missing ]; then
          [ ! -e "$f" ] || fail changed
        else
          [ -f "$f" ] || fail changed
          h=
          [ -z "$6" ] || h=$(sha "$f")
          if [ -n "$h" ]; then [ "$h" = "$6" ] || fail changed; else look "$f"; [ "$s" = "$5" ] || fail changed; fi
        fi
        e=$(mv -f "$t" "$f" 2>&1) || because "$e"
        look "$f"
        say ok "$s" "$(date +%s)"
        """#

    // MARK: Scripts

    /// - `follow` leaves in `f` what the symlinks at the end of its path lead to.
    /// - `look` leaves the stamp in `s`: size, inode, seconds of the last change, and the times as
    ///   finely as they are known.
    /// - `hidden` tells a file that isn't there from one in a folder that can't be looked into.
    /// - An `x` protects line breaks at the end of a name, which `$()` drops.
    private static let shared = #"""
        say() { printf '%s\000' "$@"; }
        follow() {
          i=0
          while [ -L "$f" ] && [ $i -lt 40 ]; do
            i=$((i + 1))
            l=$(readlink "$f" && printf x) || return 0
            l=${l%?x}
            case $l in /*) f=$l ;; *) f=${f%/*}/$l ;; esac
          done
        }
        look() {
          s=$(stat -L -c '%s %i %Z %y %z' "$1" 2>/dev/null) || s=$(stat -L -f '%z %i %c %Fm %Fc' "$1" 2>/dev/null) || s=
        }
        sha() {
          { sha256sum < "$1" || shasum -a 256 < "$1" || openssl dgst -sha256 -r < "$1"; } 2>/dev/null | { read -r h r; printf %s "$h"; }
        }
        real() { cd -P -- "$1" 2>/dev/null && pwd -P && printf x; }
        hidden() {
          d=${f%/*}
          while [ -n "$d" ] && [ ! -e "$d" ]; do d=${d%/*}; done
          [ -d "${d:-/}" ] && [ ! -x "${d:-/}" ]
        }

        """#

    private static func run(_ script: String, _ arguments: [String], on machine: UUID, stdin: Data = Data(), answer: Int) async throws -> Data {
        try await RemoteCommandRunners.run(
            RemoteCommand(
                ["/bin/sh", "-c", script, "archipel"] + arguments,
                // Bytes, whatever encoding the names are in, messages in words the scripts know, and
                // times that don't move with the time zone.
                environment: ["LC_ALL": "C", "TZ": "UTC0", "CDPATH": nil], stdin: stdin,
                // On top of a fixed wait, enough for a slow line.
                timeout: .seconds(20 + (answer + stdin.count) / 100_000), outputLimit: answer + (64 << 10)
            ),
            on: machine
        ).stdout
    }

    private static func places(_ items: [URL]) throws -> (machine: UUID, places: [RemotePath]) {
        let places = try items.map { item in
            guard let place = RemotePath(item) else { throw RemoteFolderError() }
            return place
        }
        guard let machine = places.first?.machine, places.allSatisfy({ $0.machine == machine }) else { throw RemoteFolderError() }
        return (machine, places)
    }

    private static func nextField(_ rest: inout Data.SubSequence) -> String? {
        guard let end = rest.firstIndex(of: 0) else { return nil }
        defer { rest = rest[(end + 1)...] }
        return String(decoding: rest[..<end], as: UTF8.self)
    }

    private static func fingerprint(_ rest: inout Data.SubSequence) -> Fingerprint? {
        guard let stamp = nextField(&rest), let now = nextField(&rest).flatMap({ Int64($0) }) else { return nil }
        let words = stamp.split(separator: " ")
        // It goes back to the machine with every look.
        guard stamp.utf8.count < 256, words.count > 3, let size = Int64(words[0]), size >= 0, let changed = Int64(words[2]) else { return nil }
        // Subtracted the wrapping way: the machine can send any two numbers.
        return Fingerprint(kind: .file, size: size, stamp: stamp, isSettled: changed < now && now &- changed >= 2)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// One short line without control characters, for text from the machine that the user will see.
    private static func plain(_ text: String) -> String {
        let scalars = text.unicodeScalars.prefix(300).map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: Character(scalar)
            }
        }
        return String(scalars)
    }

    // MARK: Watching

    /// Posted by `changed(on:)`, with the machine as its object.
    public static let didChange = Notification.Name("RemoteFiles.didChange")

    /// There are no file events from another machine, so views look every few seconds. Call this when
    /// something is known to have happened there, such as an agent finishing a tool, and they look at once.
    @MainActor
    public static func changed(on machine: UUID) {
        NotificationCenter.default.post(name: didChange, object: machine as NSUUID)
    }

    /// Whether a `didChange` can be about `item`.
    public static func isAbout(_ notification: Notification, _ item: URL) -> Bool {
        guard let machine = notification.object as? NSUUID, let place = RemotePath(item) else { return false }
        return machine as UUID == place.machine
    }
}

/// Keeps the looks at something on another machine apart: never two at once, and fewer while they fail.
@MainActor
public final class RemoteCheck {
    private var running: Task<Void, Never>?
    private var isWantedAgain = false
    private var failures = 0
    private var notBefore: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant

    public init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Runs `look`, or waits for the one that is under way. With `isUrgent` another follows that one,
    /// which may have looked too early, and an earlier failure holds nothing up. Otherwise nothing
    /// happens while it is too soon after a failure.
    ///
    /// Without a connection nothing goes over the wire, so that is no failure, and the first look
    /// after it is back is not held up either.
    public func run(isUrgent: Bool, _ look: @escaping @MainActor () async throws -> Void) async {
        if let running {
            if isUrgent { isWantedAgain = true }
            return await running.value
        }
        if !isUrgent, let notBefore, now() < notBefore { return }
        let task = Task {
            repeat {
                isWantedAgain = false
                do {
                    try await look()
                    failures = 0
                    notBefore = nil
                } catch RemoteCommandError.notConnected {
                    failures = 0
                    notBefore = nil
                } catch {
                    failures += 1
                    notBefore = now() + .seconds(min(60, 2 << min(failures, 5)))
                }
            } while isWantedAgain
            running = nil
        }
        running = task
        await task.value
    }
}
    /// Which look `running` is. One that was cancelled can end after the next has begun.
    private var turn = 0
        turn += 1
        let current = turn
                    guard current == turn else { return }
                } catch where current != turn {
                    return

    /// Stops the look that is under way, and what it runs on the machine, when nobody wants the answer
    /// any more. Cancelling the task that called `run` doesn't: another caller may wait for the same look.
    public func cancel() {
        guard let running else { return }
        turn += 1
        isWantedAgain = false
        self.running = nil
        running.cancel()
    }
