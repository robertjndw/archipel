//! One process per session. It owns the pty or the pipes of one program and
//! listens on one unix socket. Nothing is shared with other sessions, so a
//! crash or an upgrade of the helper touches only what it touches.

const std = @import("std");
const build_options = @import("build_options");
const sys = @import("sys.zig");
const frame = @import("frame.zig");
const flow = @import("flow.zig");
const proto = @import("proto.zig");
const vt = @import("vt.zig");
const Queue = @import("queue.zig").Queue;
const Place = @import("place.zig").Place;
const replay = @import("replay.zig");
const reports = @import("reports.zig");
const Allocator = std.mem.Allocator;

/// Flag on terminal data. From the session: this frame asks the terminal
/// something. From the client: the payload starts with the u64 stream position
/// up to which its terminal has seen everything, followed by what it answered.
/// Position and answer travel in one frame, so a connection that dies takes
/// either both or neither, and every question gets exactly one answer.
pub const flag_question: u8 = 1;

/// Output waiting for the client beyond this makes the program wait, as with
/// any terminal that cannot keep up.
const out_high = 64 * 1024;
const in_window = 256 * 1024;
const in_low = 64 * 1024;
const stderr_keep = 32 * 1024;
/// How long a finished session waits for someone to look at the result.
const linger_ms = 24 * 60 * 60 * 1000;
const compress_after_ms = 10_000;
/// More hooks than this at once wait their turn. The deadline is for one that
/// connects and then says nothing; an honest one has given up long before.
const max_hooks = 32;
const hook_limit_ms = 6000;

const Conn = struct {
    fd: sys.fd_t,
    decoder: frame.Decoder = .{},
    out: Queue = .{},
    /// Send what is queued, then hang up.
    closing: bool = false,
    dead: bool = false,
    wants_exit: bool = false,

    fn destroy(self: *Conn, gpa: Allocator) void {
        sys.close(self.fd);
        self.decoder.deinit(gpa);
        self.out.deinit(gpa);
        gpa.destroy(self);
    }
};

/// A hook leaving its report: u32 length, then the report. Nothing is ever sent
/// back, and there is nothing else it could ask for.
const Hook = struct {
    fd: sys.fd_t,
    deadline: i64,
    in: std.ArrayList(u8) = .empty,
    dead: bool = false,
};

/// The one connection that sees output and sends input.
const Client = struct {
    conn: *Conn,
    credit: flow.Credit,
    window: flow.Window,
    /// Input bytes not yet counted as consumed.
    unhandled: usize = 0,
    exit_sent: bool = false,
    /// The report on its way, a copy because the queue may drop it any time.
    report: ?reports.Report = null,
    report_sent: usize = 0,
    /// Number of the last one begun.
    reported: u64 = 0,
};

const Terminal = struct {
    screen: *vt.Screen,
    pty: sys.fd_t,
    /// Output on its way to the client. Empty while detached.
    out: Queue = .{},
    /// Stream position of the last byte added to `out`, and of the last byte
    /// sent, counted from the attach.
    queued: u64 = 0,
    sent: u64 = 0,
    questions: std.ArrayList(Question) = .empty,
    past: replay.Past = .{},
    /// Up to here the client gets output from before it attached. We have
    /// answered what was asked in there.
    repeated: u64 = 0,

    /// An answer we hold back because the client's terminal should give it.
    /// Should the connection die first, nobody would answer and the program
    /// could hang, so then ours goes out after all.
    /// It is somewhere between `from` and `at`, which can be in two frames.
    const Question = struct { from: u64, at: u64, answer: []const u8 };

    fn confirm(self: *Terminal, gpa: Allocator, at: u64) void {
        while (self.questions.items.len > 0 and self.questions.items[0].at <= at) {
            gpa.free(self.questions.orderedRemove(0).answer);
        }
    }
};

const Stdio = struct {
    stdout: sys.fd_t,
    stderr: sys.fd_t,
    out: replay.Replay,
    /// Next offset to send to the client.
    sent: u64 = 0,
    tail: Queue = .{},
};

const Session = struct {
    gpa: Allocator,
    place: Place,
    spec: proto.Create,
    listener: sys.fd_t,
    hook_listener: sys.fd_t,
    signals: sys.fd_t,
    created: i64,

    pid: sys.pid_t,
    /// Where input goes: the pty or the program's stdin. -1 once closed.
    input: sys.fd_t,
    in: Queue = .{},
    /// What the client typed or said, without what it sent twice.
    intake: replay.Intake = .{},
    in_eof: bool = false,
    body: union(enum) { terminal: Terminal, stdio: Stdio },

    exit: ?sys.Exit = null,
    output_done: bool = false,
    last_output: i64,
    /// Set with `exit`.
    ending: flow.Ending = .at(0),
    ended_at: ?i64 = null,
    /// An agent that was told to end by closing its input has until then.
    term_at: ?i64 = null,
    kill_at: ?i64 = null,
    /// Someone asked for the end, so output still on its way is not worth
    /// waiting for. A client that stopped reading must not prevent it.
    unwanted: bool = false,
    quit: bool = false,

    conns: std.ArrayList(*Conn) = .empty,
    client: ?Client = null,
    hooks: std.ArrayList(*Hook) = .empty,
    reports: reports.Reports = .{},

    const Source = union(enum) { listener, hook_listener, signals, conn: *Conn, hook: *Hook, input, output, stderr };

    fn run(self: *Session) !void {
        var fds: std.ArrayList(sys.pollfd) = .empty;
        var sources: std.ArrayList(Source) = .empty;
        while (true) {
            self.sweep();
            // The name is free by now and nobody waits, so this only sees to it
            // that nothing of the program is left.
            if (self.quit and self.conns.items.len == 0 and self.kill_at == null) return;

            fds.clearRetainingCapacity();
            sources.clearRetainingCapacity();
            const add = struct {
                fn add(s: *Session, f: *std.ArrayList(sys.pollfd), o: *std.ArrayList(Source), fd: sys.fd_t, events: i16, source: Source) !void {
                    // macOS reports a hangup even with nothing asked for, so a
                    // descriptor we do not care about now has to stay out.
                    if (fd < 0 or events == 0) return;
                    try f.append(s.gpa, .{ .fd = fd, .events = events, .revents = 0 });
                    try o.append(s.gpa, source);
                }
            }.add;
            try add(self, &fds, &sources, self.signals, sys.POLL.IN, .signals);
            if (!self.quit) try add(self, &fds, &sources, self.listener, sys.POLL.IN, .listener);
            if (!self.quit and self.hooks.items.len < max_hooks) try add(self, &fds, &sources, self.hook_listener, sys.POLL.IN, .hook_listener);
            for (self.hooks.items) |hook| try add(self, &fds, &sources, hook.fd, sys.POLL.IN, .{ .hook = hook });
            for (self.conns.items) |conn| {
                const events: i16 = (if (conn.closing) 0 else @as(i16, sys.POLL.IN)) | (if (conn.out.len() > 0) @as(i16, sys.POLL.OUT) else 0);
                try add(self, &fds, &sources, conn.fd, events, .{ .conn = conn });
            }
            if (self.in.len() > 0) try add(self, &fds, &sources, self.input, sys.POLL.OUT, .input);
            if (self.wantsOutput()) try add(self, &fds, &sources, self.outputFd(), sys.POLL.IN, .output);
            if (self.body == .stdio) try add(self, &fds, &sources, self.body.stdio.stderr, sys.POLL.IN, .stderr);

            sys.poll(fds.items, self.timeout());

            for (fds.items, sources.items) |p, source| {
                if (p.revents == 0) continue;
                switch (source) {
                    .listener => self.accept(),
                    .hook_listener => _ = self.acceptHook(),
                    .hook => |hook| self.readHook(hook),
                    .signals => self.onSignals(),
                    .conn => |conn| self.onConn(conn, p.revents),
                    .input => self.flushInput(),
                    .output => try self.readOutput(),
                    .stderr => self.readStderr(),
                }
            }
            try self.onTime();
            self.sweepHooks();
            self.pump() catch self.dropClient();
        }
    }

    // MARK: Time

    fn timeout(self: *Session) ?i64 {
        const now = sys.now();
        var next: ?i64 = null;
        if (self.term_at) |t| next = earlier(next, t);
        if (self.kill_at) |t| next = earlier(next, t);
        for (self.hooks.items) |hook| next = earlier(next, hook.deadline);
        const ending = self.exit != null and self.ended_at == null;
        if (ending and self.unwanted) return 0;
        if (ending and self.wantsOutput()) next = earlier(next, self.ending.due());
        if (self.ended_at) |t| next = earlier(next, t + linger_ms);
        if (self.body == .terminal and self.last_output != 0 and !ending) next = earlier(next, self.last_output + compress_after_ms);
        return if (next) |t| @max(t - now, 0) else null;
    }

    fn earlier(a: ?i64, b: i64) i64 {
        return if (a) |t| @min(t, b) else b;
    }

    fn onTime(self: *Session) !void {
        const now = sys.now();
        if (self.term_at) |t| if (now >= t) self.terminate();
        if (self.kill_at) |t| if (now >= t) {
            self.kill_at = null;
            if (self.body == .stdio) sys.killGroup(self.pid, 9) else self.signalAll(9);
        };
        for (self.hooks.items) |hook| if (now >= hook.deadline) {
            hook.dead = true;
        };
        // A background job can hold the pty open long after the shell is
        // gone. The session is over when its program is, plus a moment for
        // the last output.
        if (self.exit != null and self.ended_at == null and (self.unwanted or self.output_done or try self.isOutputOver(now))) {
            self.gatherReports();
            self.closeOutput();
            self.ended_at = now;
            // A program that ignores the hangup of its terminal, as under nohup,
            // means to outlive it.
            if (self.body == .terminal) self.kill_at = null;
        }
        if (self.ended_at) |t| if (now >= t + linger_ms) self.stop();
        if (self.body == .terminal and self.last_output != 0 and now >= self.last_output + compress_after_ms) {
            // Zero marks "nothing new since the last time".
            if (self.exit == null or self.ended_at != null) {
                self.body.terminal.screen.compress();
                self.last_output = 0;
            }
        }
    }

    fn isOutputOver(self: *Session, now: i64) !bool {
        // The window may only just have opened again, with the end still unread.
        if (now >= self.ending.due() and !self.ending.has_all) try self.readOutput();
        return self.output_done or (self.wantsOutput() and self.ending.has_all and now >= self.ending.due());
    }

    fn stop(self: *Session) void {
        if (self.quit) return;
        self.quit = true;
        self.place.giveUp(self.spec.id);
        for (self.conns.items) |conn| conn.closing = true;
    }

    // MARK: The program

    fn outputFd(self: *Session) sys.fd_t {
        if (self.output_done) return -1;
        return switch (self.body) {
            .terminal => |t| t.pty,
            .stdio => |s| s.stdout,
        };
    }

    fn wantsOutput(self: *Session) bool {
        return switch (self.body) {
            .terminal => |*t| self.client == null or t.out.len() < out_high,
            .stdio => |*s| s.out.room() > 0,
        };
    }

    fn readOutput(self: *Session) !void {
        var buf: [16 * 1024]u8 = undefined;
        // A few rounds per wakeup, because Linux hands out at most 4 KB of a
        // pty at a time. Not endless, or a flood would lock out the client.
        for (0..8) |_| {
            if (!self.wantsOutput() or self.output_done) return;
            const limit = switch (self.body) {
                .terminal => buf.len,
                .stdio => |*s| @min(buf.len, s.out.room()),
            };
            const n = sys.read(self.outputFd(), buf[0..limit]) catch |err| switch (err) {
                error.WouldBlock => return self.ending.ranDry(),
                error.Closed => 0,
            };
            self.last_output = sys.now();
            self.ending.read(n, sys.now());
            if (n == 0) return self.closeOutput();
            switch (self.body) {
                .terminal => |*t| try self.onTerminalOutput(t, buf[0..n]),
                .stdio => |*s| try s.out.append(self.gpa, buf[0..n]),
            }
        }
    }

    fn onTerminalOutput(self: *Session, t: *Terminal, bytes: []const u8) !void {
        t.screen.feed(bytes);
        const replies = t.screen.replies.items;
        try t.past.add(self.gpa, bytes, replies.len > 0);
        if (self.client == null) return self.answer(replies);
        try t.out.append(self.gpa, bytes);
        t.queued += bytes.len;
        if (replies.len > 0) try t.questions.append(self.gpa, .{ .from = t.queued - bytes.len, .at = t.queued, .answer = try self.gpa.dupe(u8, replies) });
    }

    /// Ours, not the user's, so it may be dropped when the program ignores
    /// its input while asking on and on.
    fn answer(self: *Session, bytes: []const u8) void {
        if (bytes.len == 0 or self.in.len() + bytes.len > in_low) return;
        self.in.append(self.gpa, bytes) catch return;
        self.flushInput();
    }

    fn closeOutput(self: *Session) void {
        if (self.output_done) return;
        switch (self.body) {
            .terminal => |*t| {
                if (self.input == t.pty) self.input = -1;
                sys.close(t.pty);
            },
            .stdio => |*s| sys.close(s.stdout),
        }
        self.output_done = true;
    }

    fn readStderr(self: *Session) void {
        const s = &self.body.stdio;
        var buf: [8 * 1024]u8 = undefined;
        const n = sys.read(s.stderr, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Closed => 0,
        };
        if (n == 0) {
            sys.close(s.stderr);
            s.stderr = -1;
            return;
        }
        s.tail.append(self.gpa, buf[0..n]) catch return;
        if (s.tail.len() > stderr_keep) s.tail.consume(s.tail.len() - stderr_keep);
    }

    fn flushInput(self: *Session) void {
        while (self.in.len() > 0 and self.input >= 0) {
            const n = sys.write(self.input, self.in.readable()) catch |err| switch (err) {
                error.WouldBlock => break,
                error.Closed => {
                    // The program closed its stdin. It may still be working,
                    // so only the input is over.
                    self.closeInput();
                    break;
                },
            };
            self.in.consume(n);
        }
        if (self.input < 0) self.in.consume(self.in.len());
        if (self.in.len() == 0 and self.in_eof) self.closeInput();
        self.in.trim(self.gpa);
    }

    fn closeInput(self: *Session) void {
        if (self.input < 0) return;
        if (self.body == .stdio) sys.close(self.input);
        self.input = -1;
    }

    fn signalAll(self: *Session, sig: u8) void {
        if (self.exit != null) return;
        // The job in front has a process group of its own.
        if (self.body == .terminal and !self.output_done) {
            if (sys.foregroundGroup(self.body.terminal.pty)) |group| if (group != self.pid) sys.killGroup(group, sig);
        }
        sys.killGroup(self.pid, sig);
    }

    /// Ends the program and what it started, the way `ChildProcess.shutdown` in
    /// ACPKit does on the Mac: Codex takes up to 4.2 s to clean up after its input
    /// closed, and a TERM before that cuts it off.
    fn end(self: *Session, now: bool) void {
        self.unwanted = true;
        if (self.kill_at != null) return;
        if (now or self.body == .terminal or self.exit != null) return self.terminate();
        if (self.term_at != null) return;
        self.term_at = sys.now() + 5000;
        self.in_eof = true;
        self.flushInput();
    }

    fn terminate(self: *Session) void {
        self.unwanted = true;
        self.term_at = null;
        switch (self.body) {
            // A shell ignores TERM but takes the hint when its terminal hangs up.
            .terminal => if (self.exit != null) return else self.signalAll(1),
            // Also after its exit, for what it left behind.
            .stdio => sys.killGroup(self.pid, 15),
        }
        self.kill_at = sys.now() + 2000;
    }

    fn onSignals(self: *Session) void {
        var buf: [64]u8 = undefined;
        const n = sys.read(self.signals, &buf) catch return;
        for (buf[0..n]) |sig| if (sig == @backingInt(sys.SIG.TERM)) {
            self.terminate();
            self.stop();
        };
        // Reaped only when we are done, so that signals to its group can never
        // reach another one with the same number.
        if (self.exit == null) if (sys.hasExited(self.pid)) |exit| {
            self.exit = exit;
            self.last_output = sys.now();
            self.ending = .at(self.last_output);
            if (self.term_at != null) self.terminate();
        };
    }

    // MARK: Reports

    fn acceptHook(self: *Session) bool {
        const fd = std.c.accept(self.hook_listener, null, null);
        if (fd < 0) return false;
        sys.cloexec(fd);
        sys.nonblock(fd);
        const hook = self.gpa.create(Hook) catch {
            sys.close(fd);
            return true;
        };
        hook.* = .{ .fd = fd, .deadline = sys.now() + hook_limit_ms };
        self.hooks.append(self.gpa, hook) catch self.destroyHook(hook);
        return true;
    }

    /// Takes all that is there. An agent that runs one hook after the other
    /// means the order, and the first one can be gone with its report still in
    /// the socket when the second connects.
    fn readHook(self: *Session, hook: *Hook) void {
        var buf: [32 * 1024]u8 = undefined;
        while (!hook.dead) {
            const n = sys.read(hook.fd, &buf) catch |err| switch (err) {
                error.WouldBlock => return,
                error.Closed => 0,
            };
            if (n == 0) break;
            hook.in.appendSlice(self.gpa, buf[0..n]) catch break;
            const bytes = hook.in.items;
            if (bytes.len < 4) continue;
            const len = std.mem.readInt(u32, bytes[0..4], .little);
            if (len > reports.max_report) break;
            if (bytes.len - 4 < len) continue;
            self.reports.add(self.gpa, bytes[4..][0..len]) catch {};
            break;
        }
        hook.dead = true;
    }

    fn sweepHooks(self: *Session) void {
        var i: usize = 0;
        while (i < self.hooks.items.len) {
            if (self.hooks.items[i].dead) self.destroyHook(self.hooks.orderedRemove(i)) else i += 1;
        }
    }

    fn destroyHook(self: *Session, hook: *Hook) void {
        sys.close(hook.fd);
        hook.in.deinit(self.gpa);
        self.gpa.destroy(hook);
    }

    /// The agent's last hook and its exit can show up in the same moment, and
    /// after the exit a client listens no more.
    fn gatherReports(self: *Session) void {
        // Rounds, since only so many hooks fit at once, and not endless.
        for (0..8) |_| {
            while (self.hooks.items.len < max_hooks and self.acceptHook()) {}
            if (self.hooks.items.len == 0) return;
            for (self.hooks.items) |hook| self.readHook(hook);
            self.sweepHooks();
        }
    }

    /// One piece of a report. False if there is none to send.
    fn sendReport(self: *Session, client: *Client) !bool {
        if (client.exit_sent) return false;
        if (client.report == null) {
            const next = self.reports.after(client.reported) orelse return false;
            client.report = .{ .number = next.number, .blob = try self.gpa.dupe(u8, next.blob) };
            client.report_sent = 0;
            client.reported = next.number;
        }
        const report = client.report.?;
        const rest = report.blob[client.report_sent..];
        const n = @min(rest.len, frame.data_chunk);
        var number: [8]u8 = undefined;
        std.mem.writeInt(u64, &number, report.number, .little);
        try frame.appendParts(&client.conn.out, self.gpa, .report, if (n < rest.len) frame.report_more else 0, 0, &.{ &number, rest[0..n] });
        client.report_sent += n;
        if (n == rest.len) self.forgetReport(client);
        return true;
    }

    fn forgetReport(self: *Session, client: *Client) void {
        if (client.report) |report| self.gpa.free(report.blob);
        client.report = null;
    }

    // MARK: Connections

    fn accept(self: *Session) void {
        const fd = std.c.accept(self.listener, null, null);
        if (fd < 0) return;
        sys.cloexec(fd);
        sys.nonblock(fd);
        const conn = self.gpa.create(Conn) catch return sys.close(fd);
        conn.* = .{ .fd = fd };
        self.conns.append(self.gpa, conn) catch conn.destroy(self.gpa);
    }

    fn sweep(self: *Session) void {
        var i: usize = 0;
        while (i < self.conns.items.len) {
            const conn = self.conns.items[i];
            if (conn.closing and conn.out.len() == 0) conn.dead = true;
            if (!conn.dead) {
                i += 1;
                continue;
            }
            if (self.isClient(conn)) self.dropClient();
            conn.destroy(self.gpa);
            _ = self.conns.swapRemove(i);
        }
    }

    fn isClient(self: *Session, conn: *Conn) bool {
        return if (self.client) |c| c.conn == conn else false;
    }

    fn dropClient(self: *Session) void {
        const client = if (self.client) |*c| c else return;
        client.conn.closing = true;
        self.forgetReport(client);
        self.client = null;
        if (self.body == .terminal) {
            const t = &self.body.terminal;
            for (t.questions.items) |q| {
                self.answer(q.answer);
                self.gpa.free(q.answer);
            }
            t.questions.clearAndFree(self.gpa);
            t.out.deinit(self.gpa);
            t.queued = 0;
            t.sent = 0;
            t.repeated = 0;
        }
    }

    fn onConn(self: *Session, conn: *Conn, revents: i16) void {
        if (conn.dead) return;
        if (revents & sys.POLL.OUT != 0) flushConn(conn);
        if (conn.closing) {
            // macOS reports a hangup without POLLOUT, so the write that would
            // fail never happens and poll returns at once, forever.
            if (revents & (sys.POLL.HUP | sys.POLL.ERR) != 0) conn.dead = true;
            return;
        }
        if (revents & (sys.POLL.IN | sys.POLL.HUP | sys.POLL.ERR) == 0) return;
        var buf: [32 * 1024]u8 = undefined;
        const n = sys.read(conn.fd, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Closed => 0,
        };
        if (n == 0) {
            conn.dead = true;
            return;
        }
        self.onBytes(conn, buf[0..n]) catch |err| {
            self.send(conn, .err, proto.Failure{ .code = @errorName(err) }) catch {};
            if (self.isClient(conn)) self.dropClient();
            conn.closing = true;
        };
    }

    fn onBytes(self: *Session, conn: *Conn, bytes: []const u8) !void {
        try conn.decoder.feed(self.gpa, bytes);
        while (try conn.decoder.next()) |f| {
            if (conn.closing) return;
            try self.onFrame(conn, f);
        }
        conn.decoder.buf.trim(self.gpa);
    }

    fn flushConn(conn: *Conn) void {
        while (conn.out.len() > 0) {
            const n = sys.write(conn.fd, conn.out.readable()) catch |err| switch (err) {
                error.WouldBlock => return,
                error.Closed => {
                    conn.dead = true;
                    return;
                },
            };
            conn.out.consume(n);
        }
    }

    fn send(self: *Session, conn: *Conn, t: frame.Type, value: anytype) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        try frame.append(&conn.out, self.gpa, t, 0, 0, try proto.encode(arena.allocator(), value));
    }

    fn onFrame(self: *Session, conn: *Conn, f: frame.Frame) !void {
        switch (f.type) {
            .info => return self.send(conn, .info_ok, self.info()),
            .attach => return self.attach(conn, f.payload),
            .kill => {
                conn.wants_exit = true;
                var arena: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena.deinit();
                const req = try proto.parse(proto.Kill, arena.allocator(), f.payload);
                return self.end(req.now);
            },
            else => {},
        }
        if (!self.isClient(conn)) return;
        const client = &self.client.?;
        switch (f.type) {
            .window => try client.credit.grant(try int(u32, f.payload)),
            .data => {
                // Only the terminal's own answers come without an offset. They
                // belong to one connection and must not be sent again.
                if (self.body != .terminal or f.flags & flag_question == 0) return error.OffsetRequired;
                if (f.payload.len < 8) return error.BadFrame;
                const at = std.mem.readInt(u64, f.payload[0..8], .little);
                self.body.terminal.confirm(self.gpa, at);
                const bytes = f.payload[8..];
                try client.window.received(bytes.len);
                client.unhandled += bytes.len;
                if (self.input >= 0 and at > self.body.terminal.repeated) try self.in.append(self.gpa, bytes);
                self.flushInput();
            },
            .data_at => {
                if (f.payload.len < 8) return error.BadFrame;
                const bytes = f.payload[8..];
                try client.window.received(bytes.len);
                client.unhandled += bytes.len;
                const fresh = try self.intake.accept(std.mem.readInt(u64, f.payload[0..8], .little), bytes);
                if (self.input >= 0) try self.in.append(self.gpa, fresh);
                var at: [8]u8 = undefined;
                std.mem.writeInt(u64, &at, self.intake.next, .little);
                try frame.append(&conn.out, self.gpa, .ack, 0, 0, &at);
                self.flushInput();
            },
            .ack => {
                if (self.body != .stdio) return error.TerminalHasNoOffsets;
                try self.body.stdio.out.ack(self.gpa, try int(u64, f.payload));
            },
            .report_ack => self.reports.ack(self.gpa, try int(u64, f.payload)),
            .eof => if (self.body == .stdio) {
                self.in_eof = true;
                self.flushInput();
            },
            .resize => {
                if (f.payload.len != 8) return error.BadFrame;
                var n: [4]u16 = undefined;
                for (&n, 0..) |*v, i| v.* = std.mem.readInt(u16, f.payload[i * 2 ..][0..2], .little);
                try self.resize(.{ .cols = n[0], .rows = n[1], .xpixel = n[2], .ypixel = n[3] });
            },
            .signal => self.signalAll(try int(u8, f.payload)),
            .stderr_tail => if (self.body == .stdio)
                try frame.append(&conn.out, self.gpa, .stderr_tail, 0, 0, self.body.stdio.tail.readable()),
            .detach => {
                self.dropClient();
                try self.send(conn, .detached, proto.Detached{ .reason = "asked" });
            },
            .close => if (self.ended_at != null) {
                try self.send(conn, .detached, proto.Detached{ .reason = "closed" });
                self.stop();
            },
            else => {},
        }
    }

    fn int(comptime T: type, payload: []const u8) !T {
        if (payload.len != @sizeOf(T)) return error.BadFrame;
        return std.mem.readInt(T, payload[0..@sizeOf(T)], .little);
    }

    fn resize(self: *Session, size: vt.Size) !void {
        if (self.body != .terminal or size.cols == 0 or size.rows == 0) return;
        const t = &self.body.terminal;
        if (size.cols != t.screen.size.cols or size.rows != t.screen.size.rows) t.past.forget();
        try t.screen.resize(size);
        // Whatever the resize made our terminal say, the attached one says too.
        t.screen.replies.clearRetainingCapacity();
        if (!self.output_done) sys.resizePty(t.pty, winsize(size));
    }

    fn attach(self: *Session, conn: *Conn, payload: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const req = try proto.parse(proto.Attach, arena.allocator(), payload);
        // Checked before the old client goes, so a bad request changes nothing.
        if (self.body == .stdio) _ = try self.body.stdio.out.from(req.resume_from);

        // The newest one wins. After a dropped network the old connection may
        // still look alive here for a while, and the user is on the new one.
        if (self.client) |old| if (old.conn != conn) {
            self.dropClient();
            try self.send(old.conn, .detached, proto.Detached{ .reason = "taken" });
        } else return error.AlreadyAttached;

        var client: Client = .{ .conn = conn, .credit = .{}, .window = .init(in_window) };
        try client.credit.grant(req.window);
        if (self.in.len() > in_low) {
            // The program still ignores what it got before.
            client.window.open = 0;
            client.unhandled = in_window;
        }
        var ok: proto.AttachOk = .{ .kind = self.spec.kind, .window = client.window.open, .in_next = self.intake.next };
        switch (self.body) {
            .stdio => |*s| {
                s.sent = req.resume_from;
                ok.out_end = s.out.end();
                try self.send(conn, .attach_ok, ok);
            },
            .terminal => |*t| {
                if (req.theme) |theme| t.screen.setTheme(theme);
                // Reflowed to the new width before it is written out, so that
                // it is not wrapped a second time on arrival.
                if (req.size) |size| try self.resize(size);
                if (t.past.since(req.resume_from)) |missed| {
                    ok.screen = 0;
                    ok.out_end = req.resume_from;
                    try self.send(conn, .attach_ok, ok);
                    try t.out.append(self.gpa, missed);
                    t.repeated = missed.len;
                    // The terminal answers these all the same, and has to be
                    // told that its answers are none of the user's typing.
                    for (t.past.asked.items) |asked| if (asked.to > req.resume_from)
                        try t.questions.append(self.gpa, .{ .from = asked.from -| req.resume_from, .at = asked.to - req.resume_from, .answer = "" });
                } else {
                    const state = try t.screen.snapshot();
                    defer self.gpa.free(state);
                    ok.screen = state.len;
                    ok.out_end = t.past.end();
                    try self.send(conn, .attach_ok, ok);
                    try t.out.append(self.gpa, state);
                }
                t.queued = t.out.len();
            },
        }
        self.client = client;
    }

    /// Moves what the client allows from the session to its connection.
    fn pump(self: *Session) !void {
        if (self.ended_at) |_| {
            for (self.conns.items) |conn| if (conn.wants_exit) {
                conn.wants_exit = false;
                try self.send(conn, .exit, self.exitInfo());
                self.stop();
            };
        }
        const client = if (self.client) |*c| c else return;
        const conn = client.conn;
        if (client.unhandled > 0 and self.in.len() <= in_low) {
            const grant = client.window.consumed(client.unhandled);
            client.unhandled = 0;
            if (grant) |n| {
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, n, .little);
                try frame.append(&conn.out, self.gpa, .window, 0, 0, &buf);
            }
        }
        // Until the socket is full or nothing is left. Stopping earlier would
        // leave output lying here with no event to come back for it.
        while (try self.fill(client)) {
            flushConn(conn);
            if (conn.dead or conn.out.len() > 0) break;
        }
        flushConn(conn);
        conn.out.trim(self.gpa);
    }

    /// Turns pending output into frames, up to the high mark. True if there
    /// is more that the client would take.
    fn fill(self: *Session, client: *Client) !bool {
        const conn = client.conn;
        var rest: usize = 0;
        while (conn.out.len() < out_high) {
            // Piece by piece in turn with the output, so neither holds up the other.
            const reported = try self.sendReport(client);
            const pending = switch (self.body) {
                .terminal => |*t| t.out.readable(),
                .stdio => |*s| try s.out.from(s.sent),
            };
            rest = pending.len;
            // A question in the repeated part and one after it are answered in
            // different ways, so they never share a frame.
            const most = switch (self.body) {
                .terminal => |*t| if (t.sent < t.repeated) t.repeated - t.sent else frame.data_chunk,
                .stdio => frame.data_chunk,
            };
            const n = client.credit.take(@intCast(@min(pending.len, frame.data_chunk, most)));
            if (n == 0) if (reported) continue else break;
            rest -= n;
            switch (self.body) {
                .terminal => |*t| {
                    t.sent += n;
                    const asks = for (t.questions.items) |q| {
                        if (q.at > t.sent - n and q.from < t.sent) break true;
                    } else false;
                    try frame.append(&conn.out, self.gpa, .data, if (asks) flag_question else 0, 0, pending[0..n]);
                    t.out.consume(n);
                    t.out.trim(self.gpa);
                },
                .stdio => |*s| {
                    var at: [8]u8 = undefined;
                    std.mem.writeInt(u64, &at, s.sent, .little);
                    try frame.appendParts(&conn.out, self.gpa, .data_at, 0, 0, &.{ &at, pending[0..n] });
                    s.sent += n;
                },
            }
        }
        const more_reports = !client.exit_sent and (client.report != null or self.reports.after(client.reported) != null);
        if (self.ended_at != null and rest == 0 and !more_reports and !client.exit_sent and conn.out.len() < out_high) {
            client.exit_sent = true;
            try self.send(conn, .exit, self.exitInfo());
        }
        return more_reports or (rest > 0 and client.credit.available > 0);
    }

    fn exitInfo(self: *Session) proto.Exit {
        return .from(self.exit.?, if (self.body == .stdio) self.body.stdio.out.end() else 0);
    }

    fn info(self: *Session) proto.Info {
        var i: proto.Info = .{
            .id = self.spec.id,
            .version = build_options.version,
            .kind = self.spec.kind,
            .running = self.ended_at == null,
            .attached = self.client != null,
            .pid = self.pid,
            .created = self.created,
            .meta = self.spec.meta,
            .reports = @intCast(self.reports.items.items.len),
        };
        if (self.exit) |exit| switch (exit) {
            .code => |c| i.code = c,
            .signal => |s| i.signal = s,
        };
        switch (self.body) {
            .terminal => |*t| {
                i.title = t.screen.title();
                i.pwd = t.screen.pwd();
                i.cols = t.screen.size.cols;
                i.rows = t.screen.size.rows;
            },
            .stdio => |*s| {
                i.out_end = s.out.end();
                i.out_held = s.out.held.len();
                i.blocked = s.out.room() == 0;
            },
        }
        return i;
    }
};

fn winsize(size: vt.Size) sys.winsize {
    return .{ .row = size.rows, .col = size.cols, .xpixel = size.xpixel, .ypixel = size.ypixel };
}

/// Runs in the detached process. Standard input is a socket to the bridge:
/// it brings the request, takes back one answer and is then closed.
pub fn main(gpa: Allocator, dir: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    const arena = arena_state.allocator();
    var session = start(gpa, arena, dir) catch |err| {
        answerBridge(arena, proto.Failure{ .code = @errorName(err), .message = failureText(arena) });
        return;
    };
    answerBridge(arena, .{ .ok = true });
    session.run() catch session.terminate();
    _ = sys.reap(session.pid);
    // Only if `stop` has not done it. A slow connection can keep us here for
    // a while after that, and by then the name may belong to a new session.
    if (!session.quit) session.place.giveUp(session.spec.id);
}

var failure: sys.Failure = .{};

fn failureText(arena: Allocator) []const u8 {
    if (failure.errno == .SUCCESS) return "";
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ @tagName(failure.stage), @tagName(failure.errno) }) catch "";
}

fn answerBridge(arena: Allocator, value: anytype) void {
    const text = proto.encode(arena, value) catch return;
    _ = sys.write(0, text) catch {};
    const null_fd = std.c.open("/dev/null", std.c.O{ .ACCMODE = .RDWR });
    _ = std.c.dup2(null_fd, 0);
    if (null_fd > 2) sys.close(null_fd);
}

fn start(gpa: Allocator, arena: Allocator, dir: []const u8) !Session {
    var request: std.ArrayList(u8) = .empty;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = try sys.read(0, &buf);
        if (n == 0) break;
        try request.appendSlice(arena, buf[0..n]);
    }
    const spec = try proto.parse(proto.Create, arena, request.items);
    const place = try Place.open(arena, dir);
    // Listening comes before starting the program: whoever finds the name
    // taken must not have run anything yet.
    const listeners = try place.listen(spec.id);
    errdefer {
        place.giveUp(spec.id);
        sys.close(listeners.session);
        sys.close(listeners.reports);
        sys.close(listeners.life);
    }
    const signals = try sys.signals();

    const cmd = try proto.command(arena, spec.argv, spec.cwd, spec.env, spec.kind == .terminal, try place.reportsPath(arena, spec.id));
    var session: Session = .{
        .gpa = gpa,
        .place = place,
        .spec = spec,
        .listener = listeners.session,
        .hook_listener = listeners.reports,
        .signals = signals,
        .created = sys.unixTime(),
        .last_output = sys.now(),
        .pid = undefined,
        .input = undefined,
        .body = undefined,
    };
    switch (spec.kind) {
        .terminal => {
            const screen = try vt.Screen.create(gpa, spec.size, spec.scrollback);
            screen.setTheme(spec.theme);
            const child = try sys.spawnPty(cmd, winsize(spec.size), &failure);
            session.pid = child.pid;
            session.input = child.pty;
            session.body = .{ .terminal = .{ .screen = screen, .pty = child.pty } };
        },
        .stdio => {
            const child = try sys.spawnPipes(cmd, &failure);
            session.pid = child.pid;
            session.input = child.stdin;
            session.body = .{ .stdio = .{
                .stdout = child.stdout,
                .stderr = child.stderr,
                .out = .{ .limit = @max(spec.buffer, frame.data_chunk) },
            } };
        },
    }
    return session;
}
