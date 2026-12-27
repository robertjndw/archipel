//! A connection to a server on this machine, for a page opened on the Mac. It
//! only ever leads to this machine's own loopback addresses: the request names
//! a port, and the two hosts it may name are all there are.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const flow = @import("flow.zig");
const frame = @import("frame.zig");
const Queue = @import("queue.zig").Queue;
const Allocator = std.mem.Allocator;
const c = std.c;

/// Known to the client, which doesn't wait for `dial_ok` before it uses this.
pub const window = 256 * 1024;
/// What all connections together may have on their way here. As much as one of
/// them alone, so a single upload is not slower for it.
pub const shared_window = 256 * 1024;
const low = 64 * 1024;
/// How long a server may take to accept, which on loopback is only ever long
/// when its queue is full.
const patience = 10_000;
/// They all take descriptors, and a terminal or a command needs some too.
pub const limit = 128;

pub const Host = enum {
    v4,
    v6,

    /// Browsers take `localhost` for either, and many servers listen on one of
    /// them only. The one named here is tried first, then the other.
    pub fn parse(text: []const u8) error{NotLoopback}!Host {
        if (std.mem.eql(u8, text, "127.0.0.1")) return .v4;
        if (std.mem.eql(u8, text, "::1")) return .v6;
        return error.NotLoopback;
    }

    pub fn other(self: Host) Host {
        return if (self == .v4) .v6 else .v4;
    }
};

const Address = extern union { any: c.sockaddr, v4: c.sockaddr.in, v6: c.sockaddr.in6 };

fn address(host: Host, port: u16) struct { Address, c.socklen_t } {
    var addr: Address = std.mem.zeroes(Address);
    const big = std.mem.nativeToBig(u16, port);
    switch (host) {
        .v4 => {
            addr.v4.family = c.AF.INET;
            addr.v4.port = big;
            addr.v4.addr = std.mem.nativeToBig(u32, 0x7f000001);
            return .{ addr, @sizeOf(c.sockaddr.in) };
        },
        .v6 => {
            addr.v6.family = c.AF.INET6;
            addr.v6.port = big;
            addr.v6.addr[15] = 1;
            return .{ addr, @sizeOf(c.sockaddr.in6) };
        },
    }
}

/// Starts connecting. Whether it worked shows in `outcome` once the descriptor
/// can be written to.
fn begin(host: Host, port: u16) !sys.fd_t {
    const addr, const len = address(host, port);
    const fd = c.socket(if (host == .v4) c.AF.INET else c.AF.INET6, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer sys.close(fd);
    sys.cloexec(fd);
    sys.nonblock(fd);
    const on: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &on, @sizeOf(c_int));
    if (c.connect(fd, &addr.any, len) != 0 and sys.errno() != .INPROGRESS) return error.ConnectionRefused;
    return fd;
}

fn outcome(fd: sys.fd_t) error{ConnectionRefused}!void {
    var code: c_int = 0;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &code, &len) != 0 or code != 0) return error.ConnectionRefused;
    // Connecting to a port nobody listens on can pick that same port for our
    // own end, and TCP then connects the socket to itself.
    var ours: Address = std.mem.zeroes(Address);
    var theirs: Address = std.mem.zeroes(Address);
    len = @sizeOf(Address);
    if (c.getsockname(fd, &ours.any, &len) != 0) return error.ConnectionRefused;
    len = @sizeOf(Address);
    if (c.getpeername(fd, &theirs.any, &len) != 0) return error.ConnectionRefused;
    // At the same place in both families.
    if (ours.v4.port == theirs.v4.port) return error.ConnectionRefused;
}

/// Whether somebody listens there. For where the system can't be asked.
pub fn answers(port: u16) bool {
    for ([_]Host{ .v4, .v6 }) |host| {
        const fd = begin(host, port) catch continue;
        defer sys.close(fd);
        var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.OUT, .revents = 0 }};
        sys.poll(&fds, 50);
        // A full queue: somebody is there, only busy.
        if (fds[0].revents == 0) return true;
        outcome(fd) catch continue;
        return true;
    }
    return false;
}

pub const Dial = struct {
    fd: sys.fd_t,
    port: u16,
    /// Where to try next if this one refuses.
    next: ?Host,
    connecting: bool = true,
    deadline: i64,
    credit: flow.Credit,
    receiving: flow.Window = .init(window),
    unhandled: usize = 0,
    in: Queue = .{},
    /// The client sends no more.
    in_eof: bool = false,
    /// The server knows that too.
    is_shut: bool = false,
    /// The server sends no more.
    out_eof: bool = false,

    pub fn open(port: u16, first: Host, credit: flow.Credit) !Dial {
        if (port == 0) return error.InvalidPort;
        var next: ?Host = first.other();
        const fd = begin(first, port) catch retry: {
            next = null;
            break :retry try begin(first.other(), port);
        };
        return .{ .fd = fd, .port = port, .next = next, .deadline = sys.now() + patience, .credit = credit };
    }

    /// Call when it can be written to while connecting. True once it is connected.
    pub fn advance(self: *Dial) !bool {
        outcome(self.fd) catch |err| {
            self.close();
            self.fd = try begin(self.next orelse return err, self.port);
            self.next = null;
            return false;
        };
        self.connecting = false;
        return true;
    }

    pub fn events(self: *const Dial, may_read: bool) i16 {
        if (self.connecting) return sys.POLL.OUT;
        var result: i16 = 0;
        if (may_read and !self.out_eof and self.credit.available > 0) result |= sys.POLL.IN;
        if (self.in.len() > 0) result |= sys.POLL.OUT;
        return result;
    }

    pub fn receive(self: *Dial, gpa: Allocator, bytes: []const u8) !void {
        try self.receiving.received(bytes.len);
        // Not something a working client does.
        if (self.in_eof) return error.DataAfterEnd;
        self.unhandled += bytes.len;
        try self.in.append(gpa, bytes);
    }

    /// Passes on what the client sent. Returns what it may now send again.
    pub fn flush(self: *Dial, gpa: Allocator) !?u32 {
        if (self.connecting) return null;
        while (self.in.len() > 0) {
            const n = sys.write(self.fd, self.in.readable()) catch |err| switch (err) {
                error.WouldBlock => break,
                error.Closed => return error.ConnectionReset,
            };
            self.in.consume(n);
        }
        if (self.in.len() == 0) {
            self.in.trim(gpa);
            if (self.in_eof and !self.is_shut) {
                self.is_shut = true;
                _ = c.shutdown(self.fd, c.SHUT.WR);
            }
        }
        if (self.unhandled == 0 or self.in.len() > low) return null;
        defer self.unhandled = 0;
        return self.receiving.consumed(self.unhandled);
    }

    /// Both ends have said everything.
    pub fn isOver(self: *const Dial) bool {
        return self.out_eof and self.is_shut;
    }

    pub fn close(self: *Dial) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
    }

    /// Ends it the way it ended on the Mac. An orderly close would tell the
    /// server that it had received a whole request.
    pub fn reset(self: *Dial) void {
        const now: c.linger = .{ .onoff = 1, .linger = 0 };
        // macOS ignores a reset that arrives ahead of data, and the server would
        // wait forever.
        if (self.fd >= 0 and unread(self.fd) == 0) _ = c.setsockopt(self.fd, c.SOL.SOCKET, c.SO.LINGER, &now, @sizeOf(c.linger));
        self.close();
    }
};

fn unread(fd: sys.fd_t) c_int {
    if (builtin.os.tag == .linux) return 0;
    const nwrite = 0x1024;
    var count: c_int = 0;
    var len: c.socklen_t = @sizeOf(c_int);
    return if (c.getsockopt(fd, c.SOL.SOCKET, nwrite, &count, &len) == 0) count else 0;
}

const testing = std.testing;

/// A listener on a port the system picks.
pub fn listenForTest(host: Host) !struct { sys.fd_t, u16 } {
    const fd = c.socket(if (host == .v4) c.AF.INET else c.AF.INET6, c.SOCK.STREAM, 0);
    var addr, var len = address(host, 0);
    if (c.bind(fd, &addr.any, len) != 0 or c.listen(fd, 5) != 0) return error.SkipZigTest;
    if (c.getsockname(fd, &addr.any, &len) != 0) return error.Unexpected;
    return .{ fd, std.mem.bigToNative(u16, addr.v4.port) };
}

fn settle(dial: *Dial) !void {
    while (true) {
        var fds = [_]sys.pollfd{.{ .fd = dial.fd, .events = dial.events(true), .revents = 0 }};
        sys.poll(&fds, 5000);
        if (try dial.advance()) return;
    }
}

test "only the two loopback hosts can be named" {
    try testing.expectEqual(Host.v4, try Host.parse("127.0.0.1"));
    try testing.expectEqual(Host.v6, try Host.parse("::1"));
    for ([_][]const u8{ "", "localhost", "0.0.0.0", "::", "10.0.0.1", "127.0.0.1.example.com", "::ffff:10.0.0.1", "[::1]" }) |host|
        try testing.expectError(error.NotLoopback, Host.parse(host));
    try testing.expectError(error.InvalidPort, Dial.open(0, .v4, .{}));
}

test "a server on either address is found from both" {
    for ([_]Host{ .v4, .v6 }) |there| {
        const server, const port = try listenForTest(there);
        defer sys.close(server);
        try testing.expect(answers(port));
        for ([_]Host{ .v4, .v6 }) |first| {
            var dial: Dial = try .open(port, first, .{});
            defer dial.close();
            try settle(&dial);
        }
    }
}

test "nobody there is an error and not a wait" {
    const server, const port = try listenForTest(.v4);
    sys.close(server);
    try testing.expect(!answers(port));
    var dial = Dial.open(port, .v6, .{}) catch |err| return testing.expectEqual(error.ConnectionRefused, err);
    defer dial.close();
    try testing.expectError(error.ConnectionRefused, settle(&dial));
}

test "each direction ends by itself and a reset is seen" {
    const gpa = testing.allocator;
    const server, const port = try listenForTest(.v4);
    defer sys.close(server);
    var dial: Dial = try .open(port, .v4, .{});
    defer dial.close();
    defer dial.in.deinit(gpa);
    try settle(&dial);
    const peer = c.accept(server, null, null);
    try dial.receive(gpa, "request");
    dial.in_eof = true;
    _ = try dial.flush(gpa);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("request", buf[0..try sys.read(peer, &buf)]);
    try testing.expectEqual(0, try sys.read(peer, &buf));
    // It can still answer.
    try testing.expectEqual(6, try sys.write(peer, "answer"));
    try testing.expect(!dial.isOver());
    try testing.expectError(error.DataAfterEnd, dial.receive(gpa, "more"));
    sys.close(peer);
}

test "a reset arrives as one" {
    const server, const port = try listenForTest(.v4);
    defer sys.close(server);
    var dial: Dial = try .open(port, .v4, .{});
    try settle(&dial);
    const peer = c.accept(server, null, null);
    defer sys.close(peer);
    dial.reset();
    var fds = [_]sys.pollfd{.{ .fd = peer, .events = sys.POLL.IN, .revents = 0 }};
    sys.poll(&fds, 5000);
    var buf: [1]u8 = undefined;
    try testing.expectError(error.Closed, sys.read(peer, &buf));
}

test "a client can not send more than its window" {
    const gpa = testing.allocator;
    const server, const port = try listenForTest(.v4);
    defer sys.close(server);
    var dial: Dial = try .open(port, .v4, .{});
    defer dial.close();
    defer dial.in.deinit(gpa);
    const all = try gpa.alloc(u8, window);
    defer gpa.free(all);
    @memset(all, 'x');
    try dial.receive(gpa, all);
    try testing.expectError(error.WindowExceeded, dial.receive(gpa, "x"));
}
