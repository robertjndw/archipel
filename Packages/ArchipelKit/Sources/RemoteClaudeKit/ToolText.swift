import Foundation

/// Everything the machine says goes through here before Claude gets it, since Claude Code draws it
/// into the user's terminal.
enum ToolText {
    /// For lists. A result that is too long for Claude Code goes into a file here, and Claude is told
    /// to read that, which it has no tool for. The limit it uses is in `RemoteTool.definition`.
    static let limit = 40_000

    /// `text` without anything a terminal would act on. Escape sequences go as a whole, other
    /// control characters one by one.
    static func clean(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        var next = scalars.next()
        while let scalar = next {
            next = scalars.next()
            switch scalar {
            case "\n", "\t": result.append(scalar)
            case "\r":
                // A progress bar draws over itself. As text its steps are lines.
                if next != "\n" { result.append("\n") }
            case "\u{1B}":
                guard let kind = next else { break }
                next = scalars.next()
                switch kind {
                case "[":
                    while let byte = next, !("\u{40}"..."\u{7E}").contains(byte), byte != "\n" { next = scalars.next() }
                    if next != "\n" { next = scalars.next() }
                case "]", "P", "X", "^", "_":
                    // Ends with BEL or ESC \. One that never ends must not swallow the rest.
                    while let byte = next, byte != "\u{07}", byte != "\u{1B}", byte != "\n" { next = scalars.next() }
                    if next == "\u{07}" {
                        next = scalars.next()
                    } else if next == "\u{1B}" {
                        next = scalars.next()
                        if next == "\\" { next = scalars.next() }
                    }
                default: break
                }
            default:
                switch scalar.properties.generalCategory {
                case .control: break
                // Bidirectional overrides and the like, which make text read as something else.
                case .format where scalar != "\u{200D}" && scalar != "\u{200C}": break
                default: result.append(scalar)
                }
            }
        }
        return String(result)
    }

    /// Text of a file, where nothing may go missing without a trace: Claude would otherwise write
    /// edits against text that is not there.
    static func visible(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n", "\t": result.append(scalar)
            case _ where scalar.value < 0x20: result.append(Unicode.Scalar(0x2400 + scalar.value)!)
            case "\u{7F}"..."\u{9F}": result.append("\u{FFFD}")
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// For a name or a description inside a sentence.
    static func line(_ text: String, limit: Int = 200) -> String {
        String(clean(text).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
    }

    /// A file name as one line that is still exact.
    static func name(_ bytes: Data) -> String {
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }) else { return text }
        let json = try? JSONEncoder().encode(text)
        return visible(json.map { String(decoding: $0, as: UTF8.self) } ?? text)
    }
}

/// Output of any length in bounded memory: its beginning and its end.
struct OutputExcerpt: Sendable {
    private let headLimit: Int
    private let tailLimit: Int
    private var head = Data()
    private var tail = Data()
    private(set) var count = 0

    init(limit: Int = 30_000) {
        headLimit = limit / 3
        tailLimit = limit - limit / 3
    }

    mutating func append(_ bytes: Data) {
        count += bytes.count
        let toHead = min(bytes.count, headLimit - head.count)
        head.append(bytes.prefix(toHead))
        tail.append(bytes.dropFirst(toHead))
        // Not on every append, which would move the tail each time.
        if tail.count > 2 * tailLimit { tail = Data(tail.suffix(tailLimit)) }
    }

    var text: String {
        let end = tail.suffix(tailLimit)
        let missing = count - head.count - end.count
        guard missing > 0 else { return ToolText.clean(String(decoding: head + end, as: UTF8.self)) }
        return ToolText.clean(String(decoding: head, as: UTF8.self))
            + "\n\n... [\(missing) bytes cut out here] ...\n\n"
            + ToolText.clean(String(decoding: end, as: UTF8.self))
    }

    /// For showing that something is going on.
    var lastLine: String {
        let end = tail.isEmpty ? head : tail
        let text = ToolText.clean(String(decoding: end.suffix(500), as: UTF8.self))
        return String(text.split(separator: "\n").last?.prefix(200) ?? "")
    }
}
