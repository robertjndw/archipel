import Foundation

/// Follows terminal output the way Ghostty's parser does, to know when it is between two sequences,
/// and takes out what would make Ghostty open a file on this Mac.
///
/// A port of the state changes in Ghostty's parse_table.zig and UTF8Decoder.zig, without the actions.
struct TerminalOutput: Sendable {
    private enum State: UInt8, CaseIterable {
        case ground
        // In the middle of a UTF-8 character. The last four only allow part of the usual range next.
        case oneMore, twoMore, threeMore, afterE0, afterED, afterF0, afterF4
        case escape, escapeIntermediate, csi
        case dcsEntry, dcsParameter, dcsIntermediate, dcsBody
        case osc
        /// APC, and SOS and PM, which Ghostty takes for the same thing.
        case string
    }

    /// Where we are in a Kitty graphics command, `G<key>=<value>,...;<data>`.
    private enum Graphics {
        case start, key, medium, mediumValue, skipping, done
    }

    /// The next state for each byte in each state.
    private static let table: [State] = State.allCases.flatMap { state in (0...255).map { next(state, UInt8($0)) } }

    private var state = State.ground
    private var graphics = Graphics.done

    /// Nothing is unfinished, so a sequence of our own can go in here.
    var isGround: Bool { state == .ground }

    /// Goes over `bytes` from `start`, up to the end or, with `untilGround`, to just behind the byte
    /// that finishes what is open. Returns how far it came.
    mutating func pass(_ bytes: inout [UInt8], from start: Int, untilGround: Bool = false) -> Int {
        var at = start
        Self.table.withUnsafeBufferPointer { table in
            bytes.withUnsafeMutableBufferPointer { bytes in
                while at < bytes.count, !(untilGround && state == .ground) {
                    let next = table[Int(state.rawValue) << 8 | Int(bytes[at])]
                    if next == .string {
                        if state != .string {
                            graphics = .start
                        } else if graphics != .done, bytes[at] < 0x80 {
                            // Ghostty skips the higher ones, so they must not hide anything from us.
                            bytes[at] = withoutFiles(bytes[at])
                        }
                    }
                    state = next
                    at += 1
                }
            }
        }
        return at
    }

    /// Images can be sent as data, or as the name of a file or of shared memory, which Ghostty then
    /// opens (and in one case deletes) on this Mac. A program there means its own files. Anything but
    /// `t=d` becomes a kind that does not exist, for which Ghostty drops the command.
    private mutating func withoutFiles(_ byte: UInt8) -> UInt8 {
        switch (graphics, byte) {
        case (.start, _): graphics = byte == UInt8(ascii: "G") ? .key : .done
        case (_, UInt8(ascii: ";")): graphics = .done
        case (_, UInt8(ascii: ",")): graphics = .key
        case (.key, UInt8(ascii: "t")): graphics = .medium
        case (.medium, UInt8(ascii: "=")): graphics = .mediumValue
        case (.mediumValue, _):
            graphics = .skipping
            return byte == UInt8(ascii: "d") ? byte : UInt8(ascii: "x")
        default: graphics = .skipping
        }
        return byte
    }

    private static func next(_ state: State, _ byte: UInt8) -> State {
        switch state {
        case .ground:
            switch byte {
            case 0x1B: return .escape
            case 0xC2...0xDF: return .oneMore
            case 0xE0: return .afterE0
            case 0xED: return .afterED
            case 0xE1...0xEF: return .twoMore
            case 0xF0: return .afterF0
            case 0xF1...0xF3: return .threeMore
            case 0xF4: return .afterF4
            default: return .ground
            }
        // A byte that does not fit ends the character and is looked at again.
        case .oneMore: return 0x80...0xBF ~= byte ? .ground : next(.ground, byte)
        case .twoMore: return 0x80...0xBF ~= byte ? .oneMore : next(.ground, byte)
        case .threeMore: return 0x80...0xBF ~= byte ? .twoMore : next(.ground, byte)
        case .afterE0: return 0xA0...0xBF ~= byte ? .oneMore : next(.ground, byte)
        case .afterED: return 0x80...0x9F ~= byte ? .oneMore : next(.ground, byte)
        case .afterF0: return 0x90...0xBF ~= byte ? .twoMore : next(.ground, byte)
        case .afterF4: return 0x80...0x8F ~= byte ? .twoMore : next(.ground, byte)
        default: break
        }
        switch byte {
        case 0x18, 0x1A: return .ground
        case 0x1B: return .escape
        // Text in these two is UTF-8, so the bytes below mean nothing there.
        case 0x80... where state == .osc || state == .dcsBody: return state
        case 0x90: return .dcsEntry
        case 0x98, 0x9E, 0x9F: return .string
        case 0x9B: return .csi
        case 0x9D: return .osc
        case 0x80...0x9F: return .ground
        case 0xA0...: return state
        default: break
        }
        switch (state, byte) {
        case (.osc, 0x07): return .ground
        case (_, ..<0x20), (_, 0x7F), (.osc, _), (.string, _), (.dcsBody, _): return state
        case (.escape, 0x50): return .dcsEntry
        case (.escape, 0x58), (.escape, 0x5E), (.escape, 0x5F): return .string
        case (.escape, 0x5B): return .csi
        case (.escape, 0x5D): return .osc
        case (.escape, ..<0x30), (.escapeIntermediate, ..<0x30): return .escapeIntermediate
        case (.csi, ..<0x40): return .csi
        case (.dcsEntry, 0x3A), (.dcsParameter, 0x3A), (.dcsParameter, 0x3C...0x3F), (.dcsIntermediate, 0x30...0x3F): return .dcsBody
        case (.dcsEntry, ..<0x30), (.dcsParameter, ..<0x30), (.dcsIntermediate, ..<0x30): return .dcsIntermediate
        case (.dcsEntry, ..<0x40), (.dcsParameter, ..<0x40): return .dcsParameter
        case (.dcsEntry, _), (.dcsParameter, _), (.dcsIntermediate, _): return .dcsBody
        default: return .ground
        }
    }
}
