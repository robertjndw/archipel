import CryptoKit
import Foundation

/// Puts the helper on a machine and starts it, all in one ssh command, so the user signs in once.
///
/// The command is a small script that says what system it is on and what helper is there, then does
/// what it is told: take a new one from its input, or run the one it has. Deciding happens here.
struct HelperSetup: Sendable {
    /// Holds `<os>-<arch>/archipel-remote` for each supported system.
    let helpers: URL
    /// Instead of `~/.archipel-remote`. Only tests set it.
    var folder: String?

    /// Of the helpers that come with this app, as in `RemoteHelper/build.zig.zon`.
    static let version = "0.0.2"

    static let marker = Data("\u{1}archipel-setup\u{1}\n".utf8)
    /// The script's last line. What follows comes from the helper.
    static let running = "running"

    /// The `:?` stops the script when there is no home folder, instead of working on the root.
    private static func assignFolder(_ folder: String?) -> String {
        "d=" + (folder.map(Shell.quoted) ?? "\"${HOME:?}/.archipel-remote\"")
    }

    /// Everything the script needs is in any POSIX system, except for `head -c`, which Linux and
    /// macOS both have.
    ///
    /// - The marker is written with escapes, so a shell that echoes its commands does not print it.
    /// - `touch` and not `: >`, because a failed redirection of `:` makes the shell exit silently.
    /// - The new file gets the script's pid in its name. Two Macs can install at the same time.
    /// - An upload that breaks off reads as a short file, so its hash is wrong and it is removed. A
    ///   script that is stopped removes it as well.
    /// - `archipel-hook` is the helper under another name. Agents keep that path for as long as they
    ///   run, and Codex asks the user again when it changes, so it only names the file next to it.
    ///   A good link is left alone, because a hook may be starting right now. Doing without it is
    ///   better than not connecting.
    /// - The rename leaves sessions alone that run the old file.
    var script: String {
        """
        \(Self.assignFolder(folder))
        b=${d:?}/archipel-remote
        sum() {
          if [ ! -f "$1" ]; then echo missing
          elif command -v sha256sum >/dev/null 2>&1; then set -- $(sha256sum < "$1"); echo "sha256 $1"
          elif command -v shasum >/dev/null 2>&1; then set -- $(shasum -a 256 < "$1"); echo "sha256 $1"
          elif command -v cksum >/dev/null 2>&1; then set -- $(cksum < "$1"); echo "cksum $1 $2"
          else echo unknown; fi
        }
        printf '\\001archipel-setup\\001\\n'
        echo "system $(uname -s) $(uname -m)"
        echo "have $(sum "$b")"
        v=
        [ -x "$b" ] && v=$("$b" version </dev/null 2>/dev/null | head -c 100 | head -n 1)
        printf 'version %s\\n' "${v:-none}"
        read -r verb size || exit 1
        if [ "$verb" = upload ]; then
          t=${d:?}/upload-$$
          trap 'rm -f "${t:?}"; exit 1' HUP TERM
          mkdir -p "$d" && chmod 700 "$d" && touch "$t" && chmod 700 "$t" || exit 1
          echo send
          head -c "$size" > "$t"
          echo "got $(sum "$t")"
          read -r verb size || verb=
          if [ "$verb" != keep ]; then rm -f "${t:?}"; exit 1; fi
          mv -f "$t" "$b" || { rm -f "${t:?}"; exit 1; }
          trap - HUP TERM
        fi
        h=${d:?}/archipel-hook
        [ -L "$h" ] && [ -x "$h" ] || ln -sf archipel-remote "$h" 2>/dev/null
        echo \(Self.running)
        exec "$b" bridge\(folder.map { " --dir " + Shell.quoted($0 + "/run") } ?? "")
        """
    }

    /// Talks to the script until the helper runs. `onInstall` is called if one has to be copied.
    func run(on link: Link, onInstall: @Sendable () async -> Void) async throws {
        let platform = try Self.platform(try await Self.value("system", from: link))
        let binary = try await load(platform)
        let installed = try await Self.value("have", from: link)
        let theirs = try await Self.value("version", from: link)
        if try binary.matches(installed) || Self.isNewer(theirs) {
            link.sendRaw(Data("run\n".utf8))
        } else {
            await onInstall()
            do {
                try await install(binary, on: link)
            } catch let RemoteError.helperFailed(reason) {
                throw RemoteError.installFailed(reason)
            }
        }
        guard try await link.setupLine() == Self.running else { throw RemoteError.brokenProtocol("setup") }
    }

    /// Whether the helper there, going by what it says about itself, comes from a newer Archipel and
    /// can still talk to us. Another Mac put it there then, or another copy of the app on this one, and
    /// replacing it would have the two take turns in copying theirs. An equal version with other
    /// content is replaced: it is a build of someone who works on the helper, or a damaged one.
    static func isNewer(_ answer: String) -> Bool {
        let words = answer.split(separator: " ")
        guard words.count == 3, words[1] == "protocol", words[2] == "\(Wording.version)" else { return false }
        func numbers(_ version: some StringProtocol) -> [Int] { version.split(separator: ".").compactMap { Int($0) } }
        let theirs = numbers(words[0])
        return theirs.count == 3 && numbers(version).lexicographicallyPrecedes(theirs)
    }

    private func install(_ binary: Binary, on link: Link) async throws {
        link.sendRaw(Data("upload \(binary.data.count)\n".utf8))
        guard try await link.setupLine() == "send" else { throw RemoteError.brokenProtocol("setup") }
        link.sendRaw(binary.data)
        guard try binary.matches(try await Self.value("got", from: link)) else {
            link.sendRaw(Data("drop\n".utf8))
            throw RemoteError.installFailed(String(localized: "The copy arrived incomplete. The disk there may be full."))
        }
        link.sendRaw(Data("keep\n".utf8))
    }

    private static func value(_ name: String, from link: Link) async throws -> String {
        let line = try await link.setupLine()
        guard line.hasPrefix(name + " ") else { throw RemoteError.brokenProtocol("setup") }
        return String(line.dropFirst(name.count + 1))
    }

    static func platform(_ system: String) throws(RemoteError) -> String {
        let words = system.split(separator: " ")
        let os: String? = switch words.first {
        case "Linux": "linux"
        case "Darwin": "macos"
        default: nil
        }
        let arch: String? = switch words.dropFirst().first {
        case "aarch64", "arm64": "aarch64"
        case "x86_64", "amd64": "x86_64"
        default: nil
        }
        guard words.count == 2, let os, let arch else { throw .unsupportedSystem(system) }
        return "\(os)-\(arch)"
    }

    private func load(_ platform: String) async throws -> Binary {
        let url = helpers.appending(path: "\(platform)/archipel-remote")
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    guard let data = try? Data(contentsOf: url), !data.isEmpty else { throw RemoteError.helperMissing(platform) }
                    return Binary(data)
                })
            }
        }
    }

    /// The helper to install, and how to recognize it over there.
    struct Binary: Sendable {
        let data: Data
        let sha256: String

        init(_ data: Data) {
            self.data = data
            sha256 = SHA256.hash(data: data).map { byte in
                let digits = String(byte, radix: 16)
                return digits.count == 1 ? "0" + digits : digits
            }.joined()
        }

        /// `sum` is what the script says about a file. The checksum is for systems without a
        /// program for SHA-256. It is weaker, but only has to tell our own versions apart and
        /// notice a copy that was cut short: ssh already keeps others from changing it.
        func matches(_ sum: String) throws(RemoteError) -> Bool {
            let words = sum.split(separator: " ")
            switch words.first {
            case "missing": return false
            case "sha256" where words.count == 2: return words[1] == sha256
            case "cksum" where words.count == 3: return words[1] == "\(Self.posixChecksum(data))" && words[2] == "\(data.count)"
            case "unknown": throw .installFailed(String(localized: "The machine has none of sha256sum, shasum and cksum to check the copy with."))
            default: throw .brokenProtocol("setup")
            }
        }

        /// What `cksum` prints: CRC-32 with the highest bit first, over the bytes and then their count.
        static func posixChecksum(_ data: Data) -> UInt32 {
            let table = (0..<256).map { index -> UInt32 in
                (0..<8).reduce(UInt32(index) << 24) { value, _ in value & 0x8000_0000 == 0 ? value << 1 : (value << 1) ^ 0x04C1_1DB7 }
            }
            var crc: UInt32 = 0
            func add(_ byte: UInt8) { crc = (crc << 8) ^ table[Int(UInt8(crc >> 24) ^ byte)] }
            data.forEach(add)
            var length = data.count
            while length > 0 {
                add(UInt8(length & 0xFF))
                length >>= 8
            }
            return ~crc
        }
    }

    /// Removes what the script and the helper put there, by name, and the chat adapters, which
    /// `ACPRemoteInstaller` keeps in `agents`. Other Macs can have chats there that go on, and the
    /// adapters those run stay. Whatever else is in the folder stays too, and then so does the folder:
    /// `rmdir` only takes empty ones.
    static func removal(folder: String?) -> String {
        """
        \(assignFolder(folder))
        rm -f "${d:?}/archipel-remote" "${d:?}/archipel-hook" "${d:?}"/upload-* "${d:?}/run/.lock" || exit 1
        if [ -L "${d:?}/agents" ]; then rm -f "${d:?}/agents"; fi
        for a in "${d:?}"/agents/*/* "${d:?}"/agents/*/.[!.]*; do
          [ -d "$a" ] || continue
          for p in "$a"/.running/*; do
            [ -e "$p" ] || continue
            if kill -0 "${p##*/}" 2>/dev/null; then continue 2; fi
          done
          rm -rf "$a"
        done
        rm -rf "${d:?}/agents/.scratch"
        rmdir "${d:?}"/agents/* "${d:?}/agents" 2>/dev/null
        rmdir "${d:?}/run" 2>/dev/null
        rmdir "${d:?}" 2>/dev/null
        [ ! -e "${d:?}/archipel-remote" ]
        """
    }
}
