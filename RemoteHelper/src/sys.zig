//! The few system calls the helper needs, on top of libc. std.Io is built
//! around files and tasks and offers neither ptys nor a poll loop.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const fd_t = c.fd_t;
pub const pid_t = c.pid_t;
pub const winsize = c.winsize;
pub const SIG = c.SIG;
pub const pollfd = c.pollfd;
pub const POLL = c.POLL;

extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const winsize) c_int;
extern "c" fn login_tty(fd: c_int) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitid(kind: c_uint, id: c_uint, info: *c.siginfo_t, options: c_int) c_int;
extern "c" fn flock(fd: c_int, op: c_int) c_int;
extern "c" fn tcgetpgrp(fd: c_int) pid_t;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, size: *u32) c_int;

pub fn errno() c.E {
    return @fromBackingInt(@intCast(c._errno().*));
}

fn interrupted() bool {
    return errno() == .INTR;
}

pub const ReadError = error{ WouldBlock, Closed };

/// Zero bytes means end of file. EIO counts as that too: Linux reports it on
/// a pty once the last program holding the other side is gone.
pub fn read(fd: fd_t, buf: []u8) ReadError!usize {
    while (true) {
        const n = c.read(fd, buf.ptr, buf.len);
        if (n >= 0) return @intCast(n);
        switch (errno()) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .IO => return 0,
            else => return error.Closed,
        }
    }
}

pub fn write(fd: fd_t, bytes: []const u8) ReadError!usize {
    while (true) {
        const n = c.write(fd, bytes.ptr, bytes.len);
        if (n >= 0) return @intCast(n);
        switch (errno()) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => return error.Closed,
        }
    }
}

pub fn close(fd: fd_t) void {
    _ = c.close(fd);
}

/// Timeout in milliseconds, null waits forever.
pub fn poll(fds: []pollfd, timeout: ?i64) void {
    const ms: c_int = if (timeout) |t| @intCast(std.math.clamp(t, 0, 60_000)) else -1;
    // An interrupted poll leaves stale results that would look like events.
    if (c.poll(fds.ptr, @intCast(fds.len), ms) < 0) for (fds) |*p| {
        p.revents = 0;
    };
}

pub fn nonblock(fd: fd_t) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    const bit: c_int = @bitCast(c.O{ .NONBLOCK = true });
    _ = c.fcntl(fd, c.F.SETFL, flags | bit);
}

pub fn cloexec(fd: fd_t) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

/// macOS has no pipe2, so close-on-exec is set right after. The helper has
/// one thread, so nothing can fork in between.
pub fn pipe() ![2]fd_t {
    var fds: [2]fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    for (fds) |fd| cloexec(fd);
    return fds;
}

/// Milliseconds that stand still while the machine sleeps, or a remote laptop
/// would wake up to find every deadline missed.
pub fn now() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(if (builtin.os.tag == .linux) .MONOTONIC else .UPTIME_RAW, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

pub fn unixTime() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

pub fn sleepMs(ms: i64) void {
    var none: [0]pollfd = .{};
    poll(&none, ms);
}

pub fn lock(fd: fd_t) void {
    const exclusive = 2;
    while (flock(fd, exclusive) != 0 and interrupted()) {}
}

/// Whether someone else holds `lock` on the same file. Does not wait.
pub fn isLocked(fd: fd_t) bool {
    const shared_nonblocking = 1 | 4;
    return flock(fd, shared_nonblocking) != 0 and errno() == .AGAIN;
}

// MARK: Signals

var signal_pipe: [2]fd_t = .{ -1, -1 };

fn onSignal(sig: SIG) callconv(.c) void {
    const saved = c._errno().*;
    const byte: [1]u8 = .{@intCast(@backingInt(sig))};
    _ = c.write(signal_pipe[1], &byte, 1);
    c._errno().* = saved;
}

fn setHandler(sig: SIG, handler: ?c.Sigaction.handler_fn) void {
    var act: c.Sigaction = std.mem.zeroes(c.Sigaction);
    act.handler = .{ .handler = handler };
    _ = c.sigaction(sig, &act, null);
}

/// Makes CHLD and TERM arrive on the returned descriptor, one byte each.
/// PIPE and HUP are ignored: a dying connection must show up as a failed
/// write and never as the end of the process.
pub fn signals() !fd_t {
    signal_pipe = try pipe();
    for (signal_pipe) |fd| nonblock(fd);
    setHandler(.CHLD, onSignal);
    setHandler(.TERM, onSignal);
    setHandler(.PIPE, SIG.IGN);
    setHandler(.HUP, SIG.IGN);
    return signal_pipe[0];
}

/// Ignored signals survive exec. Without this, `yes | head` would never end
/// in a remote shell, and closing a terminal would not stop its programs.
fn defaultSignals() void {
    for ([_]SIG{ .CHLD, .TERM, .PIPE, .HUP, .INT, .QUIT, .TSTP, .TTIN, .TTOU }) |sig| setHandler(sig, SIG.DFL);
    var none: c.sigset_t = std.mem.zeroes(c.sigset_t);
    _ = c.sigprocmask(c.SIG.SETMASK, &none, null);
}

pub fn killGroup(pid: pid_t, sig: u8) void {
    _ = c.kill(-pid, @fromBackingInt(@as(@typeInfo(SIG).@"enum".tag_type, @intCast(sig))));
}

/// Whether anything is left in a group whose leader was reaped.
pub fn hasGroup(pid: pid_t) bool {
    return c.kill(-pid, @fromBackingInt(0)) == 0;
}

/// For a child that may not lead its group yet, moments after the fork.
pub fn killChild(pid: pid_t, sig: u8) void {
    const signal: SIG = @fromBackingInt(@as(@typeInfo(SIG).@"enum".tag_type, @intCast(sig)));
    if (c.kill(-pid, signal) != 0) _ = c.kill(pid, signal);
}

pub fn foregroundGroup(pty: fd_t) ?pid_t {
    const group = tcgetpgrp(pty);
    return if (group > 1) group else null;
}

/// For a hook, where every way out is a silent success: too slow, crashed, or
/// the other side of a pipe gone.
pub fn exitQuietly() void {
    for ([_]SIG{ .ALRM, .SEGV, .BUS, .ILL, .FPE, .TRAP, .ABRT }) |sig| setHandler(sig, onQuietEnd);
    setHandler(.PIPE, SIG.IGN);
}

fn onQuietEnd(_: SIG) callconv(.c) void {
    c._exit(0);
}

// MARK: Children

pub const Exit = union(enum) { code: u8, signal: u8 };

/// Null while the child is still running.
pub fn reap(pid: pid_t) ?Exit {
    var status: c_int = 0;
    if (c.waitpid(pid, &status, c.W.NOHANG) != pid) return null;
    const s: u32 = @bitCast(status);
    if (s & 0x7f == 0) return .{ .code = @truncate(s >> 8) };
    return .{ .signal = @truncate(s & 0x7f) };
}

/// Like `reap`, but the child keeps its place in the process table. Until it is
/// reaped nothing else can get its number, so its group can still be signalled.
pub fn hasExited(pid: pid_t) ?Exit {
    const by_pid = 1;
    const exited: c_int = 4;
    // WNOWAIT, which std lacks for macOS.
    const and_stays: c_int = if (builtin.os.tag == .linux) 0x1000000 else 0x20;
    var info: c.siginfo_t = std.mem.zeroes(c.siginfo_t);
    if (waitid(by_pid, @intCast(pid), &info, exited | c.W.NOHANG | and_stays) != 0) return null;
    const found, const status = if (builtin.os.tag == .linux) .{
        info.fields.common.first.piduid.pid,
        info.fields.common.second.sigchld.status,
    } else .{ info.pid, info.status };
    if (found != pid) return null;
    const by_itself = 1;
    return if (info.code == by_itself) .{ .code = @truncate(@as(c_uint, @bitCast(status))) } else .{ .signal = @intCast(status & 0x7f) };
}

pub const Argv = [:null]const ?[*:0]const u8;

pub const Command = struct {
    argv: Argv,
    /// Program to run when it differs from argv[0], as for a login shell.
    file: ?[*:0]const u8 = null,
    env: [:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8 = null,
};

pub const Failure = struct {
    stage: enum(u8) { fork, chdir, exec } = .fork,
    errno: c.E = .SUCCESS,
};

/// The child reports a failed chdir or exec over a close-on-exec pipe, so
/// "no such program" reaches the user as an error instead of a terminal that
/// closes at once.
fn runChild(cmd: Command, report: fd_t) noreturn {
    // Close-on-exec is not enough. In a folder that does not respond the child
    // never gets that far, and would hold the pipes of other programs open.
    closeInherited(report);
    defaultSignals();
    if (cmd.cwd) |dir| if (c.chdir(dir) != 0) fail(report, .chdir);
    // execvp looks PATH up in the environment of the new program this way.
    c.environ = @ptrCast(@constCast(cmd.env.ptr));
    _ = execvp(cmd.file orelse cmd.argv[0].?, cmd.argv.ptr);
    fail(report, .exec);
}

fn fail(report: fd_t, stage: @FieldType(Failure, "stage")) noreturn {
    const msg: [2]u8 = .{ @backingInt(stage), @intCast(@backingInt(errno())) };
    _ = c.write(report, &msg, 2);
    c._exit(127);
}

/// Everything but the standard descriptors and `kept`.
fn closeInherited(kept: ?fd_t) void {
    var fd: fd_t = 3;
    while (fd < 1024) : (fd += 1) if (fd != kept) close(fd);
}

/// Whether the program runs by now, or an error if it never will.
pub fn hasStarted(report: fd_t, failure: *Failure) error{SpawnFailed}!bool {
    var msg: [2]u8 = undefined;
    const n = read(report, &msg) catch |err| switch (err) {
        error.WouldBlock => return false,
        error.Closed => 0,
    };
    if (n < 2) return true;
    failure.* = .{ .stage = @fromBackingInt(@intCast(msg[0])), .errno = @fromBackingInt(@as(@typeInfo(c.E).@"enum".tag_type, @intCast(msg[1]))) };
    return error.SpawnFailed;
}

fn awaitExec(pid: pid_t, report: fd_t, failure: *Failure) !void {
    defer close(report);
    _ = hasStarted(report, failure) catch |err| {
        _ = c.waitpid(pid, null, 0);
        return err;
    };
}

pub const PtyChild = struct { pid: pid_t, pty: fd_t };

pub fn spawnPty(cmd: Command, size: winsize, failure: *Failure) !PtyChild {
    var master: c_int = -1;
    var slave: c_int = -1;
    if (openpty(&master, &slave, null, null, &size) != 0) return error.NoPty;
    errdefer close(master);
    cloexec(master);
    // The system's default is off, and backspace at a prompt that reads whole
    // lines would then leave half a character behind.
    var modes: c.termios = undefined;
    if (c.tcgetattr(slave, &modes) == 0) {
        modes.iflag.IUTF8 = true;
        _ = c.tcsetattr(slave, .NOW, &modes);
    }
    const report = try pipe();
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = login_tty(slave);
        runChild(cmd, report[1]);
    }
    close(slave);
    close(report[1]);
    try awaitExec(pid, report[0], failure);
    nonblock(master);
    return .{ .pid = pid, .pty = master };
}

pub const PipeChild = struct {
    pid: pid_t,
    stdin: fd_t,
    stdout: fd_t,
    stderr: fd_t,
    /// Readable as soon as `hasStarted` can tell. Until then the program may be
    /// stuck on its way, in a folder on a server that went away.
    report: fd_t,
};

/// Waits until the program runs.
pub fn spawnPipes(cmd: Command, failure: *Failure) !PipeChild {
    var child = try startPipes(cmd);
    errdefer for ([_]fd_t{ child.stdin, child.stdout, child.stderr }) |fd| close(fd);
    try awaitExec(child.pid, child.report, failure);
    child.report = -1;
    return child;
}

/// Returns at once. What is written to the program's input before it runs is
/// there when it does.
pub fn startPipes(cmd: Command) !PipeChild {
    var pipes: [4][2]fd_t = undefined;
    var opened: usize = 0;
    errdefer for (pipes[0..opened]) |pair| for (pair) |fd| close(fd);
    for (&pipes) |*pair| {
        pair.* = try pipe();
        opened += 1;
    }
    const in, const out, const err, const report = pipes;

    // Until the child has handlers of its own, ours would tell the parent about
    // a signal meant for the child, and the child would ignore it. It unblocks
    // them itself.
    var all: c.sigset_t = undefined;
    var before: c.sigset_t = undefined;
    _ = c.sigfillset(&all);
    _ = c.sigprocmask(c.SIG.BLOCK, &all, &before);
    const pid = c.fork();
    if (pid == 0) {
        // A session of its own, so one signal reaches everything it starts.
        _ = c.setsid();
        _ = c.dup2(in[0], 0);
        _ = c.dup2(out[1], 1);
        _ = c.dup2(err[1], 2);
        runChild(cmd, report[1]);
    }
    _ = c.sigprocmask(c.SIG.SETMASK, &before, null);
    if (pid < 0) return error.ForkFailed;
    for ([_]fd_t{ in[0], out[1], err[1], report[1] }) |fd| close(fd);
    for ([_]fd_t{ in[1], out[0], err[0] }) |fd| nonblock(fd);
    return .{ .pid = pid, .stdin = in[1], .stdout = out[0], .stderr = err[0], .report = report[0] };
}

/// For a hook: starts a program with our environment on the given descriptors.
/// A folder that is gone or a program that does not exist is nobody's problem.
pub fn spawnPlain(file: [*:0]const u8, argv: Argv, cwd: ?[*:0]const u8, stdio: [3]fd_t) !pid_t {
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid > 0) return pid;
    for (stdio, 0..) |fd, i| _ = c.dup2(fd, @intCast(i));
    defaultSignals();
    if (cwd) |dir| _ = c.chdir(dir);
    _ = execvp(file, argv.ptr);
    c._exit(127);
}

pub fn waitFor(pid: pid_t) void {
    while (c.waitpid(pid, null, 0) < 0 and interrupted()) {}
}

pub fn resizePty(pty: fd_t, size: winsize) void {
    // TIOCSWINSZ, which std does not have for macOS.
    const request: u32 = if (builtin.os.tag == .linux) 0x5414 else 0x80087467;
    _ = c.ioctl(pty, @bitCast(request), &size);
}

/// Starts this same program again as an independent process: a session of its
/// own, adopted by init, holding none of our descriptors. `channel` becomes
/// its standard input.
///
/// A fresh exec rather than a bare fork, so a session does not carry the
/// bridge's memory around for days.
pub fn spawnDetached(self_path: [*:0]const u8, args: Argv, channel: fd_t) !void {
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.setsid();
        // The second fork gives up session leadership, without which opening
        // a terminal device could hand us a controlling terminal.
        if (c.fork() != 0) c._exit(0);
        const null_fd = c.open("/dev/null", c.O{ .ACCMODE = .RDWR });
        _ = c.dup2(channel, 0);
        _ = c.dup2(null_fd, 1);
        _ = c.dup2(null_fd, 2);
        // sshd keeps a connection open while anything holds its pipes, and
        // not everything we inherited is marked close-on-exec.
        closeInherited(null);
        defaultSignals();
        _ = c.execve(self_path, args.ptr, @ptrCast(c.environ));
        c._exit(127);
    }
    _ = c.waitpid(pid, null, 0);
}

pub fn selfPath(buf: *[4096:0]u8) ![*:0]const u8 {
    if (builtin.os.tag == .linux) {
        const n = c.readlink("/proc/self/exe", buf, buf.len);
        if (n <= 0) return error.NoSelfPath;
        buf[@intCast(n)] = 0;
    } else {
        var size: u32 = buf.len;
        if (_NSGetExecutablePath(buf, &size) != 0) return error.NoSelfPath;
    }
    return buf;
}

pub fn socketPair() ![2]fd_t {
    var fds: [2]fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketFailed;
    for (fds) |fd| cloexec(fd);
    return fds;
}

const testing = std.testing;

/// Everything the program writes until its pty or pipe closes.
fn testOutput(fd: fd_t, buf: []u8) ![]const u8 {
    var len: usize = 0;
    const deadline = now() + 10_000;
    while (true) {
        const n = read(fd, buf[len..]) catch |err| switch (err) {
            error.WouldBlock => {
                if (now() >= deadline) return error.Timeout;
                var fds = [_]pollfd{.{ .fd = fd, .events = POLL.IN, .revents = 0 }};
                poll(&fds, 100);
                continue;
            },
            error.Closed => 0,
        };
        if (n == 0) return buf[0..len];
        len += n;
    }
}

test "backspace takes away a whole character" {
    const cmd: Command = .{
        .argv = &.{ "sh", "-c", "read -r x; printf '<%s>' \"$x\"" },
        .env = &.{"PATH=/usr/bin:/bin"},
    };
    var failure: Failure = .{};
    const child = try spawnPty(cmd, .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 }, &failure);
    defer close(child.pty);
    _ = try write(child.pty, "\u{e9}\u{1f600}\x7f\x7fa\n");
    var buf: [1024]u8 = undefined;
    const text = try testOutput(child.pty, &buf);
    _ = c.waitpid(child.pid, null, 0);
    try testing.expect(std.mem.endsWith(u8, text, "<a>"));
}

test "looking at how a child ended leaves it to be reaped" {
    for ([_][*:0]const u8{ "exit 7", "kill -9 $$" }, [_]Exit{ .{ .code = 7 }, .{ .signal = 9 } }) |script, expected| {
        const child = try startPipes(.{ .argv = &.{ "sh", "-c", script }, .env = &.{"PATH=/usr/bin:/bin"} });
        defer for ([_]fd_t{ child.stdin, child.stdout, child.stderr, child.report }) |fd| close(fd);
        const deadline = now() + 10_000;
        const exit = while (true) {
            if (hasExited(child.pid)) |exit| break exit;
            if (now() >= deadline) return error.Timeout;
            sleepMs(1);
        };
        try testing.expectEqual(expected, exit);
        try testing.expectEqual(expected, hasExited(child.pid));
        try testing.expectEqual(expected, reap(child.pid));
        try testing.expectEqual(null, hasExited(child.pid));
    }
}

test "a signal right after the start ends the child and nothing else" {
    const cmd: Command = .{ .argv = &.{ "sleep", "30" }, .env = &.{"PATH=/usr/bin:/bin"} };
    const heard = try signals();
    for (0..50) |_| {
        const child = try startPipes(cmd);
        defer for ([_]fd_t{ child.stdin, child.stdout, child.stderr, child.report }) |fd| close(fd);
        killChild(child.pid, 15);
        const exit = while (true) {
            if (reap(child.pid)) |exit| break exit;
            sleepMs(1);
        };
        try testing.expectEqual(Exit{ .signal = 15 }, exit);
    }
    var buf: [256]u8 = undefined;
    const n = try read(heard, &buf);
    for (buf[0..n]) |sig| try testing.expectEqual(@backingInt(SIG.CHLD), sig);
}
