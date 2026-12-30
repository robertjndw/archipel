import Foundation

/// The last line git and its hooks have written so far, to show while a command takes its time. Colors
/// and control characters are taken out.
struct GitOutputLine {
    private var pending = Data()

    /// Longer than any line that is shown, and short enough that a tool that never ends its line does
    /// no harm.
    private static let limit = 4096

    /// The newest line with anything on it, nil when `chunk` brought none. A line still being written
    /// counts, since a tool can sit on "Running tests... " for minutes.
    mutating func feed(_ chunk: Data) -> String? {
        pending.append(chunk)
        let pieces = pending.split(omittingEmptySubsequences: false) { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }
        let line = pieces.reversed().lazy.map(Self.readable).first { !$0.isEmpty }
        pending = Data((pieces.last ?? Data()).suffix(Self.limit))
        return line
    }

    private static func readable(_ line: Data) -> String {
        let text = String(decoding: line.prefix(limit), as: UTF8.self).replacing(escape, with: "")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        })).trimmingCharacters(in: .whitespaces)
    }

    /// Colors and cursor movements, and the start of one that is cut off at the end of a chunk.
    nonisolated(unsafe) private static let escape = /\u{1B}(\[[0-?]*[ -\/]*([@-~]|$)|[@-Z\\-_]|$)/
}
