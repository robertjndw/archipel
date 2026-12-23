@testable import ArchipelCore
import Testing

struct BackgroundServerTests {
    @Test(arguments: ["npm run dev", "python3 -m http.server 8000", "bin/rails server", "npm run build && npm start",
        "cd /Users/me/test-app && npm run dev", "npm run dev > /tmp/e2e-test.log 2>&1"])
    func aCommandWithAPortServes(command: String) {
        #expect(BackgroundServer.isServer(command: command))
    }

    @Test(arguments: ["npx playwright test", "npm run test:e2e", "make check", "./scripts/run-e2e.sh", "pytest -q",
        "torchrun train.py", "cargo nextest run", "jupyter nbconvert --execute nb.ipynb", "npm start & npx playwright test"])
    func aJobWithAPortDoesNot(command: String) {
        #expect(!BackgroundServer.isServer(command: command))
    }

    private func entry(_ pid: Int32, parent: Int32) -> ProcessEntry {
        ProcessEntry(identity: ProcessIdentity(pid: pid, startTime: 0), parentPID: parent, unixSessionID: 1)
    }

    @Test func aCommandsProcessesAreFoundUnderTheAgent() {
        let table = [entry(10, parent: 1), entry(20, parent: 10), entry(21, parent: 20), entry(22, parent: 21), entry(30, parent: 10), entry(40, parent: 1)]
        let arguments: [Int32: [String]] = [
            // How Claude hands `echo 'a b' && npm run dev` to the shell.
            20: ["/bin/zsh", "-c", #"source snapshot.sh && eval 'echo '"'"'a b'"'"' && npm run dev' < /dev/null"#],
            30: ["node", "mcp-server.js"],
            // Someone else's.
            40: ["/bin/zsh", "-c", "echo 'a b' && npm run dev"],
        ]
        func processes(_ command: String) -> Set<Int32> {
            BackgroundServer.processes(of: command, under: [10], in: table) { arguments[$0] ?? [] }
        }
        #expect(processes("echo 'a b' && npm run dev") == [20, 21, 22])
        #expect(processes("echo 'a b' … [+12 chars]") == [20, 21, 22])
        #expect(processes("npm test").isEmpty)
        #expect(processes(" ").isEmpty)
    }
}
