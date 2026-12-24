import ArchipelCore
import Foundation

extension HookMessage {
    /// What `archipel-hook` reported in the session `sessionID` on another machine. `source` and
    /// `payload` are the machine's word and nothing else about the message is: which session it is
    /// about comes from the connection, and it never counts as one from the user's settings, whose
    /// process ids would be looked up on this Mac.
    ///
    /// Nil for what no adapter understands.
    public init?(fromMachine sessionID: UUID, source: String, payload: Data, receivedAt date: Date = .now, registry: AgentRegistry = .builtIn) {
        guard payload.count <= Self.machinePayloadLimit,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              object.count <= Self.entryLimit,
              var decoded = HookDecoder.decode(source: source, payload: Self.bounded(object), receivedAt: date, registry: registry)
        else { return nil }
        // The app reads transcripts from disk. This one is on the machine, and its path could name
        // any file of this Mac.
        decoded.transcriptPath = nil
        // Only makes the app look at the transcript again.
        decoded.conversationMayHaveChanged = false
        // The limits of an account, which may not be the one this Mac shows.
        decoded.usage = nil
        decoded.model = decoded.model.map(Self.modelName)
        if var context = decoded.context {
            context.transcriptPath = nil
            context.model = context.model.map(Self.modelName)
            decoded.context = context
        }
        self.init(sessionID: sessionID, decoded: decoded, source: source)
        isFromMachine = true
    }

    /// The same away from the caller's actor. A report that is as large as allowed takes a while to
    /// read, and a machine can send one after the other.
    @concurrent
    public static func read(fromMachine sessionID: UUID, source: String, payload: Data) async -> HookMessage? {
        HookMessage(fromMachine: sessionID, source: source, payload: payload)
    }

    /// As much as the app's own socket takes.
    static let machinePayloadLimit = 4 << 20
    /// Of a list or an object. No agent's report has nearly as many fields.
    static let entryLimit = 200

    private static func modelName(_ name: String) -> String {
        DisplayLine(name, limit: 100, blanks: .dropped).text
    }

    /// The text ends up in notifications and rows, which show a fraction of this, and every id in a
    /// list is kept for a while.
    static func bounded(_ object: [String: Any]) -> [String: Any] {
        func bounded(_ value: Any) -> Any {
            switch value {
            case let text as String: text.utf8.count <= 16 << 10 ? text : String(String.UnicodeScalarView(text.unicodeScalars.prefix(4 << 10)))
            case let list as [Any]: list.prefix(entryLimit).map(bounded)
            case let object as [String: Any]:
                // Which ones are left is random, but what the adapters read is never that large.
                object.count <= entryLimit ? object.mapValues(bounded) : Dictionary(uniqueKeysWithValues: object.prefix(entryLimit).map { ($0, bounded($1)) })
            default: value
            }
        }
        return object.mapValues(bounded)
    }
}
