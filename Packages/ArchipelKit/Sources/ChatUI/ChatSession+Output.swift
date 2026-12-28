import ACPKit

extension ChatSession {
    /// The chat works in a folder on another machine.
    public var isRemote: Bool { configuration?.folder.isRemote == true }

    /// The last of what the agent's commands printed and what it said, for finding the dev servers it
    /// started. Files the agent read or wrote are left out: those mention plenty of servers nobody
    /// started.
    ///
    /// Every chat is asked for this every two seconds, on the main thread, so there is a limit to it.
    public var recentOutput: String {
        var output: [String] = []
        var room = 32_000
        for item in transcript.items.suffix(30).reversed() where room > 0 {
            let texts: [String] = switch item {
            case let .agentMessage(message): [message.text]
            case let .toolCall(call) where call.kind == .execute: call.textContent + [call.terminalOutput].compactMap(\.self)
            default: []
            }
            for text in texts.reversed() where room > 0 {
                // A server gives its address as it starts, so the beginning of a long log counts too.
                let part = text.withoutMiddle(over: min(room, 8_000))
                output.append(part)
                room -= part.utf8.count
            }
        }
        return output.reversed().joined(separator: "\n")
    }
}
