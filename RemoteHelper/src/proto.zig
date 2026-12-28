//! The JSON that opens, describes and ends channels. Everything frequent is
//! binary and lives in frame.zig.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const vt = @import("vt.zig");
const hook = @import("hook.zig");
const Allocator = std.mem.Allocator;

/// Raised only for changes an older peer could not simply ignore. Sessions
/// outlive helper upgrades, so each one says in `list` which it speaks.
pub const version = 1;

/// Sent before the first frame. A shell startup file that prints something
/// puts it in front of our output, and the client skips to these bytes.
pub const preamble = "\x00ARCHIPEL-REMOTE\x01\n";

pub const Kind = enum { terminal, stdio };

/// Null removes a variable.
pub const Env = std.json.ArrayHashMap(?[]const u8);

pub const Hello = struct {
    proto: u32,
    /// The client promises to send something at least this often. A Mac that
    /// went to sleep leaves a connection that looks alive for hours, and
    /// until the bridge gives up, the session waits for it.
    idle_timeout_ms: u32 = 20_000,
};

pub const HelloOk = struct {
    proto: u32 = version,
    version: []const u8,
    os: []const u8,
    arch: []const u8,
    home: []const u8,
    shell: []const u8,
    max_payload: u32,
    /// Path of `archipel-hook`, the same for every version of the helper. Null
    /// when it is not there.
    hook: ?[]const u8 = null,
    /// Knows `dial` and `ports`. An older helper skips them without an answer.
    ports: bool = true,
};

pub const Create = struct {
    /// Chosen by the client. When the connection dies before the answer
    /// arrives, it can ask again and learns that the session exists.
    id: []const u8,
    kind: Kind,
    /// Null starts the user's login shell.
    argv: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    env: Env = .{},
    size: vt.Size = .{ .cols = 80, .rows = 24 },
    theme: vt.Theme = .{},
    scrollback: u32 = 10_000,
    /// Unconfirmed output a stdio session holds before its agent has to wait.
    buffer: u32 = 16 * 1024 * 1024,
    /// Belongs to the client and comes back in `list`.
    meta: []const u8 = "",
};

pub const Attach = struct {
    id: []const u8,
    window: u32,
    size: ?vt.Size = null,
    theme: ?vt.Theme = null,
    /// The first byte of output the client does not have. For a terminal zero
    /// asks for the screen, which also comes when too much was missed.
    resume_from: u64 = 0,
};

pub const AttachOk = struct {
    kind: Kind,
    /// Input bytes the client may send right away.
    window: u32,
    /// Terminal only. How much of what comes first draws the screen anew. Zero
    /// when the output goes on from `resume_from` instead.
    screen: ?u64 = null,
    /// Input is safely here up to this offset. The client sends again whatever
    /// it has after it. One that never typed here before counts on from it.
    in_next: u64 = 0,
    /// For a terminal, where the output goes on after `screen`.
    out_end: u64 = 0,
};

pub const Exec = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: Env = .{},
    window: u32,
};

pub const Kill = struct {
    id: []const u8,
    /// Leaves an agent no time to end by itself after its input closed.
    now: bool = false,
};

pub const Dial = struct {
    port: u16,
    /// `127.0.0.1` or `::1`, tried first. The other one comes second.
    host: []const u8 = "127.0.0.1",
    window: u32,
};

pub const Ports = struct {
    ports: []const u16,
    /// Costs a look at every process, so only asked while it matters.
    owners: bool = false,
};

pub const Exit = struct {
    code: ?u8 = null,
    signal: ?u8 = null,
    out_end: u64 = 0,

    pub fn from(exit: sys.Exit, out_end: u64) Exit {
        return switch (exit) {
            .code => |c| .{ .code = c, .out_end = out_end },
            .signal => |s| .{ .signal = s, .out_end = out_end },
        };
    }
};

pub const Info = struct {
    id: []const u8,
    proto: u32 = version,
    version: []const u8,
    kind: Kind,
    running: bool,
    attached: bool,
    pid: i32,
    created: i64,
    code: ?u8 = null,
    signal: ?u8 = null,
    title: []const u8 = "",
    pwd: []const u8 = "",
    cols: u16 = 0,
    rows: u16 = 0,
    out_end: u64 = 0,
    out_held: u64 = 0,
    /// The agent is waiting because the buffer is full.
    blocked: bool = false,
    /// Not yet confirmed.
    reports: u32 = 0,
    meta: []const u8 = "",
};

pub const Failure = struct { code: []const u8, message: []const u8 = "" };
pub const Detached = struct { reason: []const u8 };

pub fn parse(comptime T: type, arena: Allocator, bytes: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn encode(arena: Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false });
}

const locale_variables = [_][]const u8{ "LANG", "LC_ALL", "LC_CTYPE" };
const utf8_locale = if (builtin.os.tag == .linux) "C.UTF-8" else "UTF-8";

/// Turns a request into what exec wants. No shell takes part, so nothing in
/// an argument can turn into a command. `reports` is where its hooks can reach
/// the session, and nothing else can set that: a helper started inside of a
/// session would pass on the outer one's, and the reports would go there.
///
/// Some machines set no locale for a login without a terminal, and programs in a
/// session then print question marks for anything but ASCII. We only set the
/// character set: startup files that load the system's locale skip that when they
/// find a LANG.
pub fn command(arena: Allocator, argv: ?[]const []const u8, cwd: ?[]const u8, env: Env, terminal: bool, reports: ?[]const u8) !sys.Command {
    var vars: std.ArrayList(?[*:0]const u8) = .empty;
    var has_term = false;
    var has_locale = for (locale_variables) |name| {
        if (env.map.contains(name)) break true;
    } else false;
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const text = std.mem.span(entry);
        const name = text[0 .. std.mem.findScalar(u8, text, '=') orelse text.len];
        if (env.map.contains(name) or std.mem.eql(u8, name, hook.variable)) continue;
        // sshd sets no TERM without a pty of its own.
        if (std.mem.eql(u8, name, "TERM")) if (terminal) continue else {
            has_term = true;
        };
        for (locale_variables) |variable| if (std.mem.eql(u8, name, variable) and text.len > name.len + 1) {
            has_locale = true;
        };
        try vars.append(arena, entry);
    }
    var it = env.map.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len == 0 or std.mem.findAny(u8, name, "=\x00") != null) return error.InvalidEnvironment;
        if (std.mem.eql(u8, name, hook.variable)) continue;
        const value = entry.value_ptr.* orelse continue;
        if (std.mem.eql(u8, name, "TERM")) has_term = true;
        try vars.append(arena, try joinZ(arena, &.{ name, "=", value }));
    }
    if (reports) |path| try vars.append(arena, try joinZ(arena, &.{ hook.variable, "=", path }));
    if (terminal and !has_term) try vars.append(arena, "TERM=xterm-256color");
    if (reports != null and !has_locale) try vars.append(arena, "LC_CTYPE=" ++ utf8_locale);

    var result: sys.Command = .{
        .argv = undefined,
        .env = try arena.dupeSentinel(?[*:0]const u8, vars.items, null),
        .cwd = if (cwd) |dir| try joinZ(arena, &.{dir}) else std.c.getenv("HOME"),
    };
    if (argv) |list| {
        if (list.len == 0) return error.InvalidArguments;
        const args = try arena.allocSentinel(?[*:0]const u8, list.len, null);
        for (list, args) |from, *to| to.* = try joinZ(arena, &.{from});
        result.argv = args;
    } else {
        const shell: [*:0]const u8 = std.c.getenv("SHELL") orelse "/bin/sh";
        const args = try arena.allocSentinel(?[*:0]const u8, 1, null);
        // A leading dash is how a shell learns that it is a login shell.
        args[0] = try joinZ(arena, &.{ "-", std.fs.path.basename(std.mem.span(shell)) });
        result.argv = args;
        result.file = shell;
    }
    return result;
}

/// C strings end at the first zero. Cutting an argument short there would run
/// something other than what was asked for.
fn joinZ(arena: Allocator, parts: []const []const u8) ![*:0]const u8 {
    for (parts) |part| if (std.mem.findScalar(u8, part, 0) != null) return error.InvalidArguments;
    return (try arena.dupeSentinel(u8, try std.mem.concat(arena, u8, parts), 0)).ptr;
}

test "arguments pass through untouched and zeros are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = try command(a, &.{ "echo", "$(rm -rf /); 'x' \"y\"" }, "/tmp", .{}, false, null);
    try std.testing.expectEqualStrings("$(rm -rf /); 'x' \"y\"", std.mem.span(cmd.argv[1].?));
    try std.testing.expectError(error.InvalidArguments, command(a, &.{"a\x00b"}, null, .{}, false, null));
    try std.testing.expectError(error.InvalidArguments, command(a, &.{}, null, .{}, false, null));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "where to report is the session's to say" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = setenv(hook.variable, "/outer", 1);
    defer _ = unsetenv(hook.variable);
    var env: Env = .{};
    for ([_]?[]const u8{ null, "/theirs" }) |asked| {
        if (asked) |value| try env.map.put(a, hook.variable, value);
        for ([_]?[]const u8{ null, "/ours" }) |reports| {
            const cmd = try command(a, &.{"x"}, null, env, true, reports);
            var found: ?[]const u8 = null;
            for (cmd.env) |entry| {
                const text = std.mem.span(entry.?);
                if (!std.mem.startsWith(u8, text, hook.variable ++ "=")) continue;
                try std.testing.expectEqual(null, found);
                found = text[hook.variable.len + 1 ..];
            }
            if (reports) |path| try std.testing.expectEqualStrings(path, found.?) else try std.testing.expectEqual(null, found);
        }
    }
}

test "a session gets a character set unless there is one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var before: [locale_variables.len]?[:0]const u8 = undefined;
    for (locale_variables, &before) |name, *old| {
        const z = try a.dupeSentinel(u8, name, 0);
        old.* = if (std.c.getenv(z)) |value| try a.dupeSentinel(u8, std.mem.span(value), 0) else null;
        _ = unsetenv(z);
    }
    defer for (locale_variables, before) |name, old| if (old) |value| {
        _ = setenv(a.dupeSentinel(u8, name, 0) catch continue, value, 1);
    };
    const ours = "LC_CTYPE=" ++ utf8_locale;
    const has = struct {
        fn has(cmd: sys.Command, wanted: []const u8) bool {
            return for (cmd.env) |entry| {
                if (std.mem.eql(u8, std.mem.span(entry.?), wanted)) break true;
            } else false;
        }
    }.has;
    for ([_]bool{ true, false }) |terminal| try std.testing.expect(has(try command(a, &.{"x"}, null, .{}, terminal, "/r"), ours));
    // What a command prints is read by the app, which asks for what it needs.
    try std.testing.expect(!has(try command(a, &.{"x"}, null, .{}, false, null), ours));
    var env: Env = .{};
    try env.map.put(a, "LC_ALL", "de_DE.UTF-8");
    try std.testing.expect(!has(try command(a, &.{"x"}, null, env, true, "/r"), ours));
    defer _ = unsetenv("LANG");
    _ = setenv("LANG", "", 1);
    try std.testing.expect(has(try command(a, &.{"x"}, null, .{}, true, "/r"), ours));
    _ = setenv("LANG", "de_DE.UTF-8", 1);
    try std.testing.expect(!has(try command(a, &.{"x"}, null, .{}, true, "/r"), ours));
}

test "unknown fields are ignored and missing ones get defaults" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c = try parse(Create, arena.allocator(),
        \\{"id":"a","kind":"stdio","argv":["cat"],"env":{"A":"1","B":null},"later":true}
    );
    try std.testing.expectEqual(.stdio, c.kind);
    try std.testing.expectEqual(10_000, c.scrollback);
    try std.testing.expect(c.env.map.get("B").? == null);
}
