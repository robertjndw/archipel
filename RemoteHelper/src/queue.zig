//! A byte queue: append at the end, consume from the front.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Queue = struct {
    list: std.ArrayList(u8) = .empty,
    head: usize = 0,

    /// An idle queue keeps no more than this. Dozens of sessions sit idle for
    /// hours, and each would otherwise hold on to its largest burst.
    const keep = 4 * 1024;

    pub fn deinit(self: *Queue, gpa: Allocator) void {
        self.list.deinit(gpa);
        self.* = .{};
    }

    pub fn len(self: *const Queue) usize {
        return self.list.items.len - self.head;
    }

    pub fn readable(self: *const Queue) []const u8 {
        return self.list.items[self.head..];
    }

    pub fn reserve(self: *Queue, gpa: Allocator, n: usize) !void {
        // Moving the rest to the front only once it is the smaller half keeps
        // the total copying linear in the bytes that pass through.
        if (self.head > 0 and self.head >= self.len()) {
            const rest = self.len();
            std.mem.copyForwards(u8, self.list.items[0..rest], self.list.items[self.head..]);
            self.list.items.len = rest;
            self.head = 0;
        }
        try self.list.ensureUnusedCapacity(gpa, n);
    }

    pub fn appendReserved(self: *Queue, bytes: []const u8) void {
        self.list.appendSliceAssumeCapacity(bytes);
    }

    pub fn append(self: *Queue, gpa: Allocator, bytes: []const u8) !void {
        try self.reserve(gpa, bytes.len);
        self.appendReserved(bytes);
    }

    pub fn consume(self: *Queue, n: usize) void {
        self.head += n;
        std.debug.assert(self.head <= self.list.items.len);
        if (self.head == self.list.items.len) {
            self.head = 0;
            self.list.items.len = 0;
        }
    }

    /// Gives a large idle buffer back. Separate from `consume` so a busy
    /// queue does not allocate again on every round.
    pub fn trim(self: *Queue, gpa: Allocator) void {
        if (self.len() == 0 and self.list.capacity > keep) self.list.clearAndFree(gpa);
    }
};

test "bytes come out in order through compaction" {
    const gpa = std.testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var in: u8 = 0;
    var out: u8 = 0;
    for (0..5000) |_| {
        var buf: [97]u8 = undefined;
        const n = random.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*b| {
            b.* = in;
            in +%= 1;
        }
        try q.append(gpa, buf[0..n]);
        const m = random.uintAtMost(usize, q.len());
        for (q.readable()[0..m]) |b| {
            try std.testing.expectEqual(out, b);
            out +%= 1;
        }
        q.consume(m);
        q.trim(gpa);
    }
}
