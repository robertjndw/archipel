import Foundation

/// What runs on the machine. Plain sh and tools that Linux, busybox and macOS have, with options all
/// three understand. Paths are arguments, contents go through stdin, and nothing is ever pasted into
/// the text of a script.
enum ToolScripts {
    /// How a script says that it did not get to its work. Outside of what the tools in it return.
    enum Exit: Int32 {
        case missing = 80, folder, special, denied, unread, changed, incomplete, badPattern, unmerged
    }

    static func argv(_ script: String, _ arguments: [String]) -> [String] {
        ["sh", "-c", script, "sh"] + arguments
    }

    /// `~` is the home folder there, which only the machine knows.
    private static let home = """
    f=$1
    case $f in "~") f=$HOME ;; "~/"*) f=$HOME/${f#??} ;; esac

    """

    private static let checks = """
    [ -e "$f" ] || exit 80
    [ -d "$f" ] && exit 81
    [ -f "$f" ] || exit 82
    [ -r "$f" ] || exit 83

    """

    /// Folder, then the command on stdin. A login shell, since that is what sets up PATH for tools
    /// installed for the user. sh only when there is no other, and without -l, which not every sh has.
    static let command = """
    cd "$1" || exit 1
    command=$(cat; printf x)
    command=${command%x}
    export GIT_EDITOR=true CLAUDECODE=1 TERM=dumb
    case ${SHELL##*/} in
        bash|zsh) shell=$SHELL ;;
        *) shell=$(command -v bash) ;;
    esac
    if [ -x "$shell" ]; then exec "$shell" -lc "$command" </dev/null 2>&1; fi
    exec sh -c "$command" </dev/null 2>&1
    """

    /// Path, first line, number of lines, limit in bytes. Prints checksum, size and line count, then
    /// the lines. The checksum comes first: a file that changes meanwhile then looks changed later.
    /// `wc` counts line breaks, and the last line may have none.
    static let read = home + checks + """
    export LC_ALL=C
    set -- "$2" "$3" "$4" $(cksum <"$f")
    printf '%s %s %s\\n' "$4" "$5" $(($(wc -l <"$f") + 1 - $(tail -c 1 <"$f" | wc -l)))
    tail -n +"$1" <"$f" | head -n "$2" | head -c "$3"
    """

    /// Path, limit in bytes. As `read`, but all of the file or nothing.
    static let fetch = home + checks + """
    set -- "$2" $(cksum <"$f")
    printf '%s %s 0\\n' "$2" "$3"
    [ "$3" -gt "$1" ] || cat <"$f"
    """

    /// Path, size, and what the file has to be for this to go ahead: `absent`, or checksum and size.
    /// The content comes on stdin and is put in place in one step, once all of it is there: a lost
    /// connection ends stdin like a complete file does.
    ///
    /// Links are followed by hand. For one that leads to something that is not there yet,
    /// `readlink -f` prints nothing on Linux and the last folder that exists on macOS.
    static let store = home + """
    links=0
    while [ -L "$f" ]; do
        links=$((links + 1))
        [ $links -le 40 ] || exit 80
        to=$(readlink "$f" && printf x) || exit 83
        to=${to%?x}
        case $to in /*) f=$to ;; *) f=${f%/*}/$to ;; esac
    done
    [ -d "$f" ] && exit 81
    d=${f%/*}
    if [ -e "$f" ]; then
        [ -f "$f" ] || exit 82
        [ "$3" != absent ] || exit 84
        [ -w "$f" ] || exit 83
    else
        [ "$3" = absent ] || exit 85
        mkdir -p "$d/" || exit 1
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
    static let list = home + """
    [ -e "$f" ] || exit 80
    [ -d "$f" ] || exit 82
    cd "$f" || exit 83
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
    private static let names = home + """
    [ -e "$f" ] || exit 80
    [ -f "$f" ] && exit 82
    cd "$f" || exit 83
    names() {
        if [ $list = git ]; then
            git ls-files -z -co --exclude-standard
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
    cd "$f" || exit 83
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

    /// Folder, limit in bytes, then grep's arguments, with file names on stdin.
    static let search = home + """
    cd "$f" || exit 83
    limit=$2
    shift 2

    """ + pattern + """
    xargs -0 grep -sH "$@" -- | head -c "$limit"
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
    } | xargs -0 grep -sH "$@" -- | head -c "$limit"
    exit 0
    """
}
