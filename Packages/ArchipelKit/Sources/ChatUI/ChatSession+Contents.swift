import ACPKit

extension ChatSession {
    /// Moves the images and long texts of older tool calls to disk once there is a lot of them. They are
    /// read back when a row shows them, so nothing looks different.
    ///
    /// Not for an agent on another machine: its limits already drop what is too much, and it must not
    /// fill this Mac's disk instead.
    func storeOldContents() {
        guard toolCallWeight > nextStoringWeight, !isStoringContents, configuration?.folder.isRemote != true else { return }
        let (contents, kept) = transcript.takeOldContents(beyond: Self.toolCallBudget)
        // Going through everything takes a moment, so not again before a good deal was added.
        toolCallWeight = kept
        nextStoringWeight = max(kept, Self.toolCallBudget) + Self.toolCallBudget / 2
        guard !contents.isEmpty, let store = contentStore ?? ContentStore() else { return }
        contentStore = store
        isStoringContents = true
        Task {
            let stored = await Task.detached(priority: .utility) {
                contents.compactMap { old in old.stored(in: store).map { (old: old, new: $0) } }
            }.value
            isStoringContents = false
            for (old, new) in stored {
                // Before the views ask for it by its new name.
                let (before, after) = (ToolCall(content: old.content), ToolCall(content: new))
                for (old, new) in zip(before.images, after.images) { imageCache.rename(old, to: new) }
                for (old, new) in zip(before.diffs, after.diffs) { diffCache.rename(old.texts, to: new.texts) }
            }
            transcript.replace(stored)
        }
    }
}

private extension ToolCall {
    init(content: ToolCallContent) { self.init(toolCallId: "", title: "", content: [content]) }
}
