//! Which of some ports are listened on here, and by which sessions. Asked every
//! few seconds while a terminal shows an address, so it stops as early as it
//! can, and has a deadline: every terminal waits while this runs.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const forward = @import("forward.zig");
const place_mod = @import("place.zig");
const Allocator = std.mem.Allocator;
const c = std.c;
const is_linux = builtin.os.tag == .linux;

pub const max_ports = 64;
const max_owners = 8;
/// For machines with very many processes. What is not found until then has no
/// owner, as if it belonged to no session.
const patience = 100;
/// The name of this program, as the system keeps it.
const program = "archipel-remote";

pub const Port = struct {
    port: u16,
    /// Ids of the sessions whose programs listen on it. Empty for a server that
    /// no session started, such as one in a container.
    owners: []const []const u8 = &.{},
};

/// The ones of `asked` that a connection to loopback would reach.
pub fn find(arena: Allocator, asked: []const u16, with_owners: bool, dir: []const u8) ![]const Port {
    if (asked.len > max_ports) return error.TooManyPorts;
    var found: std.ArrayList(Port) = .empty;
    var sockets: std.ArrayList(Socket) = .empty;
    const is_known = is_linux and try readTable(arena, "/proc/net/tcp", asked, &sockets);
    if (is_known) _ = try readTable(arena, "/proc/net/tcp6", asked, &sockets);
    for (asked, 0..) |port, i| {
        if (port == 0 or std.mem.findScalar(u16, asked[0..i], port) != null) continue;
        const listens = if (is_known) for (sockets.items) |s| {
            if (s.port == port) break true;
        } else false else forward.answers(port);
        if (listens) try found.append(arena, .{ .port = port });
    }
    if (!with_owners or found.items.len == 0) return found.items;

    const deadline = sys.now() + patience;
    var holders: std.ArrayList(Holder) = .empty;
    if (is_linux) try holdersOnLinux(arena, sockets.items, deadline, &holders) else try holdersOnMac(arena, found.items, deadline, &holders);
    for (found.items) |*port| {
        var owners: std.ArrayList([]const u8) = .empty;
        for (holders.items) |holder| {
            if (holder.port != port.port or owners.items.len == max_owners) continue;
            const id = try sessionOf(arena, holder.pid, dir) orelse continue;
            for (owners.items) |known| {
                if (std.mem.eql(u8, known, id)) break;
            } else try owners.append(arena, id);
        }
        port.owners = owners.items;
    }
    return found.items;
}

const Socket = struct { port: u16, inode: u64 };
const Holder = struct { port: u16, pid: sys.pid_t };

// MARK: Sockets

/// False when there is no such table, as in some sandboxes.
fn readTable(arena: Allocator, path: [*:0]const u8, asked: []const u16, into: *std.ArrayList(Socket)) !bool {
    const fd = c.open(path, c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return false;
    defer sys.close(fd);
    var text: std.ArrayList(u8) = .empty;
    var is_first = true;
    while (true) {
        try text.ensureUnusedCapacity(arena, 16 * 1024);
        const n = sys.read(fd, text.unusedCapacitySlice()) catch 0;
        text.items.len += n;
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, text.items, start, '\n')) |end| : (start = end + 1) {
            defer is_first = false;
            if (is_first) continue;
            const socket = parseLine(text.items[start..end]) catch return true;
            const s = socket orelse continue;
            if (std.mem.findScalar(u16, asked, s.port) != null) try into.append(arena, s);
        }
        if (n == 0) return true;
        const rest = text.items.len - start;
        std.mem.copyForwards(u8, text.items[0..rest], text.items[start..]);
        text.items.len = rest;
    }
}

/// Null for a listener that loopback does not reach. The kernel puts listeners
/// first, so the first line about anything else ends the search, and thousands
/// of open connections cost nothing.
fn parseLine(line: []const u8) error{NoMoreListeners}!?Socket {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    _ = words.next();
    const local = words.next() orelse return null;
    _ = words.next();
    if (!std.mem.eql(u8, words.next() orelse return null, "0A")) return error.NoMoreListeners;
    for (0..5) |_| _ = words.next();
    const inode = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
    const colon = std.mem.findScalar(u8, local, ':') orelse return null;
    const port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return null;
    // Each four bytes of the address are written as one little endian number.
    for ([_][]const u8{
        "00000000",                         "0100007F",
        "00000000000000000000000000000000", "00000000000000000000000001000000",
        "0000000000000000FFFF000000000000", "0000000000000000FFFF00000100007F",
    }) |reachable| if (std.mem.eql(u8, local[0..colon], reachable)) return .{ .port = port, .inode = inode };
    return null;
}

fn holdersOnLinux(arena: Allocator, sockets: []const Socket, deadline: i64, into: *std.ArrayList(Holder)) !void {
    const linux = std.os.linux;
    const proc = c.open("/proc", c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (proc < 0) return;
    defer sys.close(proc);
    var pids: [8 * 1024]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(proc, &pids, pids.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return;
        var entries: Entries = .{ .bytes = pids[0..n] };
        while (entries.next()) |name| {
            const pid = std.fmt.parseInt(sys.pid_t, name, 10) catch continue;
            if (sys.now() >= deadline) return;
            var path: [64]u8 = undefined;
            // Refused at once for other users' processes.
            const fds = c.open(try std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd", .{pid}, 0), c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
            if (fds < 0) continue;
            defer sys.close(fds);
            var buf: [4 * 1024]u8 align(8) = undefined;
            while (true) {
                const m = linux.getdents64(fds, &buf, buf.len);
                if (linux.errno(m) != .SUCCESS or m == 0) break;
                var open: Entries = .{ .bytes = buf[0..m] };
                while (open.next()) |entry| {
                    var target: [64]u8 = undefined;
                    const len = c.readlinkat(fds, entry.ptr, &target, target.len);
                    if (len <= 0) continue;
                    const inode = socketInode(target[0..@intCast(len)]) orelse continue;
                    for (sockets) |s| if (s.inode == inode) try into.append(arena, .{ .port = s.port, .pid = pid });
                }
            }
        }
    }
}

const Entries = struct {
    bytes: []const u8,

    fn next(self: *Entries) ?[:0]const u8 {
        const name_at = 19;
        if (self.bytes.len <= name_at) return null;
        const len = std.mem.readInt(u16, self.bytes[16..18], .native);
        if (len <= name_at or len > self.bytes.len) return null;
        defer self.bytes = self.bytes[len..];
        return std.mem.span(@as([*:0]const u8, @ptrCast(self.bytes.ptr + name_at)));
    }
};

fn socketInode(link: []const u8) ?u64 {
    const start = "socket:[";
    if (!std.mem.startsWith(u8, link, start) or link[link.len - 1] != ']') return null;
    return std.fmt.parseInt(u64, link[start.len .. link.len - 1], 10) catch null;
}

// MARK: Processes on a Mac

extern "c" fn proc_listpids(kind: u32, info: u32, buf: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buf: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pidfdinfo(pid: c_int, fd: c_int, flavor: c_int, buf: ?*anyopaque, size: c_int) c_int;

/// Sizes and offsets of the structs in <sys/proc_info.h>, the same on both
/// architectures. Written out here because std does not have them.
const mac = struct {
    const uid_only = 4;
    const list_fds = 1;
    const bsd_info = 3;
    const socket_info = 3;
    const Fd = extern struct { fd: i32, kind: u32 };
    const socket_kind = 2;

    const socket_size = 792;
    const kind_at = 256;
    const kind_tcp = 2;
    const port_at = 268;
    const family_at = 288;
    const address_at = 312;
    const state_at = 344;
    const state_listen = 1;

    const bsd_size = 136;
    const parent_at = 16;
    const name_at = 48;
    const name_len = 16;
};

fn holdersOnMac(arena: Allocator, ports: []const Port, deadline: i64, into: *std.ArrayList(Holder)) !void {
    const pids = try arena.alloc(c_int, 8192);
    const bytes = proc_listpids(mac.uid_only, c.getuid(), pids.ptr, @intCast(pids.len * @sizeOf(c_int)));
    if (bytes <= 0) return;
    const fds = try arena.alloc(mac.Fd, 4096);
    for (pids[0 .. @as(usize, @intCast(bytes)) / @sizeOf(c_int)]) |pid| {
        if (sys.now() >= deadline) return;
        const size = proc_pidinfo(pid, mac.list_fds, 0, fds.ptr, @intCast(fds.len * @sizeOf(mac.Fd)));
        if (size <= 0) continue;
        for (fds[0 .. @as(usize, @intCast(size)) / @sizeOf(mac.Fd)]) |fd| {
            if (fd.kind != mac.socket_kind) continue;
            var info: [mac.socket_size]u8 align(8) = undefined;
            if (proc_pidfdinfo(pid, fd.fd, mac.socket_info, &info, info.len) != info.len) continue;
            const port = listeningPort(&info) orelse continue;
            for (ports) |p| if (p.port == port) try into.append(arena, .{ .port = port, .pid = pid });
        }
    }
}

fn listeningPort(info: *const [mac.socket_size]u8) ?u16 {
    if (std.mem.readInt(i32, info[mac.kind_at..][0..4], .native) != mac.kind_tcp) return null;
    if (std.mem.readInt(i32, info[mac.state_at..][0..4], .native) != mac.state_listen) return null;
    const addr = info[mac.address_at..][0..16];
    const is_v4 = info[mac.family_at] & 1 != 0;
    const reachable = if (is_v4)
        std.mem.allEqual(u8, addr[12..], 0) or std.mem.eql(u8, addr[12..], &.{ 127, 0, 0, 1 })
    else
        std.mem.allEqual(u8, addr[0..15], 0) and addr[15] <= 1;
    return if (reachable) std.mem.readInt(u16, info[mac.port_at..][0..2], .big) else null;
}

// MARK: Sessions

/// The session a process belongs to: the nearest process above it that is one
/// of ours. Going by the family tree leaves out what cut itself loose, such as
/// a tmux server, whose programs do not belong to the terminal it was started in.
fn sessionOf(arena: Allocator, start: sys.pid_t, dir: []const u8) !?[]const u8 {
    var pid = start;
    for (0..64) |_| {
        const process = about(pid) orelse return null;
        if (std.mem.eql(u8, process.name(), program)) return sessionId(try arguments(arena, pid), dir);
        if (process.parent <= 1) return null;
        pid = process.parent;
    }
    return null;
}

/// What `bridge.create` starts sessions with. Null for one from before it named
/// the session.
fn sessionId(args: []const u8, dir: []const u8) ?[]const u8 {
    var words = std.mem.splitScalar(u8, args, 0);
    _ = words.next();
    if (!std.mem.eql(u8, words.next() orelse "", "session")) return null;
    var id: ?[]const u8 = null;
    var is_here = false;
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "--dir")) is_here = std.mem.eql(u8, words.next() orelse "", dir);
        if (std.mem.eql(u8, word, "--id")) id = words.next();
    }
    const found = id orelse return null;
    return if (is_here and place_mod.validId(found)) found else null;
}

const Process = struct {
    parent: sys.pid_t,
    buf: [16]u8 = @splat(0),

    fn name(self: *const Process) []const u8 {
        return std.mem.sliceTo(&self.buf, 0);
    }
};

fn about(pid: sys.pid_t) ?Process {
    if (is_linux) {
        var path: [64]u8 = undefined;
        var buf: [1024]u8 = undefined;
        return parseStat(readFile(std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch return null, &buf) orelse return null);
    }
    var info: [mac.bsd_size]u8 align(8) = undefined;
    if (proc_pidinfo(pid, mac.bsd_info, 0, &info, info.len) != info.len) return null;
    var result: Process = .{ .parent = std.mem.readInt(i32, info[mac.parent_at..][0..4], .native) };
    @memcpy(&result.buf, info[mac.name_at..][0..mac.name_len]);
    return result;
}

/// `12 (name) S 1 ...`, where the name can contain anything, even `) S 1`.
fn parseStat(text: []const u8) ?Process {
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    if (close < open) return null;
    var words = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    _ = words.next();
    var result: Process = .{ .parent = std.fmt.parseInt(sys.pid_t, words.next() orelse return null, 10) catch return null };
    const process_name = text[open + 1 .. close];
    const len = @min(process_name.len, result.buf.len);
    @memcpy(result.buf[0..len], process_name[0..len]);
    return result;
}

/// Separated by zeros. Only what a session's fit in.
fn arguments(arena: Allocator, pid: sys.pid_t) ![]const u8 {
    if (is_linux) {
        var path: [64]u8 = undefined;
        return readFile(try std.fmt.bufPrintSentinel(&path, "/proc/{d}/cmdline", .{pid}, 0), try arena.alloc(u8, 4096)) orelse "";
    }
    // KERN_PROCARGS2: the count, the path, zeros, and then the arguments
    // followed by the environment. It fails for a buffer that is too small.
    const buf = try arena.alloc(u8, 1024 * 1024);
    var len = buf.len;
    if (c.sysctl(&.{ 1, 49, pid }, 3, buf.ptr, &len, null, 0) != 0 or len < 4) return "";
    return macArguments(buf[0..len]);
}

fn macArguments(bytes: []const u8) []const u8 {
    const count = std.mem.readInt(u32, bytes[0..4], .native);
    var at = std.mem.findScalarPos(u8, bytes, 4, 0) orelse return "";
    while (at < bytes.len and bytes[at] == 0) at += 1;
    const start = at;
    for (0..count) |_| at = (std.mem.findScalarPos(u8, bytes, at, 0) orelse return "") + 1;
    return bytes[start..at];
}

fn readFile(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = c.open(path, c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer sys.close(fd);
    return buf[0..sys.read(fd, buf) catch return null];
}

const testing = std.testing;

test "lines of the table of sockets" {
    const tail = " 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 48213 1 0000000000000000 100 0 0 10 0";
    try testing.expectEqual(Socket{ .port = 5173, .inode = 48213 }, (try parseLine("   0: 0100007F:1435" ++ tail)).?);
    try testing.expectEqual(3000, (try parseLine("   1: 00000000:0BB8" ++ tail)).?.port);
    const tail6 = " 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 7 1 0";
    try testing.expectEqual(5173, (try parseLine("   0: 00000000000000000000000001000000:1435" ++ tail6)).?.port);
    try testing.expectEqual(5173, (try parseLine("   0: 00000000000000000000000000000000:1435" ++ tail6)).?.port);
    // Only for the network, so nothing a connection to loopback would reach.
    try testing.expectEqual(null, try parseLine("   2: 0502A8C0:1435" ++ tail));
    try testing.expectError(error.NoMoreListeners, parseLine("   3: 0100007F:1435 0100007F:C350 01 00000000:00000000 00:00000000 00000000  1000        0 9 1 0"));
    try testing.expectEqual(null, try parseLine("garbage"));
}

test "a process name can not pose as something else" {
    const p = parseStat("12 (a) S 1 (b) R 77 12 12 0").?;
    try testing.expectEqual(77, p.parent);
    try testing.expectEqualStrings("a) S 1 (b", p.name());
    try testing.expectEqualStrings(program, parseStat("5 (archipel-remote) S 1 5").?.name());
}

test "the session is read from its own arguments" {
    try testing.expectEqualStrings("ab-1", sessionId("archipel-remote\x00session\x00--dir\x00/run\x00--id\x00ab-1\x00", "/run").?);
    try testing.expectEqual(null, sessionId("archipel-remote\x00session\x00--dir\x00/run\x00", "/run"));
    try testing.expectEqual(null, sessionId("archipel-remote\x00session\x00--dir\x00/other\x00--id\x00ab-1\x00", "/run"));
    try testing.expectEqual(null, sessionId("archipel-remote\x00bridge\x00--dir\x00/run\x00--id\x00ab-1\x00", "/run"));
    try testing.expectEqual(null, sessionId("archipel-remote\x00session\x00--dir\x00/run\x00--id\x00../x\x00", "/run"));
}

test "finds the port and the process that listens" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]forward.Host{ .v4, .v6 }) |host| {
        const server, const port = try forward.listenForTest(host);
        const found = try find(arena, &.{ port, port, 0 }, true, "/run");
        try testing.expectEqual(1, found.len);
        try testing.expectEqual(port, found[0].port);
        try testing.expectEqual(0, found[0].owners.len);

        var holders: std.ArrayList(Holder) = .empty;
        var sockets: std.ArrayList(Socket) = .empty;
        if (is_linux) {
            for ([_][*:0]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |table| _ = try readTable(arena, table, &.{port}, &sockets);
            try holdersOnLinux(arena, sockets.items, sys.now() + 5000, &holders);
        } else try holdersOnMac(arena, found, sys.now() + 5000, &holders);
        try testing.expect(holders.items.len > 0);
        for (holders.items) |holder| try testing.expectEqual(c.getpid(), holder.pid);
        sys.close(server);
        try testing.expectEqual(0, (try find(arena, &.{port}, true, "/run")).len);
    }
    try testing.expectError(error.TooManyPorts, find(arena, &@as([max_ports + 1]u16, @splat(1)), false, "/run"));
}

test "reads the arguments of a process" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const args = try arguments(arena_state.allocator(), c.getpid());
    try testing.expect(args.len > 1 and args[args.len - 1] == 0);
    try testing.expect(about(c.getpid()).?.parent == c.getppid());
}
