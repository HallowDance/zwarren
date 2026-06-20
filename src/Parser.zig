//! Parser.zig — the escape-sequence state machine.
//!
//! Programs don't just send text; they send *control sequences* mixed into the
//! byte stream to move the cursor, set colours, clear the screen, and so on.
//! The most important of these are "CSI" sequences: `ESC [` followed by some
//! numeric parameters and a final letter. For example, `ESC [ 1 ; 31 m` means
//! "bold, red foreground", and `ESC [ 2 J` means "clear the screen".
//!
//! You cannot decode that with a single `if`, because the bytes arrive one at a
//! time and the meaning of a byte depends on what came before it. The classic
//! solution — used by xterm and described by Paul Williams' VT500 parser — is a
//! small *state machine*: each incoming byte either does something or moves us
//! to a new state. This file implements a pragmatic subset of it.
//!
//! Zig fits this beautifully: the state is an `enum`, and `switch` over the
//! state and the byte makes the transitions read like a table. The parser owns
//! no screen memory; it holds a pointer to a `Grid` and calls methods on it.

const std = @import("std");
const Grid = @import("Grid.zig");
const Parser = @This();

/// Where we are in the middle of decoding. `ground` is "just text"; the others
/// mean "we're partway through an escape sequence".
const State = enum {
    ground, // normal text and C0 controls
    escape, // saw ESC, waiting to see what kind of sequence
    csi, // inside `ESC [ ... final`
    osc, // inside `ESC ] ...` (window title etc.) — we skip the contents
    osc_esc, // saw ESC while in OSC; an ESC \ ends the string
    charset, // `ESC (` and friends — ignore the next byte
};

const max_params = 16;

// The grid is supplied per call (set at the top of feed/advance) rather than
// stored permanently. That lets a Session own its Grid and Parser by value
// without the Parser holding a dangling pointer if the Session is moved.
grid: *Grid = undefined,
state: State = .ground,

// CSI parameter collection. Parameters are decimal numbers separated by ';'.
params: [max_params]u16 = undefined,
nparams: usize = 0,
cur: u32 = 0, // the number currently being accumulated
has_digit: bool = false, // have we seen a digit since the last ';'?
private: bool = false, // a leading '?' (private/DEC modes) — we ignore these

// UTF-8 decoding state for the text path.
utf8_need: u8 = 0, // remaining continuation bytes expected
utf8_cp: u32 = 0, // code point assembled so far

pub fn init() Parser {
    return .{};
}

/// Feed a whole buffer of bytes into `grid`. The hot path for real output.
pub fn feed(self: *Parser, grid: *Grid, bytes: []const u8) void {
    self.grid = grid;
    for (bytes) |b| self.advanceByte(b);
}

/// Feed exactly one byte (handy for tests).
pub fn advance(self: *Parser, grid: *Grid, b: u8) void {
    self.grid = grid;
    self.advanceByte(b);
}

/// The state machine itself, operating on the grid set by feed/advance.
fn advanceByte(self: *Parser, b: u8) void {
    switch (self.state) {
        .ground => self.ground(b),
        .escape => self.escape(b),
        .csi => self.csi(b),
        .osc => {
            if (b == 0x07) self.state = .ground; // BEL ends an OSC string
            if (b == 0x1b) self.state = .osc_esc; // maybe ESC \ (ST)
        },
        .osc_esc => self.state = .ground, // assume the '\' of ST; done either way
        .charset => self.state = .ground, // swallow the charset id byte
    }
}

// --- ground state: text + C0 controls -------------------------------------

fn ground(self: *Parser, b: u8) void {
    switch (b) {
        0x1b => self.beginEscape(),
        0x0a, 0x0b, 0x0c => self.grid.lineFeed(), // LF, VT, FF
        0x0d => self.grid.carriageReturn(),
        0x08 => self.grid.backspace(),
        0x09 => self.grid.tab(),
        0x07 => {}, // BEL — nothing visual
        0x00...0x06, 0x0e...0x1a, 0x1c...0x1f => {}, // other C0 controls: ignore
        else => self.text(b), // 0x20+ : printable (UTF-8)
    }
}

/// Decode UTF-8 incrementally and print completed code points. Keeping a tiny
/// decoder here means a multi-byte character split across two reads still works.
fn text(self: *Parser, b: u8) void {
    if (self.utf8_need == 0) {
        if (b < 0x80) {
            self.grid.print(b);
        } else if (b & 0xe0 == 0xc0) {
            self.utf8_need = 1;
            self.utf8_cp = b & 0x1f;
        } else if (b & 0xf0 == 0xe0) {
            self.utf8_need = 2;
            self.utf8_cp = b & 0x0f;
        } else if (b & 0xf8 == 0xf0) {
            self.utf8_need = 3;
            self.utf8_cp = b & 0x07;
        } else {
            self.grid.print(0xfffd); // invalid lead byte → replacement char
        }
    } else {
        if (b & 0xc0 == 0x80) { // a valid continuation byte
            self.utf8_cp = (self.utf8_cp << 6) | (b & 0x3f);
            self.utf8_need -= 1;
            if (self.utf8_need == 0) self.grid.print(@intCast(self.utf8_cp));
        } else { // malformed: emit replacement and reprocess this byte
            self.grid.print(0xfffd);
            self.utf8_need = 0;
            self.text(b);
        }
    }
}

// --- escape state ---------------------------------------------------------

fn beginEscape(self: *Parser) void {
    self.state = .escape;
}

fn escape(self: *Parser, b: u8) void {
    switch (b) {
        '[' => { // CSI — the common case
            self.nparams = 0;
            self.cur = 0;
            self.has_digit = false;
            self.private = false;
            self.state = .csi;
        },
        ']' => self.state = .osc, // OSC: set title etc. — contents ignored
        '(', ')', '*', '+' => self.state = .charset, // designate charset, skip next
        'c' => { // RIS: full reset
            self.grid.clear();
            self.grid.pen = .{};
            self.state = .ground;
        },
        else => self.state = .ground, // ESC 7/8/M/=/> etc. — ignored for now
    }
}

// --- CSI state ------------------------------------------------------------

fn csi(self: *Parser, b: u8) void {
    switch (b) {
        '0'...'9' => {
            self.cur = self.cur * 10 + (b - '0');
            self.has_digit = true;
        },
        ';', ':' => self.pushParam(), // ':' is a sub-param separator; treat alike
        '<', '=', '>', '?' => self.private = true, // private-mode marker
        0x20...0x2f => {}, // intermediate bytes — ignore
        0x40...0x7e => { // final byte: dispatch and return to ground
            self.finishParams();
            self.dispatch(b);
            self.state = .ground;
        },
        else => self.state = .ground, // anything unexpected aborts the sequence
    }
}

fn pushParam(self: *Parser) void {
    if (self.nparams < self.params.len) {
        self.params[self.nparams] = @intCast(@min(self.cur, 65535));
        self.nparams += 1;
    }
    self.cur = 0;
    self.has_digit = false;
}

/// Commit the final parameter. A bare `ESC [ m` leaves zero params (a reset);
/// a trailing ';' contributes an explicit 0.
fn finishParams(self: *Parser) void {
    if (self.has_digit or self.nparams > 0) self.pushParam();
}

/// Parameter `i`, or `default` if it's missing or zero. Most CSI commands treat
/// a missing/zero parameter as 1 (move 1 cell) or 0 (erase mode 0).
fn param(self: *Parser, i: usize, default: u16) u16 {
    if (i >= self.nparams) return default;
    const v = self.params[i];
    return if (v == 0) default else v;
}

/// Carry out a fully-parsed CSI sequence. The final byte selects the action.
fn dispatch(self: *Parser, final: u8) void {
    const g = self.grid;
    switch (final) {
        'A' => g.cursorUp(self.param(0, 1)),
        'B' => g.cursorDown(self.param(0, 1)),
        'C' => g.cursorRight(self.param(0, 1)),
        'D' => g.cursorLeft(self.param(0, 1)),
        'E' => {
            g.cursorDown(self.param(0, 1));
            g.carriageReturn();
        },
        'F' => {
            g.cursorUp(self.param(0, 1));
            g.carriageReturn();
        },
        'G', '`' => g.cursorToCol(self.param(0, 1)),
        'd' => g.cursorToRow(self.param(0, 1)),
        'H', 'f' => g.cursorTo(self.param(0, 1), self.param(1, 1)),
        'J' => g.eraseInDisplay(self.param(0, 0)),
        'K' => g.eraseInLine(self.param(0, 0)),
        'X' => g.eraseChars(self.param(0, 1)),
        'm' => g.applySgr(self.params[0..self.nparams]),
        // Modes (h/l), save/restore cursor (s/u): recognised but not acted on.
        // These matter for full-screen apps (vim) more than for ls/cat/grep.
        'h', 'l', 's', 'u' => {},
        else => {},
    }
}

// --- tests ----------------------------------------------------------------

const testing = std.testing;

test "plain text lands in the grid" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p = Parser.init();
    p.feed(&g, "hi");
    try testing.expectEqual(@as(u21, 'h'), g.at(0, 0).cp);
    try testing.expectEqual(@as(u21, 'i'), g.at(1, 0).cp);
}

test "SGR colour sequence is applied to following text" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p = Parser.init();
    p.feed(&g, "\x1b[1;31mR");
    try testing.expect(g.at(0, 0).pen.bold);
    try testing.expectEqual(Grid.Color{ .indexed = 1 }, g.at(0, 0).pen.fg);
}

test "cursor-left CSI moves the cursor" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p = Parser.init();
    p.feed(&g, "ABC"); // cursor now at column 3
    p.feed(&g, "\x1b[2D"); // move left 2 → column 1
    try testing.expectEqual(@as(u16, 1), g.cx);
}

test "erase-display clears everything" {
    var g = try Grid.init(testing.allocator, 2, 4);
    defer g.deinit();
    var p = Parser.init();
    p.feed(&g, "hi");
    p.feed(&g, "\x1b[2J");
    try testing.expectEqual(@as(u21, ' '), g.at(0, 0).cp);
}

test "a split multi-byte UTF-8 character still decodes" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p = Parser.init();
    p.advance(&g, 0xc3); // lead byte of 'é' (U+00E9)
    p.advance(&g, 0xa9); // continuation byte
    try testing.expectEqual(@as(u21, 0xe9), g.at(0, 0).cp);
}
