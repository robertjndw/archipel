const std = @import("std");
const build_options = @import("build_options");
const sys = @import("sys.zig");
const proto = @import("proto.zig");
const Place = @import("place.zig").Place;
const bridge = @import("bridge.zig");
const session = @import("session.zig");
const hook = @import("hook.zig");

/// Ghostty logs every odd sequence a program sends. Nobody reads a session's
/// stderr, and the messages could contain what is on the screen.
pub const std_options: std.Options = .{ .logFn = noLog };

fn noLog(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

pub const panic = std.debug.FullPanic(onPanic);

/// Claude shows what a crashing hook prints, and takes some exit codes for a no.
fn onPanic(message: []const u8, address: ?usize) noreturn {
    if (hook.is_active) std.c._exit(0);
    std.debug.defaultPanic(message, address);
}

const usage =
    \\archipel-remote keeps terminals and agents running for Archipel.
    \\
    \\  bridge [--dir <folder>]   serve one connection on stdin and stdout
    \\  list [--dir <folder>]     show the sessions on this machine
    \\  version
    \\
;

pub fn main(init: std.process.Init.Minimal) u8 {
    return run(init) catch |err| {
        // The ssh client shows this, and the app can put it in an error.
        print(2, "archipel-remote: ");
        print(2, @errorName(err));
        print(2, "\n");
        return 1;
    };
}

fn run(init: std.process.Init.Minimal) !u8 {
    const gpa = std.heap.c_allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    const arena = arena_state.allocator();

    var args = init.args.iterate();
    if (hook.isHook(args.next() orelse "")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| rest.append(arena, arg) catch std.c._exit(0);
        hook.main(rest.items);
    }
    const verb = args.next() orelse "";
    var dir: ?[]const u8 = null;
    while (args.next()) |arg| {
        // Only there to be read from outside. See ports.zig.
        if (std.mem.eql(u8, arg, "--id")) {
            _ = args.next();
            continue;
        }
        if (!std.mem.eql(u8, arg, "--dir")) return error.UnknownOption;
        dir = args.next() orelse return error.FolderMissing;
    }

    if (std.mem.eql(u8, verb, "version")) {
        print(1, try std.fmt.allocPrint(arena, "{s} protocol {d}\n", .{ build_options.version, proto.version }));
    } else if (std.mem.eql(u8, verb, "bridge")) {
        bridge.main(gpa, try Place.open(arena, dir)) catch |err| switch (err) {
            // The normal end of every bridge.
            error.ClientGone => return 0,
            else => return err,
        };
    } else if (std.mem.eql(u8, verb, "session")) {
        try session.main(gpa, dir orelse return error.FolderMissing);
    } else if (std.mem.eql(u8, verb, "list")) {
        for ((try bridge.list(gpa, arena, try Place.open(arena, dir))).sessions) |info| {
            print(1, try proto.encode(arena, info));
            print(1, "\n");
        }
    } else {
        print(2, usage);
        return 2;
    }
    return 0;
}

fn print(fd: sys.fd_t, text: []const u8) void {
    _ = sys.write(fd, text) catch {};
}
