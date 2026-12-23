//! What an agent's hooks reported, kept until Archipel confirms it. A report is
//! a source, such as `claude`, and one JSON object. Neither is looked at here.
//!
//! One blob: u8 length of the source | source | JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Larger ones are refused. The hook cuts down what is over 512 KiB first.
pub const max_report = 1024 * 1024;
pub const max_source = 64;

const max_count = 1000;
const max_bytes = 4 * 1024 * 1024;

/// Repeated on every redraw, and only the last one says anything. Hours offline
/// would otherwise push out everything else.
const replaceable = "claude-statusline";

pub const Report = struct { number: u64, blob: []u8 };

pub const Reports = struct {
    items: std.ArrayList(Report) = .empty,
    bytes: usize = 0,
    /// Number of the newest one. The first is 1. Gaps are normal.
    last: u64 = 0,

    pub fn deinit(self: *Reports, gpa: Allocator) void {
        for (self.items.items) |r| gpa.free(r.blob);
        self.items.deinit(gpa);
        self.* = .{};
    }

    pub fn add(self: *Reports, gpa: Allocator, blob: []const u8) !void {
        const from = source(blob) orelse return error.BadReport;
        if (blob.len > max_report) return error.BadReport;
        try self.items.ensureUnusedCapacity(gpa, 1);
        const copy = try gpa.dupe(u8, blob);
        if (std.mem.eql(u8, from, replaceable)) {
            for (self.items.items, 0..) |r, i| if (std.mem.eql(u8, source(r.blob).?, replaceable)) {
                self.drop(gpa, i);
                break;
            };
        }
        while (self.items.items.len >= max_count or self.bytes + blob.len > max_bytes) self.drop(gpa, 0);
        self.last += 1;
        self.bytes += copy.len;
        self.items.appendAssumeCapacity(.{ .number = self.last, .blob = copy });
    }

    fn drop(self: *Reports, gpa: Allocator, index: usize) void {
        const gone = self.items.orderedRemove(index);
        self.bytes -= gone.blob.len;
        gpa.free(gone.blob);
    }

    /// Forgets everything up to and including `number`.
    pub fn ack(self: *Reports, gpa: Allocator, number: u64) void {
        while (self.items.items.len > 0 and self.items.items[0].number <= number) self.drop(gpa, 0);
    }

    /// The oldest one after `number`.
    pub fn after(self: *const Reports, number: u64) ?Report {
        if (self.last <= number) return null;
        return for (self.items.items) |r| {
            if (r.number > number) break r;
        } else null;
    }
};

/// Null for something that is not a report.
pub fn source(blob: []const u8) ?[]const u8 {
    if (blob.len < 1) return null;
    const len = blob[0];
    if (len == 0 or len > max_source or blob.len <= 1 + @as(usize, len)) return null;
    return blob[1..][0..len];
}

const testing = std.testing;

fn numbers(r: *const Reports, buf: []u64) []u64 {
    for (r.items.items, 0..) |item, i| buf[i] = item.number;
    return buf[0..r.items.items.len];
}

test "reports stay until they are confirmed" {
    const gpa = testing.allocator;
    var r: Reports = .{};
    defer r.deinit(gpa);
    for ([_][]const u8{ "\x01a{1}", "\x01a{2}", "\x01b{3}" }) |blob| try r.add(gpa, blob);
    try testing.expectEqualStrings("\x01a{1}", r.after(0).?.blob);
    try testing.expectEqual(3, r.after(2).?.number);
    try testing.expectEqual(null, r.after(3));
    r.ack(gpa, 2);
    r.ack(gpa, 1);
    try testing.expectEqual(3, r.after(0).?.number);
    r.ack(gpa, std.math.maxInt(u64));
    try testing.expectEqual(0, r.bytes);
    try r.add(gpa, "\x01a{4}");
    try testing.expectEqual(4, r.after(3).?.number);
}

test "a full queue drops the oldest, by count and by size" {
    const gpa = testing.allocator;
    var r: Reports = .{};
    defer r.deinit(gpa);
    for (0..max_count + 5) |_| try r.add(gpa, "\x01a{}");
    try testing.expectEqual(max_count, r.items.items.len);
    try testing.expectEqual(6, r.after(0).?.number);

    const big = try gpa.alloc(u8, max_report);
    defer gpa.free(big);
    @memset(big, 'x');
    big[0] = 1;
    for (0..6) |_| try r.add(gpa, big);
    try testing.expectEqual(4, r.items.items.len);
    try testing.expect(r.bytes <= max_bytes);
    try testing.expectEqual(r.last, r.items.items[3].number);
}

test "only the last status line is kept, in its place" {
    const gpa = testing.allocator;
    var r: Reports = .{};
    defer r.deinit(gpa);
    for ([_][]const u8{ "\x11claude-statusline{1}", "\x06claude{2}", "\x11claude-statusline{3}", "\x06claude{4}" }) |blob| try r.add(gpa, blob);
    var buf: [4]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 2, 3, 4 }, numbers(&r, &buf));
}

test "what is not a report is refused" {
    var r: Reports = .{};
    for ([_][]const u8{ "", "\x00{}", "\x05abc", "\x03abc", "\xff" ++ @as([300]u8, @splat('a')) }) |blob|
        try testing.expectError(error.BadReport, r.add(testing.allocator, blob));
}
