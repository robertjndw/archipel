import Foundation
import Testing
@testable import ArchipelCore

struct LoopbackAddressTests {
    @Test(arguments: [
        ("http://localhost:5173/a%20b?q=1&r=%2F#top", "http://localhost:9000/a%20b?q=1&r=%2F#top", 5173),
        ("http://127.0.0.1:8000", "http://127.0.0.1:9000", 8000),
        ("http://[::1]:3000/", "http://[::1]:9000/", 3000),
        ("https://localhost", "https://localhost:9000", 443),
        ("http://LOCALHOST./x", "http://localhost:9000/x", 80),
        ("http://app.localhost:3000/", "http://app.localhost:9000/", 3000),
        ("http://0.0.0.0:8080/", "http://localhost:9000/", 8080),
        ("http://[::]:8080/", "http://localhost:9000/", 8080),
        ("http://127.1.2.3:80/", "http://127.0.0.1:9000/", 80),
        ("http://127.1:80/", "http://127.0.0.1:9000/", 80),
        ("http://2130706433:80/", "http://127.0.0.1:9000/", 80),
        ("http://0x7f.1:80/", "http://127.0.0.1:9000/", 80),
        ("http://0177.0.0.1:80/", "http://127.0.0.1:9000/", 80),
        ("http://0:80/", "http://localhost:9000/", 80),
        ("http://[::ffff:127.0.0.1]:80/", "http://127.0.0.1:9000/", 80),
        ("http://user:pw@localhost:80/", "http://user:pw@localhost:9000/", 80),
        ("http://%6cocalhost:80/", "http://localhost:9000/", 80),
    ])
    func movesToAnotherPort(text: String, moved: String, port: Int) throws {
        let url = try #require(URL(string: text))
        let address = try #require(LoopbackAddress(url))
        #expect(address.port == port)
        #expect(address.on(port: 9000)?.absoluteString == moved)
    }

    @Test(arguments: [
        "https://example.com", "http://192.168.1.20:5173/", "http://localhost.example.com/", "http://notlocalhost/",
        "http://128.0.0.1/", "http://[::2]/", "http://[::ffff:10.0.0.1]/", "ftp://localhost/", "file:///etc/hosts", "http://localhost:0/",
        "http://example.com/?u=http://localhost:3000",
    ])
    func leavesOthersAlone(text: String) throws {
        let url = try #require(URL(string: text))
        #expect(LoopbackAddress(url) == nil)
    }

    @Test(arguments: [
        // Never got anywhere.
        (nil, "http://localhost:5173/a", "http://localhost:5173/a"),
        (nil, "http://localhost:9000/a", "http://localhost:9000/a"),
        // Still on its server, on another page of it by now.
        ("http://localhost:5173/b?q=1#top", "http://localhost:9000/a", "http://localhost:9000/b?q=1#top"),
        ("http://127.0.0.1:5173/b", "http://localhost:9000/a", "http://127.0.0.1:9000/b"),
        ("http://localhost:5173/b", "http://localhost:5173/a", "http://localhost:5173/b"),
        // Gone to another one.
        ("https://example.com/login", "http://localhost:9000/a", nil),
        ("https://example.com/login", "http://localhost:5173/a", nil),
        ("https://example.com:5173/login", "http://localhost:9000/a", nil),
        ("http://localhost:3000/", "http://localhost:9000/a", nil),
    ] as [(String?, String, String?)])
    func aPageFollowsOnlyItsOwnServer(page: String?, new: String, expected: String?) throws {
        let old = try #require(URL(string: "http://localhost:5173/a"))
        let target = LoopbackAddress.destination(of: page.flatMap { URL(string: $0) }, from: old, to: try #require(URL(string: new)))
        #expect(target?.absoluteString == expected)
    }

    /// Whatever the pill opens is recognized, or it would open this Mac's port.
    @Test(arguments: ["http://localhost:1", "http://127.0.0.1:2/", "http://0.0.0.0:3", "http://[::1]:4", "https://[::]:5/x"])
    func coversEveryDetectedServer(text: String) throws {
        let link = try #require(DevServerDetector.links(in: text).first)
        #expect(LoopbackAddress(link.url)?.port == link.port && LoopbackAddress(link.openURL)?.port == link.port)
    }
}
