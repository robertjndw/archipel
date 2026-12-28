//! `archipel-hook` on this machine: the same program under another name. Agents
//! run it for their hooks, and it leaves what they say with its session, which
//! passes it on to Archipel now or after the next reconnect.
//!
//!   archipel-hook                      Claude Code, payload on stdin
//!   archipel-hook statusline           Claude Code's status line, input on stdin
//!   archipel-hook codex-notify <json>  Codex
//!   archipel-hook event <source>       any agent, payload on stdin
//!
//! Behaves like Sources/archipel-hook/main.swift, which explains the agents'
//! side in more detail. Keep the two in step. As a hook it never prints, never
//! hangs and never fails: Claude reads what a hook prints and lets it say no
//! with its exit code.

const std = @import("std");
const sys = @import("sys.zig");
const place = @import("place.zig");
const reports = @import("reports.zig");
const toml = @import("toml.zig");
const c = std.c;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const program = "archipel-hook";
/// Where the session listens for reports. Set by the session for its program
/// and by nobody else.
pub const variable = "ARCHIPEL_REMOTE_REPORTS";

/// So that a crash can end as quietly as everything else.
pub var is_active = false;

pub fn isHook(argv0: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(argv0), program);
}

const Mode = union(enum) { claude, statusline, codex: []const u8, event: []const u8 };

fn mode(args: []const []const u8) Mode {
    const verb = if (args.len > 0) args[0] else "";
    if (std.mem.eql(u8, verb, "statusline")) return .statusline;
    if (args.len >= 2) {
        if (std.mem.eql(u8, verb, "codex-notify")) return .{ .codex = args[args.len - 1] };
        if (std.mem.eql(u8, verb, "event") and args[1].len > 0) return .{ .event = args[1] };
    }
    return .claude;
}

pub fn main(args: []const []const u8) noreturn {
    is_active = true;
    const what = mode(args);
    sys.exitQuietly();
    // The user's own status line gets more time, since it may run git.
    _ = c.alarm(if (what == .statusline) 5 else 2);
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    run(arena.allocator(), what) catch {};
    c._exit(0);
}

fn run(arena: Allocator, what: Mode) !void {
    switch (what) {
        .claude => try report(arena, "claude", try input(arena)),
        .event => |source| try report(arena, source, try input(arena)),
        .codex => |payload| {
            report(arena, "codex", payload) catch {};
            try runUserNotify(arena, payload);
        },
        .statusline => {
            const raw = try input(arena);
            const parsed = parse(arena, raw) catch null;
            if (parsed) |object| if (statusReport(arena, object) catch null) |text| send(arena, "claude-statusline", text) catch {};
            try runUserStatusLine(arena, raw, parsed);
        },
    }
}

fn report(arena: Allocator, source: []const u8, raw: []const u8) !void {
    try send(arena, source, try slimmed(arena, raw));
}

// MARK: What is reported

/// Deeper than any payload. The JSON writer calls itself for every level and
/// gives up at 256.
const max_depth = 128;
/// No payload comes near it, but an agent gone wrong must not fill the memory.
const max_input = 64 * 1024 * 1024;
const slim_above = 512 * 1024;

fn input(arena: Allocator) ![]const u8 {
    return readAll(arena, 0, max_input);
}

fn readAll(arena: Allocator, fd: sys.fd_t, limit: usize) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch |err| switch (err) {
            error.WouldBlock => {
                var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.IN, .revents = 0 }};
                sys.poll(&fds, null);
                continue;
            },
            error.Closed => return err,
        };
        if (n == 0) return bytes.items;
        if (bytes.items.len + n > limit) return error.TooLarge;
        try bytes.appendSlice(arena, buf[0..n]);
    }
}

fn tooDeep(text: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => quoted = !quoted,
        '\\' => i += 1,
        '[', '{' => if (!quoted) {
            depth += 1;
            if (depth > max_depth) return true;
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return false;
}

fn parse(arena: Allocator, text: []const u8) !std.json.ObjectMap {
    if (tooDeep(text)) return error.TooDeep;
    const value = try std.json.parseFromSliceLeaky(Value, arena, text, .{
        .duplicate_field_behavior = .use_last,
        .max_value_len = max_input,
        // 1e300 written out as digits is three hundred characters.
        .parse_numbers = false,
    });
    return if (value == .object) value.object else error.NotAnObject;
}

/// The keys the app's adapters read, for every agent.
const decoded_keys = [_][]const u8{
    "hook_event_name",        "session_id", "agent_id",  "tool_name",              "notification_type", "message",
    "last_assistant_message", "type",       "thread-id", "last-assistant-message", "source",            "reason",
    "event",                  "opencodeSessionID",       "action",
};
const summarised_input_keys = [_][]const u8{ "command", "file_path", "notebook_path", "path", "url", "query", "pattern" };

/// Checks the payload and cuts a big one down to what the app looks at. Small
/// ones go through as they are, so a key the app starts reading tomorrow needs
/// no new helper.
fn slimmed(arena: Allocator, raw: []const u8) ![]const u8 {
    const object = try parse(arena, raw);
    if (raw.len <= slim_above) return raw;

    var slim: std.json.ObjectMap = .empty;
    const longest = 64 * 1024;
    for (decoded_keys) |key| if (string(object, key)) |text|
        try slim.put(arena, key, .{ .string = if (text.len > longest) prefix(text, longest / 4) else text });
    if (object.get("background_tasks")) |tasks| if (tasks == .array) try slim.put(arena, "background_tasks", tasks);
    // Without its text fields a Write is still a Write to that path.
    if (object.get("tool_input")) |value| if (value == .object) {
        var summary: std.json.ObjectMap = .empty;
        for (summarised_input_keys) |key| if (value.object.get(key)) |field| switch (field) {
            .string => |text| try summary.put(arena, key, .{ .string = prefix(text, 2048) }),
            .array => |words| if (try firstWords(arena, words.items, 32, 512)) |few| try summary.put(arena, key, few),
            else => {},
        };
        if (summary.count() > 0) try slim.put(arena, "tool_input", .{ .object = summary });
    };
    if (object.get("running")) |value| if (value == .bool) try slim.put(arena, "running", value);
    if (string(object, "prompt")) |text| try slim.put(arena, "prompt", .{ .string = prefix(text, 600) });
    if (object.get("resources")) |value| if (value == .array) if (try firstWords(arena, value.array.items, 5, 1024)) |few| try slim.put(arena, "resources", few);
    return stringify(arena, slim);
}

/// The status line runs on every redraw and its input has the whole session
/// state in it. Null when there is nothing in it for the app.
fn statusReport(arena: Allocator, object: std.json.ObjectMap) !?[]const u8 {
    if (object.get("rate_limits") == null and object.get("context_window") == null) return null;
    var few: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "rate_limits", "context_window", "model", "transcript_path" }) |key|
        if (object.get(key)) |value| try few.put(arena, key, value);
    return try stringify(arena, few);
}

fn stringify(arena: Allocator, object: std.json.ObjectMap) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, Value{ .object = object }, .{});
}

fn string(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

/// Null unless all of them are strings.
fn firstWords(arena: Allocator, items: []const Value, count: usize, length: usize) !?Value {
    for (items) |item| if (item != .string) return null;
    var few: std.json.Array = .init(arena);
    for (items[0..@min(items.len, count)]) |item| try few.append(.{ .string = prefix(item.string, length) });
    return .{ .array = few };
}

/// The first `count` characters. Text out of the JSON parser is valid UTF-8.
fn prefix(text: []const u8, count: usize) []const u8 {
    var end: usize = 0;
    for (0..count) |_| {
        if (end >= text.len) return text;
        end += std.unicode.utf8ByteSequenceLength(text[end]) catch return text[0..end];
    }
    return text[0..@min(end, text.len)];
}

/// Leaves one report with the session, or does nothing outside of one.
fn send(arena: Allocator, source: []const u8, payload: []const u8) !void {
    const path = std.mem.span(c.getenv(variable) orelse return);
    if (source.len == 0 or source.len > reports.max_source) return;
    const len = 1 + source.len + payload.len;
    if (len > reports.max_report) return;
    var head: [5]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(len), .little);
    head[4] = @intCast(source.len);
    const message = try std.mem.concat(arena, u8, &.{ &head, source, payload });

    const fd = try place.dial(path);
    defer sys.close(fd);
    var rest: []const u8 = message;
    while (rest.len > 0) rest = rest[try sys.write(fd, rest)..];
}

// MARK: What the user has set up themselves

/// Archipel's status line replaces the user's, so theirs is run with the same
/// input and its output passed through.
fn runUserStatusLine(arena: Allocator, raw: []const u8, object: ?std.json.ObjectMap) !void {
    const project: ?[]const u8 = project: {
        const o = object orelse break :project null;
        if (o.get("workspace")) |w| if (w == .object) if (string(w.object, "project_dir")) |dir| break :project dir;
        break :project string(o, "cwd");
    };
    const command = try userStatusLine(arena, project) orelse return;
    const pipe = try sys.pipe();
    const devnull = c.open("/dev/null", c.O{ .ACCMODE = .RDWR });
    const argv = try arena.dupeSentinel(?[*:0]const u8, &.{ "sh", "-c", try zero(arena, command) }, null);
    const pid = try sys.spawnPlain("/bin/sh", argv, if (project) |dir| try zero(arena, dir) else null, .{ pipe[0], 1, devnull });
    sys.close(pipe[0]);
    var rest = raw;
    while (rest.len > 0) rest = rest[sys.write(pipe[1], rest) catch break ..];
    sys.close(pipe[1]);
    sys.waitFor(pid);
}

/// Same precedence as Claude: local project settings, shared project settings,
/// then user settings. The first file that sets a status line decides.
fn userStatusLine(arena: Allocator, project: ?[]const u8) !?[]const u8 {
    var files: [3]?[]const u8 = @splat(null);
    if (project) |dir| {
        files[0] = try std.fs.path.join(arena, &.{ dir, ".claude/settings.local.json" });
        files[1] = try std.fs.path.join(arena, &.{ dir, ".claude/settings.json" });
    }
    if (try folder(arena, "CLAUDE_CONFIG_DIR", ".claude")) |dir| files[2] = try std.fs.path.join(arena, &.{ dir, "settings.json" });
    for (files) |file| {
        const text = readFile(arena, file orelse continue) catch continue;
        switch (statusLineIn(arena, text)) {
            .unset => {},
            .unusable => return null,
            .command => |command| return command,
        }
    }
    return null;
}

const StatusLine = union(enum) { unset, unusable, command: []const u8 };

fn statusLineIn(arena: Allocator, settings: []const u8) StatusLine {
    const object = parse(arena, settings) catch return .unset;
    const line = object.get("statusLine") orelse return .unset;
    if (line != .object) return .unset;
    const kind = string(line.object, "type") orelse return .unusable;
    const command = string(line.object, "command") orelse return .unusable;
    if (!std.mem.eql(u8, kind, "command") or std.mem.trim(u8, command, " \t").len == 0) return .unusable;
    // Someone pasted ours into their own settings; running it would loop.
    if (std.mem.find(u8, command, program) != null) return .unusable;
    return .{ .command = command };
}

/// Codex has room for one `notify` program and Archipel took it. The user's own
/// is run the way Codex would have, and never waited for.
fn runUserNotify(arena: Allocator, payload: []const u8) !void {
    const home = try folder(arena, "CODEX_HOME", ".codex") orelse return;
    const text = try readFile(arena, try std.fs.path.join(arena, &.{ home, "config.toml" }));
    const words = try userNotify(arena, text) orelse return;
    const argv = try arena.allocSentinel(?[*:0]const u8, words.len + 1, null);
    for (words, argv[0..words.len]) |word, *to| to.* = try zero(arena, word);
    argv[words.len] = try zero(arena, payload);
    const devnull = c.open("/dev/null", c.O{ .ACCMODE = .RDWR });
    _ = try sys.spawnPlain(argv[0].?, argv, null, .{ devnull, devnull, devnull });
}

fn userNotify(arena: Allocator, config: []const u8) !?[]const []const u8 {
    const words = try toml.topLevelStrings(arena, "notify", config) orelse return null;
    if (words.len == 0 or words[0].len == 0) return null;
    for (words) |word| if (std.mem.find(u8, word, program) != null) return null;
    return words;
}

fn folder(arena: Allocator, name: [*:0]const u8, default: []const u8) !?[]const u8 {
    if (c.getenv(name)) |dir| if (dir[0] != 0) return std.mem.span(dir);
    const home = c.getenv("HOME") orelse return null;
    return try std.fs.path.join(arena, &.{ std.mem.span(home), default });
}

fn readFile(arena: Allocator, path: []const u8) ![]const u8 {
    const fd = c.open(try zero(arena, path), c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.Unreadable;
    defer sys.close(fd);
    return readAll(arena, fd, 16 * 1024 * 1024);
}

fn zero(arena: Allocator, text: []const u8) ![*:0]const u8 {
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidArguments;
    return (try arena.dupeSentinel(u8, text, 0)).ptr;
}

const testing = std.testing;

test "arguments mean the same as for the Mac's archipel-hook" {
    try testing.expect(isHook("/home/me/.archipel-remote/archipel-hook") and isHook("archipel-hook"));
    try testing.expect(!isHook("/home/me/archipel-hook/archipel-remote"));
    try testing.expectEqual(.claude, mode(&.{}));
    try testing.expectEqual(.statusline, mode(&.{"statusline"}));
    try testing.expectEqualStrings("{}", mode(&.{ "codex-notify", "x", "{}" }).codex);
    try testing.expectEqualStrings("gemini", mode(&.{ "event", "gemini" }).event);
    try testing.expectEqual(.claude, mode(&.{ "event", "" }));
    try testing.expectEqual(.claude, mode(&.{"codex-notify"}));
}

test "a big payload keeps what the app reads" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const small = "{\n \"anything\": [1e300] }";
    try testing.expectEqualStrings(small, try slimmed(a, small));

    const pad = try a.alloc(u8, slim_above);
    @memset(pad, 'x');
    const big = try std.fmt.allocPrint(a,
        \\{{"hook_event_name":"Stop","message":"\u00e9{s}","junk":"{s}","source":3,"running":true,"prompt":"{s}",
        \\"background_tasks":[{{"n":1e300}}],"resources":["1","2","3","4","5","6"],
        \\"tool_input":{{"content":"{s}","file_path":"/a","command":["ls","-l"],"pattern":[1]}}}}
    , .{ pad, pad, pad, pad });
    const slim = try parse(a, try slimmed(a, big));
    try testing.expectEqual(7, slim.count());
    try testing.expectEqualStrings("Stop", string(slim, "hook_event_name").?);
    try testing.expectEqual(16 * 1024 + 1, string(slim, "message").?.len);
    try testing.expectEqual(600, string(slim, "prompt").?.len);
    try testing.expectEqual(5, slim.get("resources").?.array.items.len);
    try testing.expectEqualStrings("1e300", slim.get("background_tasks").?.array.items[0].object.get("n").?.number_string);
    const summary = slim.get("tool_input").?.object;
    try testing.expectEqual(2, summary.count());
    try testing.expectEqualStrings("-l", summary.get("command").?.array.items[1].string);
}

test "what is no JSON object, or absurdly deep, is not reported" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for ([_][]const u8{ "", "[]", "1", "{", "{} {}", "{\"a\":\"\xff\"}", "{\"a\":" ++ @as([200]u8, @splat('[')) ++ @as([200]u8, @splat(']')) ++ "}" }) |bad|
        try testing.expect(std.meta.isError(slimmed(a, bad)));
    _ = try slimmed(a, "{\"a\":\"" ++ @as([200]u8, @splat('[')) ++ "\\\"\"}");
}

test "the status line sends the limits and little else" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try testing.expectEqual(null, try statusReport(a, try parse(a, "{\"model\":{},\"cwd\":\"/\"}")));
    try testing.expectEqualStrings(
        "{\"rate_limits\":{\"used\":4.50},\"model\":\"m\"}",
        (try statusReport(a, try parse(a, "{\"model\":\"m\", \"cwd\":\"/\", \"rate_limits\": {\"used\": 4.50}}"))).?,
    );
}

test "the first settings with a status line decide" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for ([_][]const u8{ "", "{}", "[]", "{\"statusLine\":1}" }) |text| try testing.expectEqual(.unset, statusLineIn(a, text));
    for ([_][]const u8{
        "{\"statusLine\":{}}",
        "{\"statusLine\":{\"type\":\"other\",\"command\":\"x\"}}",
        "{\"statusLine\":{\"type\":\"command\",\"command\":\" \"}}",
        "{\"statusLine\":{\"type\":\"command\",\"command\":\"/x/archipel-hook statusline\"}}",
    }) |text| try testing.expectEqual(.unusable, statusLineIn(a, text));
    try testing.expectEqualStrings("date", statusLineIn(a, "{\"statusLine\":{\"type\":\"command\",\"command\":\"date\"}}").command);
}

test "the user's notify runs unless it is ours" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try testing.expectEqualStrings("say", (try userNotify(a, "notify = [\"say\", \"done\"]")).?[0]);
    for ([_][]const u8{ "notify = []", "notify = [\"\"]", "notify = [\"/x/archipel-hook\", \"codex-notify\"]" }) |text|
        try testing.expectEqual(null, try userNotify(a, text));
}
