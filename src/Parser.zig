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
//! In Zig the state is an `enum`, and `switch` over the state and the byte
//! makes the transitions read like a table. The parser owns no screen memory;
//! `feed` is handed a `Grid` and calls methods on it.

const std = @import("std");
const Grid = @import("Grid.zig");
const png = @import("png.zig");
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

/// Feed a buffer of bytes into `grid`. A sequence may be split across calls;
/// the parser picks up where it left off.
pub fn feed(self: *Parser, grid: *Grid, bytes: []const u8) void {
    self.grid = grid;
    for (bytes) |b| self.advance(b);
}

/// The state machine itself, operating on the grid set by `feed`.
fn advance(self: *Parser, b: u8) void {
    switch (self.state) {
        .ground => self.ground(b),
        .escape => self.escape(b),
        .csi => self.csi(b),
        .osc => {
            if (b == 0x07) { // BEL terminates the string
                self.dispatchOsc();
                self.state = .ground;
            } else if (b == 0x1b) {
                self.state = .osc_esc; // maybe the ESC of an ST (ESC \) terminator
            } else {
                self.grid.oscPush(b); // collect the body for dispatchOsc
            }
        },
        .osc_esc => {
            if (b == 0x5c) self.dispatchOsc(); // ESC \ = ST, the string terminator
            self.state = .ground; // any other byte aborts the sequence
        },
        .charset => self.state = .ground, // swallow the charset id byte
    }
}

// --- ground state: text + C0 controls -------------------------------------

fn ground(self: *Parser, b: u8) void {
    switch (b) {
        0x1b => self.state = .escape,
        0x0a, 0x0b, 0x0c => self.grid.lineFeed(), // LF, VT, FF
        0x0d => self.grid.carriageReturn(),
        0x08 => self.grid.backspace(),
        0x09 => self.grid.tab(),
        0x00...0x07, 0x0e...0x1a, 0x1c...0x1f => {}, // BEL and other C0: ignore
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

fn escape(self: *Parser, b: u8) void {
    switch (b) {
        '[' => { // CSI — the common case
            self.nparams = 0;
            self.cur = 0;
            self.has_digit = false;
            self.private = false;
            self.state = .csi;
        },
        ']' => { // OSC: window title, colours, and inline images
            self.grid.oscStart();
            self.state = .osc;
        },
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
        // Everything else is ignored, including modes (h/l) and save/restore
        // cursor (s/u), which matter for full-screen apps like vim.
        else => {},
    }
}

// --- OSC sequences (ESC ] ... ST), including inline images ----------------

// iTerm2's inline-image escape is an OSC whose body starts with this. After it
// comes `key=value;key=value...:<base64 image file>`. Tools like imgcat, chafa
// (`-f iterm`) and matplotlib's iterm backend emit it; this is what lets a
// picture appear in the terminal. Other OSC bodies (e.g. "0;title") we ignore.
const image_prefix = "1337;File=";

/// Act on a completed OSC body (collected in `grid.osc`). Right now the only
/// one we handle is the inline image; everything else is silently dropped, just
/// as before.
fn dispatchOsc(self: *Parser) void {
    const body = self.grid.oscSlice();
    if (std.mem.startsWith(u8, body, image_prefix)) {
        self.placeInlineImage(body[image_prefix.len..]);
    }
}

/// Parse `key=value;...:<base64>`, decode the image, and hand it to the grid.
/// Anything malformed (bad base64, unsupported image, no room) just returns —
/// a dropped image is far better than a crashed terminal.
fn placeInlineImage(self: *Parser, spec: []const u8) void {
    const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return;
    const args = spec[0..colon];
    const b64 = spec[colon + 1 ..];

    // Read any explicit size. iTerm2 allows cells ("10"), pixels ("160px") and
    // percentages; we honour cells and pixels and let the grid auto-size the
    // rest (preserving the aspect ratio when only one side is given).
    var want_cols: ?u16 = null;
    var want_rows: ?u16 = null;
    var it = std.mem.splitScalar(u8, args, ';');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const key = kv[0..eq];
        const val = kv[eq + 1 ..];
        if (std.mem.eql(u8, key, "width")) want_cols = sizeInCells(val, self.grid.cell_px_w);
        if (std.mem.eql(u8, key, "height")) want_rows = sizeInCells(val, self.grid.cell_px_h);
    }

    const allocator = self.grid.allocator;

    // Decode the base64 payload into the raw file bytes. `decoderWithIgnore`
    // skips any whitespace some senders sprinkle in.
    const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const raw = allocator.alloc(u8, dec.calcSizeUpperBound(b64.len)) catch return;
    defer allocator.free(raw);
    const n = dec.decode(raw, b64) catch return;

    // Decode the image file to pixels, then give the pixels to the grid. On a
    // placement error the grid hasn't taken ownership, so we free them here.
    var img = png.decode(allocator, raw[0..n]) catch return;
    self.grid.placeImage(img.width, img.height, img.rgba, want_cols, want_rows) catch img.deinit();
}

/// Convert an iTerm2 size token to a cell count. "10" is already cells; "160px"
/// is pixels (rounded up to whole cells); anything else (percent, "auto", or a
/// parse failure) yields null, meaning "you decide".
fn sizeInCells(val: []const u8, cell_px: u16) ?u16 {
    if (val.len == 0) return null;
    if (std.mem.endsWith(u8, val, "px")) {
        const px = std.fmt.parseInt(u32, val[0 .. val.len - 2], 10) catch return null;
        if (cell_px == 0) return null;
        // Do the round-up in u64: px is attacker-controlled and px + cell_px
        // would overflow u32 (a safe-mode panic) for a huge `width=...px`.
        const cells = (@as(u64, px) + cell_px - 1) / cell_px;
        return @intCast(@min(cells, std.math.maxInt(u16)));
    }
    if (std.mem.endsWith(u8, val, "%")) return null; // percentage: let grid size it
    return std.fmt.parseInt(u16, val, 10) catch null;
}

// --- tests ----------------------------------------------------------------

const testing = std.testing;

test "plain text lands in the grid" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "hi");
    try testing.expectEqual(@as(u21, 'h'), g.at(0, 0).cp);
    try testing.expectEqual(@as(u21, 'i'), g.at(1, 0).cp);
}

test "SGR colour sequence is applied to following text" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "\x1b[1;31mR");
    try testing.expect(g.at(0, 0).pen.bold);
    try testing.expectEqual(Grid.Color{ .indexed = 1 }, g.at(0, 0).pen.fg);
}

test "cursor-left CSI moves the cursor" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "ABC"); // cursor now at column 3
    p.feed(&g, "\x1b[2D"); // move left 2 → column 1
    try testing.expectEqual(@as(u16, 1), g.cx);
}

test "erase-display clears everything" {
    var g = try Grid.init(testing.allocator, 2, 4);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "hi");
    p.feed(&g, "\x1b[2J");
    try testing.expectEqual(@as(u21, ' '), g.at(0, 0).cp);
}

test "an OSC title sequence is ignored and following text still prints" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "\x1b]0;my title\x07hi"); // set-title OSC, BEL-terminated, then "hi"
    try testing.expectEqual(@as(u21, 'h'), g.at(0, 0).cp);
    try testing.expectEqual(@as(u21, 'i'), g.at(1, 0).cp);
}

test "an OSC terminated by ST (ESC backslash) is also ignored cleanly" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "\x1b]0;t\x1b\\X"); // ESC \ terminator, then "X"
    try testing.expectEqual(@as(u21, 'X'), g.at(0, 0).cp);
}

test "an OSC 1337 inline image is decoded and placed in the grid" {
    // A real 2x2 RGBA PNG (zlib-compressed), the kind imgcat/chafa would send.
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAE0lEQVR42mP4z8DwHwyBNAg0AABJSQl4nFEXkgAAAABJRU5ErkJggg==";

    var g = try Grid.init(testing.allocator, 6, 20);
    defer g.deinit();
    g.setCellPixels(8, 16); // give images a cell size to scale to

    var p: Parser = .{};
    // OSC 1337;File=inline=1:<base64>  terminated by BEL.
    p.feed(&g, "\x1b]1337;File=inline=1:");
    p.feed(&g, png_b64); // payload can arrive in a separate read
    p.feed(&g, "\x07");

    try testing.expectEqual(@as(usize, 1), g.images.items.len);
    const img = g.images.items[0];
    try testing.expectEqual(@as(u32, 2), img.px_w);
    try testing.expectEqual(@as(u32, 2), img.px_h);
    // 2x2 pixels in 8x16 cells rounds up to a single cell.
    try testing.expectEqual(@as(u16, 1), img.cols);
    try testing.expectEqual(@as(u16, 1), img.rows);
}

test "sizeInCells understands cells, pixels, and gives up gracefully" {
    try testing.expectEqual(@as(?u16, 10), sizeInCells("10", 8));
    try testing.expectEqual(@as(?u16, 20), sizeInCells("160px", 8)); // 160/8
    try testing.expectEqual(@as(?u16, 21), sizeInCells("161px", 8)); // rounds up
    try testing.expectEqual(@as(?u16, null), sizeInCells("50%", 8));
    try testing.expectEqual(@as(?u16, null), sizeInCells("auto", 8));
}

test "a split multi-byte UTF-8 character still decodes" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p: Parser = .{};
    p.feed(&g, "\xc3"); // lead byte of 'é' (U+00E9)
    p.feed(&g, "\xa9"); // continuation byte in a later read
    try testing.expectEqual(@as(u21, 0xe9), g.at(0, 0).cp);
}
