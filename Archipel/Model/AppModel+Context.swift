import AgentKit
import ArchipelCore
import Foundation

extension AppModel {
    /// A status line can send the context window on every redraw. Only a request going out or
    /// coming back changes it, so the rest are dropped before they re-render the status bar.
    func recordContext(_ context: SessionContext, for id: Session.ID) {
        let previous = self.context(of: id)
        guard previous != context else { return }
        // A new transcript is a new conversation, and the old one's cache says nothing about it.
        let isNewTranscript = previous?.transcriptPath != context.transcriptPath
        if isNewTranscript { live(id)?.promptCache = nil }
        ensureLive(id).context = context
        // The cache is hidden while the agent works, and the turn-finished event reads the
        // transcript anyway. No point re-reading up to 1 MB on every request in between.
        if isNewTranscript || !activity(for: id).isBusy { refreshPromptCache(for: id) }
    }

    /// Reads when the session's prompt cache goes cold from the end of its transcript, which can
    /// run to many megabytes, so off the main actor.
    func refreshPromptCache(for id: Session.ID) {
        guard let path = context(of: id)?.transcriptPath, let reader = transcriptReader(for: id) else { return }
        live(id)?.promptCacheRead?.cancel()
        ensureLive(id).promptCacheRead = Task {
            let url = URL(fileURLWithPath: path)
            let state = await Task.detached(priority: .utility) { reader.promptCache(at: url) }.value
            // A newer read was started meanwhile, or the session went away.
            guard !Task.isCancelled, context(of: id)?.transcriptPath == path else { return }
            live(id)?.promptCacheRead = nil
            // A transcript that could not be read says nothing new, so what was known stays.
            if let state, state != promptCache(of: id) { ensureLive(id).promptCache = state }
        }
    }

    /// The reader for the transcript of the agent the session runs, one started by hand included. Only
    /// that agent's hooks are admitted, and they are what name the transcript.
    func transcriptReader(for id: Session.ID) -> (any TranscriptReader)? {
        effectiveAgent(for: id)?.adapter.transcriptReader
    }

    /// The model the session runs on. A chat knows it from its agent. A terminal has what Claude's
    /// status line last reported, or else what the launch arguments asked for.
    func modelName(for id: Session.ID) -> String? {
        if workspace.session(id: id)?.effectiveInterface == .acp { return chat(of: id)?.modelName }
        return live(id)?.process.reportedModel ?? live(id)?.process.launchedModel
    }

    func forgetContext(of id: Session.ID) {
        live(id)?.promptCacheRead?.cancel()
        live(id)?.promptCacheRead = nil
        if context(of: id) != nil { live(id)?.context = nil }
        if promptCache(of: id) != nil { live(id)?.promptCache = nil }
    }
}
