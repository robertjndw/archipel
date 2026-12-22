//! Per-channel flow control, end to end between Archipel and a session. The
//! bridge only relays the credit, so what a flooding terminal can have in
//! flight is what Archipel granted it, however slow the network is.

const std = @import("std");

/// What a client grants when it does not say.
pub const default_window = 128 * 1024;
/// Upper bound for a client's grant, because the bridge has to be able to
/// hold everything that is in flight.
pub const max_window = 4 * 1024 * 1024;

/// The sending side: how much the peer still allows.
pub const Credit = struct {
    available: u64 = 0,

    pub fn grant(self: *Credit, n: u32) error{WindowOverflow}!void {
        if (self.available + n > max_window) return error.WindowOverflow;
        self.available += n;
    }

    /// How many of `want` bytes may go out now.
    pub fn take(self: *Credit, want: usize) usize {
        const n: usize = @intCast(@min(want, self.available));
        self.available -= n;
        return n;
    }
};

/// The receiving side: catches a peer that ignores its window, and decides
/// when to open it again.
pub const Window = struct {
    size: u32,
    /// Granted and not yet used by the peer.
    open: u32,
    /// Handled here but not yet granted again.
    owed: u32 = 0,

    pub fn init(size: u32) Window {
        return .{ .size = size, .open = size };
    }

    pub fn received(self: *Window, n: usize) error{WindowExceeded}!void {
        if (n > self.open) return error.WindowExceeded;
        self.open -= @intCast(n);
    }

    /// Records that `n` bytes left our buffers. Returns the grant to send, or
    /// null while it is not yet worth a frame of its own.
    pub fn consumed(self: *Window, n: usize) ?u32 {
        self.owed += @intCast(n);
        std.debug.assert(self.open + self.owed <= self.size);
        if (self.owed < self.size / 2) return null;
        const grant = self.owed;
        self.owed = 0;
        self.open += grant;
        return grant;
    }
};

const testing = std.testing;

test "a sender never exceeds what was granted" {
    var c: Credit = .{};
    try testing.expectEqual(0, c.take(10));
    try c.grant(100);
    try testing.expectEqual(60, c.take(60));
    try testing.expectEqual(40, c.take(60));
    try testing.expectEqual(0, c.take(1));
    try c.grant(5);
    try testing.expectEqual(5, c.take(60));
}

test "credit cannot be pumped past the cap" {
    var c: Credit = .{};
    try c.grant(max_window);
    try testing.expectError(error.WindowOverflow, c.grant(1));
    try testing.expectEqual(max_window, c.available);
}

test "a peer that ignores its window is caught" {
    var w: Window = .init(100);
    try w.received(100);
    try testing.expectError(error.WindowExceeded, w.received(1));
}

test "both sides stay in step and never deadlock" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var credit: Credit = .{};
    var window: Window = .init(1000);
    try credit.grant(window.size);
    var buffered: usize = 0;
    var total: usize = 0;
    for (0..20_000) |_| {
        const sent = credit.take(random.uintLessThan(usize, 700));
        try window.received(sent);
        buffered += sent;
        total += sent;
        try testing.expect(buffered <= window.size);
        const handled = random.uintAtMost(usize, buffered);
        buffered -= handled;
        if (window.consumed(handled)) |g| try credit.grant(g);
        // With nothing left to handle, the sender must be able to go on.
        if (buffered == 0) try testing.expect(credit.available > 0);
    }
    try testing.expect(total > 1_000_000);
}
