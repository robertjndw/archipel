//! Keeps a stdio agent's output until Archipel confirms it. Positions are
//! byte offsets from the start of the stream, so a connection that dies in
//! the middle of a line resumes in the middle of that line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Queue = @import("queue.zig").Queue;

pub const Replay = struct {
    limit: usize,
    /// Offset of the oldest byte still held.
    base: u64 = 0,
    held: Queue = .{},

    pub fn deinit(self: *Replay, gpa: Allocator) void {
        self.held.deinit(gpa);
    }

    /// Offset after the newest byte.
    pub fn end(self: *const Replay) u64 {
        return self.base + self.held.len();
    }

    /// How much may be read from the child now. At zero the caller stops
    /// reading, the pipe fills and the child waits: slow, but nothing is lost.
    pub fn room(self: *const Replay) usize {
        return self.limit - self.held.len();
    }

    pub fn append(self: *Replay, gpa: Allocator, bytes: []const u8) !void {
        std.debug.assert(bytes.len <= self.room());
        try self.held.append(gpa, bytes);
    }

    /// Everything from `offset` on. Fails for bytes already confirmed and
    /// dropped, and for bytes that do not exist yet. Both mean the client's
    /// bookkeeping belongs to some other session.
    pub fn from(self: *const Replay, offset: u64) error{OutOfRange}![]const u8 {
        if (offset < self.base or offset > self.end()) return error.OutOfRange;
        return self.held.readable()[@intCast(offset - self.base)..];
    }

    /// An older offset than the last one is fine and does nothing.
    pub fn ack(self: *Replay, gpa: Allocator, offset: u64) error{OutOfRange}!void {
        if (offset > self.end()) return error.OutOfRange;
        if (offset <= self.base) return;
        self.held.consume(@intCast(offset - self.base));
        self.held.trim(gpa);
        self.base = offset;
    }
};

/// A terminal's newest output, for a client that comes back and missed no more
/// than this. It goes on from there and keeps what its window has of its own, such
/// as where it is scrolled to. Anyone else gets the whole screen.
pub const Past = struct {
    held: Replay = .{ .limit = 256 * 1024 },
    /// The pieces in which the program asked its terminal something.
    asked: std.ArrayList(Asked) = .empty,

    pub const Asked = struct { from: u64, to: u64 };

    const most_asked = 4096;

    pub fn deinit(self: *Past, gpa: Allocator) void {
        self.held.deinit(gpa);
        self.asked.deinit(gpa);
    }

    pub fn end(self: *const Past) u64 {
        return self.held.end();
    }

    pub fn add(self: *Past, gpa: Allocator, bytes: []const u8, asks: bool) !void {
        const over = bytes.len -| self.held.room();
        self.held.held.consume(over);
        self.held.base += over;
        try self.held.append(gpa, bytes);
        if (!asks) return;
        if (self.asked.items.len == most_asked) self.forget();
        try self.asked.append(gpa, .{ .from = self.end() - bytes.len, .to = self.end() });
    }

    /// Call when the size changed. What was written for the old one is wrong in
    /// a window that has the new one.
    pub fn forget(self: *Past) void {
        self.held.base = self.end();
        self.held.held.consume(self.held.held.len());
        self.asked.clearRetainingCapacity();
    }

    /// Null when the client has to start over.
    pub fn since(self: *const Past, offset: u64) ?[]const u8 {
        return if (offset == 0) null else self.held.from(offset) catch null;
    }
};

/// The other direction: input a client sends again after a reconnect must
/// reach the agent once, because a repeated prompt would be carried out twice.
pub const Intake = struct {
    next: u64 = 0,

    /// Returns the part of `bytes` not seen before.
    pub fn accept(self: *Intake, offset: u64, bytes: []const u8) error{Gap}![]const u8 {
        if (offset > self.next) return error.Gap;
        const seen = self.next - offset;
        if (seen >= bytes.len) return bytes[bytes.len..];
        const fresh = bytes[@intCast(seen)..];
        self.next += fresh.len;
        return fresh;
    }
};

const testing = std.testing;

test "replays from the confirmed offset only" {
    const gpa = testing.allocator;
    var r: Replay = .{ .limit = 16 };
    defer r.deinit(gpa);
    try r.append(gpa, "0123456789");
    try testing.expectEqualStrings("456789", try r.from(4));
    try r.ack(gpa, 4);
    try testing.expectEqualStrings("456789", try r.from(4));
    try testing.expectError(error.OutOfRange, r.from(3));
    try testing.expectError(error.OutOfRange, r.from(11));
    try testing.expectError(error.OutOfRange, r.ack(gpa, 11));
    try r.ack(gpa, 2);
    try testing.expectEqual(4, r.base);
    try testing.expectEqualStrings("", try r.from(10));
}

test "a full buffer leaves no room until something is confirmed" {
    const gpa = testing.allocator;
    var r: Replay = .{ .limit = 8 };
    defer r.deinit(gpa);
    try r.append(gpa, "abcdefgh");
    try testing.expectEqual(0, r.room());
    try r.ack(gpa, 3);
    try testing.expectEqual(3, r.room());
    try r.append(gpa, "ijk");
    try testing.expectEqualStrings("defghijk", try r.from(3));
}

test "a confirmed burst does not stay in memory" {
    const gpa = testing.allocator;
    var r: Replay = .{ .limit = 1 << 20 };
    defer r.deinit(gpa);
    const burst = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(burst);
    try r.append(gpa, burst);
    try r.ack(gpa, r.end());
    try testing.expect(r.held.list.capacity <= 4 * 1024);
    try r.append(gpa, "go on");
    try testing.expectEqualStrings("go on", try r.from(1 << 20));
}

test "only the newest output is kept, under its old numbers" {
    const gpa = testing.allocator;
    var p: Past = .{ .held = .{ .limit = 8 } };
    defer p.deinit(gpa);
    try p.add(gpa, "abcdef", true);
    try testing.expectEqual(null, p.since(0));
    try testing.expectEqualStrings("cdef", p.since(2).?);
    try p.add(gpa, "ghij", false);
    try testing.expectEqual(null, p.since(1));
    try testing.expectEqualStrings("cdefghij", p.since(2).?);
    try testing.expectEqualStrings("", p.since(10).?);
    try testing.expectEqual(null, p.since(11));
    try testing.expectEqualSlices(Past.Asked, &.{.{ .from = 0, .to = 6 }}, p.asked.items);
    p.forget();
    try testing.expectEqual(null, p.since(9));
    try testing.expectEqualStrings("", p.since(10).?);
    try p.add(gpa, "k", false);
    try testing.expectEqualStrings("k", p.since(10).?);
}

test "random kills lose and repeat nothing" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    var r: Replay = .{ .limit = 512 };
    defer r.deinit(gpa);
    var produced: u64 = 0;
    // What the client has, and what it has confirmed. Confirmations lag.
    var received: u64 = 0;
    var sent: u64 = 0;
    while (received < 200_000) {
        const n = random.uintAtMost(usize, @min(r.room(), 100));
        var buf: [100]u8 = undefined;
        for (buf[0..n]) |*b| {
            b.* = @truncate(produced *% 31);
            produced += 1;
        }
        try r.append(gpa, buf[0..n]);

        const pending = try r.from(sent);
        const m = random.uintAtMost(usize, pending.len);
        const delivered = pending[0..m];
        sent += m;
        if (random.uintLessThan(u8, 10) == 0) {
            // The connection dies and only part of the send arrived.
            const arrived = random.uintAtMost(usize, m);
            for (delivered[0..arrived]) |b| {
                try testing.expectEqual(@as(u8, @truncate(received *% 31)), b);
                received += 1;
            }
            sent = received;
        } else {
            for (delivered) |b| {
                try testing.expectEqual(@as(u8, @truncate(received *% 31)), b);
                received += 1;
            }
            if (random.boolean()) try r.ack(gpa, received);
        }
    }
}

test "input sent twice is taken once" {
    var in: Intake = .{};
    try testing.expectEqualStrings("hello", try in.accept(0, "hello"));
    try testing.expectEqualStrings("", try in.accept(0, "hello"));
    try testing.expectEqualStrings(" you", try in.accept(3, "lo you"));
    try testing.expectError(error.Gap, in.accept(10, "x"));
    try testing.expectEqual(9, in.next);
}
