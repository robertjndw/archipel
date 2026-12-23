import Foundation
import SandboxKit
import Testing

struct ClosedSandboxTests {
    @Test func `an empty profile allows no files, programs or connections`() throws {
        let text = try ClosedSandboxProfile(allowances: SandboxAllowances()).text()
        #expect(text == """
        (version 1)
        (deny default)
        (allow process-fork)
        (allow process-info* (target self))
        (allow signal (target self) (target children))
        (allow sysctl-read)

        """)
    }

    @Test func `every kind of rule`() throws {
        let text = try ClosedSandboxProfile(allowances: SandboxAllowances(
            readable: [.subpath("/r")], writable: [.literal("/w"), .literal("/w"), .regex("^/dev/ttys[0-9]+$")], executable: [.literal("/x \"y\"")], visible: [.literal("/v")],
            connections: [.local(port: 1), .remote(port: 443), .unixSocket(.literal("/s"))], services: ["a.b"], ownTerminal: true
        )).text()
        #expect(text.hasSuffix("""
        (allow file-read-metadata
            (literal "/v"))
        (allow file-read*
            (subpath "/r")
            (literal "/w")
            (regex "^/dev/ttys[0-9]+$")
            (literal (param "TTY"))
            (literal "/x \\"y\\""))
        (allow file-write*
            (literal "/w")
            (regex "^/dev/ttys[0-9]+$")
            (literal (param "TTY")))
        (deny file-write-create (vnode-type SYMLINK))
        (allow file-ioctl
            (regex "^/dev/ttys[0-9]+$")
            (literal (param "TTY")))
        (allow process-exec
            (literal "/x \\"y\\""))
        (allow network-outbound
            (remote tcp "*:443"))
        (deny network-outbound (remote ip "localhost:*"))
        (allow network-outbound
            (remote tcp "localhost:1")
            (literal "/s"))
        (allow mach-lookup
            (global-name "a.b"))

        """))
    }

    @Test func `a rule that cannot be written throws instead of being left out`() {
        let rules = [
            SandboxAllowances(readable: [.subpath("relative")]), SandboxAllowances(writable: [.literal("/a\nb")]), SandboxAllowances(executable: [.literal("")]),
            SandboxAllowances(visible: [.literal("x")]), SandboxAllowances(connections: [.unixSocket(.literal("x"))]), SandboxAllowances(services: [""]),
        ]
        for rule in rules { #expect(throws: SandboxProfileError.self) { try ClosedSandboxProfile(allowances: rule).text() } }
    }

    @Test func `every link on the way to a file`() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "links-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "real/deep"), withIntermediateDirectories: true)
        let base = SandboxPath.resolvedPath(root)
        for (link, target) in [("first", "second"), ("second", "\(base)/real"), ("real/up", "../real/./deep"), ("circle", "circle"), ("gone", "nowhere")] {
            try FileManager.default.createSymbolicLink(atPath: "\(base)/\(link)", withDestinationPath: target)
        }
        #expect(SandboxPath.links(in: base + "/real/deep/file") == [])
        #expect(SandboxPath.links(in: base + "/first/up//file") == ["first", "second", "real/up"].map { "\(base)/\($0)" })
        #expect(SandboxPath.links(in: base + "/first/../second/") == ["first", "second", "second"].map { "\(base)/\($0)" })
        #expect(SandboxPath.links(in: base + "/gone/file") == [base + "/gone"])
        #expect(Set(SandboxPath.links(in: base + "/circle")) == [base + "/circle"])
        #expect(SandboxPath.links(in: "/tmp/file") == ["/tmp"])
    }

    @Test func `the folders above some paths`() {
        #expect(SandboxPath.ancestors(of: ["/a/b/c", "/a/d", "/"]) == [.literal("/"), .literal("/a"), .literal("/a/b")])
    }
}
