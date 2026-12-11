import Foundation

/// Several agents' earlier conversations as one list, the way History shows a worktree's.
public enum HistoryMerge {
    /// Newest first. Conversations without a time go last, and ties keep the order they came in:
    /// the lists' order, then each list's own, which is how the agents sorted them.
    public static func merge<Element>(_ lists: [[Element]], date: (Element) -> Date?) -> [Element] {
        let all = lists.joined().enumerated().map { (offset: $0.offset, element: $0.element, date: date($0.element)) }
        return all.sorted { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case let (left?, right?) where left != right: left > right
            case (nil, _?): false
            case (_?, nil): true
            default: lhs.offset < rhs.offset
            }
        }.map(\.element)
    }
}
