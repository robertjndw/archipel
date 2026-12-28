import Foundation
import Testing
import TestSupport
@testable import RemoteFolderKit

struct RemoteFolderListingTests {
    private func names(_ listing: RemoteFolderListing) -> [String] { listing.folders.map(\.name) }

    @Test func listsFoldersOnly() async throws {
        let machine = try await PretendMachine()
        try await machine.sh(#"""
            mkdir -p code/repo/.git/deep code/tree code/.hidden "code/a b" "code/it's \"q\" \$x \\n" code/-n code/ü "code/$(printf 'new\nline')"
            echo gitdir > code/tree/.git
            echo x > code/file
            ln -s repo code/link; ln -s nowhere code/broken; ln -s circle code/circle; ln -s file code/filelink
            """#)
        let listing = try await RemoteFolderListing.list("~/code", on: machine.id)
        #expect(Set(names(listing)) == ["repo", "tree", ".hidden", "a b", #"it's "q" $x \n"#, "-n", "ü", "new\nline", "link"])
        #expect(Set(listing.folders.filter(\.isRepository).map(\.name)) == ["repo", "tree", "link"])
        #expect(listing.folders.filter(\.isHidden).map(\.name) == [".hidden"])
        #expect(!listing.isCut && !listing.isRepository)
        #expect(listing.folder == (try machine.url("code")))
        for folder in listing.folders { #expect(RemotePath(folder.url)?.absolutePath == machine.home + "/code/" + folder.name) }
        #expect(machine.commands.count == 1)
        #expect(try await RemoteFolderListing.list("code/repo", on: machine.id).isRepository)
        #expect(try await RemoteFolderListing.list("code/a b", on: machine.id).folders.isEmpty)
        #expect(try await !RemoteFolderListing.list("/", on: machine.id).folders.isEmpty)
    }

    /// Only Linux has file systems that take such a name.
    @Test(.enabled(if: PretendMachine.container != nil)) func namesThatAreNotTextAreLeftOut() async throws {
        let machine = try await PretendMachine()
        try await machine.sh(#"mkdir -p d/ok "d/$(printf 'bad\377')"; mkdir "$(printf 'e\377')"; ln -s "$(printf 'e\377')" e"#)
        #expect(names(try await RemoteFolderListing.list("d", on: machine.id)) == ["ok"])
        await #expect(throws: RemoteFolderListing.Failure.unusableName) { try await RemoteFolderListing.list("e", on: machine.id) }
    }

    @Test func resolvesWhatTheUserTypes() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir -p real/sub; ln -s real/sub short; mkdir -- '-dash' '~odd'")
        for (typed, place) in [("", ""), ("~", ""), ("~/", ""), ("~/short", "real/sub"), ("short/../", "real"), ("real//./sub/", "real/sub"), ("-dash", "-dash"), ("~odd", "~odd")] {
            #expect(try await RemoteFolderListing.resolve(typed, on: machine.id) == machine.url(place), "\(typed)")
        }
        #expect(try await RemoteFolderListing.resolve(machine.home + "/short", on: machine.id) == machine.url("real/sub"))
        #expect(try await RemotePath(RemoteFolderListing.resolve("/", on: machine.id))?.absolutePath == "/")
    }

    @Test func saysWhatIsWrong() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo x > file; mkdir locked shut; chmod 311 locked; chmod 000 shut")
        await #expect(throws: RemoteFolderListing.Failure.notFound("nowhere")) { try await RemoteFolderListing.list("nowhere", on: machine.id) }
        await #expect(throws: RemoteFolderListing.Failure.notAFolder("file")) { try await RemoteFolderListing.list("file", on: machine.id) }
        await #expect(throws: RemoteFolderListing.Failure.unusableName) { try await RemoteFolderListing.list("a\0b", on: machine.id) }
        // Nothing is closed to root, which is who runs in a container.
        if PretendMachine.container == nil {
            for name in ["locked", "shut"] {
                await #expect(throws: RemoteFolderListing.Failure.notReadable(name)) { try await RemoteFolderListing.list(name, on: machine.id) }
            }
        }
        try await machine.sh("chmod 755 locked shut")
    }

    @Test func aHugeFolderIsCut() async throws {
        let machine = try await PretendMachine()
        // Names long enough to reach the limit of the answer with few of them.
        try await machine.sh(#"mkdir big; cd big; n=$(printf '%0240d' 0); i=0; while [ $i -lt 90 ]; do set --; j=0; while [ $j -lt 50 ]; do set -- "$@" "$n$i.$j"; j=$((j+1)); done; mkdir "$@"; i=$((i+1)); done"#)
        let cut = try await RemoteFolderListing.list("big", on: machine.id)
        #expect(cut.isCut && cut.folders.count > 4000 && cut.folders.count < 4500, "\(cut.folders.count)")
        #expect(cut.folders.allSatisfy { $0.name.count >= 243 })
        let few = try await RemoteFolderListing.list("big", on: machine.id, limit: 10)
        #expect(few.isCut && few.folders.count == 10)
    }

    @Test func aHostileAnswerNamesNothingElse() async throws {
        let machine = ScriptedMachine.register { _ in .printed("ok\0-/home/me\n\0-..\0-.\0-a/b\0-/etc\0-\0xodd\0rgood\0end\0") }
        let listing = try await RemoteFolderListing.list(on: machine)
        #expect(names(listing) == ["good", "odd"])
        #expect(listing.folders.allSatisfy { RemotePath($0.url)?.machine == machine })
        for answer in ["", "ok\0", "ok\0-relative\n\0end\0", "what\0", "ok\0-/a/../b\n\0end\0"] {
            let machine = ScriptedMachine.register { _ in .printed(answer) }
            await #expect(throws: (any Error).self) { try await RemoteFolderListing.list(on: machine) }
        }
    }

    /// Work that goes through a path folder by folder has to stay small, whatever the machine says.
    @Test func aPathLongerThanAnySystemAllowsIsRefused() async throws {
        for path in [String(repeating: "/a", count: 2500), "/" + String(repeating: "a", count: 5000)] {
            let machine = ScriptedMachine.register { _ in .printed("ok\0-\(path)\n\0end\0") }
            await #expect(throws: RemoteFolderListing.Failure.unusableName) { try await RemoteFolderListing.list(on: machine) }
            await #expect(throws: RemoteFolderListing.Failure.unusableName) { try await RemoteFolderListing.resolve(on: machine) }
        }
        let longest = String(repeating: "/a", count: 2048)
        #expect(RemotePath(machine: UUID(), absolutePath: longest + "/")?.absolutePath == longest)
        #expect(RemotePath(machine: UUID(), absolutePath: longest + "/a") == nil)
    }

    @Test func asksWhichItemsExist() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir 'a b'; echo x > file; ln -s nowhere broken")
        let items = try ["a b", "file", "broken", "nowhere", "a"].map { try machine.url($0) }
        #expect(try await RemoteFolderListing.existing(items) == Set(items.prefix(3)))
        #expect(try await RemoteFolderListing.existing([]).isEmpty)
        #expect(try await RemoteFolderListing.existingFiles(items) == [items[1]])
        let decoy = try RemoteDecoy()
        await #expect(throws: RemoteFolderError()) { try await RemoteFolderListing.existing([decoy.local]) }
        await #expect(throws: RemoteFolderError()) { try await RemoteFolderListing.existing(items + [decoy.remote]) }
    }
}
