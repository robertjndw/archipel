import Foundation

/// Reads the order of an object's keys straight from the bytes of a message.
///
/// `JSONValue.object` and every `Decodable` dictionary forget the order members came in, and for
/// a few payloads that order is the meaning: the questions of an elicitation form are asked in
/// the order the agent wrote them. This scanner walks the raw line just far enough to list those
/// keys, and gives up (nil) on anything it does not expect rather than guessing.
public enum JSONKeyOrder {
    /// The keys of the object reached from the top-level object by following `path`, in document
    /// order and each once. Nil when the bytes are not valid JSON along the way, or a step of the
    /// path is missing or not an object.
    ///
    /// A key that appears twice at one level is followed at its last occurrence, which is the
    /// member a decoder keeps.
    public static func keys(in json: Data, at path: [String]) -> [String]? {
        var scanner = Scanner(bytes: Array(json))
        return scanner.keys(at: path[...])
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        /// Nesting beyond this is not something an agent sends on purpose, and a skip that never
        /// ends on crafted input would be worse than giving up.
        static let maximumDepth = 512

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func keys(at path: ArraySlice<String>) -> [String]? {
            skipWhitespace()
            guard peek == UInt8(ascii: "{") else { return nil }
            guard let first = path.first else { return objectKeys() }
            guard let start = lastValueStart(of: first) else { return nil }
            index = start
            return keys(at: path.dropFirst())
        }

        /// Reads the object at `index` and returns where the value of the last member named
        /// `key` starts. Nil when there is none or the object is malformed.
        private mutating func lastValueStart(of key: String) -> Int? {
            var found: Int?
            let completed = forEachMember { name, valueStart in
                if name == key { found = valueStart }
            }
            return completed ? found : nil
        }

        private mutating func objectKeys() -> [String]? {
            var keys: [String] = []
            var seen: Set<String> = []
            let completed = forEachMember { name, _ in
                if seen.insert(name).inserted { keys.append(name) }
            }
            return completed ? keys : nil
        }

        /// Walks the members of the object at `index`, skipping their values, and leaves `index`
        /// after its closing brace. False when it is not a well-formed object.
        private mutating func forEachMember(_ body: (String, Int) -> Void) -> Bool {
            guard consume(UInt8(ascii: "{")) else { return false }
            skipWhitespace()
            if consume(UInt8(ascii: "}")) { return true }
            while true {
                skipWhitespace()
                guard let name = readString() else { return false }
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { return false }
                skipWhitespace()
                body(name, index)
                guard skipValue() else { return false }
                skipWhitespace()
                if consume(UInt8(ascii: ",")) { continue }
                return consume(UInt8(ascii: "}"))
            }
        }

        /// Skips one value of any kind. Containers are skipped by counting brackets, outside of
        /// strings, so deep nesting costs no recursion.
        private mutating func skipValue() -> Bool {
            guard let byte = peek else { return false }
            switch byte {
            case UInt8(ascii: "\""):
                return skipString()
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var stack: [UInt8] = []
                while let current = peek {
                    switch current {
                    case UInt8(ascii: "\""):
                        guard skipString() else { return false }
                        continue
                    case UInt8(ascii: "{"):
                        stack.append(UInt8(ascii: "}"))
                    case UInt8(ascii: "["):
                        stack.append(UInt8(ascii: "]"))
                    case UInt8(ascii: "}"), UInt8(ascii: "]"):
                        guard stack.popLast() == current else { return false }
                    default:
                        break
                    }
                    guard stack.count <= Self.maximumDepth else { return false }
                    index += 1
                    if stack.isEmpty { return true }
                }
                return false
            default:
                // A number, `true`, `false` or `null`: everything up to the next delimiter.
                let start = index
                while let current = peek, !Self.isDelimiter(current) { index += 1 }
                return index > start
            }
        }

        private static func isDelimiter(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), UInt8(ascii: " "), 0x09, 0x0A, 0x0D: true
            default: false
            }
        }

        private mutating func skipString() -> Bool {
            guard consume(UInt8(ascii: "\"")) else { return false }
            while let byte = peek {
                index += 1
                switch byte {
                case UInt8(ascii: "\""): return true
                case UInt8(ascii: "\\"):
                    guard peek != nil else { return false }
                    index += 1
                default:
                    guard byte >= 0x20 else { return false }
                }
            }
            return false
        }

        /// Reads a string and decodes its escapes, so a key compares equal to what a decoder
        /// would make of it.
        private mutating func readString() -> String? {
            let start = index
            guard skipString() else { return nil }
            let body = bytes[(start + 1)..<(index - 1)]
            guard body.contains(UInt8(ascii: "\\")) else {
                return String(validating: body, as: UTF8.self)
            }
            // JSONDecoder does the escapes exactly as the rest of the message is decoded.
            return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
        }

        private var peek: UInt8? {
            index < bytes.count ? bytes[index] : nil
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard peek == byte else { return false }
            index += 1
            return true
        }

        private mutating func skipWhitespace() {
            while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
        }
    }
}
