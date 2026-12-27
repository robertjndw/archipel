//! The framing shared by both hops: the ssh channel between Archipel and the
//! bridge, and the unix socket between the bridge and one session process.
//! Using one format for both lets the bridge forward session frames by
//! rewriting only the channel number.
//!
//! Header, 12 bytes, little endian:
//!   u8 type | u8 flags | u16 reserved (zero) | u32 channel | u32 payload length

const std = @import("std");
const Allocator = std.mem.Allocator;
const Queue = @import("queue.zig").Queue;

pub const header_len = 12;

/// A peer that announces more than this is broken or hostile, so the
/// connection ends instead of the length turning into an allocation.
pub const max_payload = 256 * 1024;

/// Data is cut far below the limit: while one frame is on the wire no other
/// channel can speak.
pub const data_chunk = 16 * 1024;

pub const Type = enum(u8) {
    // Connection, always channel 0.
    hello = 0x01,
    hello_ok = 0x02,
    ping = 0x03,
    pong = 0x04,
    err = 0x05,
    list = 0x06,
    list_ok = 0x07,
    /// Which of some ports are listened on. See ports.zig.
    ports = 0x08,
    ports_ok = 0x09,

    // Opening a channel.
    create = 0x10,
    create_ok = 0x11,
    attach = 0x12,
    attach_ok = 0x13,
    exec = 0x14,
    exec_ok = 0x15,
    /// Ends a session without attaching. Answered with `exit`.
    kill = 0x16,
    /// Connects to a port of this machine. Then `data`, `window` and `eof` go
    /// both ways. It is over when both sides sent `eof`, or with `err`. The
    /// client doesn't have to wait for `dial_ok` with the first 256 KB, which are
    /// part of the window that `dial_ok` names.
    dial = 0x17,
    dial_ok = 0x18,

    // Traffic on an open channel.
    /// Terminal output, a terminal's answers to it, and both ways of an exec.
    data = 0x20,
    /// Like `data`, but the payload starts with the u64 stream offset of its
    /// first byte: everything of a stdio session, and what is typed into a
    /// terminal.
    data_at = 0x21,
    /// u64: every byte below this offset is safely with the receiver.
    ack = 0x22,
    /// u32: the sender may send this many more data bytes. On channel 0 it is
    /// about what all dialed connections together have on the wire: each side
    /// returns what arrived, whether or not it could pass it on yet.
    window = 0x23,
    eof = 0x24,
    resize = 0x25,
    /// u8 signal number, sent to the program and everything it started.
    signal = 0x26,
    exit = 0x27,
    stderr_tail = 0x28,
    /// From the session: u64 number, then a piece of the report. See reports.zig.
    /// Costs no window, because the session keeps few enough of them.
    report = 0x29,
    /// u64: this report and all before it are with the client.
    report_ack = 0x2a,

    // Closing.
    detach = 0x30,
    detached = 0x31,
    /// The client has seen the exit status, so the session may forget it. For a
    /// dialed connection: drop it. Answered with the same, as its last frame.
    close = 0x32,

    // Bridge to session only.
    info = 0x40,
    info_ok = 0x41,

    /// Newer peers may send types this build does not know. They are skipped,
    /// which is what makes adding one a compatible change.
    _,
};

/// `flags` of a data frame coming from an exec.
pub const stream_stdout: u8 = 0;
pub const stream_stderr: u8 = 1;

/// `flags` of the data a client sends to a dialed connection. It counts against
/// the window on channel 0, which has to work out also when the channel is gone
/// by the time it arrives.
pub const data_dialed: u8 = 1;

/// `flags` of a report that goes on in the next frame.
pub const report_more: u8 = 1;

pub const Frame = struct {
    type: Type,
    flags: u8 = 0,
    channel: u32,
    /// Points into the decoder and is valid until its next call.
    payload: []const u8,
};

pub fn writeHeader(buf: *[header_len]u8, t: Type, flags: u8, channel: u32, len: usize) void {
    buf[0] = @backingInt(t);
    buf[1] = flags;
    std.mem.writeInt(u16, buf[2..4], 0, .little);
    std.mem.writeInt(u32, buf[4..8], channel, .little);
    std.mem.writeInt(u32, buf[8..12], @intCast(len), .little);
}

pub fn append(q: *Queue, gpa: Allocator, t: Type, flags: u8, channel: u32, payload: []const u8) !void {
    return appendParts(q, gpa, t, flags, channel, &.{payload});
}

/// Appends all of the frame or nothing, so running out of memory can never
/// leave half a frame in the queue.
pub fn appendParts(q: *Queue, gpa: Allocator, t: Type, flags: u8, channel: u32, parts: []const []const u8) !void {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    if (len > max_payload) return error.FrameTooLarge;
    try q.reserve(gpa, header_len + len);
    var header: [header_len]u8 = undefined;
    writeHeader(&header, t, flags, channel, len);
    q.appendReserved(&header);
    for (parts) |p| q.appendReserved(p);
}

/// Turns a byte stream into frames. Holds at most one frame plus one read.
pub const Decoder = struct {
    buf: Queue = .{},
    /// The frame handed out last. It is dropped on the next call rather than
    /// right away, because the caller still reads its payload.
    taken: usize = 0,

    pub fn deinit(self: *Decoder, gpa: Allocator) void {
        self.buf.deinit(gpa);
    }

    pub fn feed(self: *Decoder, gpa: Allocator, bytes: []const u8) !void {
        self.release();
        try self.buf.append(gpa, bytes);
    }

    pub fn next(self: *Decoder) error{FrameTooLarge}!?Frame {
        self.release();
        const bytes = self.buf.readable();
        if (bytes.len < header_len) return null;
        const len = std.mem.readInt(u32, bytes[8..12], .little);
        if (len > max_payload) return error.FrameTooLarge;
        if (bytes.len < header_len + len) return null;
        self.taken = header_len + len;
        return .{
            .type = @fromBackingInt(bytes[0]),
            .flags = bytes[1],
            .channel = std.mem.readInt(u32, bytes[4..8], .little),
            .payload = bytes[header_len..][0..len],
        };
    }

    fn release(self: *Decoder) void {
        self.buf.consume(self.taken);
        self.taken = 0;
    }
};

const testing = std.testing;

test "frames survive being split at every byte" {
    const gpa = testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    try append(&q, gpa, .data, 1, 7, "hello");
    try append(&q, gpa, .eof, 0, 9, "");
    try append(&q, gpa, .data_at, 0, 0xffff_fffe, &@as([300]u8, @splat('x')));
    const bytes = q.readable();

    for (1..bytes.len) |cut| {
        var d: Decoder = .{};
        defer d.deinit(gpa);
        var seen: usize = 0;
        for ([_][]const u8{ bytes[0..cut], bytes[cut..] }) |part| {
            try d.feed(gpa, part);
            while (try d.next()) |f| : (seen += 1) switch (seen) {
                0 => {
                    try testing.expectEqual(Type.data, f.type);
                    try testing.expectEqual(1, f.flags);
                    try testing.expectEqual(7, f.channel);
                    try testing.expectEqualStrings("hello", f.payload);
                },
                1 => try testing.expectEqual(0, f.payload.len),
                2 => {
                    try testing.expectEqual(0xffff_fffe, f.channel);
                    try testing.expectEqual(300, f.payload.len);
                },
                else => unreachable,
            };
        }
        try testing.expectEqual(3, seen);
    }
}

test "an oversized length is refused before its payload arrives" {
    const gpa = testing.allocator;
    var d: Decoder = .{};
    defer d.deinit(gpa);
    var header: [header_len]u8 = undefined;
    writeHeader(&header, .data, 0, 1, max_payload + 1);
    try d.feed(gpa, &header);
    try testing.expectError(error.FrameTooLarge, d.next());
}

test "an unknown type decodes so that it can be skipped" {
    const gpa = testing.allocator;
    var d: Decoder = .{};
    defer d.deinit(gpa);
    var header: [header_len]u8 = undefined;
    writeHeader(&header, @fromBackingInt(0xee), 0, 3, 2);
    try d.feed(gpa, &header);
    try d.feed(gpa, "ab");
    try testing.expectEqualStrings("ab", (try d.next()).?.payload);
    try testing.expectEqual(null, try d.next());
}

test "a frame over the limit is not appended at all" {
    const gpa = testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    const big = try gpa.alloc(u8, max_payload + 1);
    defer gpa.free(big);
    try testing.expectError(error.FrameTooLarge, append(&q, gpa, .data, 0, 1, big));
    try testing.expectEqual(0, q.len());
}
