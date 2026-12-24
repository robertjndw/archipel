//! Where session sockets live, and who may use them.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const c = std.c;

const Address = c.sockaddr.un;
/// 104 on macOS, 108 on Linux, including the terminating zero.
const max_path = @typeInfo(@FieldType(Address, "path")).array.len;
pub const max_id = 40;
/// What the socket for reports adds to the name. Not valid in an id, so it is
/// never taken for a session.
const reports_suffix = ".r";
const max_name = max_id + reports_suffix.len;
/// What the file that proves a session alive adds to the name. Not valid in an
/// id, so it is never taken for a session.
const life_suffix = ".l";

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id) return false;
    for (id) |ch| switch (ch) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

fn newSocket() !sys.fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    sys.cloexec(fd);
    return fd;
}

/// Connects a hook to the socket for reports. Neither this nor a write to it
/// takes longer than a second each.
pub fn dial(path: []const u8) !sys.fd_t {
    var addr: Address = std.mem.zeroes(Address);
    addr.family = c.AF.UNIX;
    if (path.len >= max_path) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    const fd = try newSocket();
    errdefer sys.close(fd);
    const limit: c.timeval = .{ .sec = 1, .usec = 0 };
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &limit, @sizeOf(c.timeval));
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(Address)) != 0) return error.ConnectFailed;
    return fd;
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
            if (run.len + 1 + max_name >= max_path)
                break :dir try std.fmt.allocPrintSentinel(arena, "/tmp/archipel-{d}", .{c.getuid()}, 0);
            _ = c.mkdir(base, 0o700);
            break :dir run;
        };
        if (dir.len + 1 + max_name >= max_path) return error.PathTooLong;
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

    fn address(self: Place, id: []const u8, suffix: []const u8) !Address {
        std.debug.assert(validId(id));
        var addr: Address = std.mem.zeroes(Address);
        addr.family = c.AF.UNIX;
        _ = std.fmt.bufPrintSentinel(&addr.path, "{s}/{s}{s}", .{ self.dir, id, suffix }, 0) catch return error.PathTooLong;
        return addr;
    }

    pub fn reportsPath(self: Place, arena: std.mem.Allocator, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ self.dir, id, reports_suffix });
    }

    /// Never waits. A session that is suspended or stuck accepts nothing, and
    /// once its queue is full, Linux would hold up everyone else who asks.
    pub fn connect(self: Place, id: []const u8) !sys.fd_t {
        const addr = try self.address(id, "");
        const fd = try newSocket();
        errdefer sys.close(fd);
        sys.nonblock(fd);
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(Address)) != 0) return switch (sys.errno()) {
            .NOENT => error.NoSuchSession,
            .AGAIN => error.SessionBusy,
            .CONNREFUSED => if (self.isAlive(id)) error.SessionBusy else error.StaleSession,
            else => error.ConnectFailed,
        };
        return fd;
    }

    /// A refused connection does not tell: macOS also refuses one the queue
    /// has no room for. The lock goes away only with the process.
    fn isAlive(self: Place, id: []const u8) bool {
        var buf: [max_path + 8]u8 = undefined;
        const fd = c.open(self.lifePath(&buf, id) catch return false, c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return false;
        defer sys.close(fd);
        // Shared, so two who look at the same time don't take each other for it.
        return sys.isLocked(fd);
    }

    fn lifePath(self: Place, buf: []u8, id: []const u8) ![:0]const u8 {
        std.debug.assert(validId(id));
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}", .{ self.dir, id, life_suffix }, 0);
    }

    /// Always a new file: a session that has given up the name may still hold
    /// the lock on the old one.
    fn lockLife(self: Place, id: []const u8) !sys.fd_t {
        var buf: [max_path + 8]u8 = undefined;
        const fd = c.open(try self.lifePath(&buf, id), c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.LockFailed;
        sys.lock(fd);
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

    /// Reports get a socket of their own. Programs in the session learn its path,
    /// and whoever connects there can do nothing but leave one.
    /// The session keeps all three open until it ends. `life` is never read or
    /// written, only locked.
    pub const Listeners = struct { session: sys.fd_t, reports: sys.fd_t, life: sys.fd_t };

    pub fn listen(self: Place, id: []const u8) !Listeners {
        const held = try self.guard();
        defer sys.close(held);
        if (self.connect(id)) |fd| {
            sys.close(fd);
            return error.SessionExists;
        } else |err| switch (err) {
            error.SessionBusy => return error.SessionExists,
            error.NoSuchSession, error.StaleSession => self.remove(id),
            else => return err,
        }
        errdefer self.remove(id);
        // Before there is a socket, so none is ever seen without the lock.
        const life = try self.lockLife(id);
        errdefer sys.close(life);
        const old = c.umask(0o177);
        defer _ = c.umask(old);
        const session = try bind(try self.address(id, ""), 16);
        errdefer sys.close(session);
        // macOS refuses a connection the queue has no room for, and an agent
        // can run dozens of hooks at once.
        return .{ .session = session, .reports = try bind(try self.address(id, reports_suffix), 128), .life = life };
    }

    fn bind(addr: Address, backlog: c_uint) !sys.fd_t {
        const fd = try newSocket();
        errdefer sys.close(fd);
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(Address)) != 0) return error.BindFailed;
        if (c.listen(fd, backlog) != 0) return error.BindFailed;
        sys.nonblock(fd);
        return fd;
    }

    /// For the session itself, while the name is still its own.
    pub fn giveUp(self: Place, id: []const u8) void {
        const held = self.guard() catch null;
        defer if (held) |fd| sys.close(fd);
        self.remove(id);
    }

    /// Only with `guard` held.
    fn remove(self: Place, id: []const u8) void {
        var buf: [max_path + 8]u8 = undefined;
        if (self.lifePath(&buf, id)) |path| _ = c.unlink(path) else |_| {}
        // The session's own last. As long as it is there, the other one is found.
        for ([_][]const u8{ reports_suffix, "" }) |suffix| {
            const addr = self.address(id, suffix) catch return;
            _ = c.unlink(@ptrCast(&addr.path));
        }
    }

    /// A crash or a reboot leaves the files behind with nobody listening.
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

const testing = std.testing;

pub const TestPlace = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    place: Place,

    pub fn open(self: *TestPlace) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        const dir = try std.fmt.allocPrint(self.arena.allocator(), ".zig-cache/tmp/{s}/run", .{self.tmp.sub_path});
        self.place = try .open(self.arena.allocator(), dir);
    }

    pub fn close(self: *TestPlace) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn has(self: *TestPlace, name: []const u8) !bool {
        const path = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/{s}", .{ self.place.dir, name }, 0);
        return c.access(path, 0) == 0;
    }

    /// Connects until the session, which accepts nothing, has no more room.
    pub fn crowd(self: *TestPlace, id: []const u8) !void {
        for (0..1000) |_| sys.close(self.place.connect(id) catch |err| return testing.expectEqual(error.SessionBusy, err));
        return error.NeverFull;
    }
};

test "a session that does not accept neither blocks nor counts as dead" {
    var t: TestPlace = undefined;
    try t.open();
    defer t.close();
    const listeners = try t.place.listen("a");
    try t.crowd("a");
    t.place.removeIfStale("a");
    try testing.expect(try t.has("a"));
    try testing.expectError(error.SessionBusy, t.place.connect("a"));
    try testing.expectError(error.SessionExists, t.place.listen("a"));

    // It died without cleaning up.
    sys.close(listeners.session);
    try testing.expectError(error.SessionBusy, t.place.connect("a"));
    sys.close(listeners.life);
    sys.close(listeners.reports);
    try testing.expectError(error.StaleSession, t.place.connect("a"));
    t.place.removeIfStale("a");
    try testing.expect(!try t.has("a"));
    try testing.expect(!try t.has("a.l"));
    try testing.expectError(error.NoSuchSession, t.place.connect("a"));
}

test "a name can be used again while the session that had it winds down" {
    var t: TestPlace = undefined;
    try t.open();
    defer t.close();
    const old = try t.place.listen("a");
    t.place.giveUp("a");
    const new = try t.place.listen("a");
    defer sys.close(new.session);
    defer sys.close(new.life);
    defer sys.close(new.reports);
    sys.close(old.session);
    sys.close(old.life);
    sys.close(old.reports);
    try t.crowd("a");
    const ids = try t.place.ids(t.arena.allocator());
    try testing.expectEqual(1, ids.len);
    try testing.expectEqualStrings("a", ids[0]);
}
