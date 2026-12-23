//! Mux.zig — the multiplexer: many panes in one window.
//!
//! This is the "application brain". It owns the array of `Session`s (one
//! terminal per pane), tracks which pane is focused, and runs a small modal
//! state machine:
//!
//!   normal : keystrokes go to the focused pane's child
//!   copy   : keystrokes drive a text selection (Ctrl+Shift+Space to enter)
//!   pane   : keystrokes move focus between panes (Ctrl+Shift+W to enter)
//!
//! Deliberately X11-free. The window backend (`x11.zig`) decodes raw X events
//! into a neutral `KeyEvent` and calls `handleKey`; in return it gets an
//! `Action` telling it what (if anything) the outside world must do — really
//! just "put this text on the clipboard". Everything else Mux does itself.
//! Keeping X out of here means this file is plain logic: no cycle with the
//! backend, and the layout and focus logic is unit-tested below.

const std = @import("std");
const Grid = @import("Grid.zig");
const Session = @import("Session.zig");
const Select = @import("Select.zig");
const Mux = @This();

pub const Mode = enum { normal, copy, pane };

/// A pane's position and size, in character cells.
pub const Rect = struct { x: u16, y: u16, cols: u16, rows: u16 };

/// Which keys the backend can hand us, normalised away from X11. Special keys
/// get a `code`; letter/digit keys also carry their base character in `ch`
/// (lowercased, modifier-independent) so chords like Ctrl+Shift+W still work
/// even though Ctrl mangles the typed bytes.
pub const KeyCode = enum { char, enter, escape, tab, backspace, space, up, down, left, right, home, end, page_up, page_down, delete, other };

pub const KeyEvent = struct {
    code: KeyCode = .other,
    ch: u8 = 0, // base letter/digit, or 0
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    tbuf: [8]u8 = undefined, // the bytes to send to the child (normal typing)
    tlen: u8 = 0,
    pub fn text(self: *const KeyEvent) []const u8 {
        return self.tbuf[0..self.tlen];
    }
};

/// What the backend must do after a key. Almost always `.none`/`.redraw`; the
/// one thing Mux can't do itself is talk to the X clipboard.
pub const Action = union(enum) {
    none,
    redraw,
    /// Put this (heap-allocated) text on the clipboard; the backend frees it.
    copy: []const u8,
};

const Dir = enum { left, right, up, down };

allocator: std.mem.Allocator,
sessions: [4]Session = undefined,
count: usize,
focus: usize = 0,
mode: Mode = .normal,
sel: Select = .{},
total_cols: u16,
total_rows: u16,

/// Create `count` panes (1 or 4), each a Session running `argv`, sized to its
/// slot in the layout.
pub fn init(allocator: std.mem.Allocator, argv: []const [*:0]const u8, count: usize, cols: u16, rows: u16) !Mux {
    var self: Mux = .{
        .allocator = allocator,
        .count = count,
        .total_cols = cols,
        .total_rows = rows,
    };
    for (0..count) |i| {
        const r = self.paneRect(i);
        self.sessions[i] = Session.init(allocator, argv, r.rows, r.cols) catch |err| {
            for (self.sessions[0..i]) |*s| s.deinit();
            return err;
        };
    }
    return self;
}

pub fn deinit(self: *Mux) void {
    for (self.panes()) |*s| s.deinit();
}

/// The live sessions, one per pane.
pub fn panes(self: *Mux) []Session {
    return self.sessions[0..self.count];
}

pub fn focused(self: *Mux) *Session {
    return &self.sessions[self.focus];
}

/// Read pane `i`'s output; flag activity if it isn't the focused pane.
pub fn pumpPane(self: *Mux, i: usize) Session.Pumped {
    const r = self.sessions[i].pump();
    if (r == .data and i != self.focus) self.sessions[i].activity = true;
    return r;
}

pub fn allDead(self: *Mux) bool {
    for (self.panes()) |s| if (s.alive) return false;
    return true;
}

// --- layout ---------------------------------------------------------------

/// Where pane `i` sits, in cells. One pane fills the window; four panes tile a
/// 2×2 grid with a one-cell separator gap down the middle and across.
pub fn paneRect(self: *const Mux, i: usize) Rect {
    if (self.count == 1) {
        return .{ .x = 0, .y = 0, .cols = self.total_cols, .rows = self.total_rows };
    }
    const left_w: u16 = @max(1, (self.total_cols -| 1) / 2);
    const top_h: u16 = @max(1, (self.total_rows -| 1) / 2);
    const right_x = left_w + 1;
    const bot_y = top_h + 1;
    const right_w: u16 = if (self.total_cols > right_x) self.total_cols - right_x else 1;
    const bot_h: u16 = if (self.total_rows > bot_y) self.total_rows - bot_y else 1;
    return switch (i) {
        0 => .{ .x = 0, .y = 0, .cols = left_w, .rows = top_h },
        1 => .{ .x = right_x, .y = 0, .cols = right_w, .rows = top_h },
        2 => .{ .x = 0, .y = bot_y, .cols = left_w, .rows = bot_h },
        else => .{ .x = right_x, .y = bot_y, .cols = right_w, .rows = bot_h },
    };
}

/// The column / row where the 2×2 separators are drawn (only meaningful when
/// count == 4).
pub fn sepCol(self: *const Mux) u16 {
    return self.paneRect(0).cols;
}
pub fn sepRow(self: *const Mux) u16 {
    return self.paneRect(0).rows;
}

/// Re-tile after the window changed size.
pub fn resize(self: *Mux, cols: u16, rows: u16) void {
    self.total_cols = cols;
    self.total_rows = rows;
    for (self.panes(), 0..) |*s, i| {
        const r = self.paneRect(i);
        s.resize(r.rows, r.cols);
    }
}

// --- input ----------------------------------------------------------------

pub fn handleKey(self: *Mux, kev: KeyEvent) Action {
    const r = self.paneRect(self.focus);

    // Scrollback works in any mode; typing (handled below) snaps back to live.
    if (kev.shift and kev.code == .page_up) {
        self.focused().grid.scrollBack(@max(1, r.rows / 2));
        return .redraw;
    }
    if (kev.shift and kev.code == .page_down) {
        self.focused().grid.scrollForward(@max(1, r.rows / 2));
        return .redraw;
    }

    return switch (self.mode) {
        .normal => self.keyNormal(kev, r),
        .copy => self.keyCopy(kev, r),
        .pane => self.keyPane(kev),
    };
}

fn keyNormal(self: *Mux, kev: KeyEvent, r: Rect) Action {
    // Enter copy mode on the focused pane.
    if (kev.ctrl and kev.shift and kev.code == .space) {
        const g = &self.focused().grid;
        self.sel.enter(@min(g.cx, r.cols - 1), @min(g.cy, r.rows - 1));
        self.mode = .copy;
        return .redraw;
    }
    // Enter pane-select mode.
    if (kev.ctrl and kev.shift and kev.ch == 'w') {
        self.mode = .pane;
        return .redraw;
    }
    self.sendToChild(kev);
    return .redraw;
}

fn sendToChild(self: *Mux, kev: KeyEvent) void {
    const seq: []const u8 = if (kev.text().len > 0) kev.text() else switch (kev.code) {
        .up => "\x1b[A",
        .down => "\x1b[B",
        .right => "\x1b[C",
        .left => "\x1b[D",
        .home => "\x1b[H",
        .end => "\x1b[F",
        .delete => "\x1b[3~",
        .page_up => "\x1b[5~",
        .page_down => "\x1b[6~",
        else => "",
    };
    if (seq.len > 0) self.focused().write(seq);
}

fn keyCopy(self: *Mux, kev: KeyEvent, r: Rect) Action {
    if (kev.code == .escape or kev.ch == 'q') return self.leaveCopy(null);
    if (kev.ch == 'h' or kev.code == .left) self.sel.move(-1, 0, r.cols, r.rows);
    if (kev.ch == 'l' or kev.code == .right) self.sel.move(1, 0, r.cols, r.rows);
    if (kev.ch == 'k' or kev.code == .up) self.sel.move(0, -1, r.cols, r.rows);
    if (kev.ch == 'j' or kev.code == .down) self.sel.move(0, 1, r.cols, r.rows);
    if (kev.ch == '0' or kev.code == .home) self.sel.cx = 0;
    if (kev.code == .end) self.sel.cx = r.cols - 1;
    if (kev.code == .space or kev.ch == 'v') self.sel.toggleMark();
    if ((kev.ch == 'y' or kev.code == .enter) and self.sel.bounds() != null) {
        return self.leaveCopy(self.sel.extract(&self.focused().grid, self.allocator) catch null);
    }
    return .redraw;
}

/// Leave copy mode, handing `text` (if any) to the backend's clipboard.
fn leaveCopy(self: *Mux, text: ?[]const u8) Action {
    self.sel.cancel();
    self.mode = .normal;
    return if (text) |t| .{ .copy = t } else .redraw;
}

fn keyPane(self: *Mux, kev: KeyEvent) Action {
    if (kev.code == .escape or kev.code == .enter or kev.ch == 'q') {
        self.mode = .normal;
        return .redraw;
    }
    if (kev.ch >= '1' and kev.ch <= '4') {
        const idx: usize = kev.ch - '1';
        if (idx < self.count) self.setFocus(idx);
        return .redraw;
    }
    if (kev.ch == 'h' or kev.code == .left) self.moveFocus(.left);
    if (kev.ch == 'l' or kev.code == .right) self.moveFocus(.right);
    if (kev.ch == 'k' or kev.code == .up) self.moveFocus(.up);
    if (kev.ch == 'j' or kev.code == .down) self.moveFocus(.down);
    return .redraw;
}

fn setFocus(self: *Mux, idx: usize) void {
    self.focus = idx;
    self.sessions[idx].activity = false; // looking at it clears the indicator
}

fn moveFocus(self: *Mux, dir: Dir) void {
    if (self.count != 4) return;
    var col = self.focus % 2;
    var row = self.focus / 2;
    switch (dir) {
        .left => col -|= 1,
        .right => col = @min(1, col + 1),
        .up => row -|= 1,
        .down => row = @min(1, row + 1),
    }
    self.setFocus(row * 2 + col);
}

// --- tests ----------------------------------------------------------------
// These build a Mux by hand (no `init`, so no child processes) and only touch
// the layout and focus logic.

const testing = std.testing;

test "four panes tile the window around a one-cell gap" {
    const m: Mux = .{ .allocator = testing.allocator, .count = 4, .total_cols = 81, .total_rows = 25 };
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .cols = 40, .rows = 12 }, m.paneRect(0));
    try testing.expectEqual(Rect{ .x = 41, .y = 0, .cols = 40, .rows = 12 }, m.paneRect(1));
    try testing.expectEqual(Rect{ .x = 0, .y = 13, .cols = 40, .rows = 12 }, m.paneRect(2));
    try testing.expectEqual(Rect{ .x = 41, .y = 13, .cols = 40, .rows = 12 }, m.paneRect(3));
    try testing.expectEqual(@as(u16, 40), m.sepCol());
    try testing.expectEqual(@as(u16, 12), m.sepRow());
}

test "one pane fills the window" {
    const m: Mux = .{ .allocator = testing.allocator, .count = 1, .total_cols = 80, .total_rows = 24 };
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .cols = 80, .rows = 24 }, m.paneRect(0));
}

test "focus moves around the 2x2 grid and stops at the edges" {
    var m: Mux = .{ .allocator = testing.allocator, .count = 4, .total_cols = 80, .total_rows = 24 };
    m.moveFocus(.right);
    try testing.expectEqual(@as(usize, 1), m.focus);
    m.moveFocus(.right); // already at the right edge
    try testing.expectEqual(@as(usize, 1), m.focus);
    m.moveFocus(.down);
    try testing.expectEqual(@as(usize, 3), m.focus);
    m.moveFocus(.left);
    m.moveFocus(.up);
    try testing.expectEqual(@as(usize, 0), m.focus);
}
