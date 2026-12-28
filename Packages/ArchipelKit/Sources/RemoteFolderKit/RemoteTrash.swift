import Foundation

/// Moves files on another machine to the trash of its user, `~/.Trash` on a Mac and the one of the
/// freedesktop specification elsewhere, which file managers there show and can restore from.
public enum RemoteTrash {
    /// An item that is still where it was.
    public struct Leftover: Sendable, Equatable {
        public enum Reason: Sendable, Equatable {
            /// The trash is on another file system, and it is too much to copy.
            case tooLarge
            /// The folder it is in can't be changed.
            case notPermitted
            case other
        }

        public var url: URL
        public var reason: Reason

        public init(url: URL, reason: Reason = .other) {
            self.url = url
            self.reason = reason
        }

        /// One sentence for the user.
        public var explanation: String {
            let name = url.lastPathComponent
            return switch reason {
            case .tooLarge: String(localized: "\(name) is on another disk than the Trash and too large to move there. Delete it in a terminal instead.")
            case .notPermitted: String(localized: "You don't have permission to move \(name).")
            case .other: String(localized: "\(name) is still there.")
            }
        }
    }

    /// Returns those of `items` that are still where they were. One that was gone already is not
    /// among them. A symlink is moved as the link it is.
    ///
    /// Every item has to be somewhere below `folder`, also once the machine has resolved the symlinks
    /// on the way to it. `skipsFolders` leaves folders alone without returning them.
    ///
    /// There is only the trash in the home folder. From another file system an item has to be copied
    /// there, so one that is too large for that stays. Nothing is ever deleted instead.
    public static func trash(_ items: [URL], in folder: URL, skipsFolders: Bool = false) async throws -> [Leftover] {
        try await trash(items, in: folder, skipsFolders: skipsFolders, copyLimit: 256 << 10)
    }

    /// `copyLimit` is in KB, for all items of a round trip together.
    static func trash(_ items: [URL], in folder: URL, skipsFolders: Bool, copyLimit: Int) async throws -> [Leftover] {
        guard let root = RemotePath(folder) else { throw RemoteFolderError() }
        let places = try items.map { item in
            guard let place = RemotePath(item), place.machine == root.machine, isBelow(place.absolutePath, root.absolutePath) else { throw RemoteFolderError() }
            return place.absolutePath
        }
        let all = Set(places)
        var left: [Leftover] = []
        var batch: [(url: URL, path: String, words: [String])] = []
        var size = 0
        func send() async throws {
            guard !batch.isEmpty else { return }
            let output = try await RemoteCommandRunners.run(
                RemoteCommand(
                    ["/bin/sh", "-c", script, "archipel", root.absolutePath, skipsFolders ? "1" : "0", String(copyLimit)] + batch.flatMap(\.words),
                    // Bytes, whatever encoding the names are in. No CDPATH, which `cd` would search and report.
                    environment: ["LC_ALL": "C", "CDPATH": nil], timeout: timeout
                ),
                on: root.machine
            )
            guard output.status == 0, output.stdout.count == batch.count else { throw RemoteCommandError.unexpectedAnswer }
            for (item, answer) in zip(batch, output.stdout) {
                switch answer {
                case UInt8(ascii: "m"), UInt8(ascii: "f"): break
                // A name that isn't UTF-8 arrives here with replacement characters, and a file of that
                // spelling was never there.
                case UInt8(ascii: "g") where !item.path.unicodeScalars.contains("\u{FFFD}"): break
                case UInt8(ascii: "b"): left.append(Leftover(url: item.url, reason: .tooLarge))
                case UInt8(ascii: "p"): left.append(Leftover(url: item.url, reason: .notPermitted))
                default: left.append(Leftover(url: item.url))
                }
            }
            batch = []
            size = 0
        }
        for (url, path) in zip(items, places) where !hasAncestor(path, in: all) {
            let name = nameInTrash(path)
            let words = [path, name.stem, name.suffix, percentEncoded(path)]
            let cost = words.reduce(0) { $0 + $1.utf8.count + 8 }
            if size + cost > batchSize { try await send() }
            batch.append((url, path, words))
            size += cost
        }
        try await send()
        return left
    }

    /// The helper takes a command of 256 KB at most, and escaping can make it larger on the way.
    private static let batchSize = 96 << 10
    /// For a copy to a slow disk. What it interrupts has not left its place.
    private static let timeout = Duration.seconds(300)

    private static func isBelow(_ path: String, _ folder: String) -> Bool {
        let prefix = folder == "/" ? "/" : folder + "/"
        return path.utf8.count > prefix.utf8.count && path.utf8.starts(with: prefix.utf8)
    }

    /// A folder takes what is in it along, which would then look as if it had been missing.
    private static func hasAncestor(_ path: String, in paths: Set<String>) -> Bool {
        guard paths.count > 1 else { return false }
        var rest = path.unicodeScalars[...]
        while let slash = rest.lastIndex(of: "/"), slash != rest.startIndex {
            rest = rest[..<slash]
            if paths.contains(String(rest)) { return true }
        }
        return false
    }

    /// The name taken apart where a number goes when it is taken. Shortened, because the number and
    /// `.trashinfo` are added to a name that may have the longest length there is.
    private static func nameInTrash(_ path: String) -> (stem: String, suffix: String) {
        let scalars = path.unicodeScalars
        let name = scalars[(scalars.lastIndex(of: "/").map { scalars.index(after: $0) } ?? scalars.startIndex)...]
        var stem = name
        var suffix = name[name.endIndex...]
        if let dot = name.lastIndex(of: "."), dot != name.startIndex, String(name[dot...]).utf8.count <= 20 {
            stem = name[..<dot]
            suffix = name[dot...]
        }
        while String(stem).utf8.count > 200 { stem.removeLast() }
        return (String(stem), String(suffix))
    }

    private static func percentEncoded(_ path: String) -> String {
        path.utf8.reduce(into: "") { result, byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "/"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: "~"):
                result.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                result += String(format: "%%%02X", byte)
            }
        }
    }

    /// Prints a letter for each item: `m`oved, `g`one before, a `f`older that was skipped, or left
    /// where it is: too `b`ig to copy, not `p`ermitted, or `l` for anything else.
    ///
    /// - The `.trashinfo` file comes first and with noclobber, which is how two programs keep from
    ///   taking the same name.
    /// - macOS may let a program that came over ssh move things into `~/.Trash` but not look at it. A
    ///   name that is taken can't be seen then, so every item gets one that nothing else has.
    /// - Whether an item was moved is read from its old place, not from how `mv` ended: with `-n` that
    ///   differs between systems.
    /// - Nothing here deletes. What a failed move leaves in the trash can be a copy, the only whole
    ///   one if `mv` broke off while it was clearing the old place, or a `.trashinfo` without a
    ///   file, which the specification has everyone ignore.
    /// - `pwd` is followed by an `x`, or `$()` would cut line breaks off the end of a name.
    private static let script = #"""
        root=$1 skips=$2 budget=$3
        shift 3
        real() { r=$(cd -P -- "$1" 2>/dev/null && pwd -P && printf x) || return 1; r=${r%??}; }
        device() { stat -c %d "$1" 2>/dev/null || stat -f %d "$1" 2>/dev/null; }
        there() { [ -e "$1" ] || [ -L "$1" ]; }
        now=$(date +%Y-%m-%dT%H:%M:%S)
        umask 077
        files= info= blind= count=0 last= base=
        if real "$root"; then
          base=${r%/}
          if [ "$(uname)" = Darwin ]; then
            files=${HOME:+$HOME/.Trash}
          else
            case $XDG_DATA_HOME in /*) data=$XDG_DATA_HOME ;; *) data=${HOME:+$HOME/.local/share} ;; esac
            if [ -n "$data" ]; then files=$data/Trash/files info=$data/Trash/info; mkdir -p "$info" 2>/dev/null; fi
          fi
          [ -z "$files" ] || mkdir -p "$files" 2>/dev/null
          [ -d "$files" ] || files=
          ls "$files/" >/dev/null 2>&1 || blind=$(date +%s).$$
          home=$(device "$files")
        fi
        move() {
          dir=${1%/*} name=./${1##*/}
          dir=${dir:-/}
          [ -n "$files" ] || return 1
          if [ "$dir" != "$last" ]; then
            last=
            real "$dir" || return 1
            case $r/ in "$base"/*) ;; *) return 1 ;; esac
            cd -P -- "$dir" || return 1
            last=$dir here=$(device .)
          fi
          there "$name" || return 2
          if [ "$skips" = 1 ] && [ -d "$name" ] && [ ! -L "$name" ]; then return 3; fi
          [ -w . ] || return 5
          if [ -z "$here" ] || [ "$here" != "$home" ]; then
            size=$(du -sk "$name" 2>/dev/null)
            size=${size%%[!0-9]*}
            [ -n "$size" ] || return 1
            [ "$size" -le "$budget" ] || return 4
            budget=$((budget - size))
          fi
          n=0
          while :; do
            n=$((n + 1)) count=$((count + 1))
            [ "$n" -le 10000 ] || return 1
            if [ -n "$blind" ]; then to="$2 $blind.$count$3"; elif [ "$n" = 1 ]; then to=$2$3; else to="$2 $n$3"; fi
            if there "$files/$to"; then continue; fi
            [ -n "$info" ] || break
            if (set -C; : > "$info/$to.trashinfo") 2>/dev/null; then break; fi
            there "$info/$to.trashinfo" || return 1
          done
          if [ -n "$info" ]; then
            printf '[Trash Info]\nPath=%s\nDeletionDate=%s\n' "$4" "$now" 2>/dev/null > "$info/$to.trashinfo" || return 1
          fi
          mv -n "$name" "$files/$to" >/dev/null 2>&1 </dev/null
          if there "$name"; then return 1; fi
        }
        while [ $# -ge 4 ]; do
          move "$1" "$2" "$3" "$4"
          case $? in 0) printf m ;; 2) printf g ;; 3) printf f ;; 4) printf b ;; 5) printf p ;; *) printf l ;; esac
          shift 4
        done
        """#
}
