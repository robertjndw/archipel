import Foundation
import Testing
@testable import ArchipelCore

struct MCPServerConfigTests {
    private func stdio(_ name: String = "fs", command: String = "npx", arguments: String = "", variables: [MCPServerConfig.Variable] = []) -> MCPServerConfig {
        MCPServerConfig(name: name, command: command, arguments: arguments, variables: variables)
    }

    private func remote(_ url: String, transport: MCPServerConfig.Transport = .http, variables: [MCPServerConfig.Variable] = []) -> MCPServerConfig {
        MCPServerConfig(name: "web", transport: transport, url: url, variables: variables)
    }

    private func kinds(_ problems: [MCPServerConfig.Problem], _ severity: MCPServerConfig.Problem.Severity? = nil) -> [MCPServerConfig.Problem.Kind] {
        problems.filter { severity == nil || $0.severity == severity }.map(\.kind)
    }

    // MARK: Coding

    @Test func roundTrips() throws {
        let server = MCPServerConfig(
            name: "Docs", isEnabled: false, transport: .sse, command: "x", arguments: "-y 'a b'",
            url: "https://example.com/sse", variables: [.init(name: "Authorization")]
        )
        let data = try JSONEncoder().encode(server)
        #expect(try JSONDecoder().decode(MCPServerConfig.self, from: data) == server)
    }

    @Test func decodesWithEveryKeyMissing() throws {
        let server = try JSONDecoder().decode(MCPServerConfig.self, from: Data("{}".utf8))
        #expect(server.name == "")
        #expect(server.isEnabled)
        #expect(server.transport == .stdio)
        #expect(server.command == "" && server.arguments == "" && server.url == "")
        #expect(server.variables.isEmpty)
    }

    @Test func missingIDsGetFreshOnes() throws {
        let json = #"{"variables":[{"name":"A"},{"name":"B"}]}"#
        let one = try JSONDecoder().decode(MCPServerConfig.self, from: Data(json.utf8))
        let two = try JSONDecoder().decode(MCPServerConfig.self, from: Data(json.utf8))
        #expect(one.id != two.id)
        #expect(one.variables[0].id != one.variables[1].id)
        #expect(one.variables.map(\.name) == ["A", "B"])
    }

    @Test func unknownTransportBecomesDisabledStdio() throws {
        let json = #"{"name":"x","isEnabled":true,"transport":"websocket","url":"wss://a"}"#
        let server = try JSONDecoder().decode(MCPServerConfig.self, from: Data(json.utf8))
        #expect(server.transport == .stdio)
        #expect(!server.isEnabled)
        #expect(server.name == "x")
    }

    @Test func knownTransportKeepsItsEnabledFlag() throws {
        let server = try JSONDecoder().decode(MCPServerConfig.self, from: Data(#"{"transport":"http"}"#.utf8))
        #expect(server.transport == .http)
        #expect(server.isEnabled)
    }

    // MARK: Helpers

    @Test func secretKeyJoinsBothIDs() {
        let variable = MCPServerConfig.Variable(name: "TOKEN")
        let server = MCPServerConfig(variables: [variable])
        #expect(server.secretKey(for: variable) == "\(server.id.uuidString)/\(variable.id.uuidString)")
    }

    @Test func splitArgumentsHonoursQuotes() {
        #expect(stdio(arguments: #"-y @scope/pkg --root "/My Files" 'a b'"#).splitArguments == ["-y", "@scope/pkg", "--root", "/My Files", "a b"])
        #expect(stdio(arguments: "").splitArguments == [])
        #expect(stdio(arguments: #"--x "abc"#).splitArguments == nil)
        #expect(stdio(arguments: #"--x\"#).splitArguments == nil)
    }

    // MARK: Names

    @Test func validServerHasNoProblems() {
        #expect(stdio().problems(among: []).isEmpty)
        #expect(remote("https://example.com/mcp").problems(among: []).isEmpty)
    }

    @Test func emptyNameIsAnError() {
        #expect(kinds(stdio("  \n").problems(among: [])) == [.emptyName])
        #expect(stdio("a").problems(among: []).isEmpty)
    }

    @Test func duplicateNamesAreReportedForBoth() {
        let a = stdio("Files")
        let b = stdio(" files ")
        let c = stdio("Other")
        let problems = MCPServerConfig.problems(among: [a, b, c])
        let flagged = Set(problems.filter { $0.kind == .duplicateName }.map(\.serverID))
        #expect(flagged == [a.id, b.id])
        #expect(problems.allSatisfy { $0.serverID != c.id })
        #expect(problems.allSatisfy { $0.severity == .error && $0.field == .name })
    }

    @Test func editedServerIsCheckedAgainstTheRestExcludingItself() {
        let edited = stdio("Files")
        let other = stdio("files")
        #expect(kinds(edited.problems(among: [edited, other])) == [.duplicateName])
        #expect(edited.problems(among: [edited]).isEmpty)
        #expect(edited.problems(among: [edited, stdio("Different")]).isEmpty)
    }

    @Test func emptyNamesAreNotReportedAsDuplicates() {
        let problems = MCPServerConfig.problems(among: [stdio(""), stdio(" ")])
        #expect(kinds(problems) == [.emptyName, .emptyName])
    }

    // MARK: Stdio

    @Test func emptyCommandIsAnError() {
        #expect(kinds(stdio(command: "  ").problems(among: [])) == [.emptyCommand])
    }

    @Test func malformedArgumentsAreAnError() {
        let problems = stdio(arguments: #"--x "abc"#).problems(among: [])
        #expect(kinds(problems) == [.malformedArguments])
        #expect(problems.first?.field == .arguments)
        #expect(stdio(arguments: #"--x "abc""#).problems(among: []).isEmpty)
    }

    // MARK: URLs

    @Test(arguments: ["", "not a url", "ftp://example.com", "https://", "example.com/mcp", "http:///path"])
    func badURLsAreErrors(_ url: String) {
        for transport in [MCPServerConfig.Transport.http, .sse] {
            let problems = remote(url, transport: transport).problems(among: [])
            #expect(kinds(problems) == [.invalidURL])
            #expect(problems.first?.field == .url)
        }
    }

    @Test(arguments: ["http://localhost:8080/mcp", "HTTPS://example.com/a?b=c"])
    func goodURLsPass(_ url: String) {
        #expect(remote(url).problems(among: []).isEmpty)
    }

    @Test func credentialsInTheURLWarn() {
        let problems = remote("https://user:pw@example.com/mcp").problems(among: [])
        #expect(kinds(problems) == [.credentialsInURL])
        #expect(problems.first?.severity == .warning)
    }

    @Test func secretLookingQueryItemsWarn() {
        let problems = remote("https://example.com/mcp?API_KEY=1&Token=2&mySecretX=3&page=4").problems(among: [])
        #expect(kinds(problems, .warning) == [.secretInQuery("API_KEY"), .secretInQuery("Token"), .secretInQuery("mySecretX")])
        #expect(kinds(problems, .error).isEmpty)
        #expect(remote("https://example.com/mcp?page=4&q=token").problems(among: []).isEmpty)
    }

    // MARK: Variables

    @Test func emptyVariableNameIsAnError() {
        let variable = MCPServerConfig.Variable(name: " ")
        let problems = stdio(variables: [variable]).problems(among: [])
        #expect(kinds(problems) == [.emptyVariableName])
        #expect(problems.first?.field == .variable(variable.id))
    }

    @Test func environmentNamesAreCaseSensitiveWhenComparedForDuplicates() {
        let same = [MCPServerConfig.Variable(name: "PATH"), .init(name: "PATH")]
        #expect(kinds(stdio(variables: same).problems(among: [])) == [.duplicateVariableName, .duplicateVariableName])
        let differing = [MCPServerConfig.Variable(name: "PATH"), .init(name: "path")]
        #expect(stdio(variables: differing).problems(among: []).isEmpty)
    }

    @Test func headerNamesAreCaseInsensitiveWhenComparedForDuplicates() {
        let headers = [MCPServerConfig.Variable(name: "Authorization"), .init(name: "authorization"), .init(name: "X-Other")]
        let problems = remote("https://example.com", variables: headers).problems(among: [])
        #expect(problems.map(\.field) == [.variable(headers[0].id), .variable(headers[1].id)])
        #expect(kinds(problems) == [.duplicateVariableName, .duplicateVariableName])
    }

    @Test(arguments: ["Auth orization", "Authorization:", "X\tY"])
    func headerNamesWithWhitespaceOrColonsAreErrors(_ name: String) {
        let problems = remote("https://example.com", variables: [.init(name: name)]).problems(among: [])
        #expect(kinds(problems) == [.invalidHeaderName])
    }

    @Test(arguments: ["A=B", "A B", "A\tB"])
    func environmentNamesWithEqualsOrWhitespaceAreErrors(_ name: String) {
        #expect(kinds(stdio(variables: [.init(name: name)]).problems(among: [])) == [.invalidEnvironmentName])
    }

    @Test func eachTransportKeepsItsOwnVariableRules() {
        // A colon is fine in an environment name, "=" is fine in a header name.
        #expect(stdio(variables: [.init(name: "A:B")]).problems(among: []).isEmpty)
        #expect(remote("https://example.com", variables: [.init(name: "A=B")]).problems(among: []).isEmpty)
    }

    // MARK: Scope

    @Test func otherTransportFieldsAreIgnored() {
        var local = stdio(arguments: "ok")
        local.url = "garbage ::"
        #expect(local.problems(among: []).isEmpty)

        var web = remote("https://example.com")
        web.command = ""
        web.arguments = #"unterminated "quote"#
        #expect(web.problems(among: []).isEmpty)
    }

    @Test func disabledServersAreStillValidated() {
        var server = stdio(command: "")
        server.isEnabled = false
        #expect(kinds(server.problems(among: [])) == [.emptyCommand])
        #expect(kinds(MCPServerConfig.problems(among: [server])) == [.emptyCommand])
    }

    @Test func problemsCarryTheServerID() {
        let server = stdio(command: "")
        #expect(server.problems(among: []).allSatisfy { $0.serverID == server.id })
    }
}
