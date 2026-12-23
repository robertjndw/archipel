//! `archipel-remote bridge` is the far end of one ssh connection. It carries
//! every session, command and question over its stdin and stdout, because
//! sshd allows only ten channels per connection unless told otherwise.
//!
//! It keeps nothing worth saving. When the connection dies it exits, and the
//! session processes go on without it.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const sys = @import("sys.zig");
const frame = @import("frame.zig");
const flow = @import("flow.zig");
const proto = @import("proto.zig");
const Queue = @import("queue.zig").Queue;
const place_mod = @import("place.zig");
const hook = @import("hook.zig");
const Place = place_mod.Place;
const Allocator = std.mem.Allocator;

/// Enough to keep the pipe to sshd busy. Everything in here goes out before
/// a frame that becomes ready now, so it is also latency.
const wire_high = 32 * 1024;
const outbox_high = 64 * 1024;
/// Far above every window we grant. Only a broken client gets here.
const inbound_limit = 1024 * 1024;
const exec_window = 256 * 1024;
/// Of `exec_window`, what a client may use before `exec_ok` told it the window.
/// `CommandChannel.earlyInput` in RemoteKit is the same number.
///
/// - `data`, `eof`, `window` and `signal` may all come before `exec_ok`. They
///   are kept, in order, for a command that is still being started.
/// - They are dropped without a word when it could not be started.
const exec_early = 64 * 1024;
comptime {
    std.debug.assert(exec_early <= exec_window);
}
const exec_low = 64 * 1024;

const Channel = struct {
    id: u32,
    /// Whole frames waiting for their turn on the wire.
    outbox: Queue = .{},
    /// Nothing more will come. Goes away once the outbox is empty.
    done: bool = false,
    body: union(enum) { session: Link, exec: Exec },

    fn fail(self: *Channel, bridge: *Bridge, code: []const u8) void {
        bridge.append(&self.outbox, .err, self.id, proto.Failure{ .code = code });
        self.finish(bridge);
    }

    fn finish(self: *Channel, bridge: *Bridge) void {
        if (self.done) return;
        self.done = true;
        switch (self.body) {
            .session => |*l| {
                sys.close(l.fd);
                l.fd = -1;
            },
            .exec => |*e| {
                if (e.exit == null) sys.killGroup(e.child.pid, 9);
                e.closeAll();
            },
        }
        _ = bridge;
    }

    fn destroy(self: *Channel, gpa: Allocator) void {
        switch (self.body) {
            .session => |*l| {
                l.decoder.deinit(gpa);
                l.out.deinit(gpa);
            },
            .exec => |*e| e.in.deinit(gpa),
        }
        self.outbox.deinit(gpa);
        gpa.destroy(self);
    }
};

/// A connection to one session process.
const Link = struct {
    fd: sys.fd_t,
    decoder: frame.Decoder = .{},
    out: Queue = .{},
    /// The session said goodbye, so its hanging up is not an error.
    ended: bool = false,
};

const Exec = struct {
    child: sys.PipeChild,
    credit: flow.Credit,
    window: flow.Window = .init(exec_window),
    unhandled: usize = 0,
    in: Queue = .{},
    in_eof: bool = false,
    exit: ?sys.Exit = null,
    /// Of stdout and stderr, set with `exit`.
    endings: [2]flow.Ending = @splat(.at(0)),
    kill_at: ?i64 = null,

    fn outputDue(self: *const Exec) i64 {
        var due: i64 = 0;
        if (self.child.stdout >= 0) due = @max(due, self.endings[0].due());
        if (self.child.stderr >= 0) due = @max(due, self.endings[1].due());
        return due;
    }

    fn hasAllOutput(self: *const Exec) bool {
        return (self.child.stdout < 0 or self.endings[0].has_all) and (self.child.stderr < 0 or self.endings[1].has_all);
    }

    fn closeAll(self: *Exec) void {
        for ([_]*sys.fd_t{ &self.child.stdin, &self.child.stdout, &self.child.stderr }) |fd| closeOne(fd);
    }

    fn closeOne(fd: *sys.fd_t) void {
        if (fd.* >= 0) sys.close(fd.*);
        fd.* = -1;
    }
};

const Bridge = struct {
    gpa: Allocator,
    place: Place,
    self_path: [*:0]const u8,
    signals: sys.fd_t,
    wire: Queue = .{},
    decoder: frame.Decoder = .{},
    channels: std.ArrayList(*Channel) = .empty,
    /// Where the round robin goes on.
    turn: usize = 0,
    greeted: bool = false,
    idle_timeout: i64 = 10_000,
    last_heard: i64,

    const Source = union(enum) { stdin, stdout, signals, link: *Channel, exec_in: *Channel, exec_out: *Channel, exec_err: *Channel };

    fn run(self: *Bridge) !void {
        var fds: std.ArrayList(sys.pollfd) = .empty;
        var sources: std.ArrayList(Source) = .empty;
        while (true) {
            self.sweep();
            self.schedule();

            fds.clearRetainingCapacity();
            sources.clearRetainingCapacity();
            try self.watch(&fds, &sources, 0, sys.POLL.IN, .stdin);
            if (self.wire.len() > 0) try self.watch(&fds, &sources, 1, sys.POLL.OUT, .stdout);
            try self.watch(&fds, &sources, self.signals, sys.POLL.IN, .signals);
            for (self.channels.items) |ch| {
                if (ch.done) continue;
                const room = ch.outbox.len() < outbox_high;
                switch (ch.body) {
                    .session => |*l| try self.watch(&fds, &sources, l.fd, (if (room) @as(i16, sys.POLL.IN) else 0) | (if (l.out.len() > 0) @as(i16, sys.POLL.OUT) else 0), .{ .link = ch }),
                    .exec => |*e| {
                        if (e.in.len() > 0) try self.watch(&fds, &sources, e.child.stdin, sys.POLL.OUT, .{ .exec_in = ch });
                        if (room and e.credit.available > 0) {
                            try self.watch(&fds, &sources, e.child.stdout, sys.POLL.IN, .{ .exec_out = ch });
                            try self.watch(&fds, &sources, e.child.stderr, sys.POLL.IN, .{ .exec_err = ch });
                        }
                    },
                }
            }

            sys.poll(fds.items, self.timeout());

            for (fds.items, sources.items) |p, source| {
                if (p.revents == 0) continue;
                switch (source) {
                    .stdin => try self.readClient(),
                    .stdout => try self.flushWire(),
                    .signals => try self.onSignals(),
                    .link => |ch| self.onLink(ch, p.revents),
                    .exec_in => |ch| if (!ch.done) flushExec(ch, self.gpa),
                    .exec_out => |ch| if (!ch.done) self.readExec(ch, &ch.body.exec.child.stdout, frame.stream_stdout),
                    .exec_err => |ch| if (!ch.done) self.readExec(ch, &ch.body.exec.child.stderr, frame.stream_stderr),
                }
            }
            const now = sys.now();
            if (now - self.last_heard >= self.idle_timeout) return error.ClientSilent;
            for (self.channels.items) |ch| if (!ch.done and ch.body == .exec) self.tendExec(ch, now);
        }
    }

    fn watch(self: *Bridge, fds: *std.ArrayList(sys.pollfd), sources: *std.ArrayList(Source), fd: sys.fd_t, events: i16, source: Source) !void {
        if (fd < 0 or events == 0) return;
        try fds.append(self.gpa, .{ .fd = fd, .events = events, .revents = 0 });
        try sources.append(self.gpa, source);
    }

    fn timeout(self: *Bridge) i64 {
        const now = sys.now();
        var next = self.last_heard + self.idle_timeout;
        for (self.channels.items) |ch| if (!ch.done and ch.body == .exec) {
            const e = &ch.body.exec;
            if (e.kill_at) |t| next = @min(next, t);
            // Not while the client is what holds the output up.
            if (e.exit != null and e.credit.available > 0) next = @min(next, e.outputDue());
        };
        return @max(next - now, 0);
    }

    // MARK: To the client

    fn append(self: *Bridge, q: *Queue, t: frame.Type, channel: u32, value: anytype) void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const text = proto.encode(arena.allocator(), value) catch return;
        frame.append(q, self.gpa, t, 0, channel, text) catch |err| {
            // A list of very many sessions. Better an error than no answer.
            if (err == error.FrameTooLarge) self.append(q, .err, channel, proto.Failure{ .code = @errorName(err) });
        };
    }

    /// One frame per channel and round. A terminal that floods has at most
    /// one frame between any two frames of another channel.
    fn schedule(self: *Bridge) void {
        const n = self.channels.items.len;
        var empty: usize = 0;
        while (n > 0 and empty < n and self.wire.len() < wire_high) {
            self.turn = (self.turn + 1) % n;
            const ch = self.channels.items[self.turn];
            const waiting = ch.outbox.readable();
            if (waiting.len == 0) {
                empty += 1;
                continue;
            }
            empty = 0;
            const len = frame.header_len + std.mem.readInt(u32, waiting[8..12], .little);
            self.wire.append(self.gpa, waiting[0..len]) catch return;
            ch.outbox.consume(len);
            ch.outbox.trim(self.gpa);
        }
    }

    fn flushWire(self: *Bridge) !void {
        while (self.wire.len() > 0) {
            const n = sys.write(1, self.wire.readable()) catch |err| switch (err) {
                error.WouldBlock => return,
                error.Closed => return error.ClientGone,
            };
            self.wire.consume(n);
            self.schedule();
        }
    }

    fn sweep(self: *Bridge) void {
        var i: usize = 0;
        while (i < self.channels.items.len) {
            const ch = self.channels.items[i];
            if (ch.done and ch.outbox.len() == 0) {
                ch.destroy(self.gpa);
                _ = self.channels.orderedRemove(i);
            } else i += 1;
        }
    }

    // MARK: From the client

    fn readClient(self: *Bridge) !void {
        var buf: [64 * 1024]u8 = undefined;
        const n = sys.read(0, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Closed => return error.ClientGone,
        };
        if (n == 0) return error.ClientGone;
        self.last_heard = sys.now();
        try self.decoder.feed(self.gpa, buf[0..n]);
        while (try self.decoder.next()) |f| try self.onFrame(f);
    }

    fn find(self: *Bridge, id: u32) ?*Channel {
        for (self.channels.items) |ch| if (ch.id == id and !ch.done) return ch;
        return null;
    }

    fn onFrame(self: *Bridge, f: frame.Frame) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        if (!self.greeted) {
            if (f.type != .hello) return error.HelloExpected;
            const hello = try proto.parse(proto.Hello, arena, f.payload);
            if (hello.proto != proto.version) {
                self.append(&self.wire, .err, 0, proto.Failure{ .code = "ProtocolMismatch", .message = build_options.version });
                try self.flushWire();
                return error.ProtocolMismatch;
            }
            self.idle_timeout = @max(hello.idle_timeout_ms, 1000);
            self.greeted = true;
            self.append(&self.wire, .hello_ok, 0, proto.HelloOk{
                .version = build_options.version,
                .os = @tagName(builtin.os.tag),
                .arch = @tagName(builtin.cpu.arch),
                .home = std.mem.span(std.c.getenv("HOME") orelse ""),
                .shell = std.mem.span(std.c.getenv("SHELL") orelse "/bin/sh"),
                .max_payload = frame.max_payload,
                .hook = self.hookPath(arena),
            });
            return;
        }
        switch (f.type) {
            .ping => try frame.append(&self.wire, self.gpa, .pong, 0, 0, f.payload),
            .list => self.append(&self.wire, .list_ok, f.channel, .{ .sessions = try list(self.gpa, arena, self.place) }),
            .create => self.create(arena, f) catch |err| self.refuse(f.channel, err),
            .attach, .kill => self.link(arena, f) catch |err| self.refuse(f.channel, err),
            .exec => self.exec(arena, f) catch |err| self.refuse(f.channel, err),
            // Frames for a channel that just ended are normal: both sides
            // were talking at once.
            else => if (self.find(f.channel)) |ch| self.forward(ch, f) catch |err| ch.fail(self, @errorName(err)),
        }
    }

    /// Next to this program, where installing puts it.
    fn hookPath(self: *Bridge, arena: Allocator) ?[]const u8 {
        const dir = std.fs.path.dirname(std.mem.span(self.self_path)) orelse return null;
        const path = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, hook.program }, 0) catch return null;
        const executable = 1;
        return if (path[0] == '/' and std.c.access(path, executable) == 0) path else null;
    }

    fn refuse(self: *Bridge, channel: u32, err: anyerror) void {
        const message = if (failure.errno == .SUCCESS) "" else @tagName(failure.errno);
        self.append(&self.wire, .err, channel, proto.Failure{ .code = @errorName(err), .message = message });
        failure = .{};
    }

    fn add(self: *Bridge, channel: u32, body: @FieldType(Channel, "body")) !*Channel {
        const ch = try self.gpa.create(Channel);
        errdefer self.gpa.destroy(ch);
        ch.* = .{ .id = channel, .body = body };
        try self.channels.append(self.gpa, ch);
        return ch;
    }

    /// Waits for the session process to say that the program runs. That takes
    /// a few milliseconds, during which the other channels stand still.
    fn create(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        const spec = try proto.parse(proto.Create, arena, f.payload);
        if (!place_mod.validId(spec.id)) return error.InvalidId;
        const pair = try sys.socketPair();
        defer sys.close(pair[0]);
        {
            defer sys.close(pair[1]);
            const args = try arena.dupeSentinel(?[*:0]const u8, &.{ "archipel-remote", "session", "--dir", self.place.dir.ptr }, null);
            try sys.spawnDetached(self.self_path, args, pair[1]);
        }
        var rest = f.payload;
        while (rest.len > 0) rest = rest[try sys.write(pair[0], rest)..];
        _ = std.c.shutdown(pair[0], std.c.SHUT.WR);

        sys.nonblock(pair[0]);
        const deadline = sys.now() + 10_000;
        var answer: std.ArrayList(u8) = .empty;
        var buf: [1024]u8 = undefined;
        while (true) {
            const n = sys.read(pair[0], &buf) catch |err| switch (err) {
                error.WouldBlock => {
                    const left = deadline - sys.now();
                    if (left <= 0) return error.SessionTimeout;
                    var fds = [_]sys.pollfd{.{ .fd = pair[0], .events = sys.POLL.IN, .revents = 0 }};
                    sys.poll(&fds, left);
                    continue;
                },
                error.Closed => 0,
            };
            if (n == 0) break;
            try answer.appendSlice(arena, buf[0..n]);
        }
        const Answer = struct { ok: bool = false, code: []const u8 = "SessionDied", message: []const u8 = "" };
        const result: Answer = if (answer.items.len == 0) .{} else try proto.parse(Answer, arena, answer.items);
        if (result.ok)
            self.append(&self.wire, .create_ok, f.channel, .{ .id = spec.id })
        else
            self.append(&self.wire, .err, f.channel, proto.Failure{ .code = result.code, .message = result.message });
    }

    /// Opens a channel to an existing session and passes the request on.
    fn link(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        if (f.channel == 0 or self.find(f.channel) != null) return error.ChannelInUse;
        const target = try proto.parse(proto.Kill, arena, f.payload);
        if (!place_mod.validId(target.id)) return error.InvalidId;
        const fd = self.place.connect(target.id) catch |err| {
            if (err != error.StaleSession) return err;
            self.place.removeIfStale(target.id);
            return error.NoSuchSession;
        };
        const ch = self.add(f.channel, .{ .session = .{ .fd = fd } }) catch |err| {
            sys.close(fd);
            return err;
        };
        try self.forward(ch, f);
    }

    fn exec(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        if (f.channel == 0 or self.find(f.channel) != null) return error.ChannelInUse;
        const req = try proto.parse(proto.Exec, arena, f.payload);
        const cmd = try proto.command(arena, req.argv, req.cwd, req.env, false, null);
        var credit: flow.Credit = .{};
        try credit.grant(req.window);
        const child = try sys.spawnPipes(cmd, &failure);
        const ch = try self.add(f.channel, .{ .exec = .{ .child = child, .credit = credit } });
        self.append(&ch.outbox, .exec_ok, ch.id, .{ .window = @as(u32, exec_window), .pid = child.pid });
    }

    fn forward(self: *Bridge, ch: *Channel, f: frame.Frame) !void {
        switch (ch.body) {
            .session => |*l| {
                if (l.out.len() + f.payload.len > inbound_limit) return error.InputOverflow;
                try frame.append(&l.out, self.gpa, f.type, f.flags, 0, f.payload);
                flushLink(l);
            },
            .exec => |*e| switch (f.type) {
                .data => {
                    try e.window.received(f.payload.len);
                    e.unhandled += f.payload.len;
                    if (e.child.stdin >= 0 and !e.in_eof) try e.in.append(self.gpa, f.payload);
                    flushExec(ch, self.gpa);
                },
                .eof => {
                    e.in_eof = true;
                    flushExec(ch, self.gpa);
                },
                .window => {
                    if (f.payload.len != 4) return error.BadFrame;
                    try e.credit.grant(std.mem.readInt(u32, f.payload[0..4], .little));
                },
                // Cancelled: ask first, insist two seconds later.
                .signal => if (e.exit == null) {
                    sys.killGroup(e.child.pid, if (f.payload.len == 1) f.payload[0] else 15);
                    if (e.kill_at == null) e.kill_at = sys.now() + 2000;
                },
                else => {},
            },
        }
    }

    // MARK: Sessions

    fn flushLink(l: *Link) void {
        while (l.out.len() > 0) {
            // A dead session shows up as end of file on the reading side,
            // which also delivers what it said last.
            const n = sys.write(l.fd, l.out.readable()) catch return;
            l.out.consume(n);
        }
    }

    fn onLink(self: *Bridge, ch: *Channel, revents: i16) void {
        if (ch.done) return;
        const l = &ch.body.session;
        if (revents & sys.POLL.OUT != 0) flushLink(l);
        if (revents & (sys.POLL.IN | sys.POLL.HUP | sys.POLL.ERR) == 0) return;
        var buf: [64 * 1024]u8 = undefined;
        const n = sys.read(l.fd, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Closed => 0,
        };
        if (n == 0) return if (l.ended) ch.finish(self) else ch.fail(self, "SessionDied");
        self.relay(ch, l, buf[0..n]) catch |err| ch.fail(self, @errorName(err));
    }

    fn relay(self: *Bridge, ch: *Channel, l: *Link, bytes: []const u8) !void {
        try l.decoder.feed(self.gpa, bytes);
        while (try l.decoder.next()) |f| {
            if (f.type == .detached or f.type == .exit or f.type == .err) l.ended = true;
            try frame.append(&ch.outbox, self.gpa, f.type, f.flags, ch.id, f.payload);
        }
        l.decoder.buf.trim(self.gpa);
    }

    // MARK: Commands

    fn flushExec(ch: *Channel, gpa: Allocator) void {
        const e = &ch.body.exec;
        while (e.in.len() > 0 and e.child.stdin >= 0) {
            const n = sys.write(e.child.stdin, e.in.readable()) catch |err| switch (err) {
                error.WouldBlock => break,
                error.Closed => {
                    Exec.closeOne(&e.child.stdin);
                    break;
                },
            };
            e.in.consume(n);
        }
        if (e.child.stdin < 0) e.in.consume(e.in.len());
        if (e.in.len() == 0 and e.in_eof) Exec.closeOne(&e.child.stdin);
        if (e.unhandled > 0 and e.in.len() <= exec_low) {
            const grant = e.window.consumed(e.unhandled);
            e.unhandled = 0;
            if (grant) |n| {
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, n, .little);
                frame.append(&ch.outbox, gpa, .window, 0, ch.id, &buf) catch {};
            }
        }
    }

    fn readExec(self: *Bridge, ch: *Channel, fd: *sys.fd_t, stream: u8) void {
        const e = &ch.body.exec;
        if (fd.* < 0) return;
        var buf: [frame.data_chunk]u8 = undefined;
        const allowed: usize = @intCast(@min(buf.len, e.credit.available));
        if (allowed == 0) return;
        const n = sys.read(fd.*, buf[0..allowed]) catch |err| switch (err) {
            error.WouldBlock => return e.endings[stream].ranDry(),
            error.Closed => 0,
        };
        if (n == 0) return Exec.closeOne(fd);
        _ = e.credit.take(n);
        const ending = &e.endings[stream];
        ending.read(n, sys.now());
        // A pipe hands out all it has.
        if (n < allowed) ending.ranDry();
        frame.append(&ch.outbox, self.gpa, .data, stream, ch.id, buf[0..n]) catch ch.fail(self, "OutOfMemory");
    }

    fn tendExec(self: *Bridge, ch: *Channel, now: i64) void {
        const e = &ch.body.exec;
        if (e.kill_at) |t| if (now >= t) {
            e.kill_at = null;
            if (e.exit == null) sys.killGroup(e.child.pid, 9);
        };
        const exit = e.exit orelse return;
        const drained = e.child.stdout < 0 and e.child.stderr < 0;
        // git starts background maintenance that can inherit our pipes. The
        // command is over all the same.
        if (!drained) {
            if (now < e.outputDue() or e.credit.available == 0) return;
            // The window may only just have opened again, with the end still unread.
            if (!e.endings[0].has_all) self.readExec(ch, &e.child.stdout, 0);
            if (!e.endings[1].has_all) self.readExec(ch, &e.child.stderr, 1);
            if (ch.done or !e.hasAllOutput() or now < e.outputDue()) return;
        }
        self.append(&ch.outbox, .exit, ch.id, proto.Exit.from(exit, 0));
        ch.finish(self);
    }

    fn onSignals(self: *Bridge) !void {
        var buf: [64]u8 = undefined;
        const n = sys.read(self.signals, &buf) catch return;
        for (buf[0..n]) |sig| if (sig == @backingInt(sys.SIG.TERM)) return error.Terminated;
        for (self.channels.items) |ch| {
            if (ch.done or ch.body != .exec) continue;
            const e = &ch.body.exec;
            if (e.exit != null) continue;
            e.exit = sys.reap(e.child.pid) orelse continue;
            e.endings = @splat(.at(sys.now()));
        }
    }

    /// Commands belong to the connection, unlike sessions. A git nobody is
    /// waiting for should not hold its lock.
    fn stopCommands(self: *Bridge) void {
        var running = false;
        for (self.channels.items) |ch| if (!ch.done and ch.body == .exec and ch.body.exec.exit == null) {
            sys.killGroup(ch.body.exec.child.pid, 15);
            running = true;
        };
        if (!running) return;
        sys.sleepMs(500);
        for (self.channels.items) |ch| if (!ch.done and ch.body == .exec and ch.body.exec.exit == null) {
            if (sys.reap(ch.body.exec.child.pid) == null) sys.killGroup(ch.body.exec.child.pid, 9);
        };
    }
};

var failure: sys.Failure = .{};

/// Asks every session about itself. One that does not answer in time is left
/// out instead of holding up the rest.
pub fn list(gpa: Allocator, arena: Allocator, place: Place) ![]const std.json.Value {
    const Asked = struct { fd: sys.fd_t, decoder: frame.Decoder = .{} };
    var asked: std.ArrayList(Asked) = .empty;
    defer for (asked.items) |*a| {
        sys.close(a.fd);
        a.decoder.deinit(gpa);
    };
    for (try place.ids(arena)) |id| {
        const fd = place.connect(id) catch |err| {
            if (err == error.StaleSession) place.removeIfStale(id);
            continue;
        };
        var header: [frame.header_len]u8 = undefined;
        frame.writeHeader(&header, .info, 0, 0, 0);
        _ = sys.write(fd, &header) catch {};
        try asked.append(arena, .{ .fd = fd });
    }
    var found: std.ArrayList(std.json.Value) = .empty;
    const deadline = sys.now() + 1000;
    for (asked.items) |*a| {
        const info: ?[]const u8 = answer: while (true) {
            var buf: [4096]u8 = undefined;
            const n = sys.read(a.fd, &buf) catch |err| switch (err) {
                error.Closed => break :answer null,
                error.WouldBlock => {
                    const left = deadline - sys.now();
                    if (left <= 0) break :answer null;
                    var fds = [_]sys.pollfd{.{ .fd = a.fd, .events = sys.POLL.IN, .revents = 0 }};
                    sys.poll(&fds, left);
                    continue;
                },
            };
            if (n == 0) break :answer null;
            try a.decoder.feed(gpa, buf[0..n]);
            if (a.decoder.next() catch null) |f| if (f.type == .info_ok) break :answer try arena.dupe(u8, f.payload);
        };
        // Passed on as it is, so that fields a newer session adds survive an
        // older bridge.
        if (info) |text| try found.append(arena, std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch continue);
    }
    return found.items;
}

pub fn main(gpa: Allocator, place: Place) !void {
    var path_buf: [4096:0]u8 = undefined;
    const signals = try sys.signals();
    sys.nonblock(0);
    sys.nonblock(1);
    var bridge: Bridge = .{
        .gpa = gpa,
        .place = place,
        .self_path = try sys.selfPath(&path_buf),
        .signals = signals,
        .last_heard = sys.now(),
    };
    try bridge.wire.append(gpa, proto.preamble);
    defer bridge.stopCommands();
    return bridge.run();
}
