#if DEBUG
import ArchipelCore
import ChatUI
import Foundation

/// Sample runs for the Orchestrator tab's previews. Their engines save into a folder of their own
/// under the temporary directory and their workspace records nothing, so a preview never touches
/// the real support directory or a repository.
enum OrchestratorPreviews {
    static let runID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0001")!
    static let plannerSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0101")!
    static let schemaSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0201")!
    static let migrationSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0202")!
    static let fixSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0203")!
    static let replaySessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0204")!
    static let reviewSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0301")!
    static let secondReviewSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000E0302")!

    static let goal = """
    Add offline mode to the sync engine: queue changes made without a connection, replay them when \
    it comes back, and resolve conflicts by keeping the newest edit.
    """

    static let start = Date(timeIntervalSinceReferenceDate: 815_000_000)

    static var settings: RunSettings {
        RunSettings(
            autonomy: .milestoneSignOff,
            roles: [
                .planner: RoleAssignment(agent: .claude),
                .worker: RoleAssignment(agent: .claude),
                .reviewer: RoleAssignment(agent: .codex),
            ]
        )
    }

    static var plan: Plan {
        Plan(
            summary: "Queue offline edits locally, then replay them in order once online.",
            milestones: [
                Milestone(id: "M1", title: "Local queue", tasks: [
                    PlanTask(
                        id: "T1", title: "Add the pending-changes table",
                        instructions: "Add a `pending_changes` table with the change, its target and when it was made.",
                        acceptanceChecks: ["The migration runs on an empty database", "`swift test --filter Schema` passes"]
                    ),
                    PlanTask(
                        id: "T2", title: "Queue writes made offline", instructions: "Route writes through the queue when the reachability monitor says offline.",
                        dependsOn: ["T1"], acceptanceChecks: ["Writes made offline land in the table"]
                    ),
                    PlanTask(
                        id: "T3", title: "Survey existing conflict handling", instructions: "Read how SyncEngine resolves conflicts today and write it down.",
                        kind: .readOnly, acceptanceChecks: ["A short note on the current behaviour"]
                    ),
                ]),
                Milestone(id: "M2", title: "Replay", tasks: [
                    PlanTask(
                        id: "T4", title: "Replay the queue on reconnect", instructions: "Drain the queue in order when the connection returns.",
                        dependsOn: ["T2"], acceptanceChecks: ["Queued changes reach the server in order"]
                    ),
                    PlanTask(
                        id: "T5", title: "Keep the newest edit on conflict", instructions: "Compare timestamps and keep the newer side.",
                        dependsOn: ["T4"], acceptanceChecks: ["The conflict tests pass"]
                    ),
                ]),
            ]
        )
    }

    static var sampleHandoff: Handoff {
        Handoff(
            status: .done,
            summary: "Added the `pending_changes` table and its migration. Rows keep the change as JSON, the record it targets and the time it was made, with an index on the time for replay.",
            deviations: ["Stored the payload as JSON instead of a blob, so the table can be read in the database browser."],
            concerns: ["The migration has no down step; rolling back means dropping the table by hand."],
            filesTouched: ["Sources/Sync/Schema.swift", "Sources/Sync/Migrations/0007_pending_changes.swift", "Tests/SyncTests/SchemaTests.swift"],
            checks: [
                CheckResult(check: "The migration runs on an empty database", command: "swift test --filter MigrationTests", outcome: .pass, detail: "4 tests passed"),
                CheckResult(check: "`swift test --filter Schema` passes", command: "swift test --filter Schema", outcome: .pass),
            ]
        )
    }

    static var failingHandoff: Handoff {
        Handoff(
            status: .done,
            summary: "Writes go through the queue while offline. The reachability monitor is injected so tests can flip it.",
            concerns: ["Two writes in the same millisecond keep their order only by insertion."],
            filesTouched: ["Sources/Sync/SyncEngine.swift", "Sources/Sync/OfflineQueue.swift"],
            checks: [
                CheckResult(
                    check: "Writes made offline land in the table", command: "swift test --filter OfflineQueueTests", outcome: .fail,
                    detail: "testWritesWhileOffline: expected 3 rows, found 2. The last write raced the monitor's update."
                ),
            ]
        )
    }

    // MARK: Pieces

    static func session(_ id: UUID, _ role: RunRole, task: String? = nil, minutes: Double, ended: Double? = nil, awaiting: Bool = false) -> RunAgentSession {
        RunAgentSession(
            id: id, role: role, taskID: task, agent: role == .reviewer ? .codex : .claude,
            startedAt: start.addingTimeInterval(minutes * 60),
            endedAt: ended.map { start.addingTimeInterval($0 * 60) },
            awaitingReply: awaiting
        )
    }

    static func attempt(_ task: String, session: UUID, minutes: Double, ended: Double? = nil, handoff: Handoff? = nil, failure: AttemptFailure? = nil) -> TaskAttempt {
        TaskAttempt(
            taskID: task, sessionID: session, startCheckpoint: "base", endCheckpoint: ended == nil ? nil : "c-\(task)",
            handoff: handoff, failure: failure,
            startedAt: start.addingTimeInterval(minutes * 60),
            endedAt: ended.map { start.addingTimeInterval($0 * 60) }
        )
    }

    static func withStatuses(_ statuses: [String: TaskStatus], in plan: Plan) -> Plan {
        var plan = plan
        for m in plan.milestones.indices {
            for t in plan.milestones[m].tasks.indices {
                if let status = statuses[plan.milestones[m].tasks[t].id] { plan.milestones[m].tasks[t].status = status }
            }
        }
        return plan
    }

    static var findings: [ReviewFinding] {
        [
            ReviewFinding(
                id: "F1", severity: .major, title: "Queue order is lost on equal timestamps",
                detail: "Two writes in the same millisecond replay in the order SQLite returns them, which is not guaranteed.",
                file: "Sources/Sync/OfflineQueue.swift", line: 48, taskID: "T2",
                verify: "A test with two writes at the same time replays them in insertion order", fixTaskID: "T6"
            ),
            ReviewFinding(id: "F2", severity: .nit, title: "Table name differs from the other tables", detail: "Others are singular.", file: "Sources/Sync/Schema.swift", line: 112),
        ]
    }

    static var fixTask: PlanTask {
        PlanTask(
            id: "T6", title: "Keep queue order on equal timestamps", instructions: "Order the replay by the row id after the timestamp.",
            acceptanceChecks: ["A test with two writes at the same time replays them in insertion order"],
            status: .done, origin: .fix(round: 1, findingIDs: ["F1"])
        )
    }
}

extension OrchestratorRun {
    enum PreviewState: CaseIterable {
        case noGoal, planning, planProposed, planEdited, running, blocked, checkFailed, signOff, revised, finished, stopped
    }

    static func preview(_ state: PreviewState) -> OrchestratorRun {
        typealias P = OrchestratorPreviews
        var run = OrchestratorRun(id: P.runID, goal: P.goal, settings: P.settings, createdAt: P.start)
        let planner = P.session(P.plannerSessionID, .planner, minutes: 0, ended: state == .planning || state == .planProposed || state == .planEdited ? nil : 6)
        switch state {
        case .noGoal:
            run.goal = ""
            return run
        case .planning:
            run.agentSessions = [P.session(P.plannerSessionID, .planner, minutes: 0, awaiting: true)]
            return run
        case .planProposed, .planEdited:
            run.phase = .awaitingPlanApproval
            run.agentSessions = [planner]
            run.plan = P.plan
            run.proposedPlan = P.plan
            if state == .planEdited {
                PlanEdits.renameTask("T3", to: "Write down how conflicts work today", in: &run.plan)
                PlanEdits.setChecks([], ofTask: "T5", in: &run.plan)
                run.draftEdited = true
                run.newerProposalAvailable = true
                run.planProblems = ["Keep the newest edit on conflict has no acceptance checks."]
            }
            return run
        case .running, .blocked, .checkFailed:
            run.phase = .executing
            run.baseCheckpoint = "base"
            run.agentSessions = [
                planner,
                P.session(P.schemaSessionID, .worker, task: "T1", minutes: 7, ended: 16),
                P.session(P.migrationSessionID, .worker, task: "T2", minutes: 17, ended: state == .running ? nil : 31),
            ]
            var statuses: [String: TaskStatus] = ["T1": .done, "T2": .running]
            var second = P.attempt("T2", session: P.migrationSessionID, minutes: 17)
            if state == .blocked {
                statuses["T2"] = .blocked
                second.handoff = Handoff(status: .blocked, summary: "Writes are queued, but replay needs a decision.", blocker: "Should queued deletes win over later edits of the same record?")
                second.endedAt = P.start.addingTimeInterval(31 * 60)
                run.hold = .blocker(taskID: "T2", question: "Should queued deletes win over later edits of the same record?")
            } else if state == .checkFailed {
                statuses["T2"] = .failed
                second.handoff = P.failingHandoff
                second.endedAt = P.start.addingTimeInterval(31 * 60)
                run.settings.autonomy = .askEverything
                run.hold = .checkFailed(taskID: "T2")
            }
            run.plan = P.withStatuses(statuses, in: P.plan)
            run.attempts = [P.attempt("T1", session: P.schemaSessionID, minutes: 7, ended: 16, handoff: P.sampleHandoff), second]
            return run
        case .signOff, .revised, .finished, .stopped:
            run.phase = state == .finished ? .completed : state == .stopped ? .stopped : .executing
            run.baseCheckpoint = "base"
            var plan = P.withStatuses(["T1": .done, "T2": .done, "T3": .done], in: P.plan)
            plan.milestones[0].tasks.append(P.fixTask)
            plan.milestones[0].isReviewed = true
            run.agentSessions = [
                planner,
                P.session(P.schemaSessionID, .worker, task: "T1", minutes: 7, ended: 16),
                P.session(P.migrationSessionID, .worker, task: "T2", minutes: 17, ended: 31),
                P.session(P.reviewSessionID, .reviewer, minutes: 32, ended: 40),
                P.session(P.fixSessionID, .worker, task: "T6", minutes: 41, ended: 47),
                P.session(P.secondReviewSessionID, .reviewer, minutes: 48, ended: 52),
            ]
            run.attempts = [
                P.attempt("T1", session: P.schemaSessionID, minutes: 7, ended: 16, handoff: P.sampleHandoff),
                P.attempt("T2", session: P.migrationSessionID, minutes: 17, ended: 31, handoff: P.failingHandoff),
                P.attempt("T6", session: P.fixSessionID, minutes: 41, ended: 47, handoff: P.sampleHandoff),
            ]
            run.reviews = [
                ReviewRound(milestoneID: "M1", round: 1, sessionID: P.reviewSessionID, verdict: .changesRequested, summary: "The queue works; one ordering bug needs fixing.", findings: P.findings),
                ReviewRound(milestoneID: "M1", round: 2, sessionID: P.secondReviewSessionID, verdict: .pass, summary: "The ordering fix holds."),
            ]
            switch state {
            case .signOff:
                plan.milestones[0].awaitsSignOff = true
                run.hold = .signOff(milestoneID: "M1")
            case .revised:
                plan = P.withStatuses(["T4": .dropped, "T5": .running], in: plan)
                plan.milestones[1].tasks.insert(PlanTask(id: "T7", title: "Replay in batches of 50", instructions: "Send the queue in batches.", acceptanceChecks: ["Replay of 500 changes takes 10 requests"], origin: .plan), at: 1)
                run.planRevision = 1
                run.revisions = [PlanRevisionNote(
                    revision: 1, date: P.start.addingTimeInterval(53 * 60), trigger: .milestoneFinished("M1"),
                    rationale: "The survey found the server already accepts batches, so replaying one change at a time would be needlessly slow.",
                    addedTaskIDs: ["T7"], droppedTaskIDs: ["T4"], changedTaskIDs: ["T5"]
                )]
            case .finished:
                plan = P.withStatuses(["T4": .done, "T5": .done], in: plan)
                run.finishedAt = P.start.addingTimeInterval(94 * 60)
                run.counters.reportedCost = 6.42
                run.counters.costCurrency = "USD"
                plan.milestones[1].tasks.append(PlanTask(id: "T8", title: "Cache the server's answers", status: .dropped))
                run.attempts.append(P.attempt("T8", session: P.replaySessionID, minutes: 60, handoff: P.failingHandoff))
                run.agentSessions.append(P.session(P.replaySessionID, .worker, task: "T8", minutes: 60, ended: 66))
                run.agentSessions[run.agentSessions.count - 1].isReady = true
                run.notes = [
                    RunNote(date: P.start.addingTimeInterval(17 * 60), message: "Claude Code doesn't offer the model \"opus-9\", so it uses Sonnet.", taskID: "T2"),
                    RunNote(date: P.start.addingTimeInterval(24 * 60), message: "Queue writes made offline was retried in a fresh session. The agent process exited.", taskID: "T2"),
                ]
                run.reviews.append(ReviewRound(milestoneID: nil, round: 1, sessionID: P.secondReviewSessionID, verdict: .pass, summary: "Ready to commit."))
            case .stopped:
                plan = P.withStatuses(["T4": .interrupted], in: plan)
                run.finishedAt = P.start.addingTimeInterval(61 * 60)
            default:
                break
            }
            run.plan = plan
            return run
        }
    }
}

/// A workspace for previews: nothing is recorded, and the branch is made up.
nonisolated struct PreviewRunWorkspace: RunWorkspace {
    /// Where `PreviewFixtures.mainWorktree` says it is, which does not exist.
    let root = URL(fileURLWithPath: "/tmp/archipel-preview/orbit", isDirectory: true)

    func branch() async -> String? { "main" }

    func checkpoint(mode: CheckpointMode, runID: UUID, index: Int, message: String) async throws -> String {
        throw CocoaError(.featureUnsupported)
    }
}

extension OrchestratorStore.Entry {
    /// An entry for `run` whose sessions show `chats`, with an engine that never reaches an agent.
    static func preview(_ run: OrchestratorRun, chats: [UUID: ChatSession] = [:]) -> OrchestratorStore.Entry {
        let runtime = ChatRunRuntime(makeChat: { _, _, _ in nil })
        #if !UITESTS
        for (id, chat) in chats { runtime.showPreviewChat(chat, for: id) }
        #endif
        let store = RunStore(root: FileManager.default.temporaryDirectory.appending(path: "archipel-preview-runs", directoryHint: .isDirectory))
        let engine = RunEngine(run: run, runtime: runtime, workspace: PreviewRunWorkspace(), store: store)
        return OrchestratorStore.Entry(engine: engine, runtime: runtime)
    }
}

extension AppModel {
    /// `preview()` with the sample run in `state` loaded under `OrchestratorPreviews.runID`.
    static func orchestratorPreview(_ state: OrchestratorRun.PreviewState) -> AppModel {
        typealias P = OrchestratorPreviews
        let model = AppModel.preview()
        #if UITESTS
        let chats: [UUID: ChatSession] = [:]
        #else
        let chats: [UUID: ChatSession] = switch state {
        case .noGoal: [:]
        case .planning: [P.plannerSessionID: .preview(.streaming)]
        case .running: [P.plannerSessionID: .preview(.finished), P.schemaSessionID: .preview(.finished), P.migrationSessionID: .preview(.streaming)]
        case .blocked, .checkFailed: [P.plannerSessionID: .preview(.finished), P.migrationSessionID: .preview(.finished)]
        default: [P.plannerSessionID: .preview(.finished), P.reviewSessionID: .preview(.finished)]
        }
        #endif
        model.orchestrator.add(.preview(.preview(state), chats: chats), for: P.runID)
        return model
    }

    /// The running sample as it comes back after a relaunch: held as interrupted, its running task
    /// cut off, every session ended, and no chats.
    static func relaunchedRunPreview() -> AppModel {
        typealias P = OrchestratorPreviews
        var run = OrchestratorRun.preview(.running)
        run.hold = .interrupted
        run.plan = P.withStatuses(["T2": .interrupted], in: run.plan)
        for index in run.agentSessions.indices where run.agentSessions[index].endedAt == nil {
            run.agentSessions[index].endedAt = P.start.addingTimeInterval(30 * 60)
        }
        for index in run.attempts.indices where run.attempts[index].endedAt == nil {
            run.attempts[index].endedAt = P.start.addingTimeInterval(30 * 60)
            run.attempts[index].failure = .cancelled
        }
        let model = AppModel.preview()
        model.orchestrator.add(.preview(run), for: P.runID)
        return model
    }

    /// A run whose file could not be opened.
    static func unavailableRunPreview() -> AppModel {
        let model = AppModel.preview()
        model.orchestrator.markUnavailable(OrchestratorPreviews.runID, reason: "This run's file could not be read and was moved aside.")
        return model
    }
}
#endif

#if DEBUG
import ACPKit

extension AgentModelCatalog {
    /// What Claude Code and Codex offer, so the previews show the pickers and not their fallback.
    static var previews: [String: AgentModelCatalog] {
        func choices(_ pairs: [(String, String)]) -> [ConfigOptionValue] {
            pairs.map { ConfigOptionValue(value: $0.0, name: $0.1) }
        }
        return [
            AgentKind.claude.rawValue: AgentModelCatalog(
                models: [Group(choices: choices([("opus", "Opus 5.5"), ("fable", "Fable 5.2"), ("sonnet", "Sonnet 5.5")]))],
                thoughtLevels: choices([("low", "Low"), ("medium", "Medium"), ("high", "High")])
            ),
            AgentKind.codex.rawValue: AgentModelCatalog(
                models: [Group(choices: choices([("gpt-6-luna", "6 Luna"), ("gpt-5.6-terra", "5.6 Terra"), ("gpt-5.6-luna", "5.6 Luna")]))],
                thoughtLevels: choices([("low", "Low"), ("medium", "Medium"), ("high", "High"), ("xhigh", "Xhigh")])
            ),
        ]
    }
}
#endif
