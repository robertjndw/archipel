import Foundation
import Testing
@testable import GitKit

struct GitRelayAddressTests {
    @Test(arguments: [
        ("https://github.com/o/r.git", "https://github.com/o/r.git", "github.com"),
        ("HTTPS://GitHub.com:443/o/r/", "https://github.com/o/r", "github.com"),
        ("https://me@dev.azure.com/org/My%20Project/_git/r", "https://me@dev.azure.com/org/My%20Project/_git/r", "dev.azure.com"),
        ("https://git.example.net:8443/a/b/c.git", "https://git.example.net:8443/a/b/c.git", "git.example.net"),
        ("https://192.168.1.4/o/r", "https://192.168.1.4/o/r", "192.168.1.4"),
        ("git@GitHub.com:o/r.git", "git@github.com:o/r.git", "github.com"),
        ("work_github:o/r", "work_github:o/r", "work_github"),
        ("host.net:/srv/git/r.git", "host.net:/srv/git/r.git", "host.net"),
        ("ssh://git@ssh.github.com:443/o/r.git", "ssh://git@ssh.github.com:443/o/r.git", "ssh.github.com"),
        ("ssh://host.net:22/~me/r", "ssh://host.net/~me/r", "host.net"),
        ("https://github.com.example.net/o/r", "https://github.com.example.net/o/r", "github.com.example.net"),
    ]) func leavesOneSpelling(_ text: String, _ expected: String, _ host: String) throws {
        let address = try GitRelayAddress(text)
        #expect(address.description == expected)
        #expect(address.host == host)
        #expect(try GitRelayAddress(expected) == address)
        #expect(try JSONDecoder().decode([GitRelayAddress].self, from: JSONEncoder().encode([address])) == [address])
    }

    @Test(arguments: [
        "ext::sh -c touch%20x", "ext::sh", "fd::17", "file:///etc", "/etc/passwd", "../origin", "./a:b", "a/b:c", "http://github.com/o/r", "git://github.com/o/r",
        "ftp://github.com/o/r", "git+ssh://github.com/o/r", "-oProxyCommand=x:o/r", "--upload-pack=x", "o/r", "",
        "https://-x.com/o/r", "ssh://-oProxyCommand=x/o/r", "ssh://-oProxyCommand=x@host.net/o/r", "git@-oProxyCommand=x:o/r", "host.net:-x/r",
        "https://github.com\u{0}.evil.net/o/r", "https://github.com/o/r\n", "https://github.com/o/r\u{1B}[2K", "https://github.com/\u{202E}o/r",
        "https://gith\u{FC}b.com/o/r", "https://g\u{456}thub.com/o/r", "https://xn--gthub-3ve.com/o/r", "https://github.com./o/r", "https://github..com/o/r",
        "https://github.com\\@evil.net/o/r", "https://github.com#@evil.net/o/r", "https://github.com?@evil.net/o/r", "https://github.com%2f@evil.net/o/r",
        "https://github.com/o/r?x=y", "https://github.com/o/r#x", "https://github.com/o/../../x/r", "https://github.com//o/r", "https://github.com/o/%2e%2e/r",
        "https://github.com/o/%0a", "https://github.com/o/%zz", "https://github.com/o/r;x", "host.net:o/r$(x)", "host.net:o/r`x`", "host.net:o/'r'",
        "https://github.com", "https://github.com/", "https:///o/r", "ssh://host.net", "host.net:", "https://github/o/r",
        "https://github.com:0/o/r", "https://github.com:0443/o/r", "https://github.com:99999/o/r", "https://github.com:/o/r", "https://github.com:+443/o/r",
        "https://localhost/o/r", "ssh://localhost/o/r", "localhost:o/r", "https://x.localhost/o/r", "https://127.0.0.1/o/r", "https://127.1/o/r", "https://0/o/r",
        "https://0x7f.1/o/r", "https://1.2.3.0x4/o/r", "https://010.0.0.1/o/r", "https://1.2.3/o/r", "2130706433:o/r", "https://[::1]/o/r", "ssh://[::1]/o/r",
        "https://user:password@github.com/o/r", "https://:x@github.com/o/r", "https://ghp_abc@github.com/o/r", "https://x-access-token@github.com/o/r", "git:x@github.com:o/r",
        "https://github.com/" + String(repeating: "a", count: 2000),
    ]) func refuses(_ text: String) {
        #expect(throws: GitRelayAddress.Refusal.self) { try GitRelayAddress(text) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode([GitRelayAddress].self, from: JSONEncoder().encode([text])) }
    }

    @Test func neverRepeatsAPassword() {
        #expect(throws: GitRelayAddress.Refusal.containsPassword) { try GitRelayAddress("https://me:hunter2@github.com/o/r") }
        #expect(!GitRelayError.addressRefused(remote: "origin", .containsPassword).localizedDescription.contains("hunter2"))
    }

    @Test func namesOfRefs() {
        for name in ["main", "feature/x", "größe", "a.b", "x-", "12", "a@b"] { #expect(GitRelayName(name)?.text == name) }
        for name in [
            "", "-x", "--force", "a b", "a\nb", "a:b", "+a:b", "a~1", "a^", "a?", "a*", "[a", "a\\b", "a..b", "a@{1}", "@", "HEAD", ".a", "a/.b", "a.lock", "a.lock/b", "a.", "/a", "a/", "a//b",
            "a\u{7F}", "a\u{0}", "a\u{FFFD}", String(repeating: "a", count: 1001),
        ] { #expect(GitRelayName(name) == nil, "\(name)") }
        // git keeps both, and Swift calls them equal. "+a" is a branch too, and only ever comes after refs/heads/.
        #expect(GitRelayName("\u{E9}") != GitRelayName("e\u{301}"))
        #expect(GitRelayName("+a")?.text == "+a")
        #expect(!isGitObjectID("--all") && !isGitObjectID(String(repeating: "A", count: 40)) && isGitObjectID(String(repeating: "a", count: 40)))
    }
}
