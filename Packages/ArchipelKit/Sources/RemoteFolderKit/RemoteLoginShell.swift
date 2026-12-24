import Foundation

/// Runs programs on another machine the way the user's own terminal there would.
///
/// ssh starts a command with a bare environment. What the user installed, `~/.local/bin` or a node
/// from nvm, is only on the PATH after the login shell has read its startup files.
public enum RemoteLoginShell {
    /// `argv` as it has to be started so that the login shell's environment applies. Ends with
    /// status 127 when the program is not there.
    ///
    /// `isInteractive` because nvm, mise and the like usually sit in `~/.bashrc` or `~/.zshrc`, of
    /// which zsh reads its own only then, and Debian's bash returns from its first lines otherwise.
    ///
    /// Linux takes no single word above 128 KB, and here all of `argv` becomes one.
    public static func argv(_ argv: [String], isInteractive: Bool = true) -> [String] {
        let line = "exec /bin/sh -c " + ([start, "archipel"] + argv).map(quoted).joined(separator: " ")
        return ["/bin/sh", "-c", script(isInteractive: isInteractive), "archipel", line]
    }

    /// `argv` for a program that is talked to over stdin and stdout, where a greeting in a startup file
    /// would end up in the middle of its first message. Here the login shell only says what its
    /// environment is, and the program is started from outside of it. Nothing that startup files print
    /// gets through, not to stderr either, which is there to say why the program failed.
    ///
    /// Not by keeping the two aside as further file descriptors: bash closes those when it is a login
    /// shell in some builds, macOS's among them.
    public static func pipedArgv(_ argv: [String], isInteractive: Bool = true) -> [String] {
        // By a shell for a shell, so it is quoted right. The marker is escaped as in `locate`.
        let line = "exec /bin/sh -c " + quoted(#"printf '\001archipel\001'; export -p"#)
        return ["/bin/sh", "-c", adoptEnvironment + start, "archipel", script(isInteractive: isInteractive), line] + argv
    }

    /// Without an answer the program still starts, with what ssh gave it. The folder stays the one it is
    /// to run in, whatever a startup file changed to.
    private static let adoptEnvironment = #"""
        archipel_folder=$PWD
        archipel_mark=$(printf '\001archipel\001')
        archipel_env=$(/bin/sh -c "$1" archipel "$2" </dev/null 2>/dev/null)
        shift 2
        case $archipel_env in *"$archipel_mark"*) eval "${archipel_env##*"$archipel_mark"}" ;; esac
        PWD=$archipel_folder

        """#

    /// Has the login shell run the line in `$1`.
    ///
    /// - The line is not passed on in words of its own: nvm and others look at `$@` when a startup
    ///   file reads them, and would take the agent's options for theirs.
    /// - csh takes no `-l` beside other options and quotes differently, so it is only asked for its
    ///   PATH. For any shell that isn't known it is the files of a POSIX login shell.
    /// - Those are read right here instead of with `sh -l`, which POSIX does not have.
    ///   Inside a function, so they see no `$@` and can't change ours. No variable may be needed after
    ///   them: Debian's `/etc/profile` clears `i`, for one.
    private static func script(isInteractive: Bool) -> String {
        let flags = isInteractive ? "-l -i -c" : "-l -c"
        return """
            archipel_load() { archipel_file=$1; shift; if [ -r "$archipel_file" ]; then . "$archipel_file"; fi; }
            s=${SHELL:-/bin/sh}
            [ -x "$s" ] || s=/bin/sh
            case ${s##*/} in
            bash | zsh | ksh | ksh93 | mksh | fish) exec "$s" \(flags) "$1" ;;
            csh | tcsh)
              p=$("$s" -c 'printenv PATH' 2>/dev/null | tail -n 1)
              case $p in /*) PATH=$p; export PATH ;; esac ;;
            *)
              archipel_load /etc/profile
              archipel_load "$HOME/.profile" ;;
            esac
            exec /bin/sh -c "$1"
            """
    }

    /// Reads back unchanged in sh, bash, zsh, ksh and fish. Fish takes a backslash inside single quotes
    /// for an escape before another one or a quote, so both go outside, where all agree on them.
    private static func quoted(_ word: String) -> String {
        // By scalar: a combining mark after a quote would merge with it into one character.
        var result = String.UnicodeScalarView("'".unicodeScalars)
        for scalar in word.unicodeScalars {
            switch scalar {
            case "'": result.append(contentsOf: "'\\''".unicodeScalars)
            case "\\": result.append(contentsOf: "'\\\\'".unicodeScalars)
            default: result.append(scalar)
            }
        }
        result.append("'")
        return String(result)
    }

    /// The last step, in sh whatever the login shell is, so that a missing program ends the same way
    /// everywhere. The folders are where agents usually get installed. They come last, so they never
    /// shadow what the user's own PATH finds.
    private static let start = """
        PATH=${PATH:-/usr/bin:/bin}:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin
        export PATH
        command -v "$1" >/dev/null 2>&1 || { printf '%s: not found\\n' "$1" >&2; exit 127; }
        exec "$@"
        """

    /// Which of `programs` the user could start in a terminal there, with their full paths, and the
    /// PATH they were found on. One round trip.
    public static func locate(_ programs: [String], on machine: UUID) async throws -> (searchPATH: String, programs: [String: String]) {
        do {
            return try await locate(programs, on: machine, isInteractive: true)
        } catch RemoteCommandError.timedOut, RemoteCommandError.unexpectedAnswer {
            // A startup file written for a terminal can hang or lead elsewhere without one.
            return try await locate(programs, on: machine, isInteractive: false)
        }
    }

    private static let begin = Data("\u{1}archipel\u{1}".utf8)
    private static let end = Data("\u{1}end\u{1}".utf8)

    private static func locate(
        _ programs: [String], on machine: UUID, isInteractive: Bool
    ) async throws -> (searchPATH: String, programs: [String: String]) {
        // The markers are written as escapes, so a shell that echoes its commands does not print them.
        let script = """
            printf '\\001archipel\\001%s\\000' "$PATH"
            for p; do
              f=$(command -v "$p" 2>/dev/null)
              case $f in /*) [ -f "$f" ] && [ -x "$f" ] || f= ;; *) f= ;; esac
              printf '%s\\000' "$f"
            done
            printf '\\001end\\001'
            """
        let output = try await RemoteCommandRunners.run(
            RemoteCommand(argv(["/bin/sh", "-c", script, "archipel"] + programs, isInteractive: isInteractive), environment: ["TERM": "dumb"], timeout: .seconds(10)),
            on: machine
        ).stdout
        // The last one, since startup files are free to print anything before it.
        guard let start = output.range(of: begin, options: .backwards),
              let stop = output.range(of: end, in: start.upperBound..<output.endIndex)
        else { throw RemoteCommandError.unexpectedAnswer }
        let fields = output[start.upperBound..<stop.lowerBound].split(separator: 0, omittingEmptySubsequences: false).dropLast()
        guard fields.count == programs.count + 1, let path = String(validating: fields[fields.startIndex], as: UTF8.self), !path.isEmpty else {
            throw RemoteCommandError.unexpectedAnswer
        }
        var found: [String: String] = [:]
        for (program, field) in zip(programs, fields.dropFirst()) {
            if field.first == UInt8(ascii: "/"), let place = String(validating: field, as: UTF8.self) { found[program] = place }
        }
        return (path, found)
    }
}
