//! Just enough TOML to find one array of strings: comments, keys, strings, and
//! skipping any other value. A twin of TOMLScanner in archipel-hook/main.swift.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The array of strings at a top-level key, or null when the key is missing, is
/// something else, or the document cannot be read up to it. Everything before
/// the key is skipped value by value rather than line by line, so a multi-line
/// array or string elsewhere cannot be mistaken for the key or a table header.
pub fn topLevelStrings(arena: Allocator, name: []const u8, text: []const u8) !?[]const []const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var s: Scanner = .{ .arena = arena, .text = text };
    return s.find(name) catch |err| switch (err) {
        error.Unreadable => null,
        else => |e| return e,
    };
}

const Error = error{ Unreadable, OutOfMemory };

const Scanner = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,

    fn find(self: *Scanner, name: []const u8) Error!?[]const []const u8 {
        while (true) {
            self.skipBlank();
            // Keys after the first table header belong to that table.
            if (self.peek() == null or self.peek() == '[') return null;
            const matches = try self.key(name);
            self.skipSpaces();
            if (self.peek() != '=') return null;
            self.at += 1;
            self.skipSpaces();
            if (matches) return try self.strings();
            try self.skipValue();
        }
    }

    fn peek(self: *const Scanner) ?u8 {
        return if (self.at < self.text.len) self.text[self.at] else null;
    }

    fn starts(self: *const Scanner, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.text[@min(self.at, self.text.len)..], prefix);
    }

    fn multiline(self: *const Scanner) bool {
        return self.starts("\"\"\"") or self.starts("'''");
    }

    fn skipSpaces(self: *Scanner) void {
        while (self.peek()) |ch| : (self.at += 1) if (ch != ' ' and ch != '\t') return;
    }

    /// Spaces, line breaks and comments.
    fn skipBlank(self: *Scanner) void {
        while (self.peek()) |ch| switch (ch) {
            ' ', '\t', '\n', '\r' => self.at += 1,
            '#' => self.skipLine(),
            else => return,
        };
    }

    fn skipLine(self: *Scanner) void {
        self.at = std.mem.findScalarPos(u8, self.text, self.at, '\n') orelse self.text.len;
    }

    /// Steps over a key. True if it is `name` alone, not dotted.
    fn key(self: *Scanner, name: []const u8) Error!bool {
        var parts: usize = 0;
        var matches = false;
        while (true) {
            self.skipSpaces();
            const part = if (self.peek() == '"' or self.peek() == '\'') part: {
                if (self.multiline()) return error.Unreadable;
                break :part try self.string();
            } else part: {
                const start = self.at;
                while (self.peek()) |ch| : (self.at += 1) switch (ch) {
                    'a'...'z', 'A'...'Z', '0'...'9', '_', '-', 0x80...0xff => {},
                    else => break,
                };
                if (self.at == start) return error.Unreadable;
                break :part self.text[start..self.at];
            };
            parts += 1;
            matches = parts == 1 and std.mem.eql(u8, part, name);
            self.skipSpaces();
            if (self.peek() != '.') return matches;
            self.at += 1;
        }
    }

    /// A string of any of the four kinds. Multi-line ones come back empty, which
    /// is fine for skipping them and is why `strings` refuses them.
    fn string(self: *Scanner) Error![]const u8 {
        for ([_][]const u8{ "\"\"\"", "'''" }) |quote| if (self.starts(quote)) {
            self.at += 3;
            while (self.at < self.text.len) {
                if (quote[0] == '"' and self.peek() == '\\') {
                    self.at += 2;
                } else if (self.starts(quote)) {
                    self.at += 3;
                    // Up to two quotes may sit right before the closing three.
                    for (0..2) |_| if (self.peek() == quote[0]) {
                        self.at += 1;
                    };
                    return "";
                } else self.at += 1;
            }
            return error.Unreadable;
        };
        const quote = self.peek() orelse return error.Unreadable;
        if (quote != '"' and quote != '\'') return error.Unreadable;
        self.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (self.peek()) |ch| {
            self.at += 1;
            if (ch == quote) return out.items;
            if (ch == '\n') break;
            if (ch != '\\' or quote == '\'') {
                try out.append(self.arena, ch);
                continue;
            }
            const escape = self.peek() orelse break;
            self.at += 1;
            switch (escape) {
                'b' => try out.append(self.arena, 8),
                't' => try out.append(self.arena, '\t'),
                'n' => try out.append(self.arena, '\n'),
                'f' => try out.append(self.arena, 12),
                'r' => try out.append(self.arena, '\r'),
                'e' => try out.append(self.arena, 27),
                '"', '\\' => try out.append(self.arena, escape),
                'u', 'U' => {
                    const len: usize = if (escape == 'u') 4 else 8;
                    if (self.at + len > self.text.len) break;
                    const value = std.fmt.parseInt(u32, self.text[self.at..][0..len], 16) catch break;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(std.math.cast(u21, value) orelse break, &buf) catch break;
                    try out.appendSlice(self.arena, buf[0..n]);
                    self.at += len;
                },
                else => break,
            }
        }
        return error.Unreadable;
    }

    /// `["a", 'b', ]` with comments and line breaks anywhere between the items.
    /// Fails for anything else, so a value that is not understood is never run.
    fn strings(self: *Scanner) Error![]const []const u8 {
        if (self.peek() != '[') return error.Unreadable;
        self.at += 1;
        var items: std.ArrayList([]const u8) = .empty;
        while (true) {
            self.skipBlank();
            if (self.peek() == ']') return items.items;
            if (self.multiline()) return error.Unreadable;
            try items.append(self.arena, try self.string());
            self.skipBlank();
            if (self.peek() == ',') self.at += 1 else if (self.peek() != ']') return error.Unreadable;
        }
    }

    /// Steps over one value of any kind: strings, arrays and inline tables with
    /// whatever they hold, or a number, date or boolean up to the end of its line.
    fn skipValue(self: *Scanner) Error!void {
        switch (self.peek() orelse return error.Unreadable) {
            '"', '\'' => _ = try self.string(),
            '[', '{' => {
                var depth: usize = 0;
                while (self.peek()) |ch| {
                    switch (ch) {
                        '"', '\'' => {
                            _ = try self.string();
                            continue;
                        },
                        '#' => {
                            self.skipBlank();
                            continue;
                        },
                        '[', '{' => depth += 1,
                        // The first character opened one, so there is always one to close.
                        ']', '}' => depth -= 1,
                        else => {},
                    }
                    self.at += 1;
                    if (depth == 0) return;
                }
                return error.Unreadable;
            },
            else => while (self.peek()) |ch| : (self.at += 1) if (ch == '\n' or ch == '#') return,
        }
    }
};

const testing = std.testing;

fn expect(want: ?[]const []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try topLevelStrings(arena.allocator(), "notify", text);
    if (want == null) return testing.expectEqual(null, got);
    try testing.expectEqual(want.?.len, got.?.len);
    for (want.?, got.?) |w, g| try testing.expectEqualStrings(w, g);
}

test "finds the key behind other values" {
    try expect(&.{ "a", "b c" }, "notify = [\"a\", 'b c', ]");
    try expect(&.{ "a", "\u{e9}\t\"" },
        \\# notify = ["no"]
        \\model = "x" # why
        \\other.notify = ["no"]
        \\"dotted.key" = 3
        \\text = """
        \\notify = ["no"]
        \\"""""
        \\list = [ # ]
        \\  "]", { notify = ["no"] },
        \\]
        \\"notify" = [
        \\  "a", # first
        \\  "\u00e9\t\"",
        \\]
    );
}

test "anything not understood is no command" {
    for ([_][]const u8{
        "",                                 "[tui]\nnotify = [\"a\"]", "notify = \"a\"",     "notify = [\"a\"",
        "notify = [1]",                     "notify = [\"\"\"a\"\"\"]", "notify = [\"\\x\"]", "x = \"open\nnotify = [\"a\"]",
        "notify = [\"\\UFFFFFFFF\"]",       "notify = [\"\\ud800\"]",  "= 1",               "x = [\nnotify = [\"a\"]",
        "x = \"\"\"\\",                     "notify",                  "notify.a = [\"a\"]", "\xff\nnotify = [\"a\"]",
        "x = [\"a\\",
    }) |text| try expect(null, text);
}
