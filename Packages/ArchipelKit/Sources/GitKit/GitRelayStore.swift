import CryptoKit
import Foundation
import RemoteFolderKit

/// The bare repository on this Mac that stands between a repository on a machine and its servers.
///
/// It holds objects and refs, nothing is ever checked out, and its own config is the one git wrote
/// when it was made. The owner's `~/.gitconfig` applies on purpose: that is where the credential
/// helper is.
struct GitRelayStore: Sendable {
    let folder: URL
    /// On top of what `GitProcess` sets. How a test stands in for ssh.
    let environment: [String: String]
    let isSHA256: Bool

    init(root: URL, machine: UUID, repository: String, isSHA256: Bool, environment: [String: String]) {
        folder = Self.folder(root: root, machine: machine, repository: repository, isSHA256: isSHA256)
        self.environment = environment
        self.isSHA256 = isSHA256
    }

    /// The object format is in the name because a repository can be made anew with another one.
    static func folder(root: URL, machine: UUID, repository: String, isSHA256: Bool) -> URL {
        folder(root: root, machine: machine)
            .appending(path: Self.hash(repository, length: 32) + (isSHA256 ? "-sha256.git" : ".git"), directoryHint: .isDirectory)
    }

    static func folder(root: URL, machine: UUID) -> URL {
        root.appending(path: machine.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    private static func hash(_ text: String, length: Int) -> String {
        String(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(length))
    }

    // MARK: Refs

    /// What a server has. By address, so that a remote pointed elsewhere doesn't inherit anything.
    static func serverBranches(_ address: GitRelayAddress) -> String {
        "refs/server/\(hash(address.description, length: 16))/heads/"
    }

    /// The last commit taken over from the machine.
    static let taken = "refs/machine/head"

    // MARK: Running git

    /// For everything here, whoever the objects come from.
    ///
    /// The checks are git's own for a server that takes in what strangers push. Those turned off are
    /// about how old tools wrote dates, names and modes: harmless, and too many public
    /// repositories have such commits. What arrives stays packed, which bounds what it takes up here.
    ///
    /// The server is only the one that was approved. One that sends git on to another address would
    /// have it sign in there, and the machine would get what only this Mac's owner may read.
    private static let hardening: [String] = [
        "core.hooksPath=/dev/null", "core.fsmonitor=false", "gc.auto=0", "maintenance.auto=false",
        "transfer.fsckObjects=true", "fetch.fsckObjects=true", "submodule.recurse=false", "fetch.recurseSubmodules=false",
        "push.recurseSubmodules=no", "push.followTags=false", "fetch.pruneTags=false", "fetch.unpackLimit=1", "transfer.unpackLimit=1", "fetch.writeCommitGraph=false", "transfer.bundleURI=false",
        "http.followRedirects=false", "fetch.uriProtocols=",
    ].flatMap { ["-c", $0] } + [
        "zeroPaddedFilemode", "badTimezone", "missingSpaceBeforeDate", "badDate", "badDateOverflow", "zeroPaddedDate",
        "missingSpaceBeforeEmail", "missingEmail", "missingNameBeforeEmail", "badName", "badEmail", "nullSha1",
    ].flatMap { ["-c", "fetch.fsck.\($0)=warn"] }

    /// Every call counts as one that writes, so it has the user's PATH, with the credential helper
    /// on it. In the network lane it can be cancelled.
    func git(
        _ arguments: [String], environment extra: [String: String] = [:], lane: GitProcess.Lane = .local, onStderr: (@Sendable (Data) -> Void)? = nil
    ) async throws -> GitProcess.Output {
        var output = try await GitProcess.run(
            Self.hardening + ["--git-dir", folder.path(percentEncoded: false)] + arguments, in: folder, readOnly: false,
            environment: environment.merging(["GIT_ALLOW_PROTOCOL": "https:ssh"]) { $1 }.merging(extra) { $1 }, lane: lane, onStderr: onStderr
        )
        output.stderr = GitRelayMachine.readable(output.stderr)
        return output
    }

    /// The same with `input` to read, for lists that don't fit among the arguments.
    func git(_ arguments: [String], input: String, environment extra: [String: String] = [:]) async throws -> GitProcess.Output {
        let file = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(input.utf8).write(to: file)
        var output = try await GitProcess.run(
            URL(filePath: "/bin/sh"),
            ["-c", #"f=$1; shift; exec "$@" <"$f""#, "sh", file.path(percentEncoded: false), GitProcess.gitExecutable.path]
                + Self.hardening + ["--git-dir", folder.path(percentEncoded: false)] + arguments,
            in: folder, environment: environment.merging(["GIT_ALLOW_PROTOCOL": "", "GIT_TERMINAL_PROMPT": "0"]) { $1 }.merging(extra) { $1 }, lane: .network
        )
        output.stderr = GitRelayMachine.readable(output.stderr)
        return output
    }

    @discardableResult
    func checked(_ output: GitProcess.Output, _ name: String) throws -> String {
        guard output.status == 0 else { throw GitError(command: name, output: output) }
        return output.stdout
    }

    // MARK: On disk

    private var temporaryFolder: URL { folder.appending(path: "archipel", directoryHint: .isDirectory) }

    func temporaryFile() throws -> URL {
        try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
        return temporaryFolder.appending(path: UUID().uuidString)
    }

    /// What an operation that was killed left behind. Only one runs at a time.
    func removeLeftovers() {
        try? FileManager.default.removeItem(at: temporaryFolder)
        let packs = folder.appending(path: "objects/pack")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: packs.path)) ?? [] where name.hasPrefix("tmp_") || name.hasPrefix(".tmp-") {
            try? FileManager.default.removeItem(at: packs.appending(path: name))
        }
    }

    var exists: Bool { FileManager.default.fileExists(atPath: folder.appending(path: "HEAD").path) }

    /// Made under another name first, so that there is never half a repository.
    func create() async throws {
        let parent = folder.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let new = parent.appending(path: "new-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: new) }
        // No template, which could bring hooks. Reftable keeps branches in one file: as files of their
        // own, `Fix` and `fix` are the same one on a Mac's disk.
        let arguments = Self.hardening + ["init", "--quiet", "--bare", "--template=", "--object-format=\(isSHA256 ? "sha256" : "sha1")"]
        var output = try await GitProcess.run(arguments + ["--ref-format=reftable", new.path(percentEncoded: false)], in: parent, readOnly: false, environment: environment)
        if output.status != 0 {
            output = try await GitProcess.run(arguments + [new.path(percentEncoded: false)], in: parent, readOnly: false, environment: environment)
        }
        try checked(output, "git init")
        try FileManager.default.moveItem(at: new, to: folder)
    }

    /// In bytes, objects only.
    func size() async throws -> Int {
        let text = try checked(await git(["count-objects", "-v"]), "git count-objects")
        return text.split(separator: "\n").reduce(0) { sum, line in
            let parts = line.split(separator: ":")
            guard parts.count == 2, parts[0] == "size" || parts[0] == "size-pack" else { return sum }
            return sum + (Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0) * 1024
        }
    }

    // MARK: Objects

    /// Those of `ids` that are commits here, in the same order.
    func commits(among ids: [String]) async throws -> [String] {
        guard !ids.isEmpty else { return [] }
        let text = try checked(await git(["cat-file", "--batch-check=%(objectname) %(objecttype)"], input: ids.map { $0 + "\n" }.joined()), "git cat-file")
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            return parts.count == 2 && parts[1] == "commit" ? String(parts[0]) : nil
        }
    }

    /// Whether `id` and all it is built on are here. An object alone says little: a machine may have
    /// sent it without the rest.
    func hasAll(of id: String) async throws -> Bool {
        try await git(["rev-list", "--objects", "--quiet", id, "--not", "--all"], lane: .network).status == 0
    }

    func branches(at prefix: String) async throws -> [GitRelayName: String] {
        let text = try checked(await git(["for-each-ref", "--format=%(refname) %(objectname)", prefix]), "git for-each-ref")
        var result: [GitRelayName: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2, let name = GitRelayName.after(prefix, in: parts[0]) { result[name] = String(parts[1]) }
        }
        return result
    }

    struct Tag: Hashable {
        var name: GitRelayName
        var object: String
        /// Has an object of its own, with a message.
        var isAnnotated: Bool

        var line: String { "\(name.text) \(object)" }
    }

    func tags() async throws -> [Tag] {
        let text = try checked(await git(["for-each-ref", "--format=%(refname) %(objectname) %(objecttype)", "refs/tags"]), "git for-each-ref")
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 3, let name = GitRelayName.after("refs/tags/", in: parts[0]) else { return nil }
            return Tag(name: name, object: String(parts[1]), isAnnotated: parts[2] == "tag")
        }
    }

    /// The tags the machine was given, one line each. Git never replaces a tag there, nor brings one
    /// back that was deleted, so each goes over once.
    private var deliveredTagsFile: URL { folder.appending(path: "archipel-tags") }

    func deliveredTags() -> Set<Substring> {
        guard let text = try? String(contentsOf: deliveredTagsFile, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n"))
    }

    func setDeliveredTags(_ tags: [Tag]) throws {
        try Data(tags.map { $0.line + "\n" }.joined().utf8).write(to: deliveredTagsFile, options: .atomic)
    }

    /// Puts small packs together and leaves large ones alone, or it would write the whole history anew
    /// every few hours. Now and then it does, which is also what gets rid of commits no branch has.
    /// Both can be stopped at any time.
    func tidy() async throws {
        let mark = folder.appending(path: "archipel-packed")
        let last = try? FileManager.default.attributesOfItem(atPath: mark.path)[.modificationDate] as? Date
        let isDue = last.map { $0.timeIntervalSinceNow < -30 * 24 * 3600 } ?? false
        // Before it starts: one that is always stopped must not begin again with every fetch.
        if last == nil || isDue { try Data().write(to: mark) }
        _ = try await git(isDue ? ["-c", "gc.autoDetach=false", "gc", "--quiet"] : ["repack", "-d", "--geometric=2", "--quiet"], lane: .network)
    }
}
