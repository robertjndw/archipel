//! The terminal behind a session: Ghostty's VT core keeps the screen while
//! nobody watches, answers the queries a real terminal would have answered,
//! and writes the whole state out as escape sequences on attach.
//!
//! The snapshot started from serializeTerminalState in zmx
//! (https://github.com/neurosnap/zmx, MIT, see LICENSE-zmx). It differs in
//! restoring the primary screen under an alternate one, saved cursors, the
//! kitty keyboard stack and sequences cut in half by the attach.

const std = @import("std");
const vt = @import("ghostty-vt");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Terminal text needs an Io only for kitty image files. This one is a few
/// kilobytes where std.Io.Threaded would add a few hundred.
const tiny: vt.TinyIo = .init;

pub const Size = struct { cols: u16, rows: u16, xpixel: u16 = 0, ypixel: u16 = 0 };

/// What Archipel's own terminal looks like, so that a program asking while
/// detached picks the same light or dark theme it would have picked attached.
pub const Theme = struct {
    foreground: ?[3]u8 = null,
    background: ?[3]u8 = null,
    dark: ?bool = null,
};

pub const Screen = struct {
    gpa: Allocator,
    term: vt.Terminal,
    stream: vt.TerminalStream,
    size: Size,
    dark: ?bool = null,
    /// Answers to queries, waiting for the session to pick them up. It has to
    /// decide between sending and dropping them after every `feed`.
    replies: std.ArrayList(u8) = .empty,
    compressed_at: u64 = 0,

    /// On the heap because the stream points at the terminal and the effects
    /// find their way back here through that address.
    pub fn create(gpa: Allocator, size: Size, scrollback_lines: usize) !*Screen {
        const self = try gpa.create(Screen);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .term = undefined, .stream = undefined, .size = size };
        self.term = try .init(tiny.io(), gpa, .{
            .cols = @max(size.cols, 1),
            .rows = @max(size.rows, 1),
            .max_scrollback_bytes = null,
            .max_scrollback_lines = scrollback_lines,
            // As in the Ghostty app. Otherwise some emoji are wider here
            // than on the screen they end up on.
            .default_modes = .{ .grapheme_cluster = true, .cursor_blinking = true },
            .default_cursor_blink = null,
        });
        errdefer self.term.deinit(gpa);
        var handler = self.term.vtHandler();
        handler.effects.write_pty = onReply;
        handler.effects.device_attributes = onDeviceAttributes;
        handler.effects.size = onSize;
        handler.effects.color_scheme = onColorScheme;
        handler.effects.xtversion = onVersion;
        self.stream = .init(.{
            .allocator = gpa,
            .handler = handler,
            // An OSC 52 copy can be long. When it is even longer, the attach
            // loses that one sequence and nothing else.
            .continuation_max_bytes = 256 * 1024,
        });
        try self.resize(size);
        return self;
    }

    pub fn destroy(self: *Screen) void {
        self.stream.deinit();
        self.term.deinit(self.gpa);
        self.replies.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn setTheme(self: *Screen, theme: Theme) void {
        if (theme.foreground) |c| self.term.colors.foreground.default = .{ .r = c[0], .g = c[1], .b = c[2] };
        if (theme.background) |c| self.term.colors.background.default = .{ .r = c[0], .g = c[1], .b = c[2] };
        if (theme.dark) |d| self.dark = d;
    }

    /// Fills `replies` with the answers `bytes` asks for.
    pub fn feed(self: *Screen, bytes: []const u8) void {
        self.replies.clearRetainingCapacity();
        self.stream.nextSlice(bytes);
    }

    pub fn resize(self: *Screen, size: Size) !void {
        if (size.cols == 0 or size.rows == 0) return;
        self.size = size;
        // Ghostty clears the prompt on resize because the shell draws it
        // again. That is the attached terminal's job. Doing it here as well
        // would leave a snapshot without a prompt. (Learned from zmx.)
        const saved = self.term.flags.shell_redraws_prompt;
        self.term.flags.shell_redraws_prompt = .false;
        defer self.term.flags.shell_redraws_prompt = saved;
        try self.term.resize(self.gpa, .{
            .cols = size.cols,
            .rows = size.rows,
            .cell_size_px = if (size.xpixel > 0 and size.ypixel > 0) .{
                .width = @max(size.xpixel / size.cols, 1),
                .height = @max(size.ypixel / size.rows, 1),
            } else null,
        });
    }

    pub fn title(self: *const Screen) []const u8 {
        return self.term.getTitle() orelse "";
    }

    pub fn pwd(self: *const Screen) []const u8 {
        return self.term.getPwd() orelse "";
    }

    /// Packs scrollback nobody is looking at. Worth it only when the session
    /// is quiet, since the next scroll unpacks what it touches.
    pub fn compress(self: *Screen) void {
        const activity = self.term.compressionActivity();
        if (activity == self.compressed_at) return;
        _ = self.term.compress(.full);
        self.compressed_at = activity;
    }

    fn owner(handler: *vt.TerminalStream.Handler) *Screen {
        return @alignCast(@fieldParentPtr("term", handler.terminal));
    }

    fn onReply(handler: *vt.TerminalStream.Handler, bytes: []const u8) void {
        const self = owner(handler);
        self.replies.appendSlice(self.gpa, bytes) catch {};
    }

    /// The same answers Ghostty gives, because a program keeps the features
    /// it detected here after Archipel attaches.
    fn onDeviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        return .{
            .primary = .{ .features = &.{ .ansi_color, .clipboard } },
            .secondary = .{ .device_type = @fromBackingInt(1), .firmware_version = 10 },
        };
    }

    fn onVersion(_: *vt.TerminalStream.Handler) []const u8 {
        return "ghostty 1.4.0";
    }

    fn onColorScheme(handler: *vt.TerminalStream.Handler) ?vt.device_status.ColorScheme {
        const dark = owner(handler).dark orelse return null;
        return if (dark) .dark else .light;
    }

    fn onSize(handler: *vt.TerminalStream.Handler) ?vt.size_report.Size {
        const s = owner(handler).size;
        return .{
            .rows = s.rows,
            .columns = s.cols,
            // Invented but plausible, for clients that never sent pixels.
            .cell_width = if (s.xpixel > 0) @max(s.xpixel / s.cols, 1) else 8,
            .cell_height = if (s.ypixel > 0) @max(s.ypixel / s.rows, 1) else 16,
        };
    }

    /// Escape sequences that turn any terminal of the same size into this one.
    pub fn snapshot(self: *Screen) ![]u8 {
        var out: Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        try self.writeSnapshot(&out.writer);
        return out.toOwnedSlice();
    }

    fn writeSnapshot(self: *Screen, w: *Writer) !void {
        const term = &self.term;
        // Start clean, whatever the last connection left behind, and hold the
        // picture until all of it is there.
        try w.writeAll("\x1bc\x1b[?2026h\x1b]104\x1b\\\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\");
        try writeColors(w, term);

        const primary = term.screens.get(.primary).?;
        const alternate = term.screens.active_key == .alternate;
        if (!alternate) if (term.screens.get(.alternate)) |unused| {
            // Its text is cleared on the next visit, with the colors it was
            // left with. The rest stays.
            try w.writeAll("\x1b[?1047h");
            try writeSavedCursor(w, unused);
            try writeKeyboard(w, unused);
            try w.print("{f}\x1b[?1047l\x1b[H\x1b[0m", .{unused.cursor.style.formatterVt()});
        };
        try writeContent(w, primary);
        if (alternate) {
            // Leaving the alternate screen must land in the right place with
            // the right state, so the primary screen gets all of it before
            // the switch.
            const mode: []const u8 = if (term.modes.get(.alt_screen_legacy))
                "47"
            else if (term.modes.get(.alt_screen))
                "1047"
            else
                "1049";
            const saves = std.mem.eql(u8, mode, "1049");
            if (!saves) try writeSavedCursor(w, primary);
            try writeScreenState(w, primary, .{});
            try writeCursorShape(w, primary.cursor.cursor_style, term.modes.get(.cursor_blinking));
            // 1049 saves the cursor on its own, so what the program saved has
            // to be the current state at that moment.
            const saved = if (saves) primary.saved_cursor else null;
            if (saved) |c| try enterSaved(w, primary, c);
            try w.print("\x1b[?{s}h", .{mode});
            if (saved) |c| try leaveSaved(w, c);
            try w.writeAll("\x1b[H\x1b[0m\x1b]8;;\x1b\\");
            try writeContent(w, term.screens.active);
        }
        try writeSavedCursor(w, term.screens.active);

        // Everything that changes how text is placed comes after the text.
        try writeTabstops(w, term);
        // The style also sets whether the cursor blinks, which is a mode that
        // programs change on its own.
        try writeCursorStyle(w, term);
        try writeModes(w, term);
        try writeRegion(w, term);
        try writeScreenState(w, term.screens.active, if (term.modes.get(.origin)) .{
            .x = term.scrolling_region.left,
            .y = term.scrolling_region.top,
        } else .{});

        if (term.flags.modify_other_keys_2) try w.writeAll("\x1b[>4;2m");
        switch (term.flags.mouse_shift_capture) {
            .null => {},
            .false => try w.writeAll("\x1b[>0s"),
            .true => try w.writeAll("\x1b[>1s"),
        }
        try writeMouseShape(w, term);
        if (self.pwd().len > 0) try w.print("\x1b]7;{s}\x1b\\", .{self.pwd()});
        if (self.title().len > 0) try w.print("\x1b]2;{s}\x1b\\", .{self.title()});

        // If the program is in the middle of drawing a frame, it will end the
        // hold itself in the output that follows.
        if (!term.modes.get(.synchronized_output)) try w.writeAll("\x1b[?2026l");

        // The pty was read up to here, possibly in the middle of a sequence
        // or a character. What follows only makes sense after its beginning.
        self.stream.writeContinuation(w) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => {},
        };
    }
};

/// Scrollback and screen in one piece, so that every row ends up at its old
/// height and long lines still wrap instead of being cut.
///
/// Ghostty's own formatter (1.4.0) is close to this, but it loses rows and
/// columns when a wrapped line contains cells no program ever wrote. That
/// happens as soon as a window with a drawn border gets narrower.
fn writeContent(w: *Writer, screen: *const vt.Screen) !void {
    var rows = screen.pages.rowIterator(.right_down, .{ .screen = .{} }, null);
    var next = rows.next();
    var style: vt.Style = .{};
    var link: ?LinkRef = null;
    var continues = false;
    while (next) |pin| {
        next = rows.next();
        const page = pin.node.page();
        const row = page.getRow(pin.y);
        // Inserting or erasing lines can separate a wrapped row from its
        // other half. Then only one of the two still says so.
        const wraps = row.wrap and if (next) |n| n.node.page().getRow(n.y).wrap_continuation else false;
        // A wide character that did not fit leaves the last column empty. It
        // may have been overwritten since, and then something has to be there.
        const wide_below = wraps and if (next) |n| n.node.page().getCells(n.node.page().getRow(n.y))[0].wide == .wide else false;
        var gap: usize = 0;
        for (page.getCells(row), 0..) |*cell, x| {
            if (cell.wide == .spacer_tail or (cell.wide == .spacer_head and wide_below)) continue;
            const here = cellStyle(page, cell);
            // The terminal wraps when the row is full and more text follows.
            // So a row that wraps has no gaps, and the one after it starts
            // with something.
            const must_write = wraps or (continues and x == 0);
            if (!cell.hasText() and here.default() and !must_write) {
                gap += 1;
                continue;
            }
            if (gap > 0) try w.print("\x1b[{d}C", .{gap});
            gap = 0;
            if (!here.eql(style)) {
                try w.print("{f}", .{here.formatterVt()});
                style = here;
            }
            const target: ?LinkRef = .of(page, cell);
            if (!std.meta.eql(target, link)) {
                if (target) |t| try t.write(w) else try w.writeAll("\x1b]8;;\x1b\\");
                link = target;
            }
            try writeText(w, page, cell);
            // Wrapping onto a new row at the bottom paints all of it in the
            // current background.
            if (x == 0 and continues and style.bg_color != .none and screen.pages.cols > 2) {
                try w.writeAll("\x1b[0m\x1b[K");
                style = .{};
            }
        }
        continues = wraps;
        if (wraps or next == null) continue;
        // A new row at the bottom is filled with the current background.
        if (!style.default()) try w.writeAll("\x1b[0m");
        style = .{};
        try w.writeAll("\r\n");
    }
    try w.writeAll("\x1b[0m\x1b]8;;\x1b\\");
}

fn writeText(w: *Writer, page: *const vt.Page, cell: *const vt.Cell) !void {
    if (!cell.hasText()) return w.writeByte(' ');
    try w.print("{u}", .{cell.codepoint()});
    if (cell.content_tag != .codepoint_grapheme) return;
    if (page.lookupGrapheme(cell)) |more| for (more) |cp| try w.print("{u}", .{cp});
}

/// After writing the last column the cursor stays on it and wraps with the
/// next character. No sequence sets that state, only writing the cell again.
fn writePosition(w: *Writer, screen: *const vt.Screen, at_x: u16, y: u16, wrap_pending: bool, origin: Origin) !void {
    const pin = if (wrap_pending and at_x == screen.pages.cols - 1)
        screen.pages.pin(.{ .active = .{ .x = 0, .y = y } })
    else
        null;
    const again = pin orelse return w.print("\x1b[{d};{d}H", .{ (y -| origin.y) + 1, (at_x -| origin.x) + 1 });
    const page = again.node.page();
    const cells = page.getCells(page.getRow(again.y));
    const x = if (cells[at_x].wide == .spacer_tail) at_x - 1 else at_x;
    try w.print("\x1b[{d};{d}H{f}", .{ (y -| origin.y) + 1, (x -| origin.x) + 1, cellStyle(page, &cells[x]).formatterVt() });
    const link: ?LinkRef = .of(page, &cells[x]);
    if (link) |l| try l.write(w);
    try writeText(w, page, &cells[x]);
    if (link != null) try w.writeAll("\x1b]8;;\x1b\\");
}

const Origin = struct { x: u16 = 0, y: u16 = 0 };

const LinkRef = struct {
    page: *const vt.Page,
    id: u16,

    fn of(page: *const vt.Page, cell: *const vt.Cell) ?LinkRef {
        if (!cell.hyperlink) return null;
        return .{ .page = page, .id = page.lookupHyperlink(cell) orelse return null };
    }

    fn write(self: LinkRef, w: *Writer) !void {
        const entry = self.page.hyperlink_set.get(self.page.memory, self.id);
        const uri = entry.uri.slice(self.page.memory);
        switch (entry.id) {
            .explicit => |id| try w.print("\x1b]8;id={s};{s}\x1b\\", .{ id.slice(self.page.memory), uri }),
            .implicit => try w.print("\x1b]8;;{s}\x1b\\", .{uri}),
        }
    }
};

fn cellStyle(page: *const vt.Page, cell: *const vt.Cell) vt.Style {
    return switch (cell.content_tag) {
        .bg_color_palette => .{ .bg_color = .{ .palette = cell.content.color_palette.data } },
        .bg_color_rgb => .{ .bg_color = .{ .rgb = .{ .r = cell.content.color_rgb.r, .g = cell.content.color_rgb.g, .b = cell.content.color_rgb.b } } },
        else => {
            if (cell.style_id == 0) return .{};
            // The column a wide character did not fit in. The terminal
            // paints it on its own when it wraps, and the replay cannot say
            // in which color, so its background may be off.
            if (cell.wide == .spacer_head) return .{};
            return page.styles.get(page.memory, cell.style_id).*;
        },
    };
}

fn writeScreenState(w: *Writer, screen: *const vt.Screen, origin: Origin) !void {
    const c = &screen.cursor;
    try writePosition(w, screen, c.x, c.y, c.pending_wrap, origin);
    var f: vt.formatter.ScreenFormatter = .init(screen, .vt);
    f.content = .none;
    f.extra = .all;
    // The formatter writes only the top of the stack. A program that pops its
    // own entry on exit would then also drop the one of the shell around it.
    f.extra.kitty_keyboard = false;
    // And it overwrites the saved cursor to restore a pending wrap.
    f.extra.cursor = false;
    try f.format(w);
    try writeKeyboard(w, screen);
}

fn writeKeyboard(w: *Writer, screen: *const vt.Screen) !void {
    const stack = &screen.kitty_keyboard;
    if (stack.flags[0].int() != 0) try w.print("\x1b[={d};1u", .{stack.flags[0].int()});
    // The stack is a ring. A program that popped more than it pushed can have
    // left entries above the current one, and then it takes a full round.
    const above = for (stack.flags[@as(usize, stack.idx) + 1 ..]) |f| {
        if (f.int() != 0) break stack.flags.len;
    } else 0;
    for (1..above + stack.idx + 1) |i| try w.print("\x1b[>{d}u", .{stack.flags[i % stack.flags.len].int()});
}

fn writeSavedCursor(w: *Writer, screen: *const vt.Screen) !void {
    const saved = screen.saved_cursor orelse return;
    try enterSaved(w, screen, saved);
    try w.writeAll("\x1b7");
    try leaveSaved(w, saved);
}

/// Makes a saved cursor the current one. No region and no margins are set at
/// this point, so the origin flag does not shift the position.
fn enterSaved(w: *Writer, screen: *const vt.Screen, saved: vt.Screen.SavedCursor) !void {
    if (saved.origin) try w.writeAll("\x1b[?6h");
    try writePosition(w, screen, saved.x, saved.y, saved.pending_wrap, .{});
    if (saved.protected) try w.writeAll("\x1b[1\"q");
    if (saved.charset.charsets.get(.G0) == .dec_special) try w.writeAll("\x1b(0");
    if (saved.charset.charsets.get(.G1) == .dec_special) try w.writeAll("\x1b)0");
    if (saved.charset.gl == .G1) try w.writeAll("\x0e");
    try w.print("{f}", .{saved.style.formatterVt()});
}

fn leaveSaved(w: *Writer, saved: vt.Screen.SavedCursor) !void {
    try w.writeAll("\x1b[0m");
    if (saved.protected) try w.writeAll("\x1b[0\"q");
    if (saved.charset.charsets.get(.G0) == .dec_special) try w.writeAll("\x1b(B");
    if (saved.charset.charsets.get(.G1) == .dec_special) try w.writeAll("\x1b)B");
    if (saved.charset.gl == .G1) try w.writeAll("\x0f");
    if (saved.origin) try w.writeAll("\x1b[?6l");
}

fn writeColors(w: *Writer, term: *const vt.Terminal) !void {
    var changed = term.colors.palette.mask.iterator(.{});
    while (changed.next()) |i| {
        const c = term.colors.palette.current[i];
        try w.print("\x1b]4;{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{ i, c.r, c.g, c.b });
    }
    for ([_]struct { u8, ?vt.color.RGB }{
        .{ 10, term.colors.foreground.override },
        .{ 11, term.colors.background.override },
        .{ 12, term.colors.cursor.override },
    }) |entry| if (entry[1]) |c|
        try w.print("\x1b]{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{ entry[0], c.r, c.g, c.b });
}

fn writeModes(w: *Writer, term: *const vt.Terminal) !void {
    const info = @typeInfo(vt.Mode).@"enum";
    inline for (info.field_names) |name| {
        const mode = @field(vt.Mode, name);
        const on = term.modes.get(mode);
        switch (mode) {
            // Switching screens and holding the picture happen elsewhere.
            // Setting 132 columns clears the screen, and 1048 is an action.
            .alt_screen, .alt_screen_legacy, .alt_screen_save_cursor_clear_enter => {},
            .synchronized_output, .@"132_column", .save_cursor => {},
            else => if (on != @field(term.modes.default, name)) try writeMode(w, mode, on),
        }
    }
    // Of several mouse modes the one set last wins, which the list of modes
    // alone does not tell.
    switch (term.flags.mouse_event) {
        .none => {},
        .x10 => try writeMode(w, .mouse_event_x10, true),
        .normal => try writeMode(w, .mouse_event_normal, true),
        .button => try writeMode(w, .mouse_event_button, true),
        .any => try writeMode(w, .mouse_event_any, true),
    }
    switch (term.flags.mouse_format) {
        .x10 => {},
        .utf8 => try writeMode(w, .mouse_format_utf8, true),
        .sgr => try writeMode(w, .mouse_format_sgr, true),
        .urxvt => try writeMode(w, .mouse_format_urxvt, true),
        .sgr_pixels => try writeMode(w, .mouse_format_sgr_pixels, true),
    }
}

fn writeMode(w: *Writer, mode: vt.Mode, on: bool) !void {
    const tag: vt.modes.ModeTag = @bitCast(@backingInt(mode));
    try w.print("\x1b[{s}{d}{s}", .{ if (tag.ansi) "" else "?", tag.value, if (on) "h" else "l" });
}

fn writeRegion(w: *Writer, term: *const vt.Terminal) !void {
    const r = &term.scrolling_region;
    if (r.top != 0 or r.bottom != term.rows - 1) try w.print("\x1b[{d};{d}r", .{ r.top + 1, r.bottom + 1 });
    if (r.left != 0 or r.right != term.cols - 1) try w.print("\x1b[{d};{d}s", .{ r.left + 1, r.right + 1 });
}

fn writeTabstops(w: *Writer, term: *const vt.Terminal) !void {
    const usual = for (0..term.cols) |x| {
        if (term.tabstops.get(x) != (x > 0 and x % 8 == 0)) break false;
    } else true;
    if (usual) return;
    try w.writeAll("\x1b[3g");
    for (0..term.cols) |x| if (term.tabstops.get(x)) try w.print("\x1b[{d}G\x1bH", .{x + 1});
}

fn writeMouseShape(w: *Writer, term: *const vt.Terminal) !void {
    if (term.mouse_shape == .text) return;
    try w.writeAll("\x1b]22;");
    for (@tagName(term.mouse_shape)) |ch| try w.writeByte(if (ch == '_') '-' else ch);
    try w.writeAll("\x1b\\");
}

fn writeCursorStyle(w: *Writer, term: *const vt.Terminal) !void {
    if (term.cursor.is_default) return w.writeAll("\x1b[0 q");
    try writeCursorShape(w, term.screens.active.cursor.cursor_style, term.modes.get(.cursor_blinking));
}

fn writeCursorShape(w: *Writer, shape: vt.CursorStyle, blinking: bool) !void {
    const style: u8 = switch (shape) {
        .block, .block_hollow => 1,
        .underline => 3,
        .bar => 5,
    };
    const steady: u8 = if (blinking) 0 else 1;
    try w.print("\x1b[{d} q", .{style + steady});
}

/// Everything about a terminal that a replay has to get right, as text. The
/// tests and the harness compare two of these.
pub fn dump(w: *Writer, screen: *Screen) !void {
    const term = &screen.term;
    try w.print("size {d}x{d} active={s} title={s} pwd={s}\n", .{ term.cols, term.rows, @tagName(term.screens.active_key), screen.title(), screen.pwd() });
    try w.writeAll("modes");
    const info = @typeInfo(vt.Mode).@"enum";
    inline for (info.field_names) |name| {
        const on = term.modes.get(@field(vt.Mode, name));
        if (on != @field(term.modes.default, name)) try w.print(" {s}={}", .{ name, on });
    }
    const r = &term.scrolling_region;
    try w.print("\nregion {d},{d},{d},{d} mouse={s}/{s} shape={s} otherkeys={} tabs=", .{ r.top, r.bottom, r.left, r.right, @tagName(term.flags.mouse_event), @tagName(term.flags.mouse_format), @tagName(term.mouse_shape), term.flags.modify_other_keys_2 });
    for (0..term.cols) |x| if (term.tabstops.get(x)) try w.print("{d},", .{x});
    try w.writeAll("\ncolors");
    try writeColors(w, term);
    try w.writeAll("\n");
    for ([_]vt.ScreenSet.Key{ .primary, .alternate }) |key| {
        const s = term.screens.get(key) orelse continue;
        // The alternate screen is cleared on entry, so what an inactive one
        // still holds can never be seen again.
        if (key == .alternate and term.screens.active_key != .alternate) continue;
        const c = &s.cursor;
        try w.print("screen {s} shape={s}", .{ @tagName(key), @tagName(c.cursor_style) });
        // Leaving 1049 goes back to the saved cursor, so this one is gone too.
        if (key == term.screens.active_key or !term.modes.get(.alt_screen_save_cursor_clear_enter))
            try w.print(" cursor={d},{d} wrap={} style=[{f}] protected={}", .{ c.x, c.y, c.pending_wrap, std.zig.fmtString(try styleText(c.style)), c.protected });
        try w.writeAll(" kitty=");
        for (0..@as(usize, s.kitty_keyboard.idx) + 1) |i| try w.print("{d},", .{s.kitty_keyboard.flags[i].int()});
        try w.print(" gl={s} g0={s} g1={s}", .{ @tagName(s.charset.gl), charsetName(s.charset.charsets.get(.G0)), charsetName(s.charset.charsets.get(.G1)) });
        if (s.saved_cursor) |v| try w.print(" saved={d},{d},{},[{f}]", .{ v.x, v.y, v.origin, std.zig.fmtString(try styleText(v.style)) });
        try w.writeAll("\n");
        try dumpRows(w, s);
    }
}

/// What a person would see right now.
pub fn plain(w: *Writer, screen: *Screen) !void {
    const pages = &screen.term.screens.active.pages;
    var f: vt.formatter.ScreenFormatter = .init(screen.term.screens.active, .plain);
    f.content = .{ .selection = .init(pages.getTopLeft(.active), pages.getBottomRight(.active).?, false) };
    try f.format(w);
}

/// "ESC ( B" selects ascii where a fresh terminal has utf8, and both print
/// the same.
fn charsetName(set: vt.Charset) []const u8 {
    return if (set == .utf8) "ascii" else @tagName(set);
}

var style_buf: [256]u8 = undefined;

fn styleText(style: vt.Style) ![]const u8 {
    return std.fmt.bufPrint(&style_buf, "{f}", .{style.formatterVt()});
}

fn dumpRows(w: *Writer, s: *const vt.Screen) !void {
    var rows = s.pages.rowIterator(.right_down, .{ .screen = .{} }, null);
    while (rows.next()) |pin| {
        const page = pin.node.page();
        const row = page.getRow(pin.y);
        const cells = page.getCells(row);
        var last: vt.Style = .{};
        var link: ?usize = null;
        try w.writeAll("|");
        for (cells) |*cell| {
            if (cell.wide == .spacer_tail) continue;
            const style = cellStyle(page, cell);
            if (!style.eql(last)) {
                try w.print("<{f}>", .{std.zig.fmtString(try styleText(style))});
                last = style;
            }
            const here: ?usize = if (cell.hyperlink) 1 else null;
            if (here != link) try w.writeAll(if (here != null) "<link>" else "</link>");
            link = here;
            // An erased cell and a written space look the same and, on this
            // level, are the same.
            if (cell.hasText()) {
                try w.print("{u}", .{cell.codepoint()});
                if (cell.content_tag == .codepoint_grapheme) {
                    if (page.lookupGrapheme(cell)) |more| for (more) |cp| try w.print("{u}", .{cp});
                }
            } else try w.writeByte(' ');
        }
        // A mark without its counterpart means nothing, see writeContent.
        const below = pin.down(1);
        const wraps = row.wrap and if (below) |n| n.node.page().getRow(n.y).wrap_continuation else false;
        try w.print("|{s}\n", .{if (wraps) " wrap" else ""});
    }
}

const testing = std.testing;

fn dumpAlloc(screen: *Screen) ![]u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try dump(&out.writer, screen);
    return out.toOwnedSlice();
}

/// Feeds `before`, moves the state into a second terminal through a snapshot,
/// feeds `after` to both, and expects no difference.
fn expectSame(size: Size, before: []const u8, after: []const u8) !void {
    return expectSameResized(size, before, size, after);
}

fn expectSameResized(first: Size, before: []const u8, size: Size, after: []const u8) !void {
    const gpa = testing.allocator;
    const a = try Screen.create(gpa, first, 1000);
    defer a.destroy();
    a.feed(before);
    try a.resize(size);
    // The one known gap: in origin mode a restored cursor can sit outside the
    // scrolling region, and no sequence puts it there.
    const t = &a.term;
    const y = t.screens.active.cursor.y;
    if (t.modes.get(.origin) and (y < t.scrolling_region.top or y > t.scrolling_region.bottom)) return;
    const moved = try a.snapshot();
    defer gpa.free(moved);
    const b = try Screen.create(gpa, size, 1000);
    defer b.destroy();
    b.feed("left over from the last connection\x1b[31m\x1b[?1049h");
    b.feed(moved);
    try expectSameDump(a, b);
    a.feed(after);
    b.feed(after);
    try expectSameDump(a, b);
}

fn expectSameDump(a: *Screen, b: *Screen) !void {
    const gpa = testing.allocator;
    const want = try dumpAlloc(a);
    defer gpa.free(want);
    const got = try dumpAlloc(b);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

const small: Size = .{ .cols = 20, .rows = 5 };

test "snapshot keeps text, styles, wraps and scrollback" {
    try expectSame(small, "\u{1f469}\u{200d}\u{1f4bb}! one\r\n\x1b[1;32mtwo\x1b[0m\r\n" ++
        "a line much longer than twenty columns wraps twice here\r\n" ++
        "\x1b[48;2;10;20;30mbg\x1b[K\x1b[0m\r\n\r\n\r\nwide \u{4f60}\u{597d} e\u{301}\r\n" ++
        "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\\r\nlast", "\r\nmore");
}

test "snapshot keeps gaps in rows that a narrower window wrapped" {
    const box = "|\x1b[60G|\r\n| text\x1b[60G|\r\n|\x1b[31m red\x1b[0m\x1b[45G|\r\n\x1b[41Gx\r\nend";
    for ([_]u16{ 7, 13, 20, 29, 30, 59, 60, 80 }) |cols|
        try expectSameResized(.{ .cols = 60, .rows = 8 }, box, .{ .cols = cols, .rows = 8 }, "\r\nmore");
}

test "snapshot keeps blank rows below the cursor" {
    try expectSame(small, "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\x1b[2J\x1b[2;3Hx", "y\r\nz");
}

test "snapshot keeps the primary screen under an alternate one" {
    try expectSame(small, "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\nshell$ \x1b[33mvim\x1b[?1049h\x1b[2J\x1b[Hfull\x1b[3;4Hscreen", "!\x1b[?1049lback");
    try expectSame(small, "abc\x1b[?1047hfull", "\x1b[?1047lx");
}

test "snapshot keeps modes, region, keyboard and cursor" {
    try expectSame(small, "\x1b[?2004h\x1b[?1003h\x1b[?1000h\x1b[?1006h\x1b[?1h\x1b[>1u\x1b[>5u\x1b[4 q\x1b[?25l\x1b[2;4r\x1b[?6h\x1b[2;2Hq", "w\n\n\nx\x1b[<u");
    try expectSame(small, "\x1b[5;5H\x1b[31m\x1b7\x1b[1;1H\x1b[0mhome", "\x1b8red");
    try expectSame(small, "\x1b[3g\x1b[4G\x1bH\r", "\tX");
    try expectSame(small, "\x1b(0lqk", "x");
    try expectSame(small, "\x1b[?7l\x1b[4habc\x1b[1G", "zzzz");
    try expectSame(small, "12345678901234567890", "w");
    try expectSame(small, "\x1b]4;1;rgb:12/34/56\x1b\\\x1b]11;rgb:01/02/03\x1b\\\x1b]2;a title\x1b\\\x1b]7;file://h/tmp\x1b\\", "");
}

// FUZZ=20000 runs that many instead of a quick 300.
test "snapshot of random output" {
    const words = [_][]const u8{
        "a",           "hello world ", "\u{4f60}\u{597d}",                     "e\u{301}",  "\r\n",         "\r\n",                              "\n",
        "\r",          "\t",           "\x08",                                 "\x1b[31m",  "\x1b[1;44m",   "\x1b[0m",                           "\x1b[K",
        "\x1b[1K",     "\x1b[2K",      "\x1b[J",                               "\x1b[2J",   "\x1b[H",       "\x1b[3;5H",                         "\x1b[2;4r",
        "\x1b[r",      "\x1b[L",       "\x1b[M",                               "\x1b[2P",   "\x1b[3@",      "\x1b[4X",                           "\x1b[S",
        "\x1b[T",      "\x1b7",        "\x1b8",                                "\x1b[?7l",  "\x1b[?7h",     "\x1b[?6h",                          "\x1b[?6l",
        "\x1b[?1049h", "\x1b[?1049l",  "\x1b[?25l",                            "\x1b[>1u",  "\x1b[<u",      "\x1b[4h",                           "\x1b[4l",
        "\x1b[15G|",   "\x1b[99G|",    "a rather long line that has to wrap ", "\x1bM",     "\x1b[A",       "\x1b[5B",                           "\x1b(0q\x1b(B",
        "\x1b[5 q",    "\x1b[2 q",     "\x1b[?12l",                            "\x1b[?12h", "\x1b]2;t\x07", "\x1b]8;;http://x\x07y\x1b]8;;\x07",
    };
    const seeds: u64 = if (std.c.getenv("FUZZ")) |n| std.fmt.parseInt(u64, std.mem.span(n), 10) catch 300 else 300;
    var failed: usize = 0;
    for (0..seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var text: [2]std.ArrayList(u8) = .{ .empty, .empty };
        defer for (&text) |*t| t.deinit(testing.allocator);
        for (&text) |*t| for (0..random.uintAtMost(usize, 60)) |_|
            try t.appendSlice(testing.allocator, words[random.uintLessThan(usize, words.len)]);
        const first: Size = .{ .cols = random.intRangeAtMost(u16, 5, 30), .rows = random.intRangeAtMost(u16, 4, 8) };
        const second: Size = if (random.boolean()) first else .{ .cols = random.intRangeAtMost(u16, 5, 30), .rows = random.intRangeAtMost(u16, 4, 8) };
        expectSameResized(first, text[0].items, second, text[1].items) catch |err| {
            std.debug.print("seed {d}: {d}x{d} to {d}x{d}\n{f}\n{f}\n", .{ seed, first.cols, first.rows, second.cols, second.rows, std.zig.fmtString(text[0].items), std.zig.fmtString(text[1].items) });
            if (err != error.TestExpectedEqual) return err;
            failed += 1;
        };
    }
    if (failed > 0) std.debug.print("{d} of {d} seeds failed\n", .{ failed, seeds });
    try testing.expectEqual(0, failed);
}

test "snapshot in the middle of a sequence or a character" {
    const text = "a\x1b[1;31mb\u{4f60}c\x1b]2;title\x1b\\d\x1b[0me";
    for (0..text.len) |cut| try expectSame(small, text[0..cut], text[cut..]);
}

test "queries are answered as Ghostty would" {
    const s = try Screen.create(testing.allocator, small, 10);
    defer s.destroy();
    s.feed("\x1b[c");
    try testing.expectEqualStrings("\x1b[?62;22;52c", s.replies.items);
    s.feed("\x1b[>c");
    try testing.expectEqualStrings("\x1b[>1;10;0c", s.replies.items);
    s.feed("ab\x1b[6n");
    try testing.expectEqualStrings("\x1b[1;3R", s.replies.items);
    s.feed("\x1b]11;?\x1b\\");
    try testing.expectEqualStrings("", s.replies.items);
    s.setTheme(.{ .background = .{ 0, 0, 0 }, .dark = true });
    s.feed("\x1b]11;?\x1b\\");
    try testing.expectEqualStrings("\x1b]11;rgb:0000/0000/0000\x1b\\", s.replies.items);
    s.feed("\x1b[?996n");
    try testing.expectEqualStrings("\x1b[?997;1n", s.replies.items);
    s.feed("plain");
    try testing.expectEqualStrings("", s.replies.items);
}
