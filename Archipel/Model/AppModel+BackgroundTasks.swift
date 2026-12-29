import AgentKit
import ArchipelCore
import ChatUI
import Foundation

/// Tracks the background tasks a session's last turn left running.
struct BackgroundTaskWatch {
    /// When the agent last listed its tasks. Ends written before that are old.
    var listedAt = Date()
    /// Where the agent writes the conversation.
    var transcriptPath: String?
    /// The transcript's stamp at the last look, and the ended tasks found in it.
    var lastLook: (stamp: TranscriptStamp, ended: [TaskEnd])?
    /// Tasks and subagents the main agent started. Claude's lists also contain tasks started by
    /// subagents, but those wake the subagent, not the main agent.
    var started: Set<String> = []
    /// Ends already applied. A subagent can be resumed under the same id while its old end is still
    /// in the transcript.
    var handled: Set<TaskEnd> = []
    /// Tasks that had a port open at the last look, and since when every look found one. Two looks in
    /// a row have to agree, since a command can open a port briefly.
    var serving: [String: Date] = [:]
    /// Of a session on another machine: the last look, and the last one at which nothing could be heard
    /// from it.
    var checkedAt: Date?
    var unheardAt: Date?
}

/// A finished turn is held back while commands, workflows or subagents are still running. Claude
/// starts another turn when one of them ends, which normally settles it. Two cases never get that
/// turn: a server, which doesn't end, and a task the user stopped, which no hook reports. While a
/// result is held, this checks the processes for the first and the transcript for the second.
/// Chats need the transcript for every workflow and monitor, since the adapter never reports
/// their end.
extension AppModel {
    private static let taskLookInterval: Duration = .seconds(3)
    /// Used once a task has run for a minute. It is probably a long one by then.
    private static let slowTaskLookInterval: Duration = .seconds(10)
    private static let taskLookSlowdown: TimeInterval = 60
    private static let longestLookGap: TimeInterval = 40

    private struct TaskLook {
        var id: Session.ID
        var commands: [BackgroundTask]
        var roots: Set<Int32>
        var transcript: URL?
        var reader: (any TranscriptReader)?
        var listedAt: Date
        var lastLook: (stamp: TranscriptStamp, ended: [TaskEnd])?
    }

    private struct TaskFinding {
        var serving: Set<String> = []
        var lastLook: (stamp: TranscriptStamp, ended: [TaskEnd])?
    }

    private func updateTaskWatch(of id: Session.ID, _ change: (inout BackgroundTaskWatch) -> Void) {
        var watch = processStates[id]?.backgroundTasks ?? BackgroundTaskWatch()
        change(&watch)
        processStates[id, default: SessionProcessState()].backgroundTasks = watch
    }

    /// Records which tasks were started and when they were last listed.
    func noteTasks(_ event: AgentEvent, for id: Session.ID, before: SessionActivity) {
        // Only the transcript is compared with what was started, and a machine's isn't here.
        let isHere = !goesOnWithoutThisMac(id)
        switch event {
        // A chat's turn comes without a list.
        case .turnFinished(_, _, nil) where !isHere:
            processStates[id]?.backgroundTasks?.listedAt = .now
        case .turnFinished(_, _, .some):
            updateTaskWatch(of: id) {
                $0.listedAt = .now
                $0.handled = []
            }
        case .launched, .sessionStarted, .agentLeft:
            processStates[id]?.backgroundTasks?.started = []
        case .subagentStarted(let subagent):
            guard isHere else { break }
            updateTaskWatch(of: id) { $0.started.insert(subagent) }
        case .backgroundTaskStarted, .backgroundTasksChanged:
            if isHere, case .backgroundTaskStarted(let task, _) = event {
                updateTaskWatch(of: id) { $0.started.insert(task.id) }
            }
            // Only for the first task. Resetting it later would hide the end of an earlier one.
            if before.tasks.isEmpty { updateTaskWatch(of: id) { $0.listedAt = .now } }
        default:
            break
        }
    }

    /// A task that ends while Claude writes its last reply is missing from the list sent with
    /// Stop, but Claude starts another turn for it right after. Such tasks are added back here as
    /// still running, so the turn isn't announced as finished in between. The transcript is read
    /// synchronously because the notification would go out otherwise.
    func addingUnhandledEnds(to event: AgentEvent, of id: Session.ID) -> AgentEvent {
        guard case .turnFinished(let message, let subagents, let tasks?) = event, chats[id] == nil,
              let watch = processStates[id]?.backgroundTasks, !watch.started.isEmpty, let path = watch.transcriptPath,
              let reader = effectiveAgent(for: id)?.adapter.transcriptReader
        else { return event }
        let listed = Set(tasks.map(\.id)).union(subagents ?? [])
        // Anything older than the last list was missed when it left the queue.
        let ended = reader.unhandledTaskEnds(at: URL(fileURLWithPath: path))
            .filter { watch.started.contains($0.id) && !listed.contains($0.id) && $0.date >= watch.listedAt }
        guard !ended.isEmpty else { return event }
        scheduleRelease(of: Set(ended.map(\.id)), from: id)
        return .turnFinished(message: message, subagents: subagents, tasks: tasks + ended.map { BackgroundTask(id: $0.id) })
    }

    /// Fallback for when Claude doesn't start another turn after all.
    private func scheduleRelease(of ids: Set<String>, from id: Session.ID) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(TaskEnd.pickupTime))
            guard let self, self.activity(for: id).status == .finished else { return }
            self.apply(.backgroundTasksEnded(ids), to: id)
        }
    }

    func noteTranscript(_ path: String, for id: Session.ID) {
        if processStates[id]?.backgroundTasks?.transcriptPath != path {
            updateTaskWatch(of: id) {
                $0.transcriptPath = path
                $0.lastLook = nil
            }
        }
    }

    /// Runs for as long as any session holds a result back.
    func watchHeldResults() {
        guard taskWatchLoop == nil, !heldResults.isEmpty else { return }
        taskWatchLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let held = self.heldResults
                guard !held.isEmpty else {
                    self.taskWatchLoop = nil
                    return
                }
                await self.lookAtTasks(of: held)
                let newest = held.compactMap { self.processStates[$0]?.backgroundTasks?.listedAt }.max() ?? .distantPast
                let isRecent = Date().timeIntervalSince(newest) < Self.taskLookSlowdown
                try? await Task.sleep(for: isRecent ? Self.taskLookInterval : Self.slowTaskLookInterval)
            }
        }
    }

    private var heldResults: [Session.ID] {
        activities.filter { $0.value.status == .finished && $0.value.isUnfinished }.map(\.key)
    }

    /// No hook says where a chat's conversation is written.
    private func findTranscripts(ofChats ids: [Session.ID]) async {
        for id in ids where processStates[id]?.backgroundTasks != nil && processStates[id]?.backgroundTasks?.transcriptPath == nil {
            guard let conversation = chats[id]?.agentSessionID, let worktree = workspace.worktree(containing: id),
                  let adapter = effectiveAgent(for: id)?.adapter,
                  let file = await conversationFile(conversation, of: adapter, in: ChatHistory.agentFolder(worktree.path.path(percentEncoded: false)))
            else { continue }
            noteTranscript(file.path(percentEncoded: false), for: id)
        }
    }

    /// See `SessionActivity.tasksToGiveUp`.
    private func giveUpTasks(ofRemote id: Session.ID) async {
        guard let watch = processStates[id]?.backgroundTasks else { return }
        let now = Date()
        // A long gap means that this Mac was asleep, and the connection may only look alive.
        let wasAway = watch.checkedAt.map { now.timeIntervalSince($0) > Self.longestLookGap } ?? false
        processStates[id]?.backgroundTasks?.checkedAt = now
        if wasAway || !isHeard(id) { processStates[id]?.backgroundTasks?.unheardAt = now }
        let quietSince = max(watch.listedAt, processStates[id]?.backgroundTasks?.unheardAt ?? .distantPast)
        let activity = activity(for: id)
        let (servers, ended) = await Task.detached(priority: .utility) { activity.tasksToGiveUp(quietSince: quietSince, now: now) }.value
        guard self.activity(for: id) == activity, processStates[id]?.backgroundTasks?.listedAt == watch.listedAt else { return }
        if !servers.isEmpty { apply(.backgroundTasksAreServers(servers), to: id) }
        guard !ended.isEmpty else { return }
        if let chat = chats[id] {
            // It would list them again otherwise.
            chat.backgroundTasksEnded(ended.map { TaskEnd(id: $0, date: .now, wasStopped: true) })
        } else {
            apply(.backgroundTasksEnded(ended), to: id)
        }
    }

    private func lookAtTasks(of held: [Session.ID]) async {
        for id in held where goesOnWithoutThisMac(id) { await giveUpTasks(ofRemote: id) }
        let ids = held.filter { !goesOnWithoutThisMac($0) }
        await findTranscripts(ofChats: ids)
        let looks = ids.compactMap { id -> TaskLook? in
            guard let watch = processStates[id]?.backgroundTasks else { return nil }
            return TaskLook(
                id: id,
                commands: activity(for: id).unsettledCommands.filter { $0.command.map(BackgroundServer.canServe) == true },
                roots: agentProcesses(of: id),
                transcript: watch.transcriptPath.map { URL(fileURLWithPath: $0) },
                reader: effectiveAgent(for: id)?.adapter.transcriptReader,
                listedAt: watch.listedAt,
                lastLook: watch.lastLook
            )
        }
        guard !looks.isEmpty else { return }
        let findings = await Task.detached(priority: .utility) { Self.findings(looks) }.value
        for look in looks {
            // Skip the result if a new list came in while this was running.
            guard let finding = findings[look.id], processStates[look.id]?.backgroundTasks?.listedAt == look.listedAt,
                  activity(for: look.id).status == .finished
            else { continue }
            let now = Date()
            let known = processStates[look.id]?.backgroundTasks?.serving ?? [:]
            processStates[look.id]?.backgroundTasks?.serving = Dictionary(uniqueKeysWithValues: finding.serving.map { ($0, known[$0] ?? now) })
            let servers = Set(look.commands.filter { task in
                guard finding.serving.contains(task.id), let since = known[task.id], let command = task.command else { return false }
                return BackgroundServer.isServer(command: command, openFor: now.timeIntervalSince(since))
            }.map(\.id))
            processStates[look.id]?.backgroundTasks?.lastLook = finding.lastLook
            if !servers.isEmpty { apply(.backgroundTasksAreServers(servers), to: look.id) }
            let ended = finding.lastLook?.ended ?? []
            if let chat = chats[look.id] {
                chat.backgroundTasksEnded(ended)
                continue
            }
            let over = Set(ended.filter { $0.isOver(at: now) }).subtracting(processStates[look.id]?.backgroundTasks?.handled ?? [])
            guard !over.isEmpty else { continue }
            processStates[look.id]?.backgroundTasks?.handled.formUnion(over)
            apply(.backgroundTasksEnded(Set(over.map(\.id))), to: look.id)
        }
    }

    /// The agent's own processes. The commands it starts are their children.
    private func agentProcesses(of id: Session.ID) -> Set<Int32> {
        if let chat = chats[id] {
            // Claude runs as a child of the adapter, in the same process group.
            guard let adapter = chat.agentProcessID else { return [] }
            return [adapter]
        }
        if let process = runtimeAgents[id]?.agent?.process { return [process.pid] }
        return terminals[id]?.foregroundProcessID.map { [$0] } ?? []
    }

    nonisolated private static func findings(_ looks: [TaskLook]) -> [Session.ID: TaskFinding] {
        let table = looks.contains { !$0.commands.isEmpty && !$0.roots.isEmpty } ? ProcessSampler.processes() : []
        var result: [Session.ID: TaskFinding] = [:]
        for look in looks {
            var finding = TaskFinding()
            if !look.commands.isEmpty {
                // Covers an agent behind a wrapper, and Claude below a chat's adapter.
                let groups = Set(table.filter { look.roots.contains($0.processGroupID) }.map(\.pid))
                let roots = look.roots.union(groups)
                for task in look.commands {
                    guard let command = task.command else { continue }
                    let processes = BackgroundServer.processes(of: command, under: roots, in: table) { ProcessSampler.name(of: $0).arguments }
                    if processes.contains(where: { !ProcessSampler.listeningPorts(of: $0).isEmpty }) { finding.serving.insert(task.id) }
                }
            }
            if let url = look.transcript, let reader = look.reader, let stamp = TranscriptStamp(of: url) {
                finding.lastLook = look.lastLook?.stamp == stamp
                    ? look.lastLook
                    : (stamp, reader.endedTasks(at: url, since: look.listedAt))
            }
            result[look.id] = finding
        }
        return result
    }
}
