import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

/// A home folder on "another machine", which is this Mac without ssh in between: the setup script
/// runs in a login shell the way sshd starts it. The helper is a stand-in that only greets.
private struct Home {
    let folder: ShortFolder
    let helpers: URL
    var tools = "/usr/bin:/bin:/usr/sbin:/sbin"

    static let platform: String = {
        #if arch(arm64)
        "macos-aarch64"
        #else
        "macos-x86_64"
        #endif
    }()

    /// Says hello by itself and then keeps the connection open. `release` is what it says when asked
    /// for its version.
    static func helper(version: Int, release: String = "0.0.1 protocol 1") -> String {
        let hello = #"{"proto":1,"version":"\#(version)"}"#
        return "#!/bin/sh\nif [ \"$1\" = version ]; then echo '\(release)'; exit; fi\nprintf '\\000ARCHIPEL-REMOTE\\001\\n\\002\\000\\000\\000\\000\\000\\000\\000\\\(String(hello.utf8.count, radix: 8))\\000\\000\\000%s' '\(hello)'\nexec cat >/dev/null\n"
    }

    init() throws {
        folder = try ShortFolder()
        helpers = folder.url.appending(path: "helpers")
        try ship(Self.helper(version: 1))
        // Startup files that print something, which is what every one of these reads for a command.
        try folder.write("echo 'zsh says hi'\n", to: "home/.zshenv")
        try folder.write("echo 'bash says hi'; echo oops >&2\n", to: "home/.bash_env")
        try folder.write("echo 'fish says hi'\n", to: "home/.config/fish/config.fish")
    }

    func ship(_ helper: String) throws { try folder.write(helper, to: "helpers/\(Self.platform)/archipel-remote", executable: true) }
    var installed: URL { folder.url.appending(path: "home/.archipel-remote/archipel-remote") }
    var leftovers: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path).filter { !["archipel-remote", "archipel-hook"].contains($0) } } }
    var hook: URL { installed.deletingLastPathComponent().appending(path: "archipel-hook") }

    /// Returns the helper's version and whether it had to be copied.
    func connect(shell: String = "/bin/sh") async throws -> (version: String, isNew: Bool) {
        let setup = HelperSetup(helpers: helpers)
        let environment = ["HOME": folder.path + "/home", "PATH": tools, "BASH_ENV": folder.path + "/home/.bash_env"]
        let link = Link(ProcessWire(Launch(executable: shell, arguments: ["-c", Shell.command(setup.script)], environment: environment)), hasSetup: true)
        defer { link.close(.disconnected("")) }
        let isNew = Mutex(false)
        try link.start()
        let system = try await within(.seconds(60)) {
            try await setup.run(on: link) { isNew.withLock { $0 = true } }
            return try await link.greet()
        }
        return (system.helperVersion, isNew.withLock { $0 })
    }
}

@Suite(.timeLimit(.minutes(5))) struct SetupTests {
    @Test(arguments: Shells.all) func installsOnceFromAnyShell(_ shell: String) async throws {
        let home = try Home()
        #expect(try await home.connect(shell: shell) == ("1", true))
        #expect(try await home.connect(shell: shell) == ("1", false))
        #expect(try Data(contentsOf: home.installed) == Data(Home.helper(version: 1).utf8))
        #expect(try home.leftovers.isEmpty)
        for path in [home.installed, home.installed.deletingLastPathComponent()] {
            #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int == 0o700)
        }
    }

    @Test func replacesAnotherVersionAndADamagedOne() async throws {
        let home = try Home()
        _ = try await home.connect()
        try home.ship(Home.helper(version: 2))
        #expect(try await home.connect() == ("2", true))
        try Data("#!/bin/sh\n".utf8).write(to: home.installed)
        #expect(try await home.connect() == ("2", true))
    }

    /// Two Macs with different versions would otherwise copy theirs over the other's in turns.
    @Test func keepsTheHelperOfANewerArchipel() async throws {
        let home = try Home()
        try home.ship(Home.helper(version: 2, release: "99.0.0 protocol 1"))
        #expect(try await home.connect() == ("2", true))
        try home.ship(Home.helper(version: 1))
        #expect(try await home.connect() == ("2", false))
        // One we couldn't talk to is of no use.
        try home.ship(Home.helper(version: 3, release: "99.0.1 protocol 2"))
        try FileManager.default.removeItem(at: home.installed)
        #expect(try await home.connect() == ("3", true))
        try home.ship(Home.helper(version: 1))
        #expect(try await home.connect() == ("1", true))
    }

    @Test func tellsWhichHelperIsNewer() throws {
        let source = try String(contentsOf: Products.repository.appending(path: "RemoteHelper/build.zig.zon"), encoding: .utf8)
        #expect(source.contains(".version = \"\(HelperSetup.version)\""))
        #expect(HelperSetup.isNewer("0.0.10 protocol 1") && HelperSetup.isNewer("0.1.0 protocol 1") && HelperSetup.isNewer("1.0.0 protocol 1"))
        for old in ["\(HelperSetup.version) protocol 1", "0.0.1 protocol 1", "9.0.0 protocol 2", "9.0.0", "9.0 protocol 1", "9.x.0 protocol 1", "", "usage"] {
            #expect(!HelperSetup.isNewer(old), "\(old)")
        }
    }

    /// Linux has the first, macOS the second, and small systems may have neither.
    @Test(arguments: ["sha256sum", "shasum", "cksum", nil]) func usesWhateverCanCheckTheCopy(_ program: String?) async throws {
        var home = try Home()
        home.tools = home.folder.path + "/tools"
        try home.folder.write("", to: "tools/.keep")
        for tool in ["sh", "cat", "head", "mkdir", "chmod", "touch", "mv", "rm", "uname"] {
            let path = try #require(["/bin/", "/usr/bin/"].map { $0 + tool }.first(where: FileManager.default.fileExists))
            try FileManager.default.createSymbolicLink(atPath: "\(home.tools)/\(tool)", withDestinationPath: path)
        }
        if program == "sha256sum" {
            try home.folder.write("#!/bin/sh\nexec /usr/bin/shasum -a 256\n", to: "tools/sha256sum", executable: true)
        } else if let program {
            try home.folder.write("#!/bin/sh\nexec /usr/bin/\(program) \"$@\"\n", to: "tools/\(program)", executable: true)
        }
        if program != nil {
            #expect(try await home.connect() == ("1", true))
            #expect(try await home.connect() == ("1", false))
        } else {
            await #expect(throws: RemoteError.installFailed("The machine has none of sha256sum, shasum and cksum to check the copy with.")) { try await home.connect() }
            #expect(!FileManager.default.fileExists(atPath: home.installed.path))
            try await eventually("the unchecked copy is removed") { [home] in try home.leftovers.isEmpty }
        }
    }

    @Test func aCopyThatArrivesWrongIsNotUsed() async throws {
        var home = try Home()
        _ = try await home.connect()
        try home.ship(Home.helper(version: 2))
        // Loses the end, as a full disk would.
        try home.folder.write("#!/bin/sh\n/usr/bin/head -c 20\n", to: "tools/head", executable: true)
        home.tools = home.folder.path + "/tools:" + home.tools
        await #expect(throws: RemoteError.self) { try await home.connect() }
        #expect(try Data(contentsOf: home.installed) == Data(Home.helper(version: 1).utf8))
        try await eventually("the partial copy is removed") { [home] in try home.leftovers.isEmpty }
    }

    /// Hooks are configured with this path once and keep using it.
    @Test func theHookNamesWhateverHelperIsThere() async throws {
        let home = try Home()
        func inode() throws -> Int? { try FileManager.default.attributesOfItem(atPath: home.hook.path)[.systemFileNumber] as? Int }
        _ = try await home.connect()
        let first = try inode()
        try home.ship(Home.helper(version: 2))
        #expect(try await home.connect() == ("2", true))
        #expect(try inode() == first)
        #expect(try Data(contentsOf: home.hook) == Data(Home.helper(version: 2).utf8))
        try FileManager.default.removeItem(at: home.hook)
        #expect(try await home.connect() == ("2", false))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: home.hook.path) == "archipel-remote")
    }

    @Test(arguments: [SIGHUP, SIGTERM]) func aScriptThatIsStoppedLeavesNoCopy(_ signal: Int32) async throws {
        let home = try Home()
        let script = Process()
        script.executableURL = URL(filePath: "/bin/sh")
        script.arguments = ["-c", HelperSetup(helpers: home.helpers).script]
        script.environment = ["HOME": home.folder.path + "/home", "PATH": home.tools]
        let input = Pipe()
        (script.standardInput, script.standardOutput, script.standardError) = (input, FileHandle.nullDevice, FileHandle.nullDevice)
        try script.run()
        try input.fileHandleForWriting.write(contentsOf: Data("upload 10\nabc".utf8))
        try await eventually("the upload began") { [home] in (try? home.leftovers)?.isEmpty == false }
        kill(script.processIdentifier, signal)
        try input.fileHandleForWriting.close()
        let id = script.processIdentifier
        try await eventually("it ended") { kill(id, 0) != 0 }
        #expect(try home.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.installed.path))
    }

    @Test func aFolderThatCannotBeMadeIsAnInstallError() async throws {
        let home = try Home()
        try home.folder.write("in the way", to: "home/.archipel-remote")
        await #expect { try await home.connect() } throws: { error in
            guard case let RemoteError.installFailed(reason) = error else { return false }
            return reason.contains("mkdir")
        }
    }

    @Test func otherSystemsAreNamed() throws {
        #expect(try HelperSetup.platform("Linux x86_64") == "linux-x86_64")
        #expect(try HelperSetup.platform("Linux aarch64") == "linux-aarch64")
        #expect(try HelperSetup.platform("Darwin arm64") == "macos-aarch64")
        for system in ["FreeBSD amd64", "Linux armv7l", "Linux", "", "Linux x86_64 extra"] {
            #expect(throws: RemoteError.unsupportedSystem(system)) { try HelperSetup.platform(system) }
        }
    }

    @Test func aMissingHelperIsNamed() async throws {
        let home = try Home()
        try FileManager.default.removeItem(at: home.helpers)
        await #expect(throws: RemoteError.helperMissing(Home.platform)) { try await home.connect() }
    }

    @Test func theChecksumIsTheOneCksumPrints() async throws {
        let folder = try ShortFolder()
        for text in ["", "a", String(repeating: "The quick brown fox\n", count: 700)] {
            let file = try folder.write(text, to: "file")
            let words = try await runProcess(URL(filePath: "/usr/bin/cksum"), [file.path]).text.split(separator: " ")
            #expect(HelperSetup.Binary.posixChecksum(Data(text.utf8)) == UInt32(words[0]))
        }
    }

    @Test func removesOnlyWhatIsOurs() async throws {
        let folder = try ShortFolder()
        func remove() async throws -> Int32 {
            try await runProcess(URL(filePath: "/bin/sh"), ["-c", HelperSetup.removal(folder: nil)], environment: ["HOME": folder.path, "PATH": "/usr/bin:/bin"]).status
        }
        for name in ["archipel-remote", "archipel-hook", "upload-12", "run/.lock", "agents/codex/1.0@a/program", "agents/codex/1.0@a/.running/999999", "agents/codex/.staging-b/archive", "agents/.scratch/history/x"] { try folder.write("x", to: ".archipel-remote/\(name)") }
        #expect(try await remove() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        for name in ["archipel-remote", "mine.txt"] { try folder.write("x", to: ".archipel-remote/\(name)") }
        // Whoever moved the adapters to a larger disk loses the link and not that folder.
        try folder.write("x", to: "elsewhere/kept")
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/.archipel-remote/agents", withDestinationPath: folder.path + "/elsewhere")
        #expect(try await remove() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path + "/.archipel-remote") == ["mine.txt"])
        #expect(FileManager.default.fileExists(atPath: folder.path + "/elsewhere/kept"))
        // A chat of another Mac.
        try FileManager.default.removeItem(atPath: folder.path + "/elsewhere")
        for name in ["agents/codex/2.0@b/program", "agents/codex/2.0@b/.running/\(getpid())", "agents/codex/1.0@a/program", "archipel-remote"] {
            try folder.write("x", to: ".archipel-remote/\(name)")
        }
        #expect(try await remove() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path + "/.archipel-remote/agents/codex") == ["2.0@b"])
        // Without a home there is no telling what the paths would mean.
        let lost = try await runProcess(URL(filePath: "/bin/sh"), ["-c", HelperSetup.removal(folder: nil)], environment: ["HOME": "", "PATH": "/usr/bin:/bin"])
        #expect(lost.status != 0)
    }
}
