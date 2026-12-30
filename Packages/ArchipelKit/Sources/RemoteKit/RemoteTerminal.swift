import Foundation

/// A terminal on another machine that a window is attached to. Stays the same object across
/// reconnects: after one, output goes on where it broke off. When too much was missed for that, or
/// the size changed, the session draws its whole screen again first.
/// Keys typed in the meantime arrive once and in order.
///
/// Attached until `detach()`, the end of the session, or another window attaching to it.
public final class RemoteTerminal: Sendable, Identifiable {
    public struct Output: Sendable {
        public let bytes: Data
        /// When set, the program asked the terminal something in these bytes. Once the terminal has
        /// processed them, hand what it replied to `answer(_:with:)`, even if that is nothing.
        public let question: TerminalQuestion?
    }

    static let defaultWindow = 128 * 1024
    /// Room for a large paste into a program that is slow to read it, or while offline.
    static let inputLimit = 8 << 20

    public var id: String { channel.id }
    let channel: SessionChannel

    init(id: String, size: TerminalSize, theme: TerminalTheme?, window: Int, inputLimit: Int = RemoteTerminal.inputLimit) {
        channel = SessionChannel(id: id, kind: .terminal, window: window, inputLimit: inputLimit, size: size, theme: theme)
    }

    /// The next output, or nil when nothing more will come (see `end`) or the task is cancelled.
    /// Asking for it says that the previous one is processed, which is what lets the program send
    /// more. For one reader at a time.
    public func next() async -> Output? {
        await channel.next().map { Output(bytes: $0.bytes, question: $0.question) }
    }

    /// The next thing an agent's hook reported, or nil when nothing more will come or the task is
    /// cancelled. Reports from while there was no connection come after it is back, each once and in
    /// order, and the ones from before the end are still handed out after it. Only the newest 1000
    /// or 4 MB are kept. For one reader at a time, independent of `next()`.
    public func nextReport() async -> RemoteReport? { await channel.nextReport() }

    /// Set once nothing more will come.
    public var end: RemoteSessionEnd? { channel.end }

    /// What the user types. Throws `inputFull` when the session takes none for too long.
    public func send(_ bytes: Data) throws(RemoteError) { try channel.send(bytes) }

    /// Any time later is fine, but in the order the questions came: an answer also tells the session
    /// that all earlier questions are settled. Ignored for a question from before a reconnect,
    /// which the session has answered itself.
    public func answer(_ question: TerminalQuestion, with reply: Data) throws(RemoteError) {
        try channel.answer(question, with: reply)
    }

    public func resize(to size: TerminalSize) { channel.resize(to: size) }

    /// Used from the next reconnect on.
    public func setTheme(_ theme: TerminalTheme?) { channel.setTheme(theme) }

    /// Lets go of the session, which keeps running.
    public func detach() { channel.detach() }
}
