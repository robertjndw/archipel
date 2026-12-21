/// What the processes started in a worktree may write to.
public enum Boundary: String, Codable, CaseIterable, Sendable {
    /// Everything the user may, which is how agents ran before boundaries existed.
    case fullAccess
    /// The worktree, its repository's git directory, temp folders and the agent's own state.
    case worktreeOnly

    // A raw value this build does not know was written by a newer app. Failing here would make the
    // whole workspace file unreadable, so fall back to the stricter boundary instead of loosening it.
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Boundary(rawValue: raw) ?? .worktreeOnly
    }

    /// The one of `a` and `b` that lets a process write less. Spelled out case by case rather than
    /// read from the raw values or the declaration order, so adding a case has to decide where it
    /// ranks.
    public static func stricter(_ a: Boundary, _ b: Boundary) -> Boundary {
        a.strictness >= b.strictness ? a : b
    }

    private var strictness: Int {
        switch self {
        case .fullAccess: 0
        case .worktreeOnly: 1
        }
    }
}
