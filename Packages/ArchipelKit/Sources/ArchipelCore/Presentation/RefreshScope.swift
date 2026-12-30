/// The IDs waiting for a refresh, or all of them. Collects requests that come in while a refresh is
/// running, so asking for one project doesn't refresh every project.
public struct RefreshScope<ID: Hashable & Sendable>: Equatable, Sendable {
    private var isEverything = false
    private var ids: Set<ID> = []

    public init() {}

    public var isEmpty: Bool { !isEverything && ids.isEmpty }

    public func contains(_ id: ID) -> Bool { isEverything || ids.contains(id) }

    /// Pass nil for everything.
    public mutating func add(_ more: Set<ID>?) {
        if let more { ids.formUnion(more) } else { isEverything = true }
    }

    /// Returns what was requested and resets. Nil if there was nothing.
    public mutating func take() -> Self? {
        guard !isEmpty else { return nil }
        defer { self = Self() }
        return self
    }
}
