import ArchipelCore
import ControlKit
import Foundation
import Testing

@Suite struct ControlDecisionsTests {
    private typealias State = ControlResult.SessionInfo.State

    @Test func eachStatusHasItsState() {
        #expect(State(SessionActivity(status: .notStarted)) == .notStarted)
        #expect(State(SessionActivity(status: .starting)) == .starting)
        #expect(State(SessionActivity(status: .working)) == .working)
        #expect(State(SessionActivity(status: .needsAttention(.permission))) == .needsInput)
        #expect(State(SessionActivity(status: .finished)) == .idle)
        #expect(State(SessionActivity(status: .exited(code: 0))) == .exited)
    }

    @Test func aWorkingSubagentKeepsTheSessionWorking() {
        var activity = SessionActivity(status: .finished)
        activity.apply(.subagentStarted(id: "a"), isBeingViewed: false)
        #expect(activity.isBusy)
        #expect(State(activity) == .working)
    }

    @Test func nothingFoundIsNoRefusal() {
        #expect(WorktreeRemovalCheck().refusal(path: "/w") == nil)
        #expect(WorktreeRemovalCheck(changes: .changed(files: 0)).refusal(path: "/w") == nil)
    }

    @Test func theRefusalListsEverythingAndMentionsForce() throws {
        let check = WorktreeRemovalCheck(
            changes: .changed(files: 3),
            unsavedFiles: ["/w/a.swift"],
            busySessions: ["Claude Code", "Codex 2"],
            runningCommands: [(session: "Run", command: "npm run dev")],
            activeRuns: 2
        )
        let refusal = try #require(check.refusal(path: "/w"))
        #expect(refusal.message.contains("/w"))
        #expect(refusal.message.contains("--force"))
        #expect(refusal.candidates == [
            "3 files with uncommitted changes",
            "unsaved edits in 1 file: /w/a.swift",
            "sessions with work in flight: Claude Code, Codex 2",
            "npm run dev is running in Run",
            "2 orchestrator runs that are still going",
        ])
    }

    @Test func notKnowingAboutChangesRefusesToo() {
        let check = WorktreeRemovalCheck(changes: .unknown(reason: "fatal: not a git repository"))
        #expect(check.refusal(path: "/w")?.candidates == ["uncommitted changes could not be checked: fatal: not a git repository"])
        #expect(WorktreeRemovalCheck(changes: .changed(files: 1), activeRuns: 1).findings == [
            "1 file with uncommitted changes", "an orchestrator run that is still going",
        ])
    }
}
