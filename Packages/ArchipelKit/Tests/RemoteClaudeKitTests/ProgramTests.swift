import Foundation
import Testing
@testable import RemoteClaudeKit

struct ProgramTests {
    @Test(arguments: [
        // Says that it is done and stays.
        "exec sleep 60 >/dev/null 2>&1",
        // Leaves someone behind who could still say something.
        "sleep 60 & echo $! >pid",
        "sleep 60",
    ])
    func `a program that takes too long is given up`(script: String) async throws {
        let folder = try Folder("Program")
        let start = ContinuousClock.now
        let result = await Program.run("/bin/sh", ["-c", script], in: folder.url, limit: .milliseconds(300))
        #expect(result.status == -1)
        #expect(ContinuousClock.now - start < .seconds(30))
        if let pid = folder.pid("pid") { kill(pid, SIGKILL) }
    }

    @Test func `a program that ends in time tells how`() async throws {
        let folder = try Folder("Program")
        let result = await Program.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], in: folder.url)
        #expect(result.status == 3 && result.output == "out\nerr\n")
        #expect(await Program.run("/nothing/here", [], in: folder.url).status == -1)
    }
}
