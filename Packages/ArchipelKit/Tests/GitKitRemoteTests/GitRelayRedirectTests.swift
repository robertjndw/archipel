import Foundation
import Testing
@testable import GitKit

/// An approved server that sends git on to another one.
@Suite(.aFewAtATime) struct GitRelayRedirectTests {
    /// Followed, git would ask this Mac's login for the other server, and the machine would get what is there.
    @Test(arguments: ["https://nice.example/o/moved", "https://nice.example/o/renamed", "https://nice.example/o/renamed.git"])
    func neverFollowsToAnotherServer(_ address: String) async throws {
        let world = try await RelayWorld()
        let servers = try await WebServers(world)
        try await world.there("git config remote.origin.url \(address); echo x > x; git add .; git commit -q -m x")
        try world.approve(address)
        let refs = try await world.there("git for-each-ref refs/remotes")
        let expected = GitRelayError.moved(try GitRelayAddress(address))
        await #expect(throws: expected) { try await world.relay.fetch(in: world.repository, userInitiated: true) }
        await #expect(throws: expected) { try await world.relay.fetch(in: world.repository) }
        await #expect(throws: expected) { try await world.relay.pull(in: world.repository) }
        await #expect(throws: expected) { try await world.relay.fetch(branch: "main", from: "origin", in: world.repository) }
        await #expect(throws: expected) { try await world.relay.push(in: world.repository) }
        #expect(!servers.usedLogin && servers.askedElsewhere.isEmpty)
        #expect(try await world.there("git for-each-ref refs/remotes") == refs)
        #expect(try await world.mac("git -C private/moved.git log -1 --format=%s main") == "one")
    }

    /// GitLab sends `o/r` on to `o/r.git`.
    @Test func findsTheAddressWithGitAtTheEnd() async throws {
        let world = try await RelayWorld()
        let servers = try await WebServers(world)
        try await world.there("git config remote.origin.url https://nice.example/o/r")
        try world.approve("https://nice.example/o/r")
        try await world.commitOnServer("two")
        try await world.relay.pull(in: world.repository)
        #expect(try await world.there("cat two") == "two")
        try await world.there("echo x > x; git add .; git commit -q -m x")
        try await world.relay.push(in: world.repository)
        #expect(try await world.server("log -1 --format=%s main") == "x")
        #expect(!servers.usedLogin)
    }
}
