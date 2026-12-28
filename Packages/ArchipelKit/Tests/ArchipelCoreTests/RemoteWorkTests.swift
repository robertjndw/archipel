import ArchipelCore
import Foundation
import Testing

@Suite struct RemoteWorkTests {
    @Test func tryingAgainNeverEndsAProgramThatMayBeRunning() {
        #expect(RemoteRetry(hasProgram: true, failed: true, fresh: false) == .showAgain)
        // Restart of one that is shown, or has ended.
        #expect(RemoteRetry(hasProgram: true, failed: false, fresh: false) == .startAnew)
        // The agent isn't installed there, or the session is gone.
        #expect(RemoteRetry(hasProgram: false, failed: true, fresh: false) == .startAnew)
        #expect(RemoteRetry(hasProgram: true, failed: true, fresh: true) == .startAnew)
    }

    @Test func onlyWorkThatNeedsThisMacKeepsItAwake() {
        let here = UUID(), there = UUID()
        let working = SessionActivity(status: .working), idle = SessionActivity(status: .finished)
        func awake(_ activities: [UUID: SessionActivity]) -> Bool { activities.needThisMacAwake { $0 == there } }
        #expect(awake([here: working, there: idle]))
        #expect(!awake([here: idle, there: working]))
        #expect(awake([here: working, there: working]))
        #expect(!awake([:]))
    }

    @Test func aShellMayRunSomethingOnceItWasUsedOrWasThereBefore() {
        var shell = RemoteShellUse()
        #expect(!shell.mayRunCommand)
        shell.hasInput = true
        #expect(shell.mayRunCommand)
        shell = RemoteShellUse()
        shell.isResumed = true
        #expect(shell.mayRunCommand)
    }
}
