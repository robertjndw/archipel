import Foundation
import RemoteFolderKit
import Synchronization

/// Installs agents' adapters on other machines, for the chats that run there. One for the app: two
/// chats that need the same adapter on a machine share the install.
///
/// They go to `~/.archipel-remote/agents/<agent>/<version>@<id>`, next to the app's helper. The id is
/// new for every install, so a folder appears there complete, by a rename onto a name nobody else
/// uses. Two Macs can install at once and a connection can break anywhere without a lock that would
/// have to be cleaned up after them.
///
/// Archives are downloaded and checked on this Mac and then sent, since the machine may have neither
/// curl nor a way out. npm packages are npm's business over there.
public actor ACPRemoteInstaller {
    public typealias ProgressHandler = @Sendable (Double) async -> Void

    /// Below the helper's folder. Whoever removes the helper removes it too.
    public static let folderName = "agents"

    /// A finished install on a machine.
    public struct Installed: Sendable, Equatable {
        public var version: String
        public var source: ACPInstalledAgent.Source
        public var checksumVerified: Bool
        /// As the machine spells it.
        public var folder: String
        /// A path in `folder`.
        var program: String
        public var arguments: [String]
        public var environment: [String: String]

        /// The binary, or the script that `node` has to run.
        public var programPath: String { folder + "/" + program }
    }

    /// What there is on a machine for one agent.
    public struct Survey: Sendable, Equatable {
        /// Nil when no agent is built for the machine.
        public var platform: ACPPlatform?
        /// Full paths of the programs that were asked for, as a terminal there would find them.
        public var programs: [String: String]
        /// In no order.
        public var installed: [Installed]
        /// Whether the login shell can be started the way a terminal does. Some startup files hang or
        /// fail without one.
        public var isInteractive: Bool
        var hasLeftovers: Bool
    }

    /// Kept with each install over there. What a later registry says about a newer version must not
    /// be used to start this one.
    private struct Record: Codable {
        var version: String
        var isPackage: Bool
        var checksumVerified: Bool
        var program: String
        var arguments: [String]
        var environment: [String: String]
    }

    private struct Key: Hashable {
        var machine: UUID
        var agentID: String
    }

    /// Downloads for the machines, in the same place as this Mac's own.
    private let downloads: ACPInstaller
    private let npmTimeout: Duration
    private let installs = SharedWork<Installed>()
    private let surveys = SharedWork<Survey>()
    private var known: [Key: (registration: UUID, programs: Set<String>, survey: Survey)] = [:]

    public init(downloads: ACPInstaller, npmTimeout: Duration = .seconds(600)) {
        self.downloads = downloads
        self.npmTimeout = npmTimeout
    }

    // MARK: Looking

    /// What the machine has of `agentID`, and of `programs`. One round trip, and none for what is
    /// known from this connection already unless `isFresh`.
    ///
    /// Throws what the machine's runner throws, `RemoteCommandError` among it.
    public func survey(of agentID: String, programs: [String], on machine: UUID, isFresh: Bool = false) async throws -> Survey {
        guard ACPInstallRules.isSafeComponent(agentID) else { throw ACPInstallError.invalidIdentifier(agentID) }
        guard let registration = RemoteCommandRunners.registration(of: machine) else { throw RemoteCommandError.notConnected }
        let key = Key(machine: machine, agentID: agentID)
        if !isFresh, let known = known[key], known.registration == registration, known.programs.isSuperset(of: programs) { return known.survey }
        let work = "\(machine)/\(agentID)/\(registration)/\(programs)"
        let survey = try await surveys.value(for: work) { _ in
            do {
                return try await Self.look(for: agentID, programs, on: machine, isInteractive: true)
            } catch RemoteCommandError.timedOut, RemoteCommandError.unexpectedAnswer {
                return try await Self.look(for: agentID, programs, on: machine, isInteractive: false)
            }
        }
        known[key] = (registration, Set(programs), survey)
        return survey
    }

    /// Everything ends in a zero, which neither a path nor JSON contains.
    ///
    /// A downloaded program needs the loader of its C library at a fixed place, so that is what is
    /// looked for. NixOS has glibc and not the loader; Debian can have musl's loader installed too.
    private static let surveyScript = #"""
        say() { printf '%s\000' "$1"; }
        a=${HOME:?}/.archipel-remote/$1/$2; shift 2
        say "$(uname -s)"
        say "$(uname -m)"
        l=
        for f in /lib/ld-musl-*; do if [ -e "$f" ]; then l=musl; fi; done
        if [ -z "$l" ] || getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
          l=
          for f in /lib64/ld-linux-* /lib/ld-linux-*; do if [ -e "$f" ]; then l=glibc; fi; done
        fi
        say "$l"
        say "$a"
        for p; do
          f=$(command -v "$p" 2>/dev/null)
          case $f in
          /*) if [ -f "$f" ] && [ -x "$f" ]; then d=$(cd -P "$(dirname "$f")" 2>/dev/null && pwd -P); f=${d%/}/${f##*/}; else f=; fi ;;
          *) f= ;;
          esac
          say "$f"
        done
        n=0
        for d in "$a"/*; do
          [ -f "$d/.archipel-install" ] || continue
          p=
          IFS= read -r p < "$d/.archipel-program"
          [ -n "$p" ] && [ -f "$d/$p" ] || continue
          say "+${d##*/}"
          head -c 65536 "$d/.archipel-install"
          printf '\000'
          n=$((n + 1))
          [ "$n" -lt 50 ] || break
        done
        for d in "$a"/.staging-*; do if [ -d "$d" ]; then say leftovers; break; fi; done
        say end
        """#

    private static func look(for agentID: String, _ programs: [String], on machine: UUID, isInteractive: Bool) async throws -> Survey {
        let argv = ["/bin/sh", "-c", surveyScript, "archipel", folderName, agentID] + programs
        let output = try await RemoteCommandRunners.run(
            // Only stdout is the answer, but startup files may be chatty on the other one.
            RemoteCommand(
                RemoteLoginShell.pipedArgv(argv, isInteractive: isInteractive), environment: ["TERM": "dumb"], timeout: .seconds(15), outputLimit: 4 << 20
            ),
            on: machine
        ).stdout
        let fields = output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        guard fields.count >= 5 + programs.count, fields.last == "end", fields[3].hasPrefix("/") else { throw RemoteCommandError.unexpectedAnswer }
        var found: [String: String] = [:]
        for (program, path) in zip(programs, fields[4...]) where path.hasPrefix("/") { found[program] = path }
        let rest = fields[(4 + programs.count)...].dropLast()
        var installed: [Installed] = []
        var index = rest.startIndex
        while index + 1 < rest.endIndex, rest[index].hasPrefix("+") {
            if let item = self.installed(named: String(rest[index].dropFirst()), record: Data(rest[index + 1].utf8), in: fields[3]) { installed.append(item) }
            index += 2
        }
        return Survey(
            platform: ACPPlatform(system: fields[0], architecture: fields[1], library: fields[2]),
            programs: found, installed: installed, isInteractive: isInteractive, hasLeftovers: rest.last == "leftovers"
        )
    }

    private static func installed(named name: String, record: Data, in folder: String) -> Installed? {
        guard ACPInstallRules.isSafeComponent(name), let record = try? JSONDecoder().decode(Record.self, from: record),
              ACPInstallRules.isSafeComponent(record.version), (try? ACPInstallRules.validate(cmd: record.program)) != nil
        else { return nil }
        return Installed(
            version: record.version, source: record.isPackage ? .npmPackage : .binary, checksumVerified: record.checksumVerified,
            folder: folder + "/" + name, program: record.program, arguments: record.arguments, environment: record.environment
        )
    }

    // MARK: Installing

    /// Installs `version` on the machine, whether it is there or not. `survey` has to be of the same
    /// machine and agent and, for a package, name `node` and `npm`.
    ///
    /// `allowsFileArchives` as for `ACPInstaller.install`.
    public func install(
        agentID: String,
        version: String,
        distribution: ACPDistribution,
        on machine: UUID,
        survey: Survey,
        allowsFileArchives: Bool = false,
        progress: ProgressHandler? = nil
    ) async throws -> Installed {
        guard ACPInstallRules.isSafeComponent(agentID) else { throw ACPInstallError.invalidIdentifier(agentID) }
        guard ACPInstallRules.isSafeComponent(version) else { throw ACPInstallError.invalidIdentifier(version) }
        let installed = try await installs.value(for: "\(machine)/\(agentID)/\(version)", progress: progress) { report in
            switch distribution {
            case .binary(_, let cmd, let args, let env, _):
                try ACPInstallRules.validate(cmd: cmd)
                // The way here and the way there take about as long as each other.
                let parcel = try await self.downloads.pack(agentID: agentID, distribution: distribution, allowsFileArchives: allowsFileArchives) {
                    await report($0 / 2)
                }
                let record = Record(
                    version: version, isPackage: false, checksumVerified: parcel.isVerified, program: Self.plainest(cmd), arguments: args, environment: env
                )
                return try await self.send(parcel, record, agentID: agentID, to: machine) { await report(0.5 + $0 / 2) }
            case .npx(let package, let args, let env):
                guard let name = ACPInstallRules.packageName(ofSpec: package) else { throw ACPInstallError.invalidPackageSpec(package) }
                guard let node = survey.programs["node"] else { throw ACPInstallError.toolMissing("node") }
                guard let npm = survey.programs["npm"] else { throw ACPInstallError.toolMissing("npm") }
                let record = Record(version: version, isPackage: true, checksumVerified: false, program: "", arguments: args, environment: env)
                return try await self.installPackage(
                    package, name: name, record, agentID: agentID, node: node, npm: npm, on: machine, isInteractive: survey.isInteractive
                )
            case .uvx:
                throw ACPInstallError.notBinaryDistribution
            }
        }
        let key = Key(machine: machine, agentID: agentID)
        if known[key]?.survey.installed.contains(installed) == false { known[key]?.survey.installed.append(installed) }
        return installed
    }

    /// For the scripts below: `fail` says why in one word for the app and in the system's own.
    ///
    /// Whatever stops one of them, a lost connection included, the staging folder goes with it. One
    /// that is killed leaves it to `clean`.
    private static let staging = #"""
        umask 077
        say() { printf '%s\000' "$1"; }
        fail() { say "fail $1"; say "$2"; exit 1; }
        # BusyBox can fail to write without a word, so the disk is asked as well.
        unwritten() {
          set -- "$1" $(df -Pk "$a" 2>/dev/null | tail -n 1)
          [ "${5:-64}" -ge 64 ] || set -- 'No space left on device'
          fail write "$1"
        }
        a=${HOME:?}/.archipel-remote/$1/$2 n=$3
        s=$a/.staging-$n c=$a/.staging-$n/content
        trap 'exit 1' HUP INT TERM
        # Moves the content into place. The program is the last thing said.
        finish() {
          e=$({ printf '%s\n' "$1" > "$c/.archipel-program" && printf '%s' "$2" > "$c/.archipel-install"; } 2>&1) || unwritten "$e"
          e=$(mv "$c" "$a/$3@$n" 2>&1) || unwritten "$e"
          say "done $a/$3@$n"
        }

        """#

    /// The size is reported from the side: `cat` says nothing, and the shell waits for it. The watcher
    /// also ends by itself with the file, because a signal that comes before it has quite started can get lost.
    ///
    /// Whether programs may run there is tried out before 200 MB are sent. The permissions don't tell.
    private static let receiveScript = staging + #"""
        size=$4 program=$5 record=$6 version=$7
        e=$(mkdir -p "$c" 2>&1) || fail folder "$e"
        trap 'rm -rf "${s:?}"' EXIT
        f=$s/archive
        e=$({ printf '#!/bin/sh\n' > "$s/try" && chmod u+x "$s/try" && touch "$f"; } 2>&1) || unwritten "$e"
        "$s/try" 2>/dev/null || fail forbidden ''
        while sleep 1 >/dev/null 2>&1 && [ -f "$f" ]; do say "$(($(wc -c < "$f")))"; done 2>/dev/null &
        w=$!
        e=$(cat 2>&1 > "$f"); r=$?
        kill "$w" 2>/dev/null
        [ "$r" = 0 ] || unwritten "$e"
        [ "$(($(wc -c < "$f")))" = "$size" ] || fail short ''
        say "$size"
        e=$(tar -xzof "$f" -C "$c" 2>&1) || fail unpack "$e"
        rm -f "$f"
        [ -f "$c/$program" ] || fail missing ''
        chmod u+x "$c/$program"
        finish "$program" "$record" "$version"
        """#

    private func send(_ parcel: ACPInstaller.Parcel, _ record: Record, agentID: String, to machine: UUID, progress: @escaping ProgressHandler) async throws -> Installed {
        let size = parcel.archive.count
        let command = RemoteCommand(
            ["/bin/sh", "-c", Self.receiveScript, "archipel", Self.folderName, agentID, Self.newID(), String(size), record.program, try Self.json(record), record.version],
            environment: ["LC_ALL": "C"], stdin: parcel.archive, timeout: .seconds(30 * 60), outputLimit: 1 << 20
        )
        let fields = try await answer(to: command, on: machine) { field in
            if let received = Int(field) { await progress(min(1, max(0, Double(received) / Double(max(size, 1))))) }
        }
        return try Self.result(of: fields, record)
    }

    /// npm's own words are the best explanation there is of what went wrong. They come last and can be
    /// long.
    private static let npmScript = staging + #"""
        npm=$4 package=$5 name=$6
        e=$(mkdir -p "$c" 2>&1) || fail folder "$e"
        trap 'rm -rf "${s:?}"' EXIT
        e=$("$npm" install --prefix "$c" --fetch-retry-mintimeout=1000 --fetch-retry-maxtimeout=5000 --no-audit --no-fund --loglevel=error "$package" 2>&1 >/dev/null) || fail npm "$(printf '%s' "$e" | tail -c 3000)"
        say manifest
        head -c 262144 "$c/node_modules/$name/package.json" 2>/dev/null
        printf '\000'
        trap - EXIT
        """#

    /// The program is named by the package, so it is judged by where it really is.
    private static let keepScript = staging + #"""
        program=$4 record=$5 version=$6
        trap 'rm -rf "${s:?}"' EXIT
        [ -n "$program" ] || exit 0
        f=$c/$program
        [ -f "$f" ] || fail missing ''
        case "$(cd -P "$(dirname "$f")" && pwd -P)/" in "$(cd -P "$c" && pwd -P)"/*) ;; *) fail outside '' ;; esac
        [ ! -L "$f" ] || fail outside ''
        finish "$program" "$record" "$version"
        """#

    private func installPackage(
        _ package: String, name: String, _ record: Record, agentID: String, node: String, npm: String, on machine: UUID, isInteractive: Bool
    ) async throws -> Installed {
        let id = Self.newID()
        func script(_ text: String, _ arguments: [String]) -> [String] { ["/bin/sh", "-c", text, "archipel", Self.folderName, agentID, id] + arguments }
        let install = RemoteCommand(
            // From the login shell, for the user's proxy and registry, and because npm looks for node itself.
            RemoteLoginShell.pipedArgv(script(Self.npmScript, [npm, package, name]), isInteractive: isInteractive),
            environment: ["TERM": "dumb"], timeout: npmTimeout, outputLimit: 4 << 20
        )
        let fields: [String]
        do {
            fields = try await answer(to: install, on: machine)
        } catch RemoteCommandError.timedOut {
            throw ACPInstallError.npmTimedOut(minutes: max(1, Int(npmTimeout.components.seconds / 60)))
        }
        if fields.first?.hasPrefix("fail ") == true { return try Self.result(of: fields, record) }
        guard fields.count == 2, fields[0] == "manifest" else { throw RemoteCommandError.unexpectedAnswer }

        var record = record
        var failure: (any Error)?
        do {
            guard let manifest = (try? JSONSerialization.jsonObject(with: Data(fields[1].utf8))) as? [String: Any] else {
                throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "its package.json is missing or unreadable"))
            }
            let bin = try ACPInstallRules.bin(in: manifest, package: name)
            do { try ACPInstallRules.validate(cmd: bin) } catch { throw ACPInstallError.executableOutsideInstall(bin) }
            record.program = "node_modules/\(name)/\(Self.plainest(bin))"
        } catch {
            failure = error
        }
        // Without a program this only takes the staging folder away again.
        let keep = RemoteCommand(script(Self.keepScript, [record.program, try Self.json(record), record.version]), environment: ["LC_ALL": "C"], timeout: .seconds(60))
        do {
            let kept = try await answer(to: keep, on: machine)
            if let failure { throw failure }
            return try Self.result(of: kept, record)
        } catch {
            throw failure ?? error
        }
    }

    /// Runs `command` and returns the fields it printed, `onField` seeing each as it comes.
    private func answer(
        to command: RemoteCommand, on machine: UUID, onField: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> [String] {
        let pending = Mutex<(rest: Data, fields: [String])>((Data(), []))
        let output = try await RemoteCommandRunners.run(command, on: machine) { piece in
            let new = pending.withLock { state in
                state.rest += piece
                var parts = state.rest.split(separator: 0, omittingEmptySubsequences: false)
                state.rest = Data(parts.removeLast())
                let new = parts.map { String(decoding: $0, as: UTF8.self) }
                state.fields += new
                return new
            }
            for field in new { await onField(field) }
        }
        let fields = pending.withLock { $0.fields }
        // Ended without a word of its own, such as by a signal.
        if output.status != 0, !fields.contains(where: { $0.hasPrefix("fail ") }) {
            throw ACPInstallError.installFailed(Self.plain(String(decoding: output.stderr.suffix(2000), as: UTF8.self)))
        }
        return fields
    }

    private static func result(of fields: [String], _ record: Record) throws -> Installed {
        if let index = fields.firstIndex(where: { $0.hasPrefix("fail ") }) {
            let detail = index + 1 < fields.count ? plain(fields[index + 1]) : ""
            // In English whatever the machine's language, except for npm, which knows no other.
            if ["No space left", "ENOSPC", "quota exceeded", "EDQUOT"].contains(where: detail.contains) { throw ACPInstallError.machineFull }
            switch fields[index].dropFirst(5) {
            case "folder": throw ACPInstallError.machineFolderNotWritable(detail)
            case "short": throw ACPInstallError.transferIncomplete
            case "unpack": throw ACPInstallError.unpackFailed(tool: "tar", stderr: detail)
            case "missing": throw ACPInstallError.executableMissing(record.program)
            case "forbidden": throw ACPInstallError.machineForbidsPrograms
            case "outside": throw ACPInstallError.executableOutsideInstall(record.program)
            case "npm": throw ACPInstallError.npmFailed(stderr: detail)
            default: throw ACPInstallError.installFailed(detail)
            }
        }
        // Not always the last one, as the size can come in between.
        guard let last = fields.last(where: { $0.hasPrefix("done /") }) else { throw RemoteCommandError.unexpectedAnswer }
        return Installed(
            version: record.version, source: record.isPackage ? .npmPackage : .binary, checksumVerified: record.checksumVerified,
            folder: String(last.dropFirst(5)), program: record.program, arguments: record.arguments, environment: record.environment
        )
    }

    // MARK: Starting and cleaning up

    /// `argv` as it has to be started for `clean` to leave the install in `folder` alone while it
    /// runs. The process keeps its pid through `exec`.
    ///
    /// A note over there and not a list here, since a chat goes on without this Mac, and others may
    /// use the same machine.
    public static func argv(_ argv: [String], usingInstallIn folder: String) -> [String] {
        let script = #"d=$1/.running; shift; mkdir -p "$d" && touch "$d/$$"; exec "$@""#
        return ["/bin/sh", "-c", script, "archipel", folder] + argv
    }

    /// Everything but the install to keep, unless it is running, was started in the last day or could
    /// belong to an install that is still going on.
    private static let cleanScript = #"""
        cd "${HOME:?}/.archipel-remote/$1/$2" 2>/dev/null || exit 0
        for p in "$3"/.running/*; do
          if [ -e "$p" ] && ! kill -0 "${p##*/}" 2>/dev/null; then rm -f "$p"; fi
        done
        for d in * .staging-*; do
          [ -d "$d" ] && [ ! -L "$d" ] && [ "$d" != "$3" ] || continue
          for p in "$d"/.running/*; do
            [ -e "$p" ] || continue
            if kill -0 "${p##*/}" 2>/dev/null; then continue 2; fi
          done
          t=$d
          [ ! -d "$d/.running" ] || t=$d/.running
          [ -n "$(find "$t" -prune -mtime +0 2>/dev/null)" ] || continue
          rm -rf "./$d"
        done
        """#

    /// Removes what is no longer needed of `agentID`, on this Mac's behalf or another's. Does nothing
    /// when the last look found nothing but `installed`. No start depends on it, so a failure is not
    /// worth a word.
    public func clean(_ agentID: String, keeping installed: Installed, on machine: UUID) async {
        let key = Key(machine: machine, agentID: agentID)
        guard let survey = known[key]?.survey, survey.hasLeftovers || survey.installed.contains(where: { $0 != installed }),
              let name = installed.folder.split(separator: "/").last
        else { return }
        let command = RemoteCommand(
            ["/bin/sh", "-c", Self.cleanScript, "archipel", Self.folderName, agentID, String(name)], environment: ["LC_ALL": "C", "CDPATH": nil], timeout: .seconds(120)
        )
        _ = try? await RemoteCommandRunners.run(command, on: machine)
        // Some of what was known may be gone.
        known[key]?.survey.installed.removeAll { $0 != installed }
        known[key]?.survey.hasLeftovers = false
    }

    /// Creates a folder of its own over there for an agent that works for the app and in no project.
    public func scratchFolder(_ name: String, on machine: UUID) async throws -> RemotePath {
        guard ACPInstallRules.isSafeComponent(name) else { throw ACPInstallError.invalidIdentifier(name) }
        let script = #"umask 077; d=${HOME:?}/.archipel-remote/$1/.scratch/$2; mkdir -p "$d" && cd -P "$d" && pwd -P"#
        let output = try await RemoteCommandRunners.run(
            RemoteCommand(["/bin/sh", "-c", script, "archipel", Self.folderName, name], environment: ["LC_ALL": "C", "CDPATH": nil], timeout: .seconds(20)), on: machine
        )
        guard output.status == 0 else {
            throw ACPInstallError.machineFolderNotWritable(Self.plain(String(decoding: output.stderr, as: UTF8.self)))
        }
        guard let place = RemotePath(machine: machine, absolutePath: String(decoding: output.stdout.dropLast(), as: UTF8.self)) else {
            throw RemoteCommandError.unexpectedAnswer
        }
        return place
    }

    // MARK: Helpers

    /// The registry writes `./agent`, which no path the app hands around may contain.
    private static func plainest(_ path: String) -> String { path.split(separator: "/").filter { $0 != "." }.joined(separator: "/") }

    private static func newID() -> String { String(UUID().uuidString.prefix(8)).lowercased() }

    private static func json(_ record: Record) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(record), as: UTF8.self)
    }

    /// The machine's words for the user: no control characters, and no more than an alert can hold.
    /// Longer text loses its beginning, up to the end of a line.
    private static func plain(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { line in
            String(String.UnicodeScalarView(line.unicodeScalars.filter { ![.control, .format].contains($0.properties.generalCategory) }))
        }
        let text = lines.joined(separator: "\n")
        var end = text.suffix(1500)
        if end.startIndex > text.startIndex, let lineEnd = end.firstIndex(of: "\n") { end = end[lineEnd...] }
        return end.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
