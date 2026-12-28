@testable import ArchipelCore
import Foundation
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

    static let unnamedServers = ["python app.py", "go run .", "cargo run", "bin/rails s", "dotnet run", "php -S localhost:8000", "node index.js", "./gradlew bootRun", "make run"]

    @Test(arguments: unnamedServers)
    func aCommandThatKeepsAPortOpenServes(command: String) {
        #expect(BackgroundServer.canServe(command: command))
        #expect(!BackgroundServer.isServer(command: command, openFor: 30))
        #expect(BackgroundServer.isServer(command: command, openFor: 60))
    }

    @Test(arguments: ["npx playwright test", "python train.py", "torchrun train.py", "jupyter nbconvert --execute nb.ipynb", "npm start & npx playwright test"])
    func aJobIsNoServerHoweverLongItsPortIsOpen(command: String) {
        #expect(!BackgroundServer.canServe(command: command))
        #expect(!BackgroundServer.isServer(command: command, openFor: 3600))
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

    // MARK: On another machine

    private static let start = Date(timeIntervalSince1970: 1_000_000)
    private static let late = start + SubagentRoster.quietLimit

    private func finished(subagents: [String] = [], _ tasks: BackgroundTask...) -> SessionActivity {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, subagents: subagents, tasks: tasks), isBeingViewed: false, at: Self.start)
        return activity
    }

    @Test func aMachinesServerHoldsNothingBack() {
        var activity = finished(BackgroundTask(id: "server", command: "npm run dev"))
        let before = activity
        #expect(activity.isUnfinished)
        let (servers, ended) = activity.tasksToGiveUp(quietSince: Self.start, now: Self.start)
        #expect(servers == ["server"] && ended.isEmpty)
        activity.apply(.backgroundTasksAreServers(servers), isBeingViewed: false, at: Self.start)
        #expect(!activity.isUnfinished && activity.unread && activity.backgroundTasks == 1)
        #expect(StatusPulse.kind(from: before, to: activity, siblings: []) == .finished)
    }

    @Test func aMachinesOtherTasksHoldTheResultOnlyForSoLong() {
        var activity = finished(BackgroundTask(id: "tests", command: "npm test"), BackgroundTask(id: "flow", kind: .job))
        let early = activity.tasksToGiveUp(quietSince: Self.start, now: Self.late - 1)
        #expect(early.servers.isEmpty && early.ended.isEmpty)
        let (servers, ended) = activity.tasksToGiveUp(quietSince: Self.start, now: Self.late)
        #expect(servers == ["tests"] && ended == ["flow"])
        activity.apply(.backgroundTasksAreServers(servers), isBeingViewed: false, at: Self.late)
        #expect(activity.isUnfinished)
        activity.apply(.backgroundTasksEnded(ended), isBeingViewed: false, at: Self.late)
        #expect(!activity.isUnfinished && activity.unread)
    }

    @Test func aWorkflowWhoseAgentsStillReportIsNotGivenUp() {
        var activity = finished(BackgroundTask(id: "flow", kind: .job))
        activity.apply(.subagentActivity(id: "a"), isBeingViewed: false, at: Self.late - 5)
        #expect(activity.tasksToGiveUp(quietSince: Self.start, now: Self.late).ended.isEmpty)
    }

    /// Nobody can see on a machine that the user stopped it.
    @Test func aMachinesListedSubagentIsGivenUpWhenQuiet() {
        var activity = finished(subagents: ["a"])
        #expect(activity.subagents.nextExpiry == nil)
        #expect(activity.tasksToGiveUp(quietSince: Self.start, now: Self.late - 1).ended.isEmpty)
        // It could not be heard until just now.
        #expect(activity.tasksToGiveUp(quietSince: Self.late - 1, now: Self.late).ended.isEmpty)
        let before = activity
        let (servers, ended) = activity.tasksToGiveUp(quietSince: Self.start, now: Self.late)
        #expect(servers.isEmpty && ended == ["a"])
        activity.apply(.backgroundTasksEnded(ended), isBeingViewed: false, at: Self.late)
        #expect(!activity.isUnfinished && activity.unread)
        #expect(StatusPulse.kind(from: before, to: activity, siblings: [], isOver: true) == .finished)
    }

    @Test(arguments: ["npm run dev", "yarn start", "npx next dev", "python3 -m http.server 8000", "bin/rails server", "docker compose up", "uvicorn app:main"])
    func aServerIsKnownByName(command: String) {
        #expect(BackgroundServer.isServerByName(command: command))
    }

    @Test(arguments: ["gh run watch 123 --exit-status", "./deploy.sh dev", "npm run test:e2e", "curl http://example.com/next", "npm install"])
    func otherCommandsAreNotServersByName(command: String) {
        #expect(!BackgroundServer.isServerByName(command: command))
    }

    @Test func aLongCommandIsNotReadToItsEnd() {
        let command = String(repeating: "x ", count: 1000) + "npm run dev"
        #expect(BackgroundServer.isServer(command: command) && !BackgroundServer.isServerByName(command: command))
    }

    @Test func aMachineCannotPileUpTasks() {
        var activity = SessionActivity(status: .working)
        for number in 0..<(SessionActivity.taskLimit + 10) {
            activity.apply(.backgroundTaskStarted(BackgroundTask(id: "\(number)")), isBeingViewed: false, at: Self.start)
        }
        #expect(activity.backgroundTasks == SessionActivity.taskLimit)
    }
}
