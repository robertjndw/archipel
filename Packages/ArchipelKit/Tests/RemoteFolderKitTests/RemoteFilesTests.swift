import Foundation
import Synchronization
import Testing
import TestSupport
@testable import RemoteFolderKit

struct RemoteFilesTests {
    /// Names that a script gets wrong when it quotes one thing too little.
    static let names = ["plain.txt", "a b.txt", #"it's "q" $x \n.txt"#, "-n", "ü.txt", "new\nline.txt", "ends\n", "*", " ", "%s.txt", "=", "end", "ld.txt"]

    private func file(_ name: String, on machine: PretendMachine) throws -> URL {
        try #require(RemotePath(machine: machine.id, absolutePath: machine.home + "/" + name)).url(isDirectory: false)
    }

    private func read(_ file: URL, limit: Int = 1 << 20) async throws -> (text: String, print: RemoteFiles.Fingerprint) {
        guard case let .contents(data, print) = try await RemoteFiles.read(file, limit: limit) else { throw CocoaError(.fileReadUnknown) }
        return (String(decoding: data, as: UTF8.self), print)
    }

    private func isRoot(on machine: PretendMachine) async throws -> Bool { try await machine.sh("id -u") == "0\n" }

    private func leftovers(on machine: PretendMachine) async throws -> String {
        try await machine.sh("find . -name '.archipel*'")
    }

    // MARK: Listing

    @Test func listsWhatIsThere() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir -p d/sub d/.git; printf 12345 > d/five; echo x > d/.hidden; ln -s sub d/dir-link; ln -s five d/link; ln -s nowhere d/broken; ln -s .. d/up")
        let listing = try await RemoteFiles.list(try file("d", on: machine))
        let entries = Dictionary(uniqueKeysWithValues: listing.entries.map { ($0.name, $0) })
        #expect(Set(entries.keys) == ["sub", ".git", "five", ".hidden", "dir-link", "link", "broken", "up"])
        #expect(entries["sub"]?.kind == .folder && entries["sub"]?.isSymlink == false)
        #expect(entries["dir-link"]?.kind == .folder && entries["dir-link"]?.isSymlink == true)
        #expect(entries["link"]?.kind == .file && entries["broken"]?.kind == .other)
        #expect(entries["five"]?.url == (try file("d/five", on: machine)))
        #expect(entries["sub"]?.url == (try machine.url("d/sub")))
        #expect(!listing.isCut)
        #expect(machine.commands.count == 1)
    }

    @Test func anyNameIsListedReadAndWritten() async throws {
        let machine = try await PretendMachine()
        for name in Self.names {
            _ = try await RemoteFiles.write(Data("1 \(name)".utf8), to: file(name, on: machine), expecting: .missing)
            let (text, print) = try await read(file(name, on: machine))
            #expect(text == "1 \(name)")
            _ = try await RemoteFiles.write(Data("2".utf8), to: file(name, on: machine), expecting: print)
            #expect(try await read(file(name, on: machine)).text == "2")
        }
        let listing = try await RemoteFiles.list(machine.url())
        #expect(Set(listing.entries.map(\.name)) == Set(Self.names))
        #expect(try await RemoteFiles.stamps(of: listing.entries.map(\.url)).values.allSatisfy { $0.kind == .file && $0.text != nil })
    }

    @Test func severalFoldersTakeOneRoundTrip() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir a b empty shut; echo x > a/1; echo x > b/2; echo x > file; chmod 000 shut")
        let folders = try ["a", "file", "b", "nowhere", "empty", "shut"].map { try machine.url($0) }
        let result = try await RemoteFiles.list(folders)
        #expect(machine.commands.count == 1)
        #expect(try result[folders[0]]?.get().entries.map(\.name) == ["1"])
        #expect(result[folders[1]] == .failure(.notAFolder(machine.home + "/file")))
        #expect(try result[folders[2]]?.get().entries.map(\.name) == ["2"])
        #expect(result[folders[3]] == .failure(.notFound(machine.home + "/nowhere")))
        let empty = try #require(try result[folders[4]]?.get())
        #expect(empty.entries.isEmpty && !empty.isCut)
        if try await !isRoot(on: machine) { #expect(result[folders[5]] == .failure(.notReadable(machine.home + "/shut"))) }
        try await machine.sh("chmod 755 shut")
    }

    @Test func aFolderThatIsStillTheSameIsNotSentAgain() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir a b; echo x > a/1; echo x > b/2")
        let folders = try ["a", "b"].map { try machine.url($0) }
        var known = try await RemoteFiles.list(folders).compactMapValues { try $0.get().digest }
        #expect(known.count == 2)
        #expect(try await RemoteFiles.list(folders, unless: known).isEmpty)
        try await machine.sh("echo more > a/1; echo x > b/3")
        let changed = try await RemoteFiles.list(folders, unless: known)
        #expect(Array(changed.keys) == [folders[1]])
        let listing = try #require(try changed[folders[1]]?.get())
        #expect(Set(listing.entries.map(\.name)) == ["2", "3"])
        known[folders[1]] = listing.digest
        #expect(try await RemoteFiles.list(folders, unless: known).isEmpty)
        // Also a file that becomes a folder of the same name, and a folder that goes.
        try await machine.sh("rm -r b/2 a; mkdir b/2")
        let result = try await RemoteFiles.list(folders, unless: known)
        #expect(try result[folders[1]]?.get().entries.first { $0.name == "2" }?.kind == .folder)
        #expect(result[folders[0]] == .failure(.notFound(machine.home + "/a")))
        // A machine can't claim that for a folder nobody asked about like that.
        let liar = ScriptedMachine.register { _ in .printed("same\0\0/\0") }
        let folder = try #require(RemotePath(machine: liar, absolutePath: "/home/me")).url(isDirectory: true)
        await #expect(throws: RemoteCommandError.unexpectedAnswer) { try await RemoteFiles.list(folder) }
    }

    @Test func aHugeFolderIsCutWithoutHarmToTheNext() async throws {
        let machine = try await PretendMachine()
        try await machine.sh(#"mkdir big small; echo x > small/one; cd big; n=$(printf '%0240d' 0); i=0; while [ $i -lt 90 ]; do set --; j=0; while [ $j -lt 60 ]; do set -- "$@" "$n$i.$j"; j=$((j+1)); done; mkdir "$@"; i=$((i+1)); done"#)
        let folders = try [machine.url("big"), machine.url("small")]
        let result = try await RemoteFiles.list(folders)
        let big = try #require(try result[folders[0]]?.get())
        #expect(big.isCut && big.entries.count > 3500 && big.entries.count < 5000, "\(big.entries.count)")
        #expect(big.entries.allSatisfy { $0.name.count >= 243 })
        #expect(try result[folders[1]]?.get().entries.map(\.name) == ["one"])
        let few = try await RemoteFiles.list(folders[0], limit: 10)
        #expect(few.isCut && few.entries.count == 10)
    }

    @Test func aHostileListingNamesNothingElse() async throws {
        let machine = ScriptedMachine.register { _ in .printed("-f..\0-f.\0-fa/b\0-f/etc\0-f\0-fgood\0end\0\0/\0") }
        let folder = try #require(RemotePath(machine: machine, absolutePath: "/home/me")).url(isDirectory: true)
        let listing = try await RemoteFiles.list(folder)
        #expect(listing.entries.map(\.name) == ["good"])
        for answer in ["", "end\0", "end\0\0/\0end\0\0/\0"] {
            let machine = ScriptedMachine.register { _ in .printed(answer) }
            let folder = try #require(RemotePath(machine: machine, absolutePath: "/home/me")).url(isDirectory: true)
            await #expect(throws: (any Error).self) { try await RemoteFiles.list(folder) }
        }
    }

    // MARK: Walking

    @Test func walksAFolderThatGitDoesNotKnow() async throws {
        struct NoRepository: Error {}
        let machine = try await PretendMachine()
        try await machine.sh("mkdir -p d/src/deep d/.git d/node_modules/x 'd/a b'; cd d; echo x > .env; echo x > top; echo x > src/deep/c; echo x > .git/HEAD; echo x > node_modules/x/y; echo x > 'a b/new\nline'; ln -s .. up")
        let root = try machine.url("d")
        let all = try await RemoteFiles.paths(below: root, limit: 100) { throw NoRepository() }
        #expect(all == [".env", "a b/new\nline", "src/deep/c", "top", "up"])
        // What lies deepest goes first.
        #expect(try await RemoteFiles.walk(root, limit: 4) == [".env", "a b/new\nline", "top", "up"])
        #expect(try await RemoteFiles.paths(below: root, limit: 100) { ["from git"] } == ["from git"])
    }

    /// An empty list would say that the folder is empty.
    @Test func aFolderThatCannotBeWalkedSaysWhy() async throws {
        struct Broken: Error {}
        let machine = try await PretendMachine()
        try await machine.sh("echo x > f")
        await #expect(throws: RemoteFiles.Failure.notFound(machine.home + "/nope")) { try await RemoteFiles.walk(machine.url("nope"), limit: 10) }
        let root = try machine.url()
        // The walk would take as long again.
        let before = machine.commands.count
        await #expect(throws: RemoteCommandError.timedOut) { try await RemoteFiles.paths(below: root, limit: 10) { throw RemoteCommandError.timedOut } }
        #expect(machine.commands.count == before)
        machine.disconnect()
        await #expect(throws: RemoteCommandError.notConnected) { try await RemoteFiles.paths(below: root, limit: 10) { throw Broken() } }
    }

    // MARK: Reading

    @Test func readsOnlyWhatChanged() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo one > f; touch -t 202001020304 f")
        let url = try file("f", on: machine)
        var (text, print) = try await read(url)
        #expect(text == "one\n")
        guard case let .unchanged(second) = try await RemoteFiles.read(url, limit: 100, unless: print) else { Issue.record("read again"); return }
        print = second
        // Same length and, where the clock is coarse, the same stamp.
        try await machine.sh("echo two > f")
        guard case let .contents(data, third) = try await RemoteFiles.read(url, limit: 100, unless: print) else { Issue.record("not noticed"); return }
        #expect(String(decoding: data, as: UTF8.self) == "two\n")
        // Written again with the same contents: known by the hash, and nothing is sent.
        try await machine.sh("echo two > f2; mv f2 f")
        guard case let .unchanged(fourth) = try await RemoteFiles.read(url, limit: 100, unless: third) else { Issue.record("read again"); return }
        #expect(fourth.stamp != third.stamp && fourth.sha256 == third.sha256)
        try await machine.sh("rm f")
        guard case .notAFile(.missing) = try await RemoteFiles.read(url, limit: 100, unless: fourth) else { Issue.record("not noticed"); return }
        guard case .unchanged = try await RemoteFiles.read(url, limit: 100, unless: .missing) else { Issue.record("not known"); return }
    }

    /// The stamp of a file that was only just written proves nothing: it can be written again within
    /// what the clock can tell apart.
    @Test func anUnsettledStampIsNotTrusted() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo two > f")
        let url = try file("f", on: machine)
        var print = try await read(url).print
        print.sha256 = String(repeating: "0", count: 64)
        print.isSettled = false
        guard case .contents = try await RemoteFiles.read(url, limit: 100, unless: print) else { Issue.record("trusted"); return }
        print.isSettled = true
        guard case .unchanged = try await RemoteFiles.read(url, limit: 100, unless: print) else { Issue.record("not trusted"); return }
    }

    @Test func theLimitAppliesOverThere() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("head -c 100000 /dev/zero > big")
        guard case let .tooLarge(head, print) = try await RemoteFiles.read(file("big", on: machine), limit: 99_999) else { Issue.record("sent"); return }
        #expect(head.count == 8000 && print.size == 100_000)
        // Not even crossed the line to be thrown away here.
        let output = try await RemoteCommandRunners.run(#require(machine.commands.last), on: machine.id)
        #expect(output.stdout.count < 9000)
        guard case let .contents(data, _) = try await RemoteFiles.read(file("big", on: machine), limit: 100_000) else { Issue.record("refused"); return }
        #expect(data == Data(count: 100_000))
    }

    @Test func tellsWhyThereIsNothingToRead() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir d shut; echo x > shut/f; echo x > closed; mkfifo pipe; ln -s d link; ln -s loop loop; chmod 000 closed shut")
        for (name, kind) in [("d", RemoteFiles.Kind.folder), ("link", .folder), ("pipe", .other), ("nope", .missing), ("no/pe", .missing), ("loop", .missing)] {
            guard case let .notAFile(print) = try await RemoteFiles.read(file(name, on: machine), limit: 10) else { Issue.record("\(name)"); continue }
            #expect(print.kind == kind, "\(name)")
        }
        if try await !isRoot(on: machine) {
            for name in ["closed", "shut/f", "shut/deeper/f"] {
                await #expect(throws: RemoteFiles.Failure.notReadable(machine.home + "/" + name)) { try await RemoteFiles.read(file(name, on: machine), limit: 10) }
            }
        }
        try await machine.sh("chmod 755 shut closed")
    }

    @Test func staysInsideTheFolder() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir -p repo/sub repo-other; echo in > repo/in; echo out > out; echo out > repo-other/f; ln -s ../out repo/leak; ln -s .. repo/up; ln -s sub/../in repo/fine; ln -s repo short")
        let root = try machine.url("repo")
        for name in ["repo/in", "repo/fine", "short/in"] {
            guard case .contents = try await RemoteFiles.read(file(name, on: machine), limit: 10, inside: root) else { Issue.record("\(name)"); continue }
        }
        for name in ["repo/leak", "repo/up/out", "out", "repo-other/f"] {
            await #expect(throws: RemoteFiles.Failure.outside, "\(name)") { try await RemoteFiles.read(file(name, on: machine), limit: 10, inside: root) }
        }
    }

    // MARK: Writing

    @Test func writesThroughALinkAndKeepsTheMode() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir real; echo old > real/f; chmod 750 real/f; ln -s real/f one; ln -s one two")
        let url = try file("two", on: machine)
        let print = try await RemoteFiles.write(Data("new\n".utf8), to: url, expecting: read(url).print)
        #expect(try await machine.sh("cat real/f; ls -l real/f | cut -c 1-10; [ -L two ] && [ -L one ] && echo links") == "new\n-rwxr-x---\nlinks\n")
        // What it returns is good for the next save and the next look.
        guard case .unchanged = try await RemoteFiles.read(url, limit: 100, unless: print) else { Issue.record("not known"); return }
        _ = try await RemoteFiles.write(Data(), to: url, expecting: print)
        #expect(try await machine.sh("wc -c < real/f").trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        #expect(try await leftovers(on: machine) == "")
    }

    @Test func aNewFileGetsTheUsualMode() async throws {
        let machine = try await PretendMachine()
        _ = try await RemoteFiles.write(Data("x".utf8), to: file("new", on: machine), expecting: .missing)
        #expect(try await machine.sh("touch usual; ls -l new | cut -c 1-10") == machine.sh("ls -l usual | cut -c 1-10"))
    }

    @Test func neverReplacesAnUnseenEdit() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo old > f")
        let url = try file("f", on: machine)
        let print = try await read(url).print
        // As long as the old contents, and with the old times.
        try await machine.sh("cp -p f times; echo new > f; touch -r times f")
        await #expect(throws: RemoteFiles.Failure.changed) { try await RemoteFiles.write(Data("mine".utf8), to: url, expecting: print) }
        #expect(try await machine.sh("cat f") == "new\n")
        await #expect(throws: RemoteFiles.Failure.changed) { try await RemoteFiles.write(Data("mine".utf8), to: url, expecting: .missing) }
        #expect(try await machine.sh("cat f") == "new\n")
        try await machine.sh("rm f")
        await #expect(throws: RemoteFiles.Failure.changed) { try await RemoteFiles.write(Data("mine".utf8), to: url, expecting: print) }
        #expect(try await machine.sh("ls -A") == "times\n")
    }

    /// Without a program that makes a hash the stamp decides.
    @Test func comparesTheStampWithoutAHash() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo old > f")
        let url = try file("f", on: machine)
        var print = try await read(url).print
        print.sha256 = nil
        try await machine.sh("echo longer > f")
        await #expect(throws: RemoteFiles.Failure.changed) { try await RemoteFiles.write(Data("mine".utf8), to: url, expecting: print) }
        var fresh = try await read(url).print
        fresh.sha256 = nil
        _ = try await RemoteFiles.write(Data("mine".utf8), to: url, expecting: fresh)
        #expect(try await machine.sh("cat f") == "mine")
    }

    @Test func saysWhyItCannotWrite() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir d locked; echo old > ro; chmod 444 ro; echo old > locked/f; chmod 555 locked")
        func failure(_ name: String, _ expected: RemoteFiles.Failure, _ print: RemoteFiles.Fingerprint) async throws {
            await #expect(throws: expected, "\(name)") { try await RemoteFiles.write(Data("new".utf8), to: file(name, on: machine), expecting: print) }
        }
        try await failure("d", .notAFile(machine.home + "/d"), .missing)
        try await failure("no/f", .folderMissing(machine.home + "/no/f"), .missing)
        if try await !isRoot(on: machine) {
            try await failure("ro", .readOnly(machine.home + "/ro"), read(file("ro", on: machine)).print)
            try await failure("locked/f", .folderNotWritable(machine.home + "/locked/f"), read(file("locked/f", on: machine)).print)
            try await failure("locked/new", .folderNotWritable(machine.home + "/locked/new"), .missing)
        }
        #expect(try await machine.sh("cat ro locked/f") == "old\nold\n")
        try await machine.sh("chmod 755 locked")
        #expect(try await leftovers(on: machine) == "")
    }

    /// Needs a container with a tiny file system: `docker run --tmpfs /small:size=64k,mode=1777`.
    @Test(.enabled(if: PretendMachine.container != nil)) func aFullDiskLeavesTheOldFile() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("rm -rf /small/*; echo old > /small/f")
        let url = try #require(RemotePath(machine: machine.id, absolutePath: "/small/f")).url(isDirectory: false)
        await #expect(throws: RemoteFiles.Failure.diskFull) { try await RemoteFiles.write(Data(count: 200_000), to: url, expecting: read(url).print) }
        #expect(try await machine.sh("cat /small/f; ls -A /small") == "old\nf\n")
    }

    /// The machine sees the end of the input as soon as the connection breaks.
    @Test func halfAFileIsNeverPutInPlace() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo old > f")
        let broken = ScriptedMachine.register { command in
            var command = command
            command.stdin = command.stdin.prefix(3)
            _ = try await RemoteCommandRunners.run(command, on: machine.id)
            throw CocoaError(.fileReadUnknown)
        }
        let print = try await read(file("f", on: machine)).print
        let url = try #require(RemotePath(machine: broken, absolutePath: machine.home + "/f")).url(isDirectory: false)
        do {
            _ = try await RemoteFiles.write(Data("new contents".utf8), to: url, expecting: print)
            Issue.record("confirmed")
        } catch let RemoteFiles.Failure.unconfirmed(reason) {
            #expect(!reason.isEmpty)
        }
        #expect(try await machine.sh("cat f; ls -A") == "old\nf\n")
    }

    /// What the helper does when the connection is gone: SIGTERM to the whole group.
    @Test func aStoppedSaveCleansUp() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo old > f")
        let captured = Mutex<RemoteCommand?>(nil)
        let recorder = ScriptedMachine.register { command in
            captured.withLock { $0 = command }
            throw CocoaError(.fileReadUnknown)
        }
        let url = try #require(RemotePath(machine: recorder, absolutePath: machine.home + "/f")).url(isDirectory: false)
        _ = try? await RemoteFiles.write(Data("new".utf8), to: url, expecting: read(file("f", on: machine)).print)
        let command = try #require(captured.withLock { $0 })
        try await machine.sh("mkfifo input; echo '\(Data(command.argv[2].utf8).base64EncodedString())' | base64 -d > script")
        // The fifo keeps `cat` waiting for more. A shell acts on a signal once that has ended.
        let arguments = command.argv.dropFirst(4).map { "'\($0)'" }.joined(separator: " ")
        try await machine.sh("""
            LC_ALL=C /bin/sh script \(arguments) < input > answer 2>/dev/null &
            exec 3> input
            printf ne >&3
            while [ "$(cat .archipel-save.* 2>/dev/null)" != ne ]; do :; done
            kill -TERM $!
            exec 3>&-
            wait $! || true
            """)
        #expect(try await machine.sh("cat f; wc -c < answer | tr -d ' '; find . -name '.archipel*'") == "old\n0\n")
    }

    @Test func clearsAwayOldLeftoversOnly() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir sub; for f in .archipel-save.old sub/.archipel-save.old other; do echo x > $f; touch -t 202001020304 $f; done; echo x > .archipel-save.fresh")
        _ = try await RemoteFiles.write(Data("x".utf8), to: file("f", on: machine), expecting: .missing)
        #expect(try await machine.sh("find . -type f | sort") == "./.archipel-save.fresh\n./f\n./other\n./sub/.archipel-save.old\n")
    }

    @Test func withoutAConnectionNothingIsUncertain() async throws {
        let machine = try await PretendMachine()
        machine.disconnect()
        await #expect(throws: RemoteCommandError.notConnected) { try await RemoteFiles.write(Data(), to: file("f", on: machine), expecting: .missing) }
        await #expect(throws: RemoteCommandError.notConnected) { try await RemoteFiles.read(file("f", on: machine), limit: 1) }
    }

    @Test func nothingOnThisMacIsTouched() async throws {
        let decoy = try RemoteDecoy()
        let before = try decoy.snapshot()
        let local = decoy.local.appending(path: RemoteDecoy.fileName)
        await #expect(throws: RemoteFolderError()) { try await RemoteFiles.read(local, limit: 100) }
        await #expect(throws: RemoteFolderError()) { try await RemoteFiles.write(Data(), to: local, expecting: .missing) }
        await #expect(throws: RemoteFolderError()) { try await RemoteFiles.list(decoy.local) }
        await #expect(throws: RemoteFolderError()) { try await RemoteFiles.stamps(of: [local]) }
        await #expect(throws: RemoteCommandError.notConnected) { try await RemoteFiles.write(Data(), to: decoy.remote.appending(path: RemoteDecoy.fileName), expecting: .missing) }
        #expect(try decoy.snapshot() == before)
    }

    @Test func contentsAreNeverInArguments() async throws {
        let machine = try await PretendMachine()
        _ = try await RemoteFiles.write(Data("very secret".utf8), to: file("f", on: machine), expecting: .missing)
        #expect(machine.commands.allSatisfy { !$0.argv.joined().contains("very secret") })
    }

    // MARK: Stamps

    @Test func aStampTellsWhetherSomethingWasDone() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir d; echo x > f; ln -s d link")
        let items = try ["d", "nope", "f", "link"].map { try file($0, on: machine) }
        let before = try await RemoteFiles.stamps(of: items)
        #expect(items.map { before[$0]?.kind } == [.folder, .missing, .file, .other])
        #expect(try await RemoteFiles.stamps(of: items) == before)
        try await machine.sh("echo longer > f")
        let after = try await RemoteFiles.stamps(of: items)
        #expect(after[items[2]] != before[items[2]])
        #expect(after[items[0]] == before[items[0]] && after[items[3]] == before[items[3]])
    }

    // MARK: Checks

    @MainActor @Test func looksDoNotOverlapAndSlowDownWhenTheyFail() async throws {
        let time = Mutex(ContinuousClock.now)
        let check = RemoteCheck { time.withLock { $0 } }
        var looks = 0
        let gate = Gate()
        let first = Task { await check.run(isUrgent: false) { looks += 1; await gate.pass() } }
        await gate.reached()
        let second = Task { await check.run(isUrgent: false) { Issue.record("two at once") } }
        let third = Task { await check.run(isUrgent: true) { Issue.record("two at once") } }
        await Task.yield()
        await Task.yield()
        #expect(looks == 1)
        gate.open()
        for task in [first, second, third] { await task.value }
        // The urgent one wanted a look that started after it asked.
        #expect(looks == 2)

        func poll(_ error: (any Error)?) async { await check.run(isUrgent: false) { looks += 1; if let error { throw error } } }
        looks = 0
        await poll(RemoteCommandError.timedOut)
        await poll(nil)
        #expect(looks == 1)
        time.withLock { $0 += .seconds(4) }
        await poll(RemoteCommandError.timedOut)
        time.withLock { $0 += .seconds(4) }
        await poll(nil)
        #expect(looks == 2)
        await check.run(isUrgent: true) { looks += 1 }
        await poll(RemoteCommandError.notConnected)
        await poll(nil)
        #expect(looks == 5)
    }

    @MainActor @Test func aLookThatIsNotWantedAnyMoreIsStopped() async throws {
        let check = RemoteCheck()
        let gate = Gate()
        var wasStopped = false
        let first = Task {
            await check.run(isUrgent: false) {
                await gate.pass()
                wasStopped = Task.isCancelled
                try Task.checkCancellation()
            }
        }
        await gate.reached()
        check.cancel()
        // The next one waits neither for it nor because it failed.
        var looks = 0
        await check.run(isUrgent: false) { looks += 1 }
        #expect(looks == 1 && !wasStopped)
        gate.open()
        await first.value
        #expect(wasStopped)
        await check.run(isUrgent: false) { looks += 1 }
        #expect(looks == 2)
        check.cancel()
    }

    @MainActor @Test func aChangeIsAboutOneMachine() throws {
        let decoy = try RemoteDecoy()
        let machine = try #require(RemotePath(decoy.remote)).machine
        let note = Notification(name: RemoteFiles.didChange, object: machine as NSUUID)
        #expect(RemoteFiles.isAbout(note, decoy.remote))
        #expect(!RemoteFiles.isAbout(note, decoy.local))
        #expect(!RemoteFiles.isAbout(Notification(name: RemoteFiles.didChange, object: UUID() as NSUUID), decoy.remote))
    }
}
