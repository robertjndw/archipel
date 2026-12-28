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
        #expect(State(SessionActivity(status: .exited(code: 1))) == .failed)
    }

    @Test func aWorkingSubagentKeepsTheSessionWorking() {
        var activity = SessionActivity(status: .finished)
        activity.apply(.subagentStarted(id: "a"), isBeingViewed: false)
        #expect(activity.isBusy)
        #expect(State(activity) == .working)
    }

    @Test func aFailedTurnIsNotIdle() {
        var activity = SessionActivity(status: .working)
        activity.apply(.backgroundTaskStarted(BackgroundTask(id: "a", kind: .job)), isBeingViewed: false)
        activity.apply(.turnFailed(message: "API Error"), isBeingViewed: false)
        #expect(State(activity) == .failed)
        // Same as in the sidebar: once seen, the work that is still running shows again.
        activity.markViewed()
        #expect(State(activity) == .working)
        activity.apply(.backgroundTasksEnded(["a"]), isBeingViewed: false)
        #expect(State(activity) == .failed)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        #expect(State(activity) == .working)
    }

    @Test func aHeldResultIsStillWorking() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "a")]), isBeingViewed: false)
        #expect(State(activity) == .working)
        activity.apply(.backgroundTasksEnded(["a"]), isBeingViewed: false)
        #expect(State(activity) == .idle)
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
            unseenSessions: ["Shell"],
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
            "sessions that may still be running something on another machine: Shell",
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

struct SessionStartTests {
    private func session(_ state: ControlResult.SessionInfo.State, detail: String? = nil) -> ControlResult.SessionInfo {
        ControlResult.SessionInfo(id: UUID(), title: "", agent: "codex", worktree: UUID(), worktreePath: "/wt", state: state, detail: detail)
    }

    @Test func aFailedLaunchIsAnErrorWithItsReason() throws {
        for state in [ControlResult.SessionInfo.State.exited, .failed] {
            let error = try #require(SessionStart(session(state, detail: "The folder /wt no longer exists.")).error)
            #expect(error.message.hasPrefix("The folder /wt no longer exists. Its tab is still open"))
        }
    }

    @Test func whatRunsOrWaitsForTheUserStarted() {
        #expect(SessionStart(session(.starting)).error == nil)
        #expect(SessionStart(session(.working)).error == nil)
        #expect(SessionStart(session(.needsInput, detail: "Sign in to Codex.")).error == nil)
        // Ran and was done before the command looked.
        #expect(SessionStart(session(.exited)).error == nil)
    }

    @Test func theListSaysWhyASessionIsNotRunning() {
        let text = CommandOutput.text(for: ControlResult(sessions: [session(.exited, detail: "Exited\nwith code 1."), session(.idle)]))
        let lines = text.split(separator: "\n")
        #expect(lines[0].hasSuffix("DETAIL"))
        #expect(lines[1].hasSuffix("/wt   Exited with code 1."))
        #expect(lines[2].hasSuffix("/wt   -"))
        #expect(!CommandOutput.text(for: ControlResult(sessions: [session(.idle)])).contains("DETAIL"))
    }

    @Test func aReplyWithoutADetailStillReads() throws {
        let old = #"{"id":"00000000-0000-0000-0000-000000000001","title":"","agent":"codex","worktree":"00000000-0000-0000-0000-000000000002","worktreePath":"/wt","state":"idle"}"#
        #expect(try JSONDecoder().decode(ControlResult.SessionInfo.self, from: Data(old.utf8)).detail == nil)
    }
}
