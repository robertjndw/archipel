import Foundation

/// The kinds of frames, as in RemoteHelper/src/frame.zig, which describes each of them.
enum FrameType: UInt8, Sendable {
    case hello = 0x01, helloOK = 0x02, ping = 0x03, pong = 0x04, err = 0x05, list = 0x06, listOK = 0x07
    case ports = 0x08, portsOK = 0x09
    case create = 0x10, createOK = 0x11, attach = 0x12, attachOK = 0x13, exec = 0x14, execOK = 0x15, kill = 0x16
    case dial = 0x17, dialOK = 0x18
    case data = 0x20, dataAt = 0x21, ack = 0x22, window = 0x23, eof = 0x24, resize = 0x25, signal = 0x26, exit = 0x27, stderrTail = 0x28
    case report = 0x29, reportAck = 0x2A
    case detach = 0x30, detached = 0x31, close = 0x32
}

/// Header, 12 bytes, little endian: u8 type, u8 flags, u16 reserved, u32 channel, u32 payload length.
struct Frame: Sendable, Equatable {
    /// `flags` of data for a forwarded connection, which counts against `ForwardingCredit`.
    static let dialed: UInt8 = 1
    static let headerLength = 12
    static let maxPayload = 256 * 1024
    /// Data is cut far below the limit: while one frame is on the wire no other channel can speak.
    static let dataChunk = 16 * 1024

    var type: FrameType
    var flags: UInt8 = 0
    var channel: UInt32
    var payload = Data()

    func encoded() throws(RemoteError) -> Data {
        guard payload.count <= Self.maxPayload else { throw .tooLarge }
        var data = Data(capacity: Self.headerLength + payload.count)
        data.append(contentsOf: [type.rawValue, flags, 0, 0])
        data.append(littleEndian: channel)
        data.append(littleEndian: UInt32(payload.count))
        data.append(payload)
        return data
    }
}

/// Turns a byte stream into frames. Holds at most one frame plus one read.
struct FrameDecoder: Sendable {
    private var buffer = FIFO<UInt8>()

    mutating func feed(_ bytes: Data) {
        buffer.append(contentsOf: bytes)
    }

    /// Nil until a whole frame is there. Types this version does not know are skipped, which is what
    /// makes adding one a compatible change. An oversized length throws before its payload is awaited.
    mutating func next() throws(RemoteError) -> Frame? {
        while true {
            let header = Data(buffer.slice(from: 0, count: Frame.headerLength))
            guard header.count == Frame.headerLength,
                  let channel = header.littleEndian(UInt32.self, at: 4),
                  let length = header.littleEndian(UInt32.self, at: 8)
            else { return nil }
            guard length <= Frame.maxPayload else { throw .brokenProtocol("frame of \(length) bytes") }
            let total = Frame.headerLength + Int(length)
            guard buffer.count >= total else { return nil }
            defer { buffer.dropFirst(total) }
            guard let type = FrameType(rawValue: header[0]) else { continue }
            return Frame(type: type, flags: header[1], channel: channel, payload: Data(buffer.slice(from: Frame.headerLength, count: Int(length))))
        }
    }
}

/// Skips to the bytes that mark the start of our own output. Shell startup files that print
/// something put it in front of them.
struct MarkerScanner: Sendable {
    static let preamble = Data("\0ARCHIPEL-REMOTE\u{1}\n".utf8)
    static let limit = 1 << 20

    let marker: Data
    private var skipped = 0
    /// The end of what was seen, in case the marker is split between two reads.
    private var tail = Data()

    init(_ marker: Data) {
        self.marker = marker
    }

    /// What follows the marker, or nil while it has not come.
    mutating func feed(_ bytes: Data) throws(RemoteError) -> Data? {
        let window = tail + bytes
        if let range = window.firstRange(of: marker) {
            guard skipped <= Self.limit else { throw .brokenProtocol("no greeting") }
            return Data(window[range.upperBound...])
        }
        skipped += bytes.count
        guard skipped <= Self.limit else { throw .brokenProtocol("no greeting") }
        tail = Data(window.suffix(marker.count - 1))
        return nil
    }
}

extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func littleEndian<T: FixedWidthInteger>(_: T.Type, at offset: Int = 0) -> T? {
        guard offset >= 0, count - offset >= MemoryLayout<T>.size else { return nil }
        return withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
