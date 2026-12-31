import ACPKit
import ArchipelCore
import Foundation
import RemoteFolderKit
import UniformTypeIdentifiers

extension ChatSession {
    // MARK: Sending

    /// Sends the draft and attachments as a prompt: shows it at once, clears the composer and
    /// starts the turn. While a turn runs the prompt is queued behind it instead. Returns false,
    /// changing nothing, when neither `canSend` nor `canQueue` is true.
    ///
    /// Images are read off the main actor, so the prompt goes out a moment after the bubble shows.
    ///
    /// Also false, with `notice` saying why, when an attachment can't reach an agent on another machine.
    /// It may have been added before the agent said what it takes, or have changed since.
    @discardableResult
    public func send() -> Bool {
        // Not while a turn runs: its end decides what happens to the queue, and this prompt has to be in it.
        if canAcceptPrompt { drainEvents() }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        if canSend || canQueue, let problem = undeliverable(among: files) {
            notice = problem.message
            return false
        }
        let isBehindOthers = canSend && !queuedPrompts.isEmpty
        if canQueue || isBehindOthers {
            let prompt = QueuedPrompt(text: text, attachments: files)
            queuedPrompts.append(prompt)
            keep(prompt)
        } else {
            guard canSend, submit(QueuedPrompt(text: text, attachments: files)) else { return false }
        }
        draft = ""
        attachments = []
        if isBehindOthers { sendNextQueuedPrompt() }
        // Without a journal the prompt still counts as unsent.
        if journal != nil { emit(.unsentTextTaken) }
        return true
    }

    /// Takes a queued prompt back out, to drop it or to edit it in the composer.
    @discardableResult
    public func removeQueuedPrompt(_ id: QueuedPrompt.ID) -> QueuedPrompt? {
        guard let index = queuedPrompts.firstIndex(where: { $0.id == id }) else { return nil }
        forget(queuedPrompts[index])
        return queuedPrompts.remove(at: index)
    }

    /// Puts the newest queued prompt back into the empty composer, to change it before it goes out.
    public func editLastQueuedPrompt() {
        guard draft.isEmpty, attachments.isEmpty, let prompt = queuedPrompts.popLast() else { return }
        forget(prompt)
        draft = prompt.text
        attachments = prompt.attachments
    }

    /// Sends the oldest queued prompt, once nothing runs. False when there was none to send.
    @discardableResult
    func sendNextQueuedPrompt() -> Bool {
        if canAcceptPrompt { drainEvents() }
        guard canAcceptPrompt, let prompt = queuedPrompts.first, submit(prompt) else { return false }
        queuedPrompts.removeAll { $0.id == prompt.id }
        return true
    }

    /// Gives what is queued back to the composer, ahead of what is being typed. A turn that was
    /// stopped or failed should not be followed by prompts written while it still looked fine.
    func returnQueueToDraft() {
        guard !queuedPrompts.isEmpty else { return }
        let texts = queuedPrompts.map(\.text) + [draft]
        draft = texts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
        // Not through `addAttachments`, which reads files to check them. These were checked when they
        // were added, and `send()` checks again.
        let files = queuedPrompts.flatMap(\.attachments) + attachments
        attachments = []
        for file in files where !attachments.contains(file) { attachments.append(file) }
        queuedPrompts.forEach(forget)
        queuedPrompts = []
    }

    /// Empties the composer of a chat that is about to be shut down, for the chat that takes its
    /// place. Nil when there was nothing in it.
    ///
    /// What is queued or never reached the agent comes along, in the order it would have gone out.
    /// `keepingQueue` leaves that to an agent that goes on without this chat.
    func takeUnsentPrompt(keepingQueue: Bool = false) -> UnsentPrompt? {
        if !keepingQueue {
            if isTurnRunning { takeBackUndeliveredPrompt(transcript: &transcript) }
            if case let .prompt(_, source?) = pendingRetry {
                // Refused until the user signs in, and nobody will send it again.
                pendingRetry = nil
                queuedPrompts.insert(source, at: 0)
            }
            returnQueueToDraft()
        }
        let prompt = UnsentPrompt(text: draft, attachments: attachments)
        draft = ""
        attachments = []
        return prompt.isEmpty ? nil : prompt
    }

    /// What the next run of the app should put into the composer, should it end now. In the order of
    /// `takeUnsentPrompt`, but changes nothing, since a quit can still be cancelled.
    ///
    /// Includes a prompt whose files are still being read. What is in a journal is left out: the next run
    /// goes on with that.
    var unsentPrompt: UnsentPrompt? {
        var prompt = UnsentPrompt(text: "")
        if case let .prompt(_, source?) = pendingRetry, refusalJournal?.isInPlace != true {
            prompt.append(UnsentPrompt(text: source.text, attachments: source.attachments))
        }
        if journal?.isInPlace != true {
            if let source = promptInPreparation { prompt.append(UnsentPrompt(text: source.text, attachments: source.attachments)) }
            for queued in queuedPrompts { prompt.append(UnsentPrompt(text: queued.text, attachments: queued.attachments)) }
        }
        prompt.append(UnsentPrompt(text: draft, attachments: attachments))
        return prompt.isEmpty ? nil : prompt
    }

    /// The running turn's prompt while its files are being read. The agent doesn't have it yet, so quitting
    /// must not lose it. Prompts from the app itself are left out, they don't belong in the composer.
    var promptInPreparation: QueuedPrompt? {
        guard isTurnRunning, let runningPrompt, runningPrompt.blocks == nil, let source = runningPrompt.source, source.displayedAs == nil else { return nil }
        return source
    }

    /// The files attached to unsent prompts and the running one. Nil while an earlier run's queue is still
    /// being read.
    public var filesOfUnsentPrompts: Set<URL>? {
        guard past == nil, !(phase.isStarting && configuration?.continuation != nil) else { return nil }
        var files = Set(queuedPrompts.flatMap(\.attachments) + attachments)
        if case let .prompt(_, source?) = pendingRetry { files.formUnion(source.attachments) }
        files.formUnion(runningPrompt?.source?.attachments ?? [])
        return files
    }

    /// A prompt as the transcript shows it. It names the files; it never needs their data.
    func bubble(for prompt: QueuedPrompt) -> [ContentBlock] {
        let folder = configuration?.folder ?? ChatFolder("/")
        return (prompt.text.isEmpty ? [] : [.text(prompt.displayedAs ?? prompt.text)])
            + prompt.attachments.map { Self.linkBlock(for: $0, in: folder) }
    }

    private func submit(_ prompt: QueuedPrompt) -> Bool {
        let (text, files) = (prompt.text, prompt.attachments)
        let folder = configuration?.folder ?? ChatFolder("/")
        let acceptsImages = promptCapabilities.image
        let embedsText = promptCapabilities.embeddedContext
        return submit(showing: bubble(for: prompt), source: prompt, isKept: true) {
            await Task.detached(priority: .userInitiated) {
                Self.promptBlocks(text: text, attachments: files, acceptsImages: acceptsImages, embedsText: embedsText, in: folder)
            }.value
        }
    }

    /// The prompt `continueTurn()` sends. Agents take it as it is meant without being told more.
    static let continuePrompt = "Continue"

    /// Asks the agent to go on after a turn that stopped at its output or step limit. The prompt
    /// shows as the user's own, since that is what it is. Returns false when the last turn did
    /// not stop at a limit or the chat cannot take a prompt now.
    @discardableResult
    public func continueTurn() -> Bool {
        guard canAcceptPrompt, transcript.lastStopReason == .maxTokens || transcript.lastStopReason == .maxTurnRequests else { return false }
        return submit(QueuedPrompt(text: Self.continuePrompt))
    }

    /// Sends `text` as a prompt on the app's behalf, such as review comments or a reply from a
    /// notification, leaving the draft alone. Returns false when the chat cannot take a prompt now.
    @discardableResult
    public func send(text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAcceptPrompt, !text.isEmpty else { return false }
        return submit(QueuedPrompt(text: text))
    }

    /// Puts text into the composer that could not be sent, below what is typed there.
    public func addToDraft(_ text: String) {
        draft = draft.isEmpty ? text : draft + "\n\n" + text
    }

    /// Sends `text` while the transcript shows `line` in its place. An orchestrator's prompt to a
    /// worker runs to pages of instructions; what the reader wants to see is which task it was.
    @discardableResult
    public func send(text: String, displayedAs line: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAcceptPrompt, !text.isEmpty else { return false }
        var prompt = QueuedPrompt(text: text)
        prompt.displayedAs = line
        return submit(prompt)
    }

    /// Sends a prompt that was refused for want of a sign-in once more. `isShown` is whether the
    /// transcript still has it. `isKept` is for a prompt whose refusal is not in this agent's journal. If the
    /// agent has just ended, the prompt goes back to the composer.
    @discardableResult
    func resubmit(_ blocks: [ContentBlock], from source: QueuedPrompt?, isShown: Bool = true, isKept: Bool = false) -> Bool {
        let bubble = isShown ? nil : source.map(bubble(for:)) ?? Self.bubble(for: blocks)
        if submit(showing: bubble, source: source, isKept: isKept, prompt: { blocks }) { return true }
        if let source, source.displayedAs == nil {
            if isShown { transcript.removeLastPrompt() }
            queuedPrompts.insert(source, at: 0)
            returnQueueToDraft()
        }
        return false
    }

    /// Whether a conversation loaded again still has the refused prompt that `former` ended with. Not
    /// every agent keeps one it refused. Counted, since the same words can have been sent before.
    static func hasRefusedPrompt(_ blocks: [ContentBlock], from source: QueuedPrompt?, in loaded: ChatTranscript, formerly former: ChatTranscript) -> Bool {
        let sent = source?.text ?? blocks.compactMap { if case let .text(text) = $0 { text } else { nil } }.joined()
        // A replay has what the agent was sent, and not the line shown in its place.
        let texts = [sent, source?.displayedAs].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        func count(in transcript: ChatTranscript) -> Int {
            transcript.items.count { item in
                guard case let .userMessage(message) = item else { return false }
                return texts.contains { $0.isEmpty ? !message.attachments.isEmpty : message.text.contains($0) }
            }
        }
        return count(in: loaded) >= count(in: former)
    }

    /// Starts a turn at once and sends the prompt `makeBlocks` builds. Until the prompt is out the
    /// turn already counts as running, so no second prompt can overtake it. `isKept` is for a prompt that
    /// nothing else would bring back in the next run.
    private func submit(showing bubble: [ContentBlock]?, source prompt: QueuedPrompt?, isKept: Bool, prompt makeBlocks: @escaping @Sendable () async -> [ContentBlock]) -> Bool {
        // The prompt goes below everything said before it. This can also reveal that the agent has ended.
        drainEvents()
        guard let client, let sessionID = agentSessionID, canAcceptPrompt else { return false }
        // Before anything is awaited: from here on the composer no longer has it.
        if isKept, let prompt { keep(prompt) }
        if let bubble { transcript.appendUserPrompt(bubble) }
        transcript.dropPromptSuggestions()
        turnError = nil
        notice = nil
        endFollowUp()
        hasUnseenEnd = false
        mayFollowUp = !transcript.backgroundWork.isEmpty
        isTurnRunning = true
        isCancelling = false
        runningPrompt = RunningPrompt(source: prompt)
        turnCount += 1
        let turn = turnCount
        // The first update of every turn is reported, however close to the last turn's.
        lastActivityReport = nil
        emit(.agent(.promptSubmitted))
        // A subagent from the turn before can still be waiting for its answer.
        if nextRequestToAnnounce != nil { announceNextRequest() }
        let launchID = generation
        Task {
            let blocks = await makeBlocks()
            // Stopped, taken back or the agent lost, while the prompt was being put together.
            guard isCurrent(launchID), self.client === client, isTurnRunning, turnCount == turn, runningPrompt != nil else { return }
            if isCancelling {
                // The stop is done with, and nothing about it has to reach the agent.
                journal?.setNote(nil, for: Self.stopKey)
                if isAttaching { return endWithdrawnTurn() }
                prompt.map(forget)
                transcript.endTurn(.cancelled)
                endTurnState()
                reportInterruption()
                return
            }
            // The client gets it now, so it must not come back as unsent.
            runningPrompt?.blocks = blocks
            emit(.unsentTextTaken)
            do {
                try await client.prompt(sessionId: sessionID, blocks: blocks, note: journal == nil ? nil : Self.note(showing: bubble, of: prompt))
            } catch {
                // Only a closed connection gets here, and `.closed` ends the turn with its reason.
                // A client replaced meanwhile is not this turn's business either.
                guard isCurrent(launchID), self.client === client, isTurnRunning, closeReason == nil else { return }
                prompt.map(forget)
                transcript.endTurn(nil)
                endTurnState()
                turnError = Self.readableTurnError((error as? ACPError) ?? .encodingFailed(error.localizedDescription))
                emit(.agent(.turnFailed(message: turnError)))
                return
            }
            guard isCurrent(launchID), self.client === client, isTurnRunning, turnCount == turn else { return }
            runningPrompt?.isSent = true
            if isCancelling { await stopTurn(turn, of: client, in: sessionID) }
        }
        return true
    }

    /// Images over this size go as links, so a stray screenshot cannot blow up one message.
    nonisolated static let maximumInlineImageBytes = 10 << 20

    /// The image formats that go out inline. Adapters pass the media type on as is and the model
    /// refuses a prompt with any other, so an SVG or HEIC goes as a link instead.
    private nonisolated static let inlineImageTypes: Set<UTType> = [.png, .jpeg, .gif, .webP]

    /// A text file over this size goes as a link even to an agent that takes file contents: the
    /// agent can read a large file itself, and in part, where inline it all goes to the model.
    nonisolated static let maximumEmbeddedFileBytes = 128 << 10

    /// All the text one prompt carries inline, so a dozen mid-sized files cannot add up to a
    /// prompt that crowds out the conversation. Files past it go as links.
    nonisolated static let maximumEmbeddedPromptBytes = 512 << 10

    /// Reads image and text files, so call it off the main actor. A file that cannot be read goes
    /// as a link. `embedsText` is whether the agent takes file contents in a prompt.
    ///
    /// An agent on another machine gets its own files as links under their names there. Of a file on
    /// this Mac it only ever gets the contents and the name: the path would mean another file there.
    nonisolated static func promptBlocks(
        text: String, attachments: [URL], acceptsImages: Bool, embedsText: Bool = false, in folder: ChatFolder = ChatFolder("/")
    ) -> [ContentBlock] {
        var blocks: [ContentBlock] = []
        if !text.isEmpty { blocks.append(.text(text)) }
        var embeddedBytes = 0
        for url in attachments {
            blocks.append(block(for: url, acceptsImages: acceptsImages, embedsText: embedsText, in: folder, embeddedBytes: &embeddedBytes))
        }
        return blocks
    }

    private nonisolated static func block(for url: URL, acceptsImages: Bool, embedsText: Bool, in folder: ChatFolder, embeddedBytes: inout Int) -> ContentBlock {
        guard url.isFileURL, !url.isRemote else { return linkBlock(for: url, in: folder) }
        let uri = attachmentURI(of: url, in: folder)
        let type = UTType(filenameExtension: url.pathExtension)
        if acceptsImages, let type, inlineImageTypes.contains(type), let mimeType = type.preferredMIMEType,
           let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maximumInlineImageBytes,
           let data = try? Data(contentsOf: url)
        {
            return .image(data: data.base64EncodedString(), mimeType: mimeType, uri: uri)
        }
        if embedsText, let text = embeddableText(of: url, type: type, limit: min(maximumEmbeddedFileBytes, maximumEmbeddedPromptBytes - embeddedBytes)) {
            embeddedBytes += text.utf8.count
            return .resource(EmbeddedResource(uri: uri, mimeType: type?.preferredMIMEType, contents: .text(text)))
        }
        // It could be sent a moment ago. The agent should not go looking for it.
        if folder.isRemote { return .text(String(localized: "(The attached file \(url.lastPathComponent) couldn't be read.)")) }
        return linkBlock(for: url, in: folder)
    }

    /// The file's text, when it is text and at most `limit` bytes. A type the system does not know
    /// counts as text when the bytes are UTF-8: plenty of plain text files have no extension, or
    /// one only their project knows.
    private nonisolated static func embeddableText(of url: URL, type: UTType?, limit: Int) -> String? {
        guard limit > 0, type.map({ $0.isDynamic || $0.conforms(to: .text) }) ?? true,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= limit,
              // The file can have grown since its size was read.
              let data = try? Data(contentsOf: url), data.count <= limit
        else { return nil }
        return String(bytes: data, encoding: .utf8)
    }

    /// What the agent is told a file is called: its own address, or only the name for a file it has
    /// no way to.
    private nonisolated static func attachmentURI(of url: URL, in folder: ChatFolder) -> String {
        if let uri = folder.agentURI(of: url) { return uri }
        return "attachment:///" + (url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(["-", ".", "_"])) ?? "file")
    }

    nonisolated static func linkBlock(for url: URL, in folder: ChatFolder = ChatFolder("/")) -> ContentBlock {
        .resourceLink(ResourceLink(uri: attachmentURI(of: url, in: folder), name: url.lastPathComponent, mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType))
    }

    /// All images of one prompt to another machine. As base64 they grow by a third, and the connection
    /// takes no message over 32 MB.
    private static let maximumRemoteImageBytes = 20 << 20

    /// Adds files to the next prompt, skipping ones already there. Leaves out those that can't reach
    /// an agent on another machine, and says so in `notice`.
    public func addAttachments(_ urls: [URL]) {
        var refused: Undeliverable?
        for url in urls where !attachments.contains(url) {
            if let problem = undeliverable(among: attachments + [url]) {
                refused = refused ?? problem
            } else {
                attachments.append(url)
            }
        }
        if let refused { notice = refused.message }
    }

    /// Why a file can't go to an agent on another machine. There a link to a file of this Mac leads
    /// nowhere, or to another file, so only what fits into the prompt itself can go along.
    enum Undeliverable: Equatable {
        case kind(file: String, agentName: String)
        case tooLarge(file: String, megabytes: Int)
        case tooMuch
        case elsewhere(file: String, agentName: String)

        var message: String {
            switch self {
            case let .kind(file, agentName):
                String(localized: "\(file) is on this Mac, where \(agentName) can't open it. Copy it to the machine to use it there. Images and text files can be attached.")
            case let .tooLarge(file, 0):
                String(localized: "\(file) is too large to send to the other machine. Text files can have up to 128 KB. Copy it to the machine to use it there.")
            case let .tooLarge(file, megabytes):
                String(localized: "\(file) is too large to send to the other machine. Images can have up to \(megabytes) MB.")
            case .tooMuch:
                String(localized: "The attached files are too large together to send to the other machine. Copy some of them there to use them.")
            case let .elsewhere(file, agentName):
                String(localized: "\(file) is on another machine than \(agentName).")
            }
        }
    }

    /// The first of `files` that can't be delivered as they are now. Before the agent has said what it
    /// takes only the files themselves are judged.
    private func undeliverable(among files: [URL]) -> Undeliverable? {
        guard let folder = configuration?.folder else { return nil }
        guard folder.isRemote else {
            return files.first(where: \.isRemote).map { .elsewhere(file: $0.lastPathComponent, agentName: agentName) }
        }
        let accepts = connectedCapabilities?.promptCapabilities
        var budget = Self.maximumEmbeddedPromptBytes
        var imageBudget = Self.maximumRemoteImageBytes
        for url in files {
            let name = url.lastPathComponent
            if url.isRemote || !url.isFileURL {
                if folder.agentURI(of: url) == nil { return .elsewhere(file: name, agentName: agentName) }
                continue
            }
            let type = UTType(filenameExtension: url.pathExtension)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if let type, Self.inlineImageTypes.contains(type) {
                if accepts?.image == false { return .kind(file: name, agentName: agentName) }
                if size > Self.maximumInlineImageBytes { return .tooLarge(file: name, megabytes: Self.maximumInlineImageBytes >> 20) }
                imageBudget -= size
                if imageBudget < 0 { return .tooMuch }
                continue
            }
            if accepts?.embeddedContext == false { return .kind(file: name, agentName: agentName) }
            guard let text = Self.embeddableText(of: url, type: type, limit: Self.maximumEmbeddedFileBytes) else {
                let isText = type.map { $0.conforms(to: .text) } ?? false
                return isText && size > Self.maximumEmbeddedFileBytes ? .tooLarge(file: name, megabytes: 0) : .kind(file: name, agentName: agentName)
            }
            budget -= text.utf8.count
            if budget < 0 { return .tooMuch }
        }
        return nil
    }

    /// Attachments are files, so the image is saved to one first.
    func attachPastedImage(_ png: Data) {
        guard let images = configuration?.pastedImages else { return }
        guard let url = images.add(png) else {
            notice = String(localized: "The pasted image couldn't be saved, so it wasn't attached.")
            return
        }
        addAttachments([url])
        if !attachments.contains(url) { images.remove(url) }
    }

    /// Puts back files that were attached in an earlier chat. Whether they still exist is checked later, off
    /// the main thread, since that can hang for minutes on a disconnected network volume. `notice` then
    /// names the missing ones.
    func restoreAttachments(_ urls: [URL]) {
        for url in urls where !attachments.contains(url) { attachments.append(url) }
        let files = urls.filter { $0.isFileURL && !$0.isRemote }
        guard !files.isEmpty else { return }
        Task { [weak self] in
            let lost = await Self.lostFiles(among: files)
            guard !lost.isEmpty, let self else { return }
            // Starting and retrying both clear the notice, so wait until the chat is ready. If it ends first,
            // the chat that replaces it checks again.
            phases: for await phase in Observations({ self.phase }) {
                switch phase {
                case .ready, .ended: break phases
                case .starting, .failed: continue
                }
            }
            let gone = attachments.filter(lost.contains)
            guard !gone.isEmpty, phase.isReady else { return }
            attachments.removeAll(where: gone.contains)
            let names = gone.map(\.lastPathComponent)
            notice = names.count == 1
                ? String(localized: "\(names[0]) can't be found any more, so it was removed from your message.")
                : String(localized: "\(names.formatted()) can't be found any more, so they were removed from your message.")
        }
    }

    /// Not on the Swift concurrency pool, where a few hung checks would hold up everything else.
    private nonisolated static let fileCheckQueue = DispatchQueue(label: "archipel.attachment-check", qos: .userInitiated, attributes: .concurrent)

    private nonisolated static func lostFiles(among files: [URL]) async -> Set<URL> {
        await withCheckedContinuation { continuation in
            fileCheckQueue.async { continuation.resume(returning: Set(files.filter { isLost($0) })) }
        }
    }

    /// Whether the file was deleted or moved. False when it can't be checked or its volume
    /// isn't mounted, since it may come back.
    nonisolated static func isLost(_ file: URL, volumes: URL = URL(filePath: "/Volumes", directoryHint: .isDirectory)) -> Bool {
        var info = stat()
        guard lstat(file.path(percentEncoded: false), &info) != 0, [ENOENT, ENOTDIR].contains(errno) else { return false }
        let (path, root) = (file.standardizedFileURL.pathComponents, volumes.standardizedFileURL.pathComponents)
        guard path.count > root.count, path.starts(with: root) else { return true }
        return lstat(volumes.appending(path: path[root.count]).path(percentEncoded: false), &info) == 0
    }

    public func removeAttachment(_ url: URL) {
        attachments.removeAll { $0 == url }
    }

    // MARK: Stopping a turn

    /// Asks the agent to stop the running turn, or the reply it is giving on its own. Open permission
    /// requests and the session's questions are answered as cancelled. A turn goes on showing updates
    /// until the agent confirms it ended, a reply without a prompt until the agent goes quiet.
    ///
    /// A subagent's requests stay: the protocol leaves them to the user until that subagent
    /// reports it was cancelled too, and one that keeps running keeps them.
    ///
    /// An agent that is still at it `Timing.cancelGrace` later sets `isCancelIgnored`, and calling
    /// this again then stops the agent and ends the chat: it can no longer be trusted to be in
    /// any particular state, and a turn that goes on in the background would be worse.
    public func cancel() async {
        drainHeldText()
        guard isAgentReplying, let client, let agentSessionID, let configuration else { return }
        if isCancelling {
            if isCancelIgnored { stopUnresponsiveAgent() }
            return
        }
        isCancelling = true
        let open = pendingRequestCount
        permissionRequests.removeAll { $0.subagentID == nil }
        // `client.cancel` answers them; only the ones tied to the chat's own requests stay.
        dropElicitations(where: { $0.sessionId != nil && $0.subagentID == nil }, transcript: &transcript)
        if pendingRequestCount != open { announceNextRequest() }
        startCancelGrace(configuration.timing.cancelGrace)
        guard isTurnRunning else {
            // The agent never confirms the end of a reply nobody asked for.
            scheduleFollowUpEnd()
            return await client.cancel(sessionId: agentSessionID)
        }
        // Quitting before it is on its way must not lose it.
        journal?.setNote(Data(), for: Self.stopKey)
        // Too early for a prompt that is still being put together: that is stopped where it is sent.
        if runningPrompt?.isSent == true { await stopTurn(turnCount, of: client, in: agentSessionID) }
    }

    private func stopTurn(_ turn: Int, of client: ACPClient, in sessionID: String) async {
        // The agent isn't there yet, and doesn't have to hear of a prompt that was stopped before it was.
        if isAttaching, await client.withdrawPrompt(sessionId: sessionID) {
            guard self.client === client, isTurnRunning, turnCount == turn else { return }
            return endWithdrawnTurn()
        }
        await client.cancel(sessionId: sessionID, note: journal == nil ? nil : ACPNote(clears: Self.stopKey))
    }

    /// Ends a turn whose prompt never left, which goes back to the composer.
    private func endWithdrawnTurn() {
        journal?.setNote(nil, for: Self.stopKey)
        takeBackUndeliveredPrompt(transcript: &transcript)
        transcript.endTurn(.cancelled)
        endTurnState()
        reportInterruption()
    }

    func reportInterruption() {
        var effects: [Event] = [.agent(.turnInterrupted)]
        effects += BackgroundWork(transcript).subagentsStillRunning
        announceArrival(effects: &effects)
        emit(effects)
    }

    func startCancelGrace(_ grace: Duration) {
        let turn = turnCount
        cancelGraceTask = Task { [weak self] in
            while true {
                let outages = self?.outages
                do {
                    try await Task.sleep(for: grace)
                } catch {
                    return
                }
                guard let self, self.isAgentReplying, self.isCancelling, self.turnCount == turn else { return }
                // An agent that couldn't hear the cancel hasn't ignored it.
                guard self.hadOutage(since: outages), !self.isAgentSilent else {
                    self.isCancelIgnored = true
                    return
                }
                self.heldDeadlines += 1
                await self.waitUntilReachable()
            }
        }
    }

    private func stopUnresponsiveAgent() {
        let client = self.client
        let connection = self.connection
        agentProcesses.markEnding(connection)
        if isAttaching {
            // It may still answer, and must not come back then.
            generation += 1
            startTask?.cancel()
            startTask = nil
            catchUp = nil
            notice = nil
        }
        endContinuation()
        endPast()
        endFollowUp()
        // Nothing more from this agent is wanted, not even its exit.
        inbox = nil
        self.client = nil
        self.connection = nil
        transcript.endTurn(.cancelled)
        transcript.endBackgroundWork()
        endTurnState()
        dropAllRequests(transcript: &transcript)
        phase = .ended(ChatEnding(exitCode: nil, isClean: true, message: String(localized: "\(agentName) was stopped.")))
        emit(.agent(.processExited(code: Self.exitCode(reportedFor: .closedByClient))))
        connection?.terminateNow()
        if let client {
            Task { await client.shutdown() }
        }
    }

    // MARK: Permissions

    /// Answers a permission request with one of its options. When more are queued, the owner
    /// hears about the next one as it heard about the first, since the chat still waits.
    public func respond(to request: ChatPermissionRequest, optionId: String) async {
        guard let index = permissionRequests.firstIndex(where: { $0.id == request.id }) else { return }
        permissionRequests.remove(at: index)
        markIfRefused(request, optionId: optionId, transcript: &transcript)
        announceNextRequest()
        await client?.respond(toPermission: request.id, with: .selected(optionId: optionId))
    }

    func markIfRefused(_ request: ChatPermissionRequest, optionId: String, transcript: inout ChatTranscript) {
        switch request.options.first(where: { $0.optionId == optionId })?.kind {
        case .rejectOnce, .rejectAlways:
            // Agents need not report a refused call (Codex never does), and the status line
            // would name it as running for the rest of the turn. One that does report it wins.
            transcript.markToolCallCancelled(id: request.toolCall.toolCallId, in: request.subagentID)
        default:
            break
        }
    }

    // MARK: Settings

    /// The model the agent is on. Nil until it lists models, and while it only says "Default".
    public var modelName: String? {
        // Not `controls`: this is read from a status bar on every render and that sorts them all.
        guard let option = transcript.configOptions.first(where: { $0.category == .model }) else { return nil }
        return Self.control(for: option).resolvedModelName
    }

    /// The agent's settings for the composer, mode first, then model, then what tunes the model
    /// (its settings, speed and thinking), then the rest, each in the agent's order. Built from config options; an agent that sends none but has legacy modes
    /// gets one "Mode" control with `ChatControl.modeFallbackID`.
    public var controls: [ChatControl] {
        let options = transcript.configOptions
        if options.isEmpty {
            guard !transcript.availableModes.isEmpty else { return [] }
            let choices = transcript.availableModes.map { ConfigOptionValue(value: $0.id, name: $0.name, description: $0.description) }
            return [ChatControl(
                id: ChatControl.modeFallbackID, name: String(localized: "Mode"), category: .mode,
                value: .select(current: transcript.currentModeId, groups: [ChatControl.ChoiceGroup(name: nil, choices: choices)])
            )]
        }
        func rank(_ category: ConfigOptionCategory?) -> Int {
            switch category {
            case .mode: 0
            case .model: 1
            case .modelConfig, .speed, .thoughtLevel: 2
            default: 3
            }
        }
        let ordered = options.enumerated().sorted { a, b in
            let (left, right) = (rank(a.element.category), rank(b.element.category))
            return left != right ? left < right : a.offset < b.offset
        }
        return ordered.map { Self.control(for: $0.element) }
    }

    static func control(for option: SessionConfigOption) -> ChatControl {
        let value: ChatControl.Value
        switch option.type {
        case .boolean:
            value = .toggle(option.currentValue.boolValue ?? false)
        case .select:
            let groups: [ChatControl.ChoiceGroup] = switch option.options {
            case let .flat(values): [ChatControl.ChoiceGroup(name: nil, choices: values)]
            case let .grouped(groups): groups.map { ChatControl.ChoiceGroup(name: $0.name, choices: $0.options) }
            }
            let current = option.currentValue.stringValue
            let isChoice = groups.contains { $0.choices.contains { $0.value == current } }
            value = .select(current: isChoice ? current : nil, groups: groups)
        }
        return ChatControl(id: option.id, name: option.name, description: option.description, category: option.category, value: value)
    }

    /// Picks a choice of a select control. The agent's answer, not a guess, updates the state.
    /// Returns whether the agent made the change; a refusal also sets `notice`.
    @discardableResult
    public func setControl(_ controlID: String, to value: String) async -> Bool {
        await changeSetting(controlID, value: .string(value))
    }

    /// Turns a toggle control on or off.
    @discardableResult
    public func setControl(_ controlID: String, isOn: Bool) async -> Bool {
        await changeSetting(controlID, value: .bool(isOn))
    }

    private func changeSetting(_ controlID: String, value: JSONValue) async -> Bool {
        guard let client, let agentSessionID else { return false }
        notice = nil
        let name = controls.first { $0.id == controlID }?.name ?? String(localized: "this setting")
        let launchID = generation
        // An answer from an agent replaced meanwhile, by a retry or a restart, is about a session
        // that is gone.
        func isStillCurrent() -> Bool {
            isCurrent(launchID) && self.client === client && self.agentSessionID == agentSessionID
        }
        do {
            if controlID == ChatControl.modeFallbackID {
                guard let modeID = value.stringValue else { return false }
                try await client.setMode(sessionId: agentSessionID, modeId: modeID)
                guard isStillCurrent() else { return false }
                // No `current_mode_update` follows `session/set_mode`.
                transcript.setCurrentMode(modeID)
            } else {
                let options = try await client.setConfigOption(sessionId: agentSessionID, configId: controlID, value: value)
                guard isStillCurrent() else { return false }
                transcript.setConfigOption(controlID, to: value, answer: options)
            }
            return true
        } catch {
            guard isStillCurrent() else { return false }
            if (error as? ACPError)?.code == JSONRPCError.methodNotFound {
                notice = String(localized: "\(agentName) can't change \(name.lowercased()) from here.")
            } else {
                notice = String(localized: "Couldn't change \(name.lowercased()). \(Self.readableMessage(error))")
            }
            return false
        }
    }

    public func dismissNotice() {
        notice = nil
    }

    public func dismissAgentNotice(_ id: ChatAgentNotice.ID) {
        agentNotices.removeAll { $0.id == id }
    }

    /// Asks the chat view to put the cursor in the composer.
    public func requestComposerFocus() {
        composerFocusRequests += 1
    }
}

extension ChatTranscript {
    /// Takes over a changed setting, with the agent's `answer`: all its options as they are now.
    mutating func setConfigOption(_ id: String, to value: JSONValue, answer: [SessionConfigOption]) {
        var updated = answer
        if answer.isEmpty {
            // An agent that answers `{}` still made the change.
            updated = configOptions
            if let index = updated.firstIndex(where: { $0.id == id }) { updated[index].currentValue = value }
        }
        setConfigOptions(updated)
    }
}
