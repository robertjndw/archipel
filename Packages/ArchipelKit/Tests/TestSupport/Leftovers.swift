import Foundation
import Synchronization

/// Ends what tests started and would leave behind.
///
/// A test that fails or is cancelled at its time limit never gets to its last lines, and a test process
/// that crashes or is killed cleans up nothing. Some of what the tests start is made to outlive its
/// parent and would run until the Mac is restarted.
public enum Leftovers {
    /// Ends every process that has `folder` in its arguments or its environment, and all they started.
    /// The folder has to be the test's own. Not async, so that it can be used in a `deinit` and is not
    /// skipped in a cancelled task.
    public static func end(in folder: String) {
        var stopped: Set<pid_t> = []
        // Stopped before they are killed, since one that is still running could start another.
        while true {
            let found = processes(of: folder).subtracting(stopped)
            if found.isEmpty { break }
            for pid in found { kill(pid, SIGSTOP) }
            stopped.formUnion(found)
        }
        for pid in stopped { kill(pid, SIGKILL) }
    }

    /// Ends the process group when this process ends, even in a crash, unless it is forgotten first. For a
    /// folder that means everything `end(in:)` finds, and one in /private/tmp is deleted too.
    public static func watch(group: pid_t) { reaper?.add("group-\(group)", "") }
    public static func forget(group: pid_t) { reaper?.remove("group-\(group)") }
    public static func watch(folder: String) { reaper?.add("folder-" + name(folder), folder + "\n") }
    public static func forget(folder: String) { reaper?.remove("folder-" + name(folder)) }

    private static func name(_ folder: String) -> String { folder.split(separator: "/").joined(separator: "-") }

    private static func processes(of folder: String) -> Set<pid_t> {
        var request = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
        var size = 0
        guard sysctl(&request, 4, nil, &size, nil, 0) == 0 else { return [] }
        // More may have started by the time of the second call.
        var all = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 100)
        size = all.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&request, 4, &all, &size, nil, 0) == 0 else { return [] }
        all.removeLast(all.count - size / MemoryLayout<kinfo_proc>.stride)

        let mark = Data(folder.utf8)
        var found = Set(all.map(\.kp_proc.p_pid).filter { $0 > 1 && $0 != getpid() && words(of: $0)?.range(of: mark) != nil })
        var count = -1
        while count != found.count {
            count = found.count
            for process in all where found.contains(process.kp_eproc.e_ppid) && process.kp_proc.p_pid != getpid() { found.insert(process.kp_proc.p_pid) }
        }
        return found
    }

    /// The arguments and the environment, as far as the system shows them.
    private static func words(of pid: pid_t) -> Data? {
        var request = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&request, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var words = Data(count: size)
        guard words.withUnsafeMutableBytes({ sysctl(&request, 3, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
        return words.prefix(size)
    }

    private static let reaper = Reaper()
}

/// A separate process that waits for this one to end and then ends what is on its list. The list is a
/// folder with a file for each entry.
private final class Reaper: Sendable {
    private let list: URL
    /// The write end of the reaper's input. Only this process has it, so it closes when this process ends.
    private let line: Int32

    /// Like `Leftovers.end`, for all folders at once. The programs that come with macOS don't show their
    /// environment, so those are only found through their parent.
    private static let script = #"""
        trap '' INT TERM HUP
        cat >/dev/null
        for entry in "$1"/group-*; do kill -KILL -- "-${entry##*-}" 2>/dev/null; done
        folders=$(cat "$1"/folder-* 2>/dev/null)
        found() {
          ps -U "$(id -u)" -Ewwo pid=,ppid=,command= >"$1/processes"
          folders=$folders awk '
            BEGIN { count = split(ENVIRON["folders"], folders, "\n") }
            { parent[$1] = $2; for (i = 1; i <= count; i++) if (index($0, folders[i])) ours[$1] = 1 }
            END {
              do { more = 0; for (p in parent) if (!(p in ours) && (parent[p] in ours)) ours[p] = more = 1 } while (more)
              for (p in ours) print p
            }' "$1/processes"
        }
        stopped=
        for round in 1 2 3 4 5 6 7 8 9; do
          new=
          for pid in $(found "$1"); do
            case " $stopped " in *" $pid "*) ;; *) kill -STOP "$pid" 2>/dev/null; new="$new $pid" ;; esac
          done
          [ -n "$new" ] || break
          stopped="$stopped$new"
        done
        kill -KILL $stopped 2>/dev/null
        printf '%s\n' "$folders" | while read -r folder; do
          case $folder in /private/tmp/?*) rm -rf -- "$folder" ;; esac
        done
        rm -rf -- "$1"
        """#

    init?() {
        list = FileManager.default.temporaryDirectory.appending(path: "archipel-leftovers-\(UUID().uuidString)", directoryHint: .isDirectory)
        var ends: [Int32] = [0, 0]
        guard (try? FileManager.default.createDirectory(at: list, withIntermediateDirectories: true)) != nil, pipe(&ends) == 0 else { return nil }
        defer { close(ends[0]) }
        line = ends[1]
        _ = fcntl(line, F_SETFD, FD_CLOEXEC)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, ends[0], 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own, so that Control-C in the terminal only reaches the tests.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments = ["sh", "-c", Self.script, "sh", list.path(percentEncoded: false)].map { strdup($0) } + [nil]
        let variables = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { (arguments + variables).forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, "/bin/sh", &actions, &attributes, arguments, variables) == 0 else {
            close(line)
            return nil
        }
    }

    func add(_ name: String, _ content: String) { try? Data(content.utf8).write(to: list.appending(path: name)) }
    func remove(_ name: String) { try? FileManager.default.removeItem(at: list.appending(path: name)) }
}
