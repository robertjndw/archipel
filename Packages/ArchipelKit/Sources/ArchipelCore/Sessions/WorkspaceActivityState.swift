import Foundation

/// What the system Live Activity shows: one summary of the whole workspace. Kept free of
/// ActivityKit so it builds and tests anywhere; `WorkspaceActivityAttributes` adopts it as the
/// activity's content state.
public struct WorkspaceActivityState: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Sendable { case needsYou, failed, working, unread }

    public struct Entry: Codable, Hashable, Sendable, Identifiable {
        /// The session or run.
        public var id: UUID
        public var phase: Phase
        /// What the sidebar calls it.
        public var title: String
        /// "Agent · project / branch".
        public var subtitle: String
        /// "Needs your approval", "Working", ...
        public var detail: String

        public init(id: UUID, phase: Phase, title: String, subtitle: String, detail: String) {
            self.id = id
            self.phase = phase
            self.title = title
            self.subtitle = subtitle
            self.detail = detail
        }
    }

    /// The one permission request the activity's Allow and Deny buttons answer.
    public struct Answerable: Codable, Hashable, Sendable {
        public var sessionID: UUID
        public var token: String

        public init(sessionID: UUID, token: String) {
            self.sessionID = sessionID
            self.token = token
        }
    }

    public var phase: Phase
    public var needsYou: Int
    public var working: Int
    public var failed: Int
    public var unread: Int
    public var entries: [Entry]
    /// What the first entry asks for or last said, as its notification would put it.
    public var message: String?
    public var answerable: Answerable?

    public init(
        phase: Phase,
        needsYou: Int,
        working: Int,
        failed: Int = 0,
        unread: Int,
        entries: [Entry],
        message: String? = nil,
        answerable: Answerable?
    ) {
        self.phase = phase
        self.needsYou = needsYou
        self.working = working
        self.failed = failed
        self.unread = unread
        self.entries = entries
        self.message = message
        self.answerable = answerable
    }

    public static let entryLimit = 3

    public static let titleLimit = 40
    public static let subtitleLimit = 60
    public static let detailLimit = 80
    /// The most that fits above Allow and Deny without being cut off.
    public static let messageLimit = 100
    /// ActivityKit refuses attributes plus state beyond 4 KB. The character limits above keep
    /// ordinary text far below that, but one `Character` can be dozens of bytes (a family emoji,
    /// stacked combining marks), so the encoded size is what is checked in the end.
    public static let byteBudget = 3000

    /// `nil` when there is nothing to show, which ends the activity.
    public static func make(
        summary: AttentionSummary,
        entries: [Entry],
        message: String? = nil,
        answerable: Answerable?,
        hidesText: Bool
    ) -> WorkspaceActivityState? {
        guard let dominant = summary.dominant else { return nil }

        let phase: Phase = switch dominant {
        case .needsAttention: .needsYou
        case .failed: .failed
        case .working: .working
        case .unread: .unread
        }

        // Shared screens get counts only: titles and branches can name private work.
        let shown = hidesText ? [] : entries.prefix(entryLimit).map(\.clipped)

        let shownMessage = shown.isEmpty ? nil : message.map { clip($0, to: messageLimit) }
        // Never offer to allow something that is only shown in part.
        let isCut = message.map { flatten($0).count > messageLimit } ?? false

        // The buttons answer whatever is on top, so a request that is not the top entry must not
        // be answerable, or a tap could approve something the user cannot see.
        let answer = answerable.flatMap { candidate in
            phase == .needsYou && !isCut && shown.first?.id == candidate.sessionID ? candidate : nil
        }

        var state = WorkspaceActivityState(
            phase: phase,
            needsYou: summary.needsAttention,
            working: summary.working,
            failed: summary.failed,
            unread: summary.unread,
            entries: shown,
            message: shownMessage,
            answerable: answer
        )
        // From the end, so what stays is the most pressing. An activity that says less beats one
        // the system refuses to update.
        while !state.entries.isEmpty, state.encodedSize > byteBudget {
            state.entries.removeLast()
            if state.entries.isEmpty {
                state.message = nil
                state.answerable = nil
            }
        }
        return state
    }

    private var encodedSize: Int {
        (try? JSONEncoder().encode(self).count) ?? .max
    }

    /// For VoiceOver; the wording lives in `AttentionSummary`.
    public var accessibilityLabel: String {
        AttentionSummary(needsAttention: needsYou, failed: failed, unread: unread, working: working).accessibilityDescription
    }
}

extension WorkspaceActivityState {
    /// Activities from older versions have no `failed`, but have to decode so they can be ended.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            phase: container.decode(Phase.self, forKey: .phase),
            needsYou: container.decode(Int.self, forKey: .needsYou),
            working: container.decode(Int.self, forKey: .working),
            failed: container.decodeIfPresent(Int.self, forKey: .failed) ?? 0,
            unread: container.decode(Int.self, forKey: .unread),
            entries: container.decode([Entry].self, forKey: .entries),
            message: container.decodeIfPresent(String.self, forKey: .message),
            answerable: container.decodeIfPresent(Answerable.self, forKey: .answerable)
        )
    }
}

extension WorkspaceActivityState.Entry {
    fileprivate var clipped: Self {
        var entry = self
        entry.title = clip(title, to: WorkspaceActivityState.titleLimit)
        entry.subtitle = clip(subtitle, to: WorkspaceActivityState.subtitleLimit)
        entry.detail = clip(detail, to: WorkspaceActivityState.detailLimit)
        return entry
    }
}

private func clip(_ text: String, to limit: Int) -> String {
    let flat = flatten(text)
    guard flat.count > limit else { return flat }
    return String(flat.prefix(limit - 1)) + "…"
}

private func flatten(_ text: String) -> String {
    // Split on newlines rather than replacing them so "\r\n", which Swift counts as one
    // Character, collapses to one space like the rest.
    text.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
}
