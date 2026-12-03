@testable import ACPKit
import Foundation
import Testing

struct SessionHistoryCodingTests {
    @Test func listResponseKeepsEveryField() throws {
        let response = try decode(ListSessionsResponse.self, """
        {"sessions":[{"sessionId":"s1","cwd":"/repo","additionalDirectories":["/other"],"title":"Fix the bug",
        "updatedAt":"2026-11-30T09:15:00Z","_meta":{"x":1}}],"nextCursor":"page-2"}
        """)
        #expect(response.sessions == [SessionInfo(
            sessionId: "s1", cwd: "/repo", additionalDirectories: ["/other"], title: "Fix the bug",
            updatedAt: "2026-11-30T09:15:00Z", meta: ["x": 1]
        )])
        #expect(response.sessions.first?.id == "s1")
        #expect(response.nextCursor == "page-2")
    }

    @Test func badEntriesAreDroppedAndTheRestKept() throws {
        let response = try decode(ListSessionsResponse.self, """
        {"sessions":[{"sessionId":"s1","cwd":"/repo"},{"sessionId":"no-cwd"},{"cwd":"/repo"},42,
        {"sessionId":"s2","cwd":"/repo","title":7,"additionalDirectories":["/a",3],"updatedAt":false}]}
        """)
        #expect(response.sessions.map(\.sessionId) == ["s1", "s2"])
        #expect(response.sessions[1].title == nil)
        #expect(response.sessions[1].additionalDirectories == ["/a"])
        #expect(response.sessions[1].updatedAt == nil)
        #expect(response.nextCursor == nil)
    }

    @Test func aMissingOrBrokenListReadsAsEmpty() throws {
        #expect(try decode(ListSessionsResponse.self, "{}").sessions.isEmpty)
        #expect(try decode(ListSessionsResponse.self, #"{"sessions":"no","nextCursor":5}"#) == ListSessionsResponse(sessions: []))
        // An empty cursor would ask for the first page again, forever.
        #expect(try decode(ListSessionsResponse.self, #"{"sessions":[],"nextCursor":""}"#).nextCursor == nil)
    }

    @Test func updatedDateReadsWithAndWithoutFractionalSeconds() throws {
        let whole = SessionInfo(sessionId: "a", cwd: "/", updatedAt: "2026-11-30T09:15:00Z").updatedDate
        let fractional = SessionInfo(sessionId: "a", cwd: "/", updatedAt: "2026-11-30T09:15:00.250Z").updatedDate
        let offset = SessionInfo(sessionId: "a", cwd: "/", updatedAt: "2026-11-30T10:15:00+01:00").updatedDate
        let expected = Date(timeIntervalSince1970: 1_796_030_100)
        #expect(whole == expected)
        #expect(offset == expected)
        let fraction = try #require(fractional)
        #expect(abs(fraction.timeIntervalSince(expected) - 0.25) < 0.001)
        #expect(SessionInfo(sessionId: "a", cwd: "/", updatedAt: "yesterday").updatedDate == nil)
        #expect(SessionInfo(sessionId: "a", cwd: "/").updatedDate == nil)
    }

    @Test func requestsLeaveOutWhatIsNotGiven() throws {
        #expect(try jsonString(ListSessionsRequest()) == "{}")
        let both = try JSONValue(encoding: ListSessionsRequest(cwd: "/repo", cursor: "c"))
        #expect(both == ["cwd": "/repo", "cursor": "c"])
        #expect(try JSONValue(encoding: DeleteSessionRequest(sessionId: "s1")) == ["sessionId": "s1"])
    }
}

struct SessionHistoryClientTests {
    @Test func listSessionsSendsTheFilterAndCursor() async throws {
        let (client, agent) = makeClient()
        async let page = client.listSessions(cwd: "/repo", cursor: "c1")
        var inbox = agent.inbox.makeAsyncIterator()
        let (id, params) = try await inbox.request(ACPMethod.sessionList)
        #expect(params == ["cwd": "/repo", "cursor": "c1"])
        try agent.respond(to: id, result: ["sessions": [["sessionId": "s1", "cwd": "/repo"]], "nextCursor": "c2"])
        let response = try await page
        #expect(response.sessions.map(\.id) == ["s1"])
        #expect(response.nextCursor == "c2")
        await client.shutdown()
    }

    @Test func listSessionsPassesSignInErrorsOn() async throws {
        let (client, agent) = makeClient()
        let page = Task { try await client.listSessions() }
        var inbox = agent.inbox.makeAsyncIterator()
        let (id, params) = try await inbox.request(ACPMethod.sessionList)
        #expect(params == [:])
        try agent.respond(to: id, error: JSONRPCError.authenticationRequired, message: "Authentication required")
        await #expect { _ = try await page.value } throws: { ($0 as? ACPError)?.isAuthenticationRequired == true }
        await client.shutdown()
    }

    @Test func deleteSessionTreatsNotFoundAsSuccess() async throws {
        let (client, agent) = makeClient()
        var inbox = agent.inbox.makeAsyncIterator()
        async let deleted: Void = client.deleteSession(id: "s1")
        let (id, params) = try await inbox.request(ACPMethod.sessionDelete)
        #expect(params == ["sessionId": "s1"])
        try agent.respond(to: id, error: JSONRPCError.resourceNotFound, message: "No such session")
        try await deleted

        let refused = Task { try await client.deleteSession(id: "s2") }
        let (second, _) = try await inbox.request(ACPMethod.sessionDelete)
        try agent.respond(to: second, error: JSONRPCError.internalError, message: "disk full")
        await #expect { try await refused.value } throws: { ($0 as? ACPError)?.code == JSONRPCError.internalError }
        await client.shutdown()
    }

    @Test func logoutSendsAnEmptyObject() async throws {
        let (client, agent) = makeClient()
        async let loggedOut: Void = client.logout()
        var inbox = agent.inbox.makeAsyncIterator()
        let (id, params) = try await inbox.request(ACPMethod.logout)
        #expect(params == [:])
        try agent.respond(to: id, result: [:])
        try await loggedOut
        await client.shutdown()
    }

    @Test func cancellingAListSendsCancelRequest() async throws {
        let (client, agent) = makeClient(cancellationGrace: .seconds(30))
        let page = Task { try await client.listSessions() }
        var inbox = agent.inbox.makeAsyncIterator()
        let (id, _) = try await inbox.request(ACPMethod.sessionList)
        page.cancel()
        let params = try await inbox.notification("$/cancel_request")
        #expect(params == ["requestId": try JSONValue(encoding: id)])
        try agent.respond(to: id, error: JSONRPCError.requestCancelled, message: "cancelled")
        await #expect { _ = try await page.value } throws: { ($0 as? ACPError)?.isCancelled == true }
        await client.shutdown()
    }
}
