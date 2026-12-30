import Foundation

/// Changes JSON text in place. Whatever a change doesn't concern stays byte for byte, so a file the
/// user keeps in an order and layout of their own stays that way.
enum JSONTextEdit {
    /// `data`, which reads as `old`, changed so that it reads as `new`. Nil when that can't be done in
    /// place, as with text that isn't UTF-8 or that has a key twice.
    static func rewrite(_ data: Data, from old: [String: Any], to new: [String: Any]) -> Data? {
        let text = JSONText(bytes: [UInt8](data))
        let start = text.skippingSpace(from: 0)
        guard let root = text.container(at: start) else { return nil }
        let editor = Editor(text: text, unit: root.items.first.flatMap { text.indent(in: root.open..<$0.start) } ?? "  ")
        guard let changed = editor.merge(start..<root.close + 1, old: old, new: new, indent: "") else { return nil }

        let result = Data(text.bytes[..<start] + changed + text.bytes[(root.close + 1)...])
        guard let parsed = try? JSONSerialization.jsonObject(with: result), isEqual(parsed, new) else { return nil }
        return result
    }

    private static func isEqual(_ a: Any, _ b: Any) -> Bool {
        (a as AnyObject).isEqual(b)
    }

    private struct Editor {
        let text: JSONText
        /// One level of indentation, as the file has it.
        let unit: String

        /// The text for `new` in place of the value at `range`. `indent` is that of the line the value
        /// is on, nil when its container is written on one line.
        func merge(_ range: Range<Int>, old: Any, new: Any, indent: String?) -> [UInt8]? {
            if isEqual(old, new) { return Array(text.bytes[range]) }
            if let old = old as? [String: Any], let new = new as? [String: Any] {
                guard let container = text.container(at: range.lowerBound) else { return nil }
                var kept: [Int: [UInt8]] = [:]
                for (index, item) in container.items.enumerated() {
                    guard let key = item.key, let before = old[key] else { return nil }
                    guard let after = new[key] else { continue }
                    let inner = text.indent(in: container.gap(before: index))
                    guard let value = merge(item.value, old: before, new: after, indent: inner) else { return nil }
                    kept[index] = text.bytes[item.start..<item.value.lowerBound] + value
                }
                let added = new.keys.filter { old[$0] == nil }.sorted()
                return assemble(container, kept: kept, indent: indent, added: added.map { key in
                    { render(key, indent: nil) + ": " + render(new[key]!, indent: $0) }
                })
            }
            if let old = old as? [Any], let new = new as? [Any] {
                guard let container = text.container(at: range.lowerBound), container.items.count == old.count else { return nil }
                // Elements are only ever taken out and appended here. Any other change writes more of
                // the array anew than it has to, but still comes out right.
                var kept: [Int: [UInt8]] = [:]
                for (index, element) in old.enumerated() where kept.count < new.count && isEqual(element, new[kept.count]) {
                    kept[index] = Array(text.bytes[container.items[index].value])
                }
                return assemble(container, kept: kept, indent: indent, added: new.dropFirst(kept.count).map { value in
                    { render(value, indent: $0) }
                })
            }
            return Array(render(new, indent: indent).utf8)
        }

        private func assemble(
            _ container: JSONText.Container, kept: [Int: [UInt8]], indent: String?, added: [(_ indent: String?) -> String]
        ) -> [UInt8] {
            let bytes = text.bytes
            var result = [bytes[container.open - 1]]
            guard !kept.isEmpty || !added.isEmpty else { return result + [bytes[container.close]] }

            let first: [UInt8], next: [UInt8], end: [UInt8]
            if let last = container.items.last {
                first = Array(bytes[container.gap(before: 0)])
                next = container.items.count > 1 ? Array(bytes[container.gap(before: container.items.count - 1)]) : Array(",".utf8) + first
                end = Array(bytes[last.value.upperBound..<container.close])
            } else {
                first = Array((indent.map { "\n" + $0 + unit } ?? "").utf8)
                next = Array((indent.map { ",\n" + $0 + unit } ?? ", ").utf8)
                end = Array((indent.map { "\n" + $0 } ?? "").utf8)
            }
            var isFirst = true
            for index in kept.keys.sorted() {
                result += isFirst ? first : Array(bytes[container.gap(before: index)])
                result += kept[index]!
                isFirst = false
            }
            let inner = JSONText(bytes: first).indent(in: first.indices)
            for item in added {
                result += isFirst ? first : next
                result += Array(item(inner).utf8)
                isFirst = false
            }
            return result + end + [bytes[container.close]]
        }

        private func render(_ value: Any, indent: String?) -> String {
            let inner = indent.map { $0 + unit }
            let items: [String]
            let brackets: (String, String)
            if let object = value as? [String: Any] {
                items = object.keys.sorted().map { render($0, indent: nil) + ": " + render(object[$0]!, indent: inner) }
                brackets = ("{", "}")
            } else if let array = value as? [Any] {
                items = array.map { render($0, indent: inner) }
                brackets = ("[", "]")
            } else {
                let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
                return String(decoding: data ?? Data(), as: UTF8.self)
            }
            guard let indent, let inner, !items.isEmpty else { return brackets.0 + items.joined(separator: ", ") + brackets.1 }
            return brackets.0 + "\n" + inner + items.joined(separator: ",\n" + inner) + "\n" + indent + brackets.1
        }
    }
}

/// Finds where the parts of JSON text are. Expects text that was parsed before, and only makes sure not
/// to run past its end.
private struct JSONText {
    let bytes: [UInt8]

    struct Item {
        /// Nil in an array.
        var key: String?
        var start: Int
        var value: Range<Int>
    }

    struct Container {
        /// Just after the opening bracket.
        var open: Int
        /// At the closing one.
        var close: Int
        var items: [Item]

        /// What separates an item from the one before it, or from the opening bracket.
        func gap(before index: Int) -> Range<Int> {
            (index == 0 ? open : items[index - 1].value.upperBound)..<items[index].start
        }
    }

    func container(at start: Int) -> Container? {
        guard let bracket = byte(start), bracket == UInt8(ascii: "{") || bracket == UInt8(ascii: "[") else { return nil }
        var container = Container(open: start + 1, close: start, items: [])
        var position = skippingSpace(from: start + 1)
        while let byte = byte(position) {
            if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                container.close = position
                return container
            }
            let itemStart = position
            var key: String?
            if bracket == UInt8(ascii: "{") {
                let end = skippingValue(from: position)
                key = (try? JSONSerialization.jsonObject(with: Data(bytes[position..<end]), options: .fragmentsAllowed)) as? String
                position = skippingSpace(from: end)
                guard key != nil, self.byte(position) == UInt8(ascii: ":") else { return nil }
                position = skippingSpace(from: position + 1)
            }
            let end = skippingValue(from: position)
            guard end > position else { return nil }
            container.items.append(Item(key: key, start: itemStart, value: position..<end))
            position = skippingSpace(from: end)
            if self.byte(position) == UInt8(ascii: ",") { position = skippingSpace(from: position + 1) }
        }
        return nil
    }

    /// The whitespace after the last line break in `range`, nil without one.
    func indent(in range: Range<Int>) -> String? {
        bytes[range].lastIndex(of: UInt8(ascii: "\n")).map { String(decoding: bytes[($0 + 1)..<range.upperBound], as: UTF8.self) }
    }

    func skippingSpace(from start: Int) -> Int {
        var position = start
        while let byte = byte(position), byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { position += 1 }
        return position
    }

    private func skippingValue(from start: Int) -> Int {
        var position = start
        var depth = 0
        while let byte = byte(position) {
            switch byte {
            case UInt8(ascii: "\""):
                position = skippingString(from: position)
                if depth == 0 { return position }
                continue
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 { return position }
                depth -= 1
                if depth == 0 { return position + 1 }
            case UInt8(ascii: ","), UInt8(ascii: ":"), 0x20, 0x0A, 0x0D, 0x09:
                if depth == 0 { return position }
            default:
                break
            }
            position += 1
        }
        return position
    }

    private func skippingString(from start: Int) -> Int {
        var position = start + 1
        while let byte = byte(position) {
            if byte == UInt8(ascii: "\"") { return position + 1 }
            position += byte == UInt8(ascii: "\\") ? 2 : 1
        }
        return bytes.count
    }

    private func byte(_ position: Int) -> UInt8? {
        position < bytes.count ? bytes[position] : nil
    }
}
