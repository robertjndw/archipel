//! A terminal without a window, for the test harness. It stands in for
//! Archipel's Ghostty: same VT core, fed over stdin, asked for its state.
//!
//! Requests:  u8 op | u32 length | payload
//!   D bytes       feed output. Answer: what the terminal replies.
//!   R cols,rows   resize (two u16). Answer: empty.
//!   S             Answer: the full state as text.
//!   P             Answer: the visible screen as plain text.
//! Every answer is u32 length | bytes.

const std = @import("std");
const vt = @import("vt");
const sys = std.c;

pub const std_options: std.Options = .{ .logFn = noLog };

fn noLog(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var args = init.args.iterate();
    _ = args.next();
    const cols = try std.fmt.parseInt(u16, args.next() orelse "80", 10);
    const rows = try std.fmt.parseInt(u16, args.next() orelse "24", 10);
    const screen = try vt.Screen.create(gpa, .{ .cols = cols, .rows = rows, .xpixel = cols * 8, .ypixel = rows * 16 }, 1_000_000);
    screen.setTheme(.{ .foreground = .{ 255, 255, 255 }, .background = .{ 40, 44, 52 }, .dark = true });
    while (true) {
        var head: [5]u8 = undefined;
        if (!readAll(&head)) return;
        const payload = try gpa.alloc(u8, std.mem.readInt(u32, head[1..5], .little));
        defer gpa.free(payload);
        if (!readAll(payload)) return;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        switch (head[0]) {
            'D' => {
                screen.feed(payload);
                try out.writer.writeAll(screen.replies.items);
            },
            'R' => {
                const c = std.mem.readInt(u16, payload[0..2], .little);
                const r = std.mem.readInt(u16, payload[2..4], .little);
                try screen.resize(.{ .cols = c, .rows = r, .xpixel = c * 8, .ypixel = r * 16 });
            },
            'S' => try vt.dump(&out.writer, screen),
            'P' => try vt.plain(&out.writer, screen),
            else => return error.UnknownRequest,
        }
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(out.written().len), .little);
        writeAll(&len);
        writeAll(out.written());
    }
}

fn readAll(buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = sys.read(0, buf[got..].ptr, buf.len - got);
        if (n <= 0) return false;
        got += @intCast(n);
    }
    return true;
}

fn writeAll(bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = sys.write(1, rest.ptr, rest.len);
        if (n <= 0) std.c._exit(1);
        rest = rest[@intCast(n)..];
    }
}
