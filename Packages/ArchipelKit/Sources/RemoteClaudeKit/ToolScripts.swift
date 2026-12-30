import Foundation

/// What runs on the machine. Plain sh and tools that Linux, busybox and macOS have, with options all
/// three understand. Paths are arguments, contents go through stdin, and nothing is ever pasted into
/// the text of a script.
enum ToolScripts {
    /// How a script says that it did not get to its work. Outside of what the tools in it return.
    enum Exit: Int32 {
        case missing = 80, folder, special, denied, unread, changed, incomplete, badPattern, unmerged, outside, protected
    }

    /// Settings and hooks that make git, editors, shells or Claude run something. In small letters.
    static let protectedNames: Set<String> = [
        ".git", ".gitmodules", ".gitconfig", ".claude", ".claude.json", ".mcp.json", ".husky", ".vscode", ".idea", ".devcontainer", ".ssh", ".ripgreprc",
        ".profile", ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout",
    ]

    static func argv(_ script: String, _ arguments: [String]) -> [String] {
        ["sh", "-c", script, "sh"] + arguments
    }

    /// `~` is the home folder there, which only the machine knows.
    private static let home = """
    f=$1
    case $f in "~") f=$HOME ;; "~/"*) f=$HOME/${f#??} ;; esac
    case $f in /*) ;; *) exit 80 ;; esac

    """

    /// Goes to where a link leads, by hand. For one that leads to something that is not there yet,
    /// `readlink -f` prints nothing on Linux and the last folder that exists on macOS.
    private static let follow = """
    links=0
    while [ -L "$f" ]; do
        links=$((links + 1))
        [ $links -le 40 ] || exit 80
        to=$(readlink "$f" && printf x) || exit 83
        to=${to%?x}
        case $to in /*) f=$to ;; *) f=${f%/*}/$to ;; esac
    done

    """

    /// As `home`, but before the path comes the folder it must not lead out of, or nothing. Only the
    /// machine knows its links, and what is asked of the user goes by the path as it is written.
    ///
    /// With `guarded` set it must not lead to a protected place either.
    private static let confined = """
    root=$1
    guarded=
    shift

    """ + home + """
    # With -P, as opening a file does it. Otherwise `link/..` would be the folder the link is in.
    inside() {
        [ -n "$root" ] || return 0
        real=$(cd -P "$1" && pwd -P && printf x) || exit 83
        top=$(cd -P "$root" && pwd -P && printf x) || exit 83
        real=${real%?x}
        top=${top%?x}
        case $real/ in "${top%/}"/*)
            [ -n "$guarded" ] || return 0
            below=${real#"${top%/}"}$2
            case $(printf %s "$below/" | tr A-Z a-z) in
                \(protectedNames.sorted().map { "*/\($0)/*" }.joined(separator: "|"))) printf %s "${real%/}$2" >&2; exit 90 ;;
            esac
            return 0 ;;
        esac
        printf %s "${real%/}$2" >&2
        exit 89
    }

    """

    /// For what is there already.
    private static let reached = """
    [ -e "$f" ] || exit 80

    """ + follow + """
    if [ -d "$f" ]; then inside "$f"; else inside "${f%/*}/" "/${f##*/}"; fi

    """

    private static let checks = reached + """
    [ -d "$f" ] && exit 81
    [ -f "$f" ] || exit 82
    [ -r "$f" ] || exit 83

    """

    /// Folder and the PATH of the user's terminals, then the command on stdin. A login shell, since that
    /// is what sets up the rest for tools installed for the user. sh only when there is no other, and
    /// without -l, which not every sh has.
    ///
    /// The PATH goes in front after the startup files, which set their own. It has what nvm and the like
    /// add in files that only an interactive shell reads, and what fish adds.
    ///
    /// What the command leaves running with `&` ends with it. Its output would go nowhere, and nothing
    /// would remember it when the session ends. What only finishes printing gets a moment before that.
    static let command = home + """
    cd "$f" || exit 1
    command=$(cat; printf x)
    command='[ -z "$ARCHIPEL_PATH" ] || PATH=$ARCHIPEL_PATH:$PATH; unset ARCHIPEL_PATH; '${command%x}
    export GIT_EDITOR=true CLAUDECODE=1 TERM=dumb ARCHIPEL_PATH="$2"
    case ${SHELL##*/} in
        bash|zsh) shell=$SHELL ;;
        *) shell=$(command -v bash) ;;
    esac
    # Whoever cancels signals the whole group. This one stays to see that all of it ends.
    stopped=
    trap 'stopped=1' HUP INT TERM
    if [ -x "$shell" ]; then "$shell" -lc "$command" </dev/null 2>&1; else sh -c "$command" </dev/null 2>&1; fi
    status=$?

    # What is left of the group. Slim containers have neither ps nor pgrep, and macOS has no /proc.
    left() {
        rest=
        if [ -r /proc/self/stat ]; then
            for file in /proc/[0-9]*/stat; do
                { read -r line <"$file"; } 2>/dev/null || continue
                pid=${file%/stat}
                pid=${pid##*/}
                set -- ${line##*) }
                if [ "$3" = $$ ] && [ "$1" != Z ] && [ "$pid" != $$ ]; then rest="$rest $pid"; fi
            done
        else
            rest=$(pgrep -g $$ 2>/dev/null)
        fi
        [ -n "$rest" ]
    }
    tries=0
    [ -z "$stopped" ] || tries=10
    while left && [ $tries -lt 30 ]; do
        if [ $tries -eq 10 ]; then
            kill -TERM $rest 2>/dev/null
            [ -n "$stopped" ] || printf '\\n[What the command left running was ended with it. Use run_in_background to keep something running.]\\n'
        fi
        tries=$((tries + 1))
        sleep 0.1
    done
    [ -z "$rest" ] || kill -KILL $rest 2>/dev/null
    exit $status
    """

    /// Path, first line, number of lines, limit in bytes. Prints checksum, size and line count, then
    /// the lines. The checksum comes first: a file that changes meanwhile then looks changed later.
    /// `wc` counts line breaks, and the last line may have none.
    static let read = confined + checks + """
    export LC_ALL=C
    set -- "$2" "$3" "$4" $(cksum <"$f")
    printf '%s %s %s\\n' "$4" "$5" $(($(wc -l <"$f") + 1 - $(tail -c 1 <"$f" | wc -l)))
    tail -n +"$1" <"$f" | head -n "$2" | head -c "$3"
    """

    /// Path, limit in bytes. As `read`, but all of the file or nothing.
    static let fetch = confined + checks + """
    set -- "$2" $(cksum <"$f")
    printf '%s %s 0\\n' "$2" "$3"
    [ "$3" -gt "$1" ] || cat <"$f"
    """

    /// Path, size, what the file has to be for this to go ahead: `absent`, or checksum and size, and
    /// `guarded` unless the path itself names a protected place.
    /// The content comes on stdin and is put in place in one step, once all of it is there: a lost
    /// connection ends stdin like a complete file does.
    static let store = confined + follow + """
    guarded=$4
    [ -d "$f" ] && exit 81
    d=${f%/*}
    # Before a folder is made in the wrong place, and again below for a name like `new/..`.
    e=$d/
    while [ ! -d "$e" ]; do
        e=${e%/}
        e=${e%/*}/
    done
    inside "$e" "/${f#"$e"}"
    if [ -e "$f" ]; then
        [ -f "$f" ] || exit 82
        [ "$3" != absent ] || exit 84
        [ -w "$f" ] || exit 83
    else
        [ "$3" = absent ] || exit 85
        mkdir -p "$d/" || exit 1
        inside "$d/" "/${f##*/}"
    fi
    t=$(mktemp "$d/.archipel-XXXXXX") || exit 1
    trap 'rm -f "$t"' EXIT
    trap 'exit 1' HUP INT TERM
    if [ "$3" = absent ]; then
        chmod "$(printf %o $((0666 & ~0$(umask))))" "$t" || exit 1
    else
        cp -p "$f" "$t" || exit 1
    fi
    cat >"$t" || exit 1
    set -- "$2" "$3" $(cksum <"$t")
    [ "$4" = "$1" ] || exit 86
    new="$3 $4"
    if [ "$2" = absent ]; then
        [ ! -e "$f" ] || exit 85
    else
        set -- "$2" $(cksum <"$f")
        [ "$2 $3" = "$1" ] || exit 85
    fi
    mv -f "$t" "$f" || exit 1
    trap - EXIT
    printf %s "$new"
    """

    /// Prints a letter for the kind, the name and a NUL for everything in a folder.
    static let list = confined + reached + """
    [ -d "$f" ] || exit 82
    cd -P "$f" || exit 83
    for name in * .[!.]* ..?*; do
        if [ -L "$name" ]; then kind=l
        elif [ -d "$name" ]; then kind=d
        elif [ -e "$name" ]; then kind=f
        else continue; fi
        printf '%s%s\\0' "$kind" "$name"
    done
    """

    /// Goes to the folder. `names` then prints every file below it that git does not ignore, each with
    /// a NUL behind it. Outside of a repository, and in a folder that is ignored as a whole, really
    /// every file. `size` is how much that is, up to the limit in $2, when it is git's list.
    ///
    /// For a repository inside of the one here git only names the folder, so those are listed one by one.
    /// The folder comes with a slash behind it then. Names git puts in quotes are left out of that.
    private static let names = confined + reached + """
    [ -f "$f" ] && exit 82
    cd -P "$f" || exit 83
    inner() {
        {
            git -c core.quotePath=false ls-files -s | sed -n 's/^160000 [^ ]* [0-9]\t//p'
            git -c core.quotePath=false ls-files -o --exclude-standard | sed -n 's,/$,,p'
        } | LC_ALL=C sort -u
    }
    tracked() {
        # During a merge git lists a file once for every side.
        if [ -n "$(git ls-files -u | head -n 1)" ]; then
            git ls-files -z -co --exclude-standard | LC_ALL=C sort -zu
        else
            git ls-files -z -co --exclude-standard
        fi
        repositories
    }
    repositories() {
        inner | while IFS= read -r repository; do
            printf '%s/\\0' "$repository"
            [ ! -L "./$repository" ] && [ -e "./$repository/.git" ] || continue
            (
                # git goes on to the repository around it when this one is broken.
                cd "./$repository" && up=$(git rev-parse --show-cdup 2>/dev/null) && [ -z "$up" ] || exit
                export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false
                tracked </dev/null | xargs -0 sh -c 'folder=$1; shift; for name do printf "%s/%s\\0" "$folder" "$name"; done' sh "$repository"
            )
        done
    }
    names() {
        if [ $list = git ]; then
            git ls-files -z -co --exclude-standard
            repositories
        else
            find . -type d \\( -name .git -o -name node_modules \\) -prune -o -type f -print0 2>/dev/null
        fi
    }
    list=git
    size=0
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then size=$(names | head -c "$2" | wc -c); fi
    [ "$size" -gt 0 ] || list=find

    """

    /// Folder, limit in bytes.
    static let files = names + """
    names | head -c "$2"
    """

    /// Folder, with names on stdin. For every bunch of them a line with + or - for each name, for
    /// whether it exists, and then a line with the time of the last change for each.
    static let times = home + """
    cd -P "$f" || exit 83
    if stat -c %Y . >/dev/null 2>&1; then format=-c%Y; else format=-f%m; fi
    export format
    xargs -0 -n 200 sh -c '
        for name do
            shift
            if [ -e "$name" ] || [ -L "$name" ]; then printf +; else printf -; name=.; fi
            set -- "$@" "$name"
        done
        echo
        stat "$format" "$@"
    ' sh 2>/dev/null
    exit 0
    """

    /// Expects grep's arguments, and completes them.
    private static let pattern = """
    # A range goes by the order of the locale on macOS, where `!-/` is none in most of them.
    export LC_CTYPE="${LC_ALL:-${LC_CTYPE:-$LANG}}" LC_COLLATE=C
    unset LC_ALL
    # busybox only looks at the pattern once it has a line to compare.
    echo | grep "$@" >/dev/null
    [ $? -le 1 ] || exit 87
    # Not in busybox, which then prints lines of binary files too.
    if printf 'x\\n' | grep -I x >/dev/null 2>&1; then set -- -I "$@"; fi

    """

    /// A link in the list can lead anywhere, and what it leads to in the project is in there itself. The
    /// same goes for a folder of tracked files that a link has replaced.
    private static let unlinked = """
    xargs -0 sh -c '
        last=
        linked=
        for name do
            [ ! -L "$name" ] || continue
            case $name in */*) folder=${name%/*} ;; *) folder= ;; esac
            if [ "$folder" != "$last" ]; then
                last=$folder
                linked=
                while [ -n "$folder" ]; do
                    [ ! -L "$folder" ] || linked=1
                    case $folder in */*) folder=${folder%/*} ;; *) folder= ;; esac
                done
            fi
            [ -n "$linked" ] || printf "%s\\0" "$name"
        done
    ' sh
    """

    /// Folder, limit in bytes, `all` or nothing for whether to look into links, then grep's arguments, with
    /// file names on stdin.
    static let search = home + """
    cd -P "$f" || exit 83
    limit=$2
    links=$3
    shift 3

    """ + pattern + """
    if [ "$links" = all ]; then cat; else \(unlinked); fi | xargs -0 grep -sH "$@" -- | head -c "$limit"
    exit 0
    """

    /// `files` and `search` in one, so that the names stay on the machine. Folder, limit of the list,
    /// limit of the results, then grep's arguments. Prints the size of the list on a line of its own
    /// before the results.
    ///
    /// During a merge git lists a file once for every side, which cannot be put right here.
    static let searchAll = names + """
    if [ $list = git ]; then
        [ "$(git ls-files -u | head -c 1 | wc -c)" -eq 0 ] || exit 88
    else
        size=$(names | head -c "$2" | wc -c)
    fi
    most=$2
    limit=$3
    shift 3
    [ "$size" -gt 0 ] || { echo 0; exit 0; }

    """ + pattern + """
    echo $size
    {
        names | head -c "$most"
        # The last name may be a part of one, and that the name of another file. With a slash behind it
        # it is none.
        [ "$size" -lt "$most" ] || printf '/\\0'
    } | \(unlinked) | xargs -0 grep -sH "$@" -- | head -c "$limit"
    exit 0
    """
}
