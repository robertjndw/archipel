import Foundation

/// The prompts each role is given. Plain functions over the run, so a test can read exactly what an
/// agent would be told. Every role prompt starts with its marker line.
public enum RolePrompts {
    /// First line of every role prompt, such as "[archipel:planner]". Test agents key on it.
    public static func marker(for role: RunRole) -> String {
        "[archipel:\(role.rawValue)]"
    }

    public static func planner(goal: String, worktreePath: String, branch: String?, limits: RunLimits) -> String {
        """
        \(marker(for: .planner))
        You are the planner for a multi-step coding run. You propose a plan; other agents carry it out.

        Goal:
        \(goal)

        Repository: \(worktreePath)\(branch.map { "\nBranch: \($0)" } ?? "")

        How to work:
        - Explore the repository read-only first. Do not edit, create or delete any file yourself.
        - If something in the goal is ambiguous, ask before you plan. Use your tool for asking the user questions if you have one, with a few concrete options per question. Otherwise ask as plain text and end your turn to wait for the answers.
        - When you are ready, end your reply with one `\(StructuredReplyKind.plan.rawValue)` block. Nothing may follow it.

        \(planRules(limits: limits))

        \(planShape)
        """
    }

    public static func replanner(run: OrchestratorRun, trigger: ReplanTrigger, worktreePath: String, headCheckpoint: String?) -> String {
        let plan = run.plan
        var sections: [String] = [
            """
            \(marker(for: .planner))
            You are the planner for a multi-step coding run, called again to revise the plan.

            Goal:
            \(run.goal)

            Repository: \(worktreePath)
            Current state of the work: \(headCheckpoint.map { "checkpoint \($0)" } ?? "no checkpoint recorded")
            Why you are being called: \(describe(trigger, in: plan))
            """
        ]
        if !plan.summary.isEmpty { sections.append("Plan summary:\n\(plan.summary)") }
        if !plan.context.isEmpty { sections.append("Plan context:\n\(plan.context)") }
        sections.append("Current plan, with each task's status:\n\(planOutline(plan))")
        sections.append(handoffSection(run))
        if let findings = openFindingsSection(run) { sections.append(findings) }
        sections.append(
            """
            How to work:
            - Inspect the repository read-only as needed. Do not edit, create or delete any file yourself.
            - Keep tasks that are done exactly as they are. Never reuse an id, not even for a dropped task.
            - Change only what the new information requires: add, reword, reorder or drop tasks that have not run yet.
            - Set `rationale` to say why the plan changed.
            - If you cannot revise the plan without the user, set `needsUser` to your question.
            - End your reply with one `\(StructuredReplyKind.plan.rawValue)` block holding the whole revised plan, done tasks included. Nothing may follow it.
            """
        )
        sections.append(planRules(limits: run.settings.limits))
        sections.append(planShape)
        return sections.joined(separator: "\n\n")
    }

    public static func worker(task: PlanTask, run: OrchestratorRun, worktreePath: String) -> String {
        var sections: [String] = [
            """
            \(marker(for: .worker))
            You are a worker in a multi-step coding run. You have no memory of earlier work: this prompt is all you know. Do exactly one task.

            Worktree: \(worktreePath)
            """,
            taskSection(task),
        ]
        if !run.plan.context.isEmpty { sections.append("Context for the whole run:\n\(run.plan.context)") }
        if let dependencies = dependencySection(task, run) { sections.append(dependencies) }
        sections.append(workerRules(for: task))
        sections.append(handoffShape)
        return sections.joined(separator: "\n\n")
    }

    public static func reviewer(milestone: Milestone?, run: OrchestratorRun, worktreePath: String, fromCheckpoint: String, toCheckpoint: String) -> String {
        var sections: [String] = [
            """
            \(marker(for: .reviewer))
            You are the reviewer in a multi-step coding run. You only read: do not edit, create or delete any file.

            Goal of the run:
            \(run.goal)

            Worktree: \(worktreePath)
            """
        ]
        if let milestone {
            sections.append("Reviewing milestone \(milestone.id): \(milestone.title)\nMilestone goal:\n\(milestone.goal)")
            sections.append("Tasks in this milestone and what their workers reported:\n" + reviewedTasks(milestone.tasks, run))
        } else {
            sections.append("This is the final review of the whole run. Plan summary:\n\(run.plan.summary)")
            sections.append("Every task and what its worker reported:\n" + run.plan.milestones.map { m in
                "Milestone \(m.id): \(m.title)\n" + reviewedTasks(m.tasks, run)
            }.joined(separator: "\n"))
        }
        sections.append(
            """
            How to work:
            - Run `git diff \(fromCheckpoint) \(toCheckpoint)` yourself and read the whole diff.
            - Check the diff against the plan and against what the handoffs claim. A claim the diff does not support is a finding.
            - Rerun the acceptance checks where that is cheap.
            - Report only real problems, each with the file and line. Set severity honestly: blocker (broken or unsafe), major (wrong or missing behaviour), minor (should fix), nit (taste). Do not pad the list.
            - Use the verdict "pass" when nothing needs to change, otherwise "changesRequested".
            - End your reply with one `\(StructuredReplyKind.findings.rawValue)` block. Nothing may follow it.
            """
        )
        sections.append(findingsShape)
        return sections.joined(separator: "\n\n")
    }

    public static func repair(kind: StructuredReplyKind, problems: [String]) -> String {
        """
        Your last reply could not be used:
        \(problems.map { "- \($0)" }.joined(separator: "\n"))

        Reply again with only the corrected `\(kind.rawValue)` block.
        """
    }

    /// For a write task an earlier attempt did not finish, however that ended; `sameSession` says whether the agent still has its context.
    public static func resume(task: PlanTask, run: OrchestratorRun, sameSession: Bool, startCheckpoint: String?) -> String {
        // The attempt this prompt opens has neither yet.
        let failure = run.attempts(for: task.id).last { $0.handoff != nil || $0.failure != nil }?.failure
        let handoff = run.latestHandoff(for: task.id)
        let opening = sameSession || handoff == nil
            ? "This task was interrupted before you finished it. Some of your work may already be in the working tree."
            : "An earlier attempt at this task did not get it done. Its changes may still be in the working tree."
        var sections: [String] = ["\(marker(for: .worker))\n\(opening)"]
        if !sameSession, let handoff {
            sections.append("What the earlier attempt reported:\n" + indented(handoffText(handoff), by: "  "))
        }
        if !sameSession, let reason = failure.flatMap(describe) { sections.append(reason) }
        var steps = ["Inspect the working tree with `git status` and `git diff` to see what is already done."]
        if let startCheckpoint {
            steps.append("Run `git diff \(startCheckpoint)` to see everything changed since the task started.")
        }
        steps.append("Finish the task. Do not redo work that is already in place.")
        steps.append("Run every acceptance check.")
        steps.append("End with the `\(StructuredReplyKind.handoff.rawValue)` block described below.")
        sections.append(steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        if !sameSession {
            sections.append("You have no memory of the earlier session, so here is the full task again.")
            sections.append(taskSection(task))
            if !run.plan.context.isEmpty { sections.append("Context for the whole run:\n\(run.plan.context)") }
            if let dependencies = dependencySection(task, run) { sections.append(dependencies) }
            sections.append(workerRules(for: task))
        }
        sections.append(handoffShape)
        return sections.joined(separator: "\n\n")
    }

    /// A one-line stand-in the chat shows instead of the full prompt, such as "Task T3: Add the API client".
    public static func displayLine(for role: RunRole, task: PlanTask?, milestone: Milestone?) -> String {
        switch role {
        case .planner:
            return String(localized: "Planning")
        case .worker:
            guard let task else { return String(localized: "Task") }
            return task.title.isEmpty ? String(localized: "Task \(task.id)") : String(localized: "Task \(task.id): \(task.title)")
        case .reviewer:
            guard let milestone else { return String(localized: "Final review") }
            return milestone.title.isEmpty ? String(localized: "Review \(milestone.id)") : String(localized: "Review \(milestone.id): \(milestone.title)")
        }
    }

    // MARK: Shared pieces

    private static func planRules(limits: RunLimits) -> String {
        """
        Rules for the plan:
        - Milestones are independently verifiable slices, in the order they should be done.
        - Each task is small enough for one fresh agent session that has no memory of this conversation.
        - A task's instructions are self-contained: name the files, the behaviour and the constraints it needs.
        - Acceptance checks are runnable commands or observable facts, at least one per task.
        - `kind` is "write" when the task edits files and "readOnly" otherwise.
        - A task may depend only on tasks in the same or an earlier milestone. Ids are unique and stable: milestones "M1", "M2", tasks "T1", "T2".
        - `context` records the constraints and the user's answers that later sessions need.
        - At most \(limits.tasksPerPlan) tasks in total.
        - If you cannot plan without the user, set `needsUser` to your question and leave `milestones` empty.
        """
    }

    private static let planShape = """
        Shape of the block:
        ```\(StructuredReplyKind.plan.rawValue)
        {
          "summary": "<one paragraph>",
          "context": "<constraints and answers later sessions need>",
          "needsUser": null,
          "rationale": null,
          "milestones": [
            {
              "id": "M1",
              "title": "<short title>",
              "goal": "<what is true when this milestone is done>",
              "tasks": [
                {
                  "id": "T1",
                  "title": "<short title>",
                  "instructions": "<self-contained instructions>",
                  "kind": "write",
                  "dependsOn": [],
                  "acceptanceChecks": ["<command or observable fact>"]
                }
              ]
            }
          ]
        }
        ```
        """

    private static let handoffShape = """
        Shape of the block:
        ```\(StructuredReplyKind.handoff.rawValue)
        {
          "status": "done",
          "summary": "<what you did>",
          "deviations": [],
          "concerns": [],
          "filesTouched": [],
          "blocker": null,
          "checks": [
            { "check": "<the acceptance check, as written>", "command": "<what you ran>", "outcome": "pass", "detail": "<output or note>" }
          ]
        }
        ```
        status is "done", "blocked" or "failed". outcome is "pass", "fail" or "notRun".
        """

    private static let findingsShape = """
        Shape of the block:
        ```\(StructuredReplyKind.findings.rawValue)
        {
          "verdict": "changesRequested",
          "summary": "<overall assessment>",
          "findings": [
            {
              "id": "F1",
              "severity": "major",
              "title": "<one line>",
              "detail": "<what is wrong and why>",
              "file": "<path>",
              "line": 42,
              "taskId": "<task that caused it, or null>",
              "verify": "<how to confirm the fix>"
            }
          ]
        }
        ```
        verdict is "pass" or "changesRequested"; severity is "blocker", "major", "minor" or "nit". With "pass", "findings" may be empty.
        """

    private static func workerRules(for task: PlanTask) -> String {
        var rules = [
            "Stay inside the worktree. Do not touch files outside it.",
            "Do not commit, push, switch branches or open pull requests. The app handles history.",
            "Run every acceptance check and report each one in `checks`.",
            "If the task cannot be done as written, do not guess: set status \"blocked\" and put the question in `blocker`.",
            "List anything you did differently from the instructions in `deviations`, and worries in `concerns`.",
            "End your reply with one `\(StructuredReplyKind.handoff.rawValue)` block. Nothing may follow it.",
        ]
        if task.kind == .readOnly {
            rules.insert("This is a read-only task: change no files, and leave `filesTouched` empty.", at: 0)
        } else {
            rules.insert("List every file you changed in `filesTouched`.", at: 1)
        }
        return "Rules:\n" + rules.map { "- \($0)" }.joined(separator: "\n")
    }

    private static func taskSection(_ task: PlanTask) -> String {
        var lines = ["Your task: \(task.id): \(task.title)", "Kind: \(task.kind.rawValue)", "Instructions:", task.instructions, "Acceptance checks:"]
        lines += task.acceptanceChecks.enumerated().map { "\($0.offset + 1). \($0.element)" }
        return lines.joined(separator: "\n")
    }

    private static func dependencySection(_ task: PlanTask, _ run: OrchestratorRun) -> String? {
        let lines = task.dependsOn.compactMap { id -> String? in
            guard let dependency = run.plan.task(id: id) else { return nil }
            let summary = run.latestHandoff(for: id).map { oneLine($0.summary) } ?? ""
            return "- \(id) (\(dependency.title)): \(summary.isEmpty ? "no summary" : summary)"
        }
        return lines.isEmpty ? nil : "Tasks yours depends on, already done:\n" + lines.joined(separator: "\n")
    }

    private static func reviewedTasks(_ tasks: [PlanTask], _ run: OrchestratorRun) -> String {
        tasks.map { task in
            var text = "- \(task.id): \(task.title) [\(task.status.rawValue)]"
            if let handoff = run.latestHandoff(for: task.id) {
                text += "\n" + indented(handoffText(handoff), by: "    ")
            }
            return text
        }.joined(separator: "\n")
    }

    /// Why the earlier attempt ended, for the worker that takes over. Nil when that says nothing about the task.
    private static func describe(_ failure: AttemptFailure) -> String? {
        switch failure {
        case .cancelled, .signInRequired, .processExited, .refusal: nil
        case .turnFailed(let message): message.isEmpty ? nil : "The last attempt ended with an error: \(message)"
        case .malformedOutput: "The last attempt's handoff could not be read."
        case .maxTokens: "The last attempt ran out of output tokens."
        case .timedOut: "The last attempt ran past its time limit."
        case .checkpointRejected(let message):
            "Git then refused to commit the work. Fix what it complains about, but do not commit yourself. It said:\n" + indented(message, by: "  ")
        }
    }

    private static func describe(_ trigger: ReplanTrigger, in plan: Plan) -> String {
        func named(_ id: String) -> String {
            plan.task(id: id).map { "\(id) (\($0.title))" } ?? id
        }
        switch trigger {
        case .milestoneFinished(let id): return "milestone \(id) finished and passed review; check the rest of the plan still fits"
        case .taskFailed(let id): return "task \(named(id)) failed"
        case .taskBlocked(let id): return "task \(named(id)) is blocked and needs a different approach or an answer"
        case .userRequested: return "the user asked you to review the whole plan"
        case .changesRequested(let message):
            return "the user looked at the work so far and wants something changed. Plan it as new or reworded tasks, in a milestone that has not been reviewed. The user said:\n" + indented(message, by: "  ")
        }
    }

    private static func planOutline(_ plan: Plan) -> String {
        plan.milestones.map { m in
            let header = "Milestone \(m.id): \(m.title)" + (m.goal.isEmpty ? "" : " - \(m.goal)")
            let tasks = m.tasks.map { t in
                let deps = t.dependsOn.isEmpty ? "" : ", depends on \(t.dependsOn.joined(separator: ", "))"
                return "  - \(t.id): \(t.title) [\(t.status.rawValue), \(t.kind.rawValue)\(deps)]"
            }
            return ([header] + tasks).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    /// Tasks that finished since the plan was last revised get their whole handoff, older ones a line.
    private static func handoffSection(_ run: OrchestratorRun) -> String {
        let cutoff = run.revisions.last?.date
        var recent: [String] = []
        var older: [String] = []
        for task in run.plan.allTasks {
            guard let attempt = run.attempts(for: task.id).last(where: { $0.handoff != nil }), let handoff = attempt.handoff else { continue }
            let isRecent = cutoff.map { (attempt.endedAt ?? .distantFuture) > $0 } ?? true
            if isRecent {
                recent.append("\(task.id): \(task.title)\n" + indented(handoffText(handoff), by: "  "))
            } else {
                older.append("- \(task.id): \(task.title): \(oneLine(handoff.summary))")
            }
        }
        var parts: [String] = []
        parts.append("Handoffs since the plan was last revised:\n" + (recent.isEmpty ? "none" : recent.joined(separator: "\n")))
        if !older.isEmpty { parts.append("Earlier handoffs, in brief:\n" + older.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    private static func openFindingsSection(_ run: OrchestratorRun) -> String? {
        var latest: [String: ReviewRound] = [:]
        for review in run.reviews {
            let key = review.milestoneID ?? ""
            if let existing = latest[key], existing.round > review.round { continue }
            latest[key] = review
        }
        let open = run.reviews.filter { latest[$0.milestoneID ?? ""]?.round == $0.round }
            .flatMap(\.findings).filter { $0.fixTaskID == nil }
        guard !open.isEmpty else { return nil }
        let lines = open.map { f in
            let place = f.file.map { " (\($0)\(f.line.map { ":\($0)" } ?? ""))" } ?? ""
            return "- \(f.id) [\(f.severity.rawValue)] \(f.title)\(place)"
        }
        return "Open review findings with no fix task yet:\n" + lines.joined(separator: "\n")
    }

    private static func handoffText(_ h: Handoff) -> String {
        var lines = ["status: \(h.status.rawValue)", "summary: \(h.summary)"]
        if let blocker = h.blocker, !blocker.isEmpty { lines.append("blocker: \(blocker)") }
        if !h.deviations.isEmpty { lines.append("deviations: " + h.deviations.joined(separator: "; ")) }
        if !h.concerns.isEmpty { lines.append("concerns: " + h.concerns.joined(separator: "; ")) }
        if !h.filesTouched.isEmpty { lines.append("files: " + h.filesTouched.joined(separator: ", ")) }
        for check in h.checks {
            lines.append("check \"\(check.check)\": \(check.outcome.rawValue)" + (check.detail.map { " (\($0))" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
    }

    private static func indented(_ text: String, by prefix: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { prefix + $0 }.joined(separator: "\n")
    }
}
