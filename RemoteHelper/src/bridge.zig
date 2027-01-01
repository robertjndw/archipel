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
const forward_mod = @import("forward.zig");
const ports_mod = @import("ports.zig");
const Dial = forward_mod.Dial;
const Place = place_mod.Place;
const Allocator = std.mem.Allocator;

/// Enough to keep the pipe to sshd busy. Everything in here goes out before
/// a frame that becomes ready now, so it is also latency.
const wire_high = 32 * 1024;
const outbox_high = 64 * 1024;
/// Far above every window we grant. Only a broken client gets here.
const inbound_limit = 1024 * 1024;
/// How long a session may take until its program runs.
const create_limit_ms = 10_000;
/// How much input a command takes before it has read any of it.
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
    body: union(enum) { create: Creation, session: Link, exec: Exec, dial: Dial },

    fn fail(self: *Channel, bridge: *Bridge, code: []const u8) void {
        bridge.append(&self.outbox, .err, self.id, proto.Failure{ .code = code });
        self.finish(bridge);
    }

    fn finish(self: *Channel, bridge: *Bridge) void {
        if (self.done) return;
        self.done = true;
        switch (self.body) {
            .create => |*n| sys.close(n.fd),
            .session => |*l| {
                sys.close(l.fd);
                l.fd = -1;
            },
            .exec => |*e| {
                if (e.exit == null) bridge.abandon(e.child.pid);
                e.closeAll();
            },
            .dial => |*d| if (d.isOver()) d.close() else d.reset(),
        }
    }

    fn destroy(self: *Channel, gpa: Allocator) void {
        switch (self.body) {
            .create => |*n| n.deinit(gpa),
            .session => |*l| {
                l.decoder.deinit(gpa);
                l.out.deinit(gpa);
            },
            .exec => |*e| e.in.deinit(gpa),
            .dial => |*d| d.in.deinit(gpa),
        }
        self.outbox.deinit(gpa);
        gpa.destroy(self);
    }
};

/// A session process on its way. It says over this socket that its program runs.
/// That takes milliseconds, or forever in a folder that does not respond.
const Creation = struct {
    id: []const u8,
    fd: sys.fd_t,
    deadline: i64,
    request: Queue = .{},
    answer: Queue = .{},
    /// What the client already wants from the session, as whole frames.
    waiting: Queue = .{},

    fn deinit(self: *Creation, gpa: Allocator) void {
        gpa.free(self.id);
        for ([_]*Queue{ &self.request, &self.answer, &self.waiting }) |q| q.deinit(gpa);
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

    /// The program does not run yet, and the client has not heard of it. All it
    /// sends in the meantime counts as sent to the program.
    fn isStarting(self: *const Exec) bool {
        return self.child.report >= 0;
    }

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
        for ([_]*sys.fd_t{ &self.child.stdin, &self.child.stdout, &self.child.stderr, &self.child.report }) |fd| closeOne(fd);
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
    in: sys.fd_t = 0,
    out: sys.fd_t = 1,
    wire: Queue = .{},
    decoder: frame.Decoder = .{},
    channels: std.ArrayList(*Channel) = .empty,
    /// Killed, but not gone yet, and without a channel.
    abandoned: std.ArrayList(sys.pid_t) = .empty,
    /// Cancelled and gone, but maybe not everything they started.
    leftovers: std.ArrayList(Leftover) = .empty,
    /// Where the round robin goes on.
    turn: usize = 0,
    greeted: bool = false,
    /// What dialed connections may put on the wire together. Without it every
    /// one of them could fill a window of its own in front of a terminal.
    dial_credit: flow.Credit = .{},
    /// The connection that read last. The next one goes first, or the first few
    /// downloads would use up all of `dial_credit` every time.
    last_reader: u32 = 0,
    /// The same for what they send here, ahead of what is typed into a terminal.
    dial_window: flow.Window = .init(forward_mod.shared_window),
    idle_timeout: i64 = 10_000,
    last_heard: i64,

    /// The leader is not reaped before `kill_at`, so the group keeps its number.
    const Leftover = struct { pid: sys.pid_t, kill_at: i64 };

    const Source = union(enum) { stdin, stdout, signals, create: *Channel, link: *Channel, exec_start: *Channel, exec_in: *Channel, exec_out: *Channel, exec_err: *Channel, dial: *Channel };

    fn run(self: *Bridge) !void {
        var fds: std.ArrayList(sys.pollfd) = .empty;
        var sources: std.ArrayList(Source) = .empty;
        defer fds.deinit(self.gpa);
        defer sources.deinit(self.gpa);
        while (true) {
            try self.sweep();
            self.schedule();

            fds.clearRetainingCapacity();
            sources.clearRetainingCapacity();
            try self.watch(&fds, &sources, self.in, sys.POLL.IN, .stdin);
            if (self.wire.len() > 0) try self.watch(&fds, &sources, self.out, sys.POLL.OUT, .stdout);
            try self.watch(&fds, &sources, self.signals, sys.POLL.IN, .signals);
            const first = self.firstReader();
            for (0..self.channels.items.len) |i| {
                const ch = self.channels.items[(first + i) % self.channels.items.len];
                if (ch.done) continue;
                const room = ch.outbox.len() < outbox_high;
                switch (ch.body) {
                    .create => |*n| try self.watch(&fds, &sources, n.fd, if (n.request.len() > 0) sys.POLL.OUT else sys.POLL.IN, .{ .create = ch }),
                    .session => |*l| try self.watch(&fds, &sources, l.fd, (if (room) @as(i16, sys.POLL.IN) else 0) | (if (l.out.len() > 0) @as(i16, sys.POLL.OUT) else 0), .{ .link = ch }),
                    .exec => |*e| {
                        if (e.in.len() > 0) try self.watch(&fds, &sources, e.child.stdin, sys.POLL.OUT, .{ .exec_in = ch });
                        if (e.isStarting()) {
                            try self.watch(&fds, &sources, e.child.report, sys.POLL.IN, .{ .exec_start = ch });
                        } else if (room and e.credit.available > 0) {
                            try self.watch(&fds, &sources, e.child.stdout, sys.POLL.IN, .{ .exec_out = ch });
                            try self.watch(&fds, &sources, e.child.stderr, sys.POLL.IN, .{ .exec_err = ch });
                        }
                    },
                    .dial => |*d| try self.watch(&fds, &sources, d.fd, d.events(room and self.dial_credit.available > 0), .{ .dial = ch }),
                }
            }

            sys.poll(fds.items, self.timeout());

            for (fds.items, sources.items) |p, source| {
                if (p.revents == 0) continue;
                switch (source) {
                    .stdin => try self.readClient(),
                    .stdout => try self.flushWire(),
                    .signals => try self.onSignals(),
                    .create => |ch| if (!ch.done) self.onCreation(ch) catch |err| ch.fail(self, @errorName(err)),
                    .link => |ch| self.onLink(ch, p.revents),
                    .exec_start => |ch| if (!ch.done) self.onStart(ch),
                    .exec_in => |ch| if (!ch.done) flushExec(ch, self.gpa),
                    .exec_out => |ch| if (!ch.done) self.readExec(ch, &ch.body.exec.child.stdout, frame.stream_stdout),
                    .exec_err => |ch| if (!ch.done) self.readExec(ch, &ch.body.exec.child.stderr, frame.stream_stderr),
                    .dial => |ch| if (!ch.done) self.onDial(ch, p.revents) catch |err| ch.fail(self, @errorName(err)),
                }
            }
            const now = sys.now();
            self.stopLeftovers(now);
            if (now - self.last_heard >= self.idle_timeout) return error.ClientSilent;
            for (self.channels.items) |ch| if (!ch.done) switch (ch.body) {
                .create => |*n| if (now >= n.deadline) ch.fail(self, "SessionTimeout"),
                .exec => self.tendExec(ch, now),
                .dial => |*d| if (d.connecting and now >= d.deadline) ch.fail(self, "ConnectionTimedOut"),
                .session => {},
            };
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
        for (self.leftovers.items) |left| next = @min(next, left.kill_at);
        for (self.channels.items) |ch| if (!ch.done) switch (ch.body) {
            .create => |*n| next = @min(next, n.deadline),
            .exec => |*e| {
                if (e.kill_at) |t| next = @min(next, t);
                // Not while the client is what holds the output up.
                if (e.exit != null and e.credit.available > 0) next = @min(next, e.outputDue());
            },
            .dial => |*d| if (d.connecting) {
                next = @min(next, d.deadline);
            },
            .session => {},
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
            const n = sys.write(self.out, self.wire.readable()) catch |err| switch (err) {
                error.WouldBlock => return,
                error.Closed => return error.ClientGone,
            };
            self.wire.consume(n);
            self.schedule();
        }
    }

    fn sweep(self: *Bridge) !void {
        var i: usize = 0;
        while (i < self.channels.items.len) {
            const ch = self.channels.items[i];
            if (ch.done and ch.outbox.len() == 0) {
                _ = self.channels.orderedRemove(i);
                defer ch.destroy(self.gpa);
                if (ch.body == .create) try self.catchUp(&ch.body.create);
            } else i += 1;
        }
    }

    // MARK: From the client

    fn readClient(self: *Bridge) !void {
        var buf: [64 * 1024]u8 = undefined;
        const n = sys.read(self.in, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Closed => return error.ClientGone,
        };
        if (n == 0) return error.ClientGone;
        self.last_heard = sys.now();
        try self.decoder.feed(self.gpa, buf[0..n]);
        while (try self.decoder.next()) |f| try self.onFrame(f);
        self.decoder.buf.trim(self.gpa);
    }

    /// The session is there now, or never will be, and either answers these.
    fn catchUp(self: *Bridge, creation: *Creation) !void {
        var decoder: frame.Decoder = .{};
        defer decoder.deinit(self.gpa);
        try decoder.feed(self.gpa, creation.waiting.readable());
        while (try decoder.next()) |f| try self.onFrame(f);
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
            try self.grantDials(forward_mod.shared_window);
            return;
        }
        switch (f.type) {
            .ping => try frame.append(&self.wire, self.gpa, .pong, 0, 0, f.payload),
            .list => self.append(&self.wire, .list_ok, f.channel, try list(self.gpa, arena, self.place)),
            .create => self.create(arena, f) catch |err| self.refuse(f.channel, err),
            .attach, .kill => self.link(arena, f) catch |err| self.refuse(f.channel, err),
            .exec => self.exec(arena, f) catch |err| self.refuse(f.channel, err),
            .dial => self.dial(arena, f) catch |err| self.refuse(f.channel, err),
            .ports => self.ports(arena, f) catch |err| self.refuse(f.channel, err),
            .window => if (f.channel == 0) try self.dial_credit.grant(try size(f)) else try self.pass(f),
            .data => {
                // Also for a connection that was refused or has just ended. Returned
                // at once: going by when it could be passed on, a few servers that
                // stopped reading would hold all of it.
                if (f.flags == frame.data_dialed) {
                    try self.dial_window.received(f.payload.len);
                    if (self.dial_window.consumed(f.payload.len)) |n| try self.grantDials(n);
                }
                try self.pass(f);
            },
            else => try self.pass(f),
        }
    }

    /// Frames for a channel that just ended are normal: both sides were talking
    /// at once.
    fn pass(self: *Bridge, f: frame.Frame) !void {
        if (self.find(f.channel)) |ch| self.forward(ch, f) catch |err| ch.fail(self, @errorName(err));
    }

    fn size(f: frame.Frame) !u32 {
        if (f.payload.len != 4) return error.BadFrame;
        return std.mem.readInt(u32, f.payload[0..4], .little);
    }

    /// Next to this program, where installing puts it.
    fn hookPath(self: *Bridge, arena: Allocator) ?[]const u8 {
        const dir = std.fs.path.dirname(std.mem.span(self.self_path)) orelse return null;
        const path = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, hook.program }, 0) catch return null;
        const executable = 1;
        return if (path[0] == '/' and std.c.access(path, executable) == 0) path else null;
    }

    fn refuse(self: *Bridge, channel: u32, err: anyerror) void {
        self.append(&self.wire, .err, channel, proto.Failure{ .code = @errorName(err) });
    }

    fn add(self: *Bridge, channel: u32, body: @FieldType(Channel, "body")) !*Channel {
        const ch = try self.gpa.create(Channel);
        errdefer self.gpa.destroy(ch);
        ch.* = .{ .id = channel, .body = body };
        try self.channels.append(self.gpa, ch);
        return ch;
    }

    fn create(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        if (f.channel == 0 or self.find(f.channel) != null) return error.ChannelInUse;
        const spec = try proto.parse(proto.Create, arena, f.payload);
        if (!place_mod.validId(spec.id)) return error.InvalidId;
        const pair = try sys.socketPair();
        errdefer sys.close(pair[0]);
        {
            defer sys.close(pair[1]);
            const args = try arena.dupeSentinel(?[*:0]const u8, &.{ "archipel-remote", "session", "--dir", self.place.dir.ptr, "--id", try arena.dupeSentinel(u8, spec.id, 0) }, null);
            try sys.spawnDetached(self.self_path, args, pair[1]);
        }
        sys.nonblock(pair[0]);
        var creation: Creation = .{ .id = try self.gpa.dupe(u8, spec.id), .fd = pair[0], .deadline = sys.now() + create_limit_ms };
        errdefer creation.deinit(self.gpa);
        try creation.request.append(self.gpa, f.payload);
        _ = try self.add(f.channel, .{ .create = creation });
    }

    fn onCreation(self: *Bridge, ch: *Channel) !void {
        const creation = &ch.body.create;
        while (creation.request.len() > 0) {
            const n = sys.write(creation.fd, creation.request.readable()) catch |err| switch (err) {
                error.WouldBlock => return,
                // It died, which reading finds out.
                error.Closed => creation.request.len(),
            };
            creation.request.consume(n);
            if (creation.request.len() == 0) _ = std.c.shutdown(creation.fd, std.c.SHUT.WR);
        }
        var buf: [1024]u8 = undefined;
        while (true) {
            const n = sys.read(creation.fd, &buf) catch |err| switch (err) {
                error.WouldBlock => return,
                error.Closed => 0,
            };
            if (n == 0) break;
            try creation.answer.append(self.gpa, buf[0..n]);
        }
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const Answer = struct { ok: bool = false, code: []const u8 = "SessionDied", message: []const u8 = "" };
        const result: Answer = if (creation.answer.len() == 0) .{} else try proto.parse(Answer, arena.allocator(), creation.answer.readable());
        if (result.ok)
            self.append(&ch.outbox, .create_ok, ch.id, .{ .id = creation.id })
        else
            self.append(&ch.outbox, .err, ch.id, proto.Failure{ .code = result.code, .message = result.message });
        ch.finish(self);
    }

    fn creationOf(self: *Bridge, id: []const u8) ?*Creation {
        for (self.channels.items) |ch| if (ch.body == .create and std.mem.eql(u8, ch.body.create.id, id)) return &ch.body.create;
        return null;
    }

    /// Opens a channel to an existing session and passes the request on.
    fn link(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        if (f.channel == 0 or self.find(f.channel) != null) return error.ChannelInUse;
        const target = try proto.parse(proto.Kill, arena, f.payload);
        if (!place_mod.validId(target.id)) return error.InvalidId;
        // Whoever ends a session that is only just starting must not be told
        // that there is none.
        if (self.creationOf(target.id)) |creation| {
            if (creation.waiting.len() + f.payload.len > inbound_limit) return error.InputOverflow;
            return frame.append(&creation.waiting, self.gpa, f.type, f.flags, f.channel, f.payload);
        }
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
        const child = try sys.startPipes(cmd);
        sys.nonblock(child.report);
        var body: Exec = .{ .child = child, .credit = credit };
        _ = self.add(f.channel, .{ .exec = body }) catch |err| {
            self.abandon(child.pid);
            body.closeAll();
            return err;
        };
    }

    fn onStart(self: *Bridge, ch: *Channel) void {
        const e = &ch.body.exec;
        var failure: sys.Failure = .{};
        const started = sys.hasStarted(e.child.report, &failure) catch |err| {
            var buf: [64]u8 = undefined;
            const message = std.fmt.bufPrint(&buf, "{s}: {s}", .{ @tagName(failure.stage), @tagName(failure.errno) }) catch "";
            self.append(&ch.outbox, .err, ch.id, proto.Failure{ .code = @errorName(err), .message = message });
            return ch.finish(self);
        };
        if (!started) return;
        Exec.closeOne(&e.child.report);
        self.append(&ch.outbox, .exec_ok, ch.id, .{ .window = @as(u32, exec_window), .pid = e.child.pid });
        // The window may have to open further by now.
        flushExec(ch, self.gpa);
    }

    fn forward(self: *Bridge, ch: *Channel, f: frame.Frame) !void {
        switch (ch.body) {
            .create => {},
            .session => |*l| {
                if (l.out.len() + f.payload.len > inbound_limit) return error.InputOverflow;
                try frame.append(&l.out, self.gpa, f.type, f.flags, 0, f.payload);
                flushLink(l, self.gpa);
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
                .window => try e.credit.grant(try size(f)),
                // Cancelled: ask first, insist two seconds later.
                .signal => if (e.exit == null) {
                    sys.killChild(e.child.pid, if (f.payload.len == 1) f.payload[0] else 15);
                    if (e.kill_at == null) e.kill_at = sys.now() + 2000;
                },
                else => {},
            },
            .dial => |*d| switch (f.type) {
                .data => {
                    if (f.flags != frame.data_dialed) return error.BadFrame;
                    try d.receive(self.gpa, f.payload);
                    try self.flushDial(ch, d);
                },
                .eof => {
                    d.in_eof = true;
                    try self.flushDial(ch, d);
                },
                .window => try d.credit.grant(try size(f)),
                .close => {
                    try frame.append(&ch.outbox, self.gpa, .close, 0, ch.id, "");
                    ch.finish(self);
                },
                else => {},
            },
        }
    }

    // MARK: Sessions

    fn flushLink(l: *Link, gpa: Allocator) void {
        while (l.out.len() > 0) {
            // A dead session shows up as end of file on the reading side,
            // which also delivers what it said last.
            const n = sys.write(l.fd, l.out.readable()) catch return;
            l.out.consume(n);
        }
        l.out.trim(gpa);
    }

    fn onLink(self: *Bridge, ch: *Channel, revents: i16) void {
        if (ch.done) return;
        const l = &ch.body.session;
        if (revents & sys.POLL.OUT != 0) flushLink(l, self.gpa);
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
        if (e.unhandled > 0 and !e.isStarting() and e.in.len() <= exec_low) {
            const grant = e.window.consumed(e.unhandled);
            e.unhandled = 0;
            if (grant) |n| appendGrant(ch, gpa, n) catch {};
        }
    }

    fn appendGrant(ch: *Channel, gpa: Allocator, n: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, n, .little);
        try frame.append(&ch.outbox, gpa, .window, 0, ch.id, &buf);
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
            // Even this may not reach a child that is stuck, and the client has
            // waited long enough.
            if (e.isStarting()) return ch.fail(self, "SpawnTimeout");
            if (e.exit == null) sys.killChild(e.child.pid, 9);
        };
        if (e.isStarting()) return;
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

    /// Kills a command nobody hears about any more. It still has to be reaped, or
    /// it would stay in the process table as long as the connection.
    fn abandon(self: *Bridge, pid: sys.pid_t) void {
        sys.killChild(pid, 9);
        self.abandoned.append(self.gpa, pid) catch {};
    }

    // MARK: Ports

    fn ports(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        const req = try proto.parse(proto.Ports, arena, f.payload);
        self.append(&self.wire, .ports_ok, f.channel, .{ .ports = try ports_mod.find(arena, req.ports, req.owners, self.place.dir) });
    }

    fn dial(self: *Bridge, arena: Allocator, f: frame.Frame) !void {
        if (f.channel == 0 or self.find(f.channel) != null) return error.ChannelInUse;
        const req = try proto.parse(proto.Dial, arena, f.payload);
        var count: usize = 0;
        for (self.channels.items) |ch| {
            if (!ch.done and ch.body == .dial) count += 1;
        }
        if (count >= forward_mod.limit) return error.TooManyConnections;
        var credit: flow.Credit = .{};
        try credit.grant(req.window);
        var opened: Dial = try .open(req.port, try .parse(req.host), credit);
        _ = self.add(f.channel, .{ .dial = opened }) catch |err| {
            opened.close();
            return err;
        };
    }

    fn grantDials(self: *Bridge, n: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, n, .little);
        try frame.append(&self.wire, self.gpa, .window, 0, 0, &buf);
    }

    /// Ids only grow, and channels are kept in the order they were opened.
    fn firstReader(self: *Bridge) usize {
        for (self.channels.items, 0..) |ch, i| if (ch.id > self.last_reader) return i;
        return 0;
    }

    fn onDial(self: *Bridge, ch: *Channel, revents: i16) !void {
        const d = &ch.body.dial;
        if (d.connecting) {
            if (!try d.advance()) return;
            self.append(&ch.outbox, .dial_ok, ch.id, .{ .window = @as(u32, forward_mod.window) });
            return self.flushDial(ch, d);
        }
        if (revents & sys.POLL.OUT != 0) try self.flushDial(ch, d);
        if (ch.done or revents & (sys.POLL.IN | sys.POLL.HUP | sys.POLL.ERR) == 0) return;
        var buf: [frame.data_chunk]u8 = undefined;
        const allowed: usize = @intCast(@min(buf.len, d.credit.available, self.dial_credit.available));
        if (allowed == 0 or d.out_eof) return;
        const n = sys.read(d.fd, buf[0..allowed]) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Closed => return error.ConnectionReset,
        };
        if (n == 0) {
            d.out_eof = true;
            try frame.append(&ch.outbox, self.gpa, .eof, 0, ch.id, "");
            if (d.isOver()) ch.finish(self);
            return;
        }
        _ = d.credit.take(n);
        _ = self.dial_credit.take(n);
        self.last_reader = ch.id;
        try frame.append(&ch.outbox, self.gpa, .data, 0, ch.id, buf[0..n]);
    }

    fn flushDial(self: *Bridge, ch: *Channel, d: *Dial) !void {
        if (try d.flush(self.gpa)) |n| try appendGrant(ch, self.gpa, n);
        if (d.isOver()) ch.finish(self);
    }

    fn onSignals(self: *Bridge) !void {
        var buf: [64]u8 = undefined;
        const n = sys.read(self.signals, &buf) catch return;
        for (buf[0..n]) |sig| if (sig == @backingInt(sys.SIG.TERM)) return error.Terminated;
        for (self.channels.items) |ch| {
            if (ch.done or ch.body != .exec) continue;
            const e = &ch.body.exec;
            if (e.exit != null) continue;
            e.exit = sys.hasExited(e.child.pid) orelse continue;
            e.endings = @splat(.at(sys.now()));
            if (e.kill_at) |t| {
                e.kill_at = null;
                if (self.leftovers.append(self.gpa, .{ .pid = e.child.pid, .kill_at = t })) continue else |_| {}
            }
            _ = sys.reap(e.child.pid);
        }
        var i: usize = 0;
        while (i < self.abandoned.items.len) {
            if (sys.reap(self.abandoned.items[i]) != null) _ = self.abandoned.swapRemove(i) else i += 1;
        }
    }

    fn stopLeftovers(self: *Bridge, now: i64) void {
        var i: usize = 0;
        while (i < self.leftovers.items.len) {
            const left = self.leftovers.items[i];
            if (now >= left.kill_at) {
                sys.killGroup(left.pid, 9);
                _ = sys.reap(left.pid);
                _ = self.leftovers.swapRemove(i);
            } else i += 1;
        }
    }

    /// Commands belong to the connection, unlike sessions. A git nobody is
    /// waiting for should not hold its lock.
    fn stopCommands(self: *Bridge) void {
        const deadline = sys.now() + 500;
        for (self.channels.items) |ch| if (!ch.done and ch.body == .exec and ch.body.exec.exit == null) {
            const pid = ch.body.exec.child.pid;
            sys.killChild(pid, 15);
            // Nobody is told any more.
            ch.body.exec.exit = .{ .signal = 15 };
            self.leftovers.append(self.gpa, .{ .pid = pid, .kill_at = deadline }) catch self.abandon(pid);
        };
        // A hook git started can take longer than git itself, so it is the groups
        // that have to be gone.
        const left = &self.leftovers;
        while (left.items.len > 0) {
            var i: usize = 0;
            while (i < left.items.len) {
                const pid = left.items[i].pid;
                const is_reaped = sys.reap(pid) != null or std.c.kill(pid, @fromBackingInt(0)) != 0;
                if (is_reaped and !sys.hasGroup(pid)) _ = left.swapRemove(i) else i += 1;
            }
            const now = sys.now();
            if (now >= deadline) break;
            if (left.items.len > 0) sys.sleepMs(@min(20, deadline - now));
        }
        for (left.items) |rest| sys.killChild(rest.pid, 9);
        left.clearRetainingCapacity();
    }
};

/// Asks every session about itself. One that does not answer in time is left
/// out instead of holding up the rest.
/// `silent` names the sessions that are there and did not answer. Without it the Mac would take one
/// that is only stuck for gone, and start its agent a second time.
pub const Sessions = struct { sessions: []const std.json.Value, silent: []const []const u8 };

pub fn list(gpa: Allocator, arena: Allocator, place: Place) !Sessions {
    const Asked = struct { id: []const u8, fd: sys.fd_t, decoder: frame.Decoder = .{} };
    var asked: std.ArrayList(Asked) = .empty;
    defer for (asked.items) |*a| {
        sys.close(a.fd);
        a.decoder.deinit(gpa);
    };
    var silent: std.ArrayList([]const u8) = .empty;
    for (try place.ids(arena)) |id| {
        const fd = place.connect(id) catch |err| {
            switch (err) {
                error.StaleSession => place.removeIfStale(id),
                error.NoSuchSession => {},
                // Whatever is in the way, such as no descriptor left, says nothing about the session.
                else => try silent.append(arena, id),
            }
            continue;
        };
        var header: [frame.header_len]u8 = undefined;
        frame.writeHeader(&header, .info, 0, 0, 0);
        _ = sys.write(fd, &header) catch {};
        try asked.append(arena, .{ .id = id, .fd = fd });
    }
    var found: std.ArrayList(std.json.Value) = .empty;
    // Everything else on this connection waits meanwhile.
    const deadline = sys.now() + 500;
    for (asked.items) |*a| {
        const info: ?[]const u8 = answer: while (true) {
            var buf: [4096]u8 = undefined;
            const n = sys.read(a.fd, &buf) catch |err| switch (err) {
                error.Closed => break :answer null,
                error.WouldBlock => {
                    const left = deadline - sys.now();
                    if (left <= 0) {
                        try silent.append(arena, a.id);
                        break :answer null;
                    }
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
    return .{ .sessions = found.items, .silent = silent.items };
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

const testing = std.testing;

/// A bridge on pipes, run by a thread of its own. The test is the client.
const TestBridge = struct {
    to: sys.fd_t,
    from: sys.fd_t,
    bridge: Bridge,
    thread: ?std.Thread = null,
    result: anyerror!void = {},
    decoder: frame.Decoder = .{},

    fn open(self: *TestBridge) !void {
        const in = try sys.pipe();
        const out = try sys.pipe();
        for ([_]sys.fd_t{ in[0], out[0], out[1] }) |fd| sys.nonblock(fd);
        self.* = .{ .to = in[1], .from = out[0], .bridge = .{
            .gpa = testing.allocator,
            .place = .{ .dir = "/nonexistent" },
            .self_path = "/nonexistent",
            .signals = try sys.signals(),
            .in = in[0],
            .out = out[1],
            .greeted = true,
            .last_heard = sys.now(),
        } };
    }

    /// As a lost connection does.
    fn hangUp(self: *TestBridge) !void {
        const thread = self.thread orelse return;
        self.thread = null;
        sys.close(self.to);
        thread.join();
        try testing.expectError(error.ClientGone, self.result);
    }

    fn close(self: *TestBridge) !void {
        try self.hangUp();
        const b = &self.bridge;
        for (b.channels.items) |ch| {
            ch.finish(b);
            ch.destroy(b.gpa);
        }
        b.channels.deinit(b.gpa);
        b.abandoned.deinit(b.gpa);
        b.leftovers.deinit(b.gpa);
        b.wire.deinit(b.gpa);
        b.decoder.deinit(b.gpa);
        for ([_]sys.fd_t{ b.in, b.out, self.from }) |fd| sys.close(fd);
        self.decoder.deinit(testing.allocator);
    }

    fn start(self: *TestBridge) !void {
        self.thread = try .spawn(.{}, struct {
            fn run(t: *TestBridge) void {
                t.result = t.bridge.run();
            }
        }.run, .{self});
    }

    /// A command whose start hangs until the returned descriptor is closed. It has to
    /// end by itself at some point, since a test that fails or is stopped leaves it running.
    fn stuck(self: *TestBridge, id: u32, argv: sys.Argv) !struct { child: sys.PipeChild, report: sys.fd_t } {
        var child = try sys.startPipes(.{ .argv = argv, .env = &.{"PATH=/usr/bin:/bin"} });
        sys.close(child.report);
        const report = try sys.pipe();
        child.report = report[0];
        sys.nonblock(child.report);
        var credit: flow.Credit = .{};
        try credit.grant(flow.default_window);
        _ = try self.bridge.add(id, .{ .exec = .{ .child = child, .credit = credit } });
        return .{ .child = child, .report = report[1] };
    }

    fn send(self: *TestBridge, t: frame.Type, channel: u32, payload: []const u8) !void {
        var q: Queue = .{};
        defer q.deinit(testing.allocator);
        try frame.append(&q, testing.allocator, t, 0, channel, payload);
        try testing.expectEqual(q.len(), try sys.write(self.to, q.readable()));
    }

    /// Fails for any other frame than the expected one.
    fn expect(self: *TestBridge, t: frame.Type, channel: u32) ![]const u8 {
        const deadline = sys.now() + 10_000;
        while (true) {
            if (try self.decoder.next()) |f| {
                try testing.expectEqual(t, f.type);
                try testing.expectEqual(channel, f.channel);
                return f.payload;
            }
            var buf: [4096]u8 = undefined;
            const n = sys.read(self.from, &buf) catch |err| switch (err) {
                error.WouldBlock => {
                    if (sys.now() >= deadline) return error.Timeout;
                    var fds = [_]sys.pollfd{.{ .fd = self.from, .events = sys.POLL.IN, .revents = 0 }};
                    sys.poll(&fds, 100);
                    continue;
                },
                error.Closed => 0,
            };
            if (n == 0) return error.BridgeGone;
            try self.decoder.feed(testing.allocator, buf[0..n]);
        }
    }
};

fn isGone(pid: sys.pid_t) bool {
    return std.c.kill(pid, @fromBackingInt(0)) != 0;
}

fn expectGone(pid: sys.pid_t) !void {
    const deadline = sys.now() + 10_000;
    while (!isGone(pid)) {
        if (sys.now() >= deadline) return error.StillThere;
        sys.sleepMs(5);
    }
}

test "a session that does not answer is named and not left out" {
    var t: @import("place.zig").TestPlace = undefined;
    try t.open();
    defer t.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // One takes the connection and says nothing, the other does not even take it.
    const quiet = try t.place.listen("quiet");
    defer sys.close(quiet.session);
    defer sys.close(quiet.reports);
    defer sys.close(quiet.life);
    const full = try t.place.listen("full");
    defer sys.close(full.session);
    defer sys.close(full.reports);
    defer sys.close(full.life);
    try t.crowd("full");
    const found = try list(testing.allocator, arena.allocator(), t.place);
    try testing.expectEqual(0, found.sessions.len);
    try testing.expectEqual(2, found.silent.len);
    try testing.expectEqualStrings("full", found.silent[0]);
    try testing.expectEqualStrings("quiet", found.silent[1]);
}

test "a command that hangs as it starts holds up nothing and loses no input" {
    var t: TestBridge = undefined;
    try t.open();
    const slow = try t.stuck(1, &.{"cat"});
    try t.start();
    try t.send(.data, 1, "hello ");
    try t.send(.ping, 0, "a");
    try testing.expectEqualStrings("a", try t.expect(.pong, 0));
    try t.send(.data, 1, "you");
    try t.send(.eof, 1, "");
    try t.send(.ping, 0, "b");
    try testing.expectEqualStrings("b", try t.expect(.pong, 0));
    sys.close(slow.report);
    _ = try t.expect(.exec_ok, 1);
    try testing.expectEqualStrings("hello you", try t.expect(.data, 1));
    try testing.expect(std.mem.find(u8, try t.expect(.exit, 1), "\"code\":0") != null);
    try t.close();
}

test "a full window of input before the start is granted again after it" {
    var t: TestBridge = undefined;
    try t.open();
    const slow = try t.stuck(1, &.{ "sh", "-c", "cat >/dev/null" });
    try t.start();
    const chunk: [frame.data_chunk]u8 = @splat('x');
    for (0..exec_window / chunk.len) |_| try t.send(.data, 1, &chunk);
    try t.send(.ping, 0, "");
    _ = try t.expect(.pong, 0);
    sys.close(slow.report);
    _ = try t.expect(.exec_ok, 1);
    var granted: usize = 0;
    while (granted < exec_window) granted += std.mem.readInt(u32, (try t.expect(.window, 1))[0..4], .little);
    try t.send(.eof, 1, "");
    _ = try t.expect(.exit, 1);
    try t.close();
}

test "a command that cannot start says why and leaves nothing behind" {
    var t: TestBridge = undefined;
    try t.open();
    try t.start();
    try t.send(.exec, 1,
        \\{"argv":["true"],"cwd":"/nonexistent","window":1000}
    );
    try t.send(.data, 1, "too early");
    const text = try t.expect(.err, 1);
    try testing.expect(std.mem.find(u8, text, "SpawnFailed") != null and std.mem.find(u8, text, "chdir: NOENT") != null);
    const deadline = sys.now() + 10_000;
    while (true) {
        try t.send(.ping, 0, "");
        _ = try t.expect(.pong, 0);
        if (t.bridge.abandoned.items.len == 0) break;
        if (sys.now() >= deadline) return error.NeverReaped;
        sys.sleepMs(5);
    }
    try t.close();
}

test "cancelling a command that hangs as it starts" {
    var t: TestBridge = undefined;
    try t.open();
    const slow = try t.stuck(1, &.{ "sh", "-c", "trap '' TERM; echo ready; sleep 30 & wait; wait" });
    defer sys.close(slow.report);
    // Only then does it ignore the polite signal, as a stuck child does.
    var fds = [_]sys.pollfd{.{ .fd = slow.child.stdout, .events = sys.POLL.IN, .revents = 0 }};
    sys.poll(&fds, 10_000);
    try t.start();
    try t.send(.signal, 1, &.{15});
    try testing.expect(std.mem.find(u8, try t.expect(.err, 1), "SpawnTimeout") != null);
    try expectGone(slow.child.pid);
    for ([_]sys.fd_t{ slow.child.stdin, slow.child.stdout, slow.child.stderr, slow.child.report }) |fd|
        try testing.expect(std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0)) < 0);
    try t.close();
}

/// Waits for the program to say that it runs.
fn awaitOutput(fd: sys.fd_t) !void {
    var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.IN, .revents = 0 }};
    sys.poll(&fds, 10_000);
    if (fds[0].revents == 0) return error.Timeout;
}

test "what a cancelled command leaves behind is stopped too" {
    var t: TestBridge = undefined;
    try t.open();
    // The shell goes at once, and what it started ignores SIGTERM.
    const run = try t.stuck(1, &.{ "sh", "-c", "(trap '' TERM; echo ready; i=0; while [ $((i+=1)) -lt 600 ]; do sleep 0.1; done) >&2 & wait" });
    errdefer sys.killGroup(run.child.pid, 9);
    sys.close(run.report);
    try awaitOutput(run.child.stderr);
    try t.start();
    _ = try t.expect(.exec_ok, 1);
    _ = try t.expect(.data, 1);
    try t.send(.signal, 1, &.{15});
    try testing.expect(std.mem.find(u8, try t.expect(.exit, 1), "\"signal\":15") != null);
    try testing.expect(sys.hasGroup(run.child.pid));
    const deadline = sys.now() + 10_000;
    while (sys.hasGroup(run.child.pid)) {
        if (sys.now() >= deadline) return error.StillThere;
        sys.sleepMs(5);
    }
    try t.close();
}

test "a lost connection gives every command its time to clean up" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/cleaned", .{tmp.sub_path}, 0);
    var t: TestBridge = undefined;
    try t.open();
    // As git and its hook: one that is gone at once, one that is not, and a child
    // that outlives its parent.
    const quick = try t.stuck(1, &.{ "sleep", "30" });
    const slow = try t.stuck(2, &.{ "sh", "-c", "(trap 'sleep 0.2; echo >>\"$0\"; exit' TERM; echo ready; i=0; while [ $((i+=1)) -lt 6000 ]; do sleep 0.01; done) & wait", path });
    errdefer sys.killGroup(slow.child.pid, 9);
    const slower = try t.stuck(3, &.{ "sh", "-c", "trap 'sleep 0.2; echo >>\"$0\"; exit' TERM; echo ready; i=0; while [ $((i+=1)) -lt 6000 ]; do sleep 0.01; done", path });
    errdefer sys.killGroup(slower.child.pid, 9);
    for ([_]sys.fd_t{ quick.report, slow.report, slower.report }) |fd| sys.close(fd);
    for ([_]sys.fd_t{ slow.child.stdout, slower.child.stdout }) |fd| try awaitOutput(fd);
    t.bridge.stopCommands();
    for ([_]sys.pid_t{ quick.child.pid, slow.child.pid, slower.child.pid }) |pid| try testing.expect(!sys.hasGroup(pid));
    const file = std.c.open(path, std.c.O{ .ACCMODE = .RDONLY });
    defer sys.close(file);
    try testing.expectEqual(2, try sys.read(file, &buf));
    sys.close(t.to);
    try t.close();
}

test "a lost connection takes along a command that hangs as it starts" {
    var t: TestBridge = undefined;
    try t.open();
    const slow = try t.stuck(1, &.{ "sleep", "30" });
    defer sys.close(slow.report);
    try t.start();
    try t.send(.ping, 0, "");
    _ = try t.expect(.pong, 0);
    try t.hangUp();
    t.bridge.stopCommands();
    try testing.expect(isGone(slow.child.pid));
    try t.close();
}

test "a session that hangs as it starts holds up nothing and can be ended" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/session", .{tmp.sub_path}, 0);
    const script = std.c.open(path, std.c.O{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o700));
    _ = try sys.write(script,
        \\#!/bin/sh
        \\cat >/dev/null
        \\i=0; while [ ! -e "$0.go" ] && [ $((i+=1)) -lt 3000 ]; do sleep 0.02; done
        \\echo '{"ok":true}' >&0
        \\
    );
    sys.close(script);

    var t: TestBridge = undefined;
    try t.open();
    t.bridge.self_path = path;
    try t.start();
    try t.send(.create, 1, "{\"id\":\"a\",\"kind\":\"terminal\"}");
    try t.send(.kill, 2, "{\"id\":\"a\"}");
    try t.send(.kill, 3, "{\"id\":\"b\"}");
    try testing.expect(std.mem.find(u8, try t.expect(.err, 3), "NoSuchSession") != null);
    try t.send(.ping, 0, "");
    _ = try t.expect(.pong, 0);

    var go_buf: [256]u8 = undefined;
    const go = std.c.open(try std.fmt.bufPrintSentinel(&go_buf, "{s}.go", .{path}, 0), std.c.O{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o600));
    sys.close(go);
    try testing.expectEqualStrings("{\"id\":\"a\"}", try t.expect(.create_ok, 1));
    // Asked only now. There is no session in this test, which is the answer.
    try testing.expect(std.mem.find(u8, try t.expect(.err, 2), "NoSuchSession") != null);
    try t.close();
}
