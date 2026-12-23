import Foundation

/// Where paths on another machine really lead, for telling whether something is inside a folder.
public enum RemoteRealPaths {
    /// The names on the way to each of `paths`, as that machine's kernel would go it: symlinks
    /// followed, and what doesn't exist yet as written. Nil for a path that can't be followed with
    /// certainty, such as one through a symlink to nowhere. In the order of `paths`.
    ///
    /// The answer is the machine's word. It is about its own files, and the program that wants to
    /// change them runs there too.
    public static func resolve(_ paths: [String], on machine: UUID) async throws -> [[String]?] {
        // `..` has to be taken after the symlink before it. Asking the user is simpler than doing that
        // in sh, and agents rarely write it.
        let asked = paths.map { path in
            path.hasPrefix("/") && !path.utf8.contains(0) && !path.split(separator: "/").contains("..") && !RemotePath.isRemote(path: path)
        }
        let known = zip(paths, asked).filter(\.1).map(\.0)
        guard !known.isEmpty else { return paths.map { _ in nil } }
        // Goes up to the closest thing that exists. The kernel's own answer for a folder is `pwd -P`,
        // whose line break a name could end in too, hence the slash after it.
        let script = #"""
            for path in "$@"; do
              rest=
              while [ "$path" != / ] && [ ! -e "$path" ] && [ ! -L "$path" ]; do
                name=${path##*/}
                [ -z "$name" ] || [ "$name" = . ] || rest=/$name$rest
                path=${path%/*}
                path=${path:-/}
              done
              if [ -d "$path" ]; then
                if [ -x "$path" ] && real=$(cd -P -- "$path" 2>/dev/null && printf '%s/' "$PWD"); then printf '=%s%s\000' "$real" "$rest"; else printf '\000'; fi
              elif [ -z "$rest" ] && [ -e "$path" ] && [ ! -L "$path" ] && real=$(cd -P -- "${path%/*}/" 2>/dev/null && printf '%s/' "$PWD"); then
                printf '=%s%s\000' "$real" "${path##*/}"
              else printf '\000'; fi
            done
            """#
        let output = try await RemoteCommandRunners.run(
            RemoteCommand(["/bin/sh", "-c", script, "archipel"] + known, environment: ["LC_ALL": "C", "CDPATH": nil], timeout: .seconds(20)), on: machine
        )
        let answers = output.stdout.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        guard output.status == 0, answers.count == known.count else { throw RemoteCommandError.unexpectedAnswer }
        var next = answers.makeIterator()
        return asked.map { isAsked in
            guard isAsked, let answer = next.next(), answer.first == UInt8(ascii: "="),
                  let path = String(validating: answer.dropFirst(), as: UTF8.self), path.hasPrefix("/")
            else { return nil }
            return path.split(separator: "/").map(String.init)
        }
    }
}
