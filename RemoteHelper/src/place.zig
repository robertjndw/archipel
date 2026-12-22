//! Where session sockets live, and who may use them.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const c = std.c;

const Address = c.sockaddr.un;
/// 104 on macOS, 108 on Linux, including the terminating zero.
const max_path = @typeInfo(@FieldType(Address, "path")).array.len;
pub const max_id = 40;

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id) return false;
    for (id) |ch| switch (ch) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

pub const Place = struct {
    dir: [:0]const u8,

    /// The home folder comes first: `/run/user` disappears with the last
    /// login on systemd machines, which is exactly when sessions have to stay
    /// reachable, and `/tmp` gets cleaned by age. `/tmp` is only the way out
    /// for homes too deep for a socket path.
    pub fn open(arena: std.mem.Allocator, override: ?[]const u8) !Place {
        const dir = if (override) |o|
            try arena.dupeSentinel(u8, o, 0)
        else dir: {
            const home = c.getenv("HOME") orelse return error.NoHome;
            const base = try std.fmt.allocPrintSentinel(arena, "{s}/.archipel-remote", .{home}, 0);
            const run = try std.fmt.allocPrintSentinel(arena, "{s}/run", .{base}, 0);
            if (run.len + 1 + max_id >= max_path)
                break :dir try std.fmt.allocPrintSentinel(arena, "/tmp/archipel-{d}", .{c.getuid()}, 0);
            _ = c.mkdir(base, 0o700);
            break :dir run;
        };
        if (dir.len + 1 + max_id >= max_path) return error.PathTooLong;
        _ = c.mkdir(dir, 0o700);
        try checkOwner(dir);
        return .{ .dir = dir };
    }

    /// Someone else could have created the folder first, above all in /tmp,
    /// and would then own every terminal started in it. O_NOFOLLOW turns a
    /// planted symlink into an error.
    fn checkOwner(dir: [:0]const u8) !void {
        const fd = c.open(dir, c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
        if (fd < 0) return error.UnsafeFolder;
        defer sys.close(fd);
        const info = try stat(fd);
        if (info.uid != c.getuid()) return error.UnsafeFolder;
        if (info.mode & 0o077 != 0) return error.UnsafeFolder;
    }

    const Info = struct { uid: u32, mode: u32 };

    fn stat(fd: sys.fd_t) !Info {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var stx: linux.Statx = undefined;
            const empty: [*:0]const u8 = "";
            if (linux.errno(linux.statx(fd, empty, linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &stx)) != .SUCCESS)
                return error.UnsafeFolder;
            return .{ .uid = stx.uid, .mode = stx.mode };
        }
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0) return error.UnsafeFolder;
        return .{ .uid = st.uid, .mode = st.mode };
    }

    fn address(self: Place, id: []const u8) !Address {
        std.debug.assert(validId(id));
        var addr: Address = std.mem.zeroes(Address);
        addr.family = c.AF.UNIX;
        _ = std.fmt.bufPrintSentinel(&addr.path, "{s}/{s}", .{ self.dir, id }, 0) catch return error.PathTooLong;
        return addr;
    }

    fn newSocket() !sys.fd_t {
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        sys.cloexec(fd);
        return fd;
    }

    pub fn connect(self: Place, id: []const u8) !sys.fd_t {
        const addr = try self.address(id);
        const fd = try newSocket();
        errdefer sys.close(fd);
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(Address)) != 0) return switch (sys.errno()) {
            .NOENT => error.NoSuchSession,
            .CONNREFUSED => error.StaleSession,
            else => error.ConnectFailed,
        };
        sys.nonblock(fd);
        return fd;
    }

    /// Creating a session and clearing dead sockets both look first and act
    /// second. The lock keeps one bridge from deleting what another one is
    /// just creating.
    fn guard(self: Place) !sys.fd_t {
        var buf: [max_path + 8]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/.lock", .{self.dir}, 0);
        const fd = c.open(path, c.O{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.LockFailed;
        sys.lock(fd);
        return fd;
    }

    pub fn listen(self: Place, id: []const u8) !sys.fd_t {
        const held = try self.guard();
        defer sys.close(held);
        if (self.connect(id)) |fd| {
            sys.close(fd);
            return error.SessionExists;
        } else |err| switch (err) {
            error.NoSuchSession => {},
            error.StaleSession => self.remove(id),
            else => return err,
        }
        const addr = try self.address(id);
        const fd = try newSocket();
        errdefer sys.close(fd);
        const old = c.umask(0o177);
        defer _ = c.umask(old);
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(Address)) != 0) return error.BindFailed;
        if (c.listen(fd, 16) != 0) return error.BindFailed;
        sys.nonblock(fd);
        return fd;
    }

    pub fn remove(self: Place, id: []const u8) void {
        const addr = self.address(id) catch return;
        _ = c.unlink(@ptrCast(&addr.path));
    }

    /// A crash or a reboot leaves the socket file behind with nobody
    /// listening. Only a refused connection proves that.
    pub fn removeIfStale(self: Place, id: []const u8) void {
        const held = self.guard() catch return;
        defer sys.close(held);
        if (self.connect(id)) |fd| sys.close(fd) else |err| {
            if (err == error.StaleSession) self.remove(id);
        }
    }

    pub fn ids(self: Place, arena: std.mem.Allocator) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        const dir = c.opendir(self.dir) orelse return error.UnsafeFolder;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |entry| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            if (validId(name)) try found.append(arena, try arena.dupe(u8, name));
        }
        return found.items;
    }
};

test validId {
    try std.testing.expect(validId("3f2a-9c"));
    for ([_][]const u8{ "", ".", "..", "a/b", "A", ".lock", "a" ++ "0123456789012345678901234567890123456789" }) |bad|
        try std.testing.expect(!validId(bad));
}
