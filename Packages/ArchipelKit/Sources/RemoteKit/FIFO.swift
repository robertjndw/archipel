import Foundation

/// A queue in one array. Taking from the front moves an index, and the space is reclaimed once half
/// of it is used up, so neither end costs a copy of everything behind it.
struct FIFO<Element: Sendable>: Sendable {
    private var storage: [Element] = []
    private var head = 0

    var count: Int { storage.count - head }
    var isEmpty: Bool { count == 0 }
    var first: Element? { isEmpty ? nil : storage[head] }
    var last: Element? { isEmpty ? nil : storage[storage.count - 1] }

    mutating func append(_ element: Element) {
        storage.append(element)
    }

    mutating func append(contentsOf elements: some Sequence<Element>) {
        storage.append(contentsOf: elements)
    }

    mutating func popFirst() -> Element? {
        guard let first else { return nil }
        dropFirst(1)
        return first
    }

    mutating func dropFirst(_ n: Int) {
        head += min(max(n, 0), count)
        guard head == storage.count || (head > 64 && head > storage.count / 2) else { return }
        // Otherwise one big prompt or paste would keep its memory for as long as the session is open.
        if head == storage.count, storage.capacity > 4096 { storage = [] } else { storage.removeSubrange(..<head) }
        head = 0
    }

    mutating func updateFirst(_ change: (inout Element) -> Void) {
        if !isEmpty { change(&storage[head]) }
    }

    mutating func updateLast(_ change: (inout Element) -> Void) {
        if !isEmpty { change(&storage[storage.count - 1]) }
    }

    /// Counted from the front.
    func firstIndex(where matches: (Element) -> Bool) -> Int? {
        storage[head...].firstIndex(where: matches).map { $0 - head }
    }

    mutating func removeAll() {
        storage = []
        head = 0
    }

    /// Up to `count` elements, starting `offset` behind the front.
    func slice(from offset: Int, count wanted: Int) -> ArraySlice<Element> {
        let start = head + min(max(offset, 0), count)
        return storage[start..<start + min(max(wanted, 0), storage.count - start)]
    }
}
