import ControlKit
import Foundation
import Testing

@Suite struct ControlProtocolTests {
    /// Commands already installed keep sending this, whatever the enum is turned into later.
    @Test func requestKeepsItsWireForm() throws {
        let json = #"{"version":1,"workingDirectory":"/repo","command":{"createWorktree":{"_0":{"branch":"fix/login","existing":false,"focus":false,"agent":{"agent":"claude","prompt":"Fix it"}}}}}"#
        let request = try JSONDecoder().decode(ControlRequest.self, from: Data(json.utf8))
        #expect(request == ControlRequest(
            workingDirectory: "/repo",
            command: .createWorktree(.init(branch: "fix/login", agent: .init(agent: "claude", prompt: "Fix it")))
        ))
        #expect(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)) == request)
    }
}
