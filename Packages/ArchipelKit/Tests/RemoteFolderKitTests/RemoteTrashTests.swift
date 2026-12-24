import Foundation
import Synchronization
import Testing
import TestSupport
@testable import RemoteFolderKit

struct RemoteTrashTests {
    /// The freedesktop trash is what every system but macOS has. Here the script is made to believe
    /// it is on one by a `uname` of its own.
    enum System: CaseIterable { case mac, other }

    static let systems: [System] = PretendMachine.container == nil ? System.allCases : [.other]

    private func machine(_ system: System, tools: String? = nil) async throws -> (PretendMachine, files: String) {
        let tools = try tools ?? (system == .other && PretendMachine.container == nil ? Self.uname.get() : nil)
        let machine = try await PretendMachine(path: (tools.map { $0 + ":" } ?? "") + "/usr/bin:/bin")
        try await machine.sh("mkdir work")
        return (machine, system == .mac ? ".Trash" : ".local/share/Trash/files")
    }

    private static let uname = Result { try tool("uname", "echo Linux") }

    /// A folder with one program in it.
    private static func tool(_ name: String, _ script: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "archipel-tool-" + name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return folder.path
    }

    private func url(_ path: String, on machine: PretendMachine) throws -> URL {
        try #require(RemotePath(machine: machine.id, absolutePath: machine.home + "/" + path)).url(isDirectory: false)
    }

    /// The accent is decomposed because `Process`, which `PretendMachine` runs on, does that to its arguments.
    private static let names = [
        "plain.txt", "-rf", "a b", "*", "it's \"q\" $HOME `id`", "back\\slash", "line\nbreak", "ends in break\n", "gro\u{308}ße 日本語", ".hidden", "100%", "a.tar.gz",
        String(repeating: "n", count: 255), String(repeating: "日", count: 80) + ".swift",
    ]

    @Test(arguments: systems) func movesAnyName(_ system: System) async throws {
        let (machine, files) = try await machine(system)
        let items = try Self.names.map { try url("work/" + $0, on: machine) }
        for name in Self.names {
            try await machine.sh("printf %s " + quoted(name) + " > work/" + quoted(name))
        }
        let before = machine.commands.count
        #expect(try await RemoteTrash.trash(items, in: machine.url("work")).isEmpty)
        #expect(machine.commands.count == before + 1)
        #expect(try await machine.sh("ls -A work") == "")
        // Everything is there, with its contents.
        #expect(try await machine.sh("cd \(files); for f in * .[!.]*; do cat \"./$f\"; printf '\\001'; done").split(separator: "\u{1}").map(String.init).sorted() == Self.names.sorted())
    }

    @Test func leavesWhatTheSpecificationAsksFor() async throws {
        let (machine, files) = try await machine(.other)
        try await machine.sh("echo x > 'work/größe 100%.txt'")
        #expect(try await RemoteTrash.trash([url("work/größe 100%.txt", on: machine)], in: machine.url("work")).isEmpty)
        #expect(try await machine.sh("ls \(files)") == "größe 100%.txt\n")
        let lines = try await machine.sh("cat .local/share/Trash/info/*.trashinfo").split(separator: "\n").map(String.init)
        #expect(lines.count == 3 && lines[0] == "[Trash Info]")
        #expect(lines[1] == "Path=\(machine.home)/work/gr%C3%B6%C3%9Fe%20100%25.txt")
        #expect(lines[2].wholeMatch(of: /DeletionDate=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d/) != nil)
        #expect(try await machine.sh("ls -ld .local/share/Trash/files | cut -c1-10") == "drwx------\n")
    }

    @Test(arguments: systems) func aNameThatIsTakenGetsANumber(_ system: System) async throws {
        let (machine, files) = try await machine(system)
        for n in 1...3 {
            try await machine.sh("mkdir -p work/sub; echo \(n) > work/a.txt; echo sub\(n) > work/sub/a.txt")
            #expect(try await RemoteTrash.trash([url("work/a.txt", on: machine), url("work/sub/a.txt", on: machine)], in: machine.url("work")).isEmpty)
        }
        #expect(try await machine.sh("cd \(files); cat *").split(separator: "\n").sorted() == ["1", "2", "3", "sub1", "sub2", "sub3"])
        #expect(try await machine.sh("ls \(files)").split(separator: "\n").contains("a 2.txt"))
    }

    /// Two windows, or a file manager, can be at it at the same time.
    @Test func filesOfOneNameTrashedAtOnceAreAllKept() async throws {
        let (machine, files) = try await machine(.other)
        try await machine.sh("for i in 1 2 3 4 5 6 7 8; do mkdir work/$i; for n in a b c d; do echo $i$n > work/$i/$n; done; done")
        try await withThrowingTaskGroup(of: [RemoteTrash.Leftover].self) { group in
            for i in 1...8 {
                group.addTask { try await RemoteTrash.trash(["a", "b", "c", "d"].map { try url("work/\(i)/\($0)", on: machine) }, in: machine.url("work")) }
            }
            for try await left in group { #expect(left.isEmpty) }
        }
        let expected = (1...8).flatMap { i in ["a", "b", "c", "d"].map { "\(i)\($0)" } }
        #expect(try await machine.sh("cat \(files)/*").split(separator: "\n").map(String.init).sorted() == expected)
    }

    /// `mv -n` can end well without having moved anything.
    @Test(.enabled(if: PretendMachine.container == nil)) func aMoveThatDidNothingIsNoticed() async throws {
        let (machine, _) = try await machine(.mac, tools: Self.tool("mv", "exit 0"))
        try await machine.sh("echo x > work/a")
        let item = try url("work/a", on: machine)
        #expect(try await RemoteTrash.trash([item], in: machine.url("work")) == [.init(url: item)])
    }

    @Test(arguments: systems) func aLinkIsMovedAndNotFollowed(_ system: System) async throws {
        let (machine, files) = try await machine(system)
        try await machine.sh("mkdir kept; echo x > kept/file; ln -s ../kept work/link; ln -s nowhere work/dangling")
        #expect(try await RemoteTrash.trash([url("work/link", on: machine), url("work/dangling", on: machine)], in: machine.url("work"), skipsFolders: true).isEmpty)
        #expect(try await machine.sh("cat kept/file; ls -A work; readlink \(files)/link; readlink \(files)/dangling") == "x\n../kept\nnowhere\n")
    }

    @Test(arguments: systems) func foldersGoWholeOrNotAtAll(_ system: System) async throws {
        let (machine, files) = try await machine(system)
        try await machine.sh("mkdir -p work/a/b; echo x > work/a/b/c")
        let items = [try url("work/a/b/c", on: machine), try url("work/a", on: machine)]
        #expect(try await RemoteTrash.trash([items[1]], in: machine.url("work"), skipsFolders: true).isEmpty)
        #expect(try await machine.sh("cat work/a/b/c") == "x\n")
        #expect(try await RemoteTrash.trash(items, in: machine.url("work")).isEmpty)
        #expect(try await machine.sh("ls -A work; cat \(files)/a/b/c") == "x\n")
    }

    @Test(arguments: systems) func nothingOutsideTheFolderIsTouched(_ system: System) async throws {
        let (machine, _) = try await machine(system)
        try await machine.sh("mkdir work2; echo x > work2/file; echo x > file; ln -s .. work/up; ln -s ../work2 work/other")
        let work = try machine.url("work")
        for item in ["file", "work2/file", "work"] {
            await #expect(throws: RemoteFolderError()) { try await RemoteTrash.trash([url(item, on: machine)], in: work) }
        }
        let elsewhere = try #require(RemotePath(machine: UUID(), absolutePath: machine.home + "/work/x")).url(isDirectory: false)
        await #expect(throws: RemoteFolderError()) { try await RemoteTrash.trash([elsewhere], in: work) }
        await #expect(throws: RemoteFolderError()) { try await RemoteTrash.trash([URL(filePath: "/tmp/x")], in: work) }
        let items = [try url("work/up/file", on: machine), try url("work/other/file", on: machine)]
        #expect(try await RemoteTrash.trash(items, in: work) == items.map { .init(url: $0) })
        #expect(try await machine.sh("cat file work2/file") == "x\nx\n")
    }

    @Test(arguments: systems) func whatIsLeftIsReported(_ system: System) async throws {
        let (machine, files) = try await machine(system)
        try await machine.sh("echo x > work/a; echo x > .Trash; echo x > .local")
        let items = [try url("work/a", on: machine), try url("work/gone", on: machine)]
        #expect(try await RemoteTrash.trash([items[0]], in: machine.url("work")) == [.init(url: items[0])])
        #expect(try await machine.sh("cat work/a") == "x\n")
        try await machine.sh("rm .Trash .local")
        #expect(try await RemoteTrash.trash(items, in: machine.url("work")).isEmpty)
        #expect(try await machine.sh("ls \(files)") == "a\n")
        // A name that is not text comes back from git like this.
        let unreadable = try url("work/caf\u{FFFD}", on: machine)
        #expect(try await RemoteTrash.trash([unreadable], in: machine.url("work")) == [.init(url: unreadable)])
    }

    /// Root may write everywhere, and that is who the containers have.
    @Test(.enabled(if: PretendMachine.container == nil), arguments: systems) func aFolderThatCannotBeWrittenKeepsItsFiles(_ system: System) async throws {
        let (machine, files) = try await machine(system)
        try await machine.sh("mkdir work/locked; echo x > work/locked/a; echo x > work/b; chmod 555 work/locked")
        let items = [try url("work/locked/a", on: machine), try url("work/b", on: machine)]
        #expect(try await RemoteTrash.trash(items, in: machine.url("work")) == [.init(url: items[0], reason: .notPermitted)])
        #expect(try await machine.sh("cat work/locked/a; ls \(files); chmod 755 work/locked") == "x\nb\n")
    }

    /// macOS hides what is in the trash from a program that came over ssh.
    @Test(.enabled(if: PretendMachine.container == nil)) func aTrashThatCannotBeReadGetsNamesOfItsOwn() async throws {
        let (machine, _) = try await machine(.mac)
        try await machine.sh("mkdir .Trash; echo old > .Trash/a.txt; echo new > work/a.txt; chmod 300 .Trash")
        #expect(try await RemoteTrash.trash([url("work/a.txt", on: machine)], in: machine.url("work")).isEmpty)
        let names = try await machine.sh("chmod 700 .Trash; cat .Trash/a.txt; ls .Trash").split(separator: "\n").map(String.init)
        #expect(names.count == 3 && names[0] == "old")
        #expect(names.dropFirst().contains { $0.wholeMatch(of: /a \d+\.\d+\.1\.txt/) != nil }, "\(names)")
    }

    @Test(.enabled(if: PretendMachine.container != nil)) func fromAnotherFileSystemItIsCopiedUnlessItIsLarge() async throws {
        let (machine, files) = try await machine(.other)
        let folder = "/dev/shm/" + UUID().uuidString
        try await machine.sh("mkdir -p \(folder)/dir; echo small > \(folder)/dir/small; head -c 3000000 /dev/zero > \(folder)/large; ln -s /etc \(folder)/link")
        let root = try #require(RemotePath(machine: machine.id, absolutePath: folder)).url(isDirectory: true)
        let items = try ["dir", "large", "link"].map { try #require(RemotePath(machine: machine.id, absolutePath: folder + "/" + $0)).url(isDirectory: false) }
        #expect(try await RemoteTrash.trash(items, in: root, skipsFolders: false, copyLimit: 1000) == [.init(url: items[1], reason: .tooLarge)])
        #expect(try await machine.sh("ls \(folder); cat \(files)/dir/small; readlink \(files)/link; wc -c < \(folder)/large") == "large\nsmall\n/etc\n3000000\n")
    }

    /// Two file systems, as far as `stat` can tell.
    @Test(.enabled(if: PretendMachine.container == nil)) func whatIsTooLargeToCopySaysSo() async throws {
        let (machine, _) = try await machine(.mac, tools: Self.tool("stat", #"case "$3" in */.Trash) echo 1 ;; *) echo 2 ;; esac"#))
        try await machine.sh("mkdir work/large; head -c 200000 /dev/zero > work/large/file; echo x > work/small")
        let items = [try url("work/large", on: machine), try url("work/small", on: machine)]
        let left = try await RemoteTrash.trash(items, in: machine.url("work"), skipsFolders: false, copyLimit: 100)
        #expect(left == [.init(url: items[0], reason: .tooLarge)])
        #expect(try await machine.sh("ls work .Trash") == ".Trash:\nsmall\n\nwork:\nlarge\n")
    }

    @Test func manyItemsStayWithinWhatOneCommandTakes() async throws {
        let sizes = Mutex<[Int]>([])
        let id = ScriptedMachine.register { command in
            let count = (command.argv.count - 7) / 4
            sizes.withLock { $0.append(command.argv.reduce(0) { $0 + $1.utf8.count }) }
            return .printed(String(repeating: "m", count: count - 1) + "l")
        }
        let folder = try #require(RemotePath(machine: id, absolutePath: "/work"))
        let items = try (0..<2000).map { try #require(RemotePath(machine: id, absolutePath: "/work/" + String(repeating: "ü", count: 50) + "\($0)")).url(isDirectory: false) }
        let left = try await RemoteTrash.trash(items, in: folder.url(isDirectory: true))
        #expect(left.count == sizes.withLock { $0.count } && left.last?.url == items.last)
        #expect(sizes.withLock { $0.allSatisfy { $0 < 128 << 10 } })
    }

    @Test(arguments: ["", "mm", "m\n"]) func anAnswerThatDoesNotFitIsAnError(_ answer: String) async throws {
        let id = ScriptedMachine.register { _ in .printed(answer) }
        let folder = try #require(RemotePath(machine: id, absolutePath: "/work")).url(isDirectory: true)
        let item = try #require(RemotePath(machine: id, absolutePath: "/work/a")).url(isDirectory: false)
        await #expect(throws: RemoteCommandError.unexpectedAnswer) { try await RemoteTrash.trash([item], in: folder) }
        #expect(try await RemoteTrash.trash([], in: folder).isEmpty)
    }

    private func quoted(_ name: String) -> String {
        "'" + name.replacing("'", with: "'\\''") + "'"
    }
}
