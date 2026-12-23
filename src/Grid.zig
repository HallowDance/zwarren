//! Grid.zig — the model of "what is on the screen".
//!
//! A terminal is, at heart, a 2-D array of cells. Each cell holds one character
//! and how to draw it (colors, bold, ...). The cursor says where the next
//! character lands. Everything the parser decodes — "move the cursor", "erase
//! this line", "set the colour to red" — ends up as a method call on this Grid.
//!
//! This file is deliberately free of any I/O. It does not know about PTYs,
//! escape sequences, or how pixels reach a screen. That separation is what
//! makes it straightforward to unit-test (see the `test` blocks at the bottom):
//! we can drive the model and assert on cells without spawning a process.
//!
//! `Grid.zig` uses the file-as-struct idiom: the file itself *is* the `Grid`
//! type. `@This()` refers to it, and `@import("Grid.zig")` yields the struct.

const std = @import("std");
const Grid = @This();

/// A colour. A tagged union lets one value be "use the terminal default",
/// "palette entry N" (the 16- or 256-colour palette), or a 24-bit true colour —
/// and the compiler forces us to handle each case when we render.
pub const Color = union(enum) {
    default,
    indexed: u8,
    rgb: struct { r: u8, g: u8, b: u8 },
};

/// The drawing attributes in effect — the "pen" the terminal writes with.
/// New cells copy whatever the pen currently holds.
pub const Pen = struct {
    fg: Color = .default,
    bg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
};

/// One character cell. `cp` is a Unicode code point (u21 covers all of them).
pub const Cell = struct {
    cp: u21 = ' ',
    pen: Pen = .{},
};

/// An inline image placed in the grid (see the iTerm2 handling in Parser.zig).
///
/// The tricky part of an image isn't the pixels — it's *where it lives* as the
/// screen scrolls. A character cell is addressed by a (column, row) that shifts
/// the moment anything scrolls, which is no good as an anchor. So we pin each
/// image to an **absolute row**: a number that never changes once assigned,
/// counting from the very first line the terminal ever showed. `scrolled_total`
/// (below) is how many rows have scrolled off the top so far, which is exactly
/// the absolute index of the live screen's top row — so converting between the
/// two is one subtraction (see `imageScreenRow`).
pub const Image = struct {
    id: u64, // unique, never reused — lets the frontend cache scaled pixels
    anchor: u64, // absolute row of the image's top edge
    col: u16, // starting column
    cols: u16, // width in cells
    rows: u16, // height in cells
    px_w: u32, // source pixel dimensions (the frontend scales to fit the cells)
    px_h: u32,
    rgba: []u8, // owned: width*height*4 bytes

    fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
    }
};

allocator: std.mem.Allocator,
rows: u16,
cols: u16,
/// Cells stored row-major: index = y * cols + x.
cells: []Cell,
/// Cursor position. May sit one column past the end before wrapping.
cx: u16 = 0,
cy: u16 = 0,
/// The current pen — applied to every character we print.
pen: Pen = .{},

// --- scrollback ---
// Rows that scroll off the top are kept here in a ring buffer so the user can
// scroll up through history. Each slot is an owned row (its own []Cell); only
// the `hist_len` slots starting at `hist_start` are live. `view` is how many
// rows we are scrolled back from the live bottom (0 = showing the live screen).
hist: [][]Cell,
hist_start: usize = 0,
hist_len: usize = 0,
view: usize = 0,

// --- inline images ---
// Images are anchored to absolute rows (see `Image`). `scrolled_total` is the
// running count of rows that have scrolled off the top of the live screen — the
// absolute index of the top live row. `cell_px_w`/`cell_px_h` are the pixel
// size of one cell, which only the GUI knows; it sets them via `setCellPixels`.
// They stay 0 in headless modes, where images are simply dropped. `osc` is a
// scratch buffer the parser fills with an OSC sequence's body (an image can be
// hundreds of KB of base64, too big to keep on the parser's stack).
images: std.ArrayList(Image) = .empty,
next_image_id: u64 = 0, // hands out Image.id; only ever increases
scrolled_total: u64 = 0,
cell_px_w: u16 = 0,
cell_px_h: u16 = 0,
osc: std.ArrayList(u8) = .empty,

/// Cap the OSC scratch buffer so a runaway stream can't grow it without bound.
const max_osc = 16 * 1024 * 1024;

/// How many scrollback rows we keep. ~5000 lines is plenty for reading agent
/// output without using much memory.
const default_history = 5000;

pub fn init(allocator: std.mem.Allocator, rows: u16, cols: u16) !Grid {
    const cells = try allocator.alloc(Cell, @as(usize, rows) * cols);
    errdefer allocator.free(cells);
    @memset(cells, .{});
    const hist = try allocator.alloc([]Cell, default_history);
    return .{
        .allocator = allocator,
        .rows = rows,
        .cols = cols,
        .cells = cells,
        .hist = hist,
    };
}

pub fn deinit(self: *Grid) void {
    for (0..self.hist_len) |i| self.allocator.free(self.histRow(i));
    self.allocator.free(self.hist);
    self.allocator.free(self.cells);
    for (self.images.items) |*img| img.deinit(self.allocator);
    self.images.deinit(self.allocator);
    self.osc.deinit(self.allocator);
}

// --- scrollback API -------------------------------------------------------

/// The i-th oldest history row (0 = oldest still kept).
fn histRow(self: *const Grid, i: usize) []Cell {
    return self.hist[(self.hist_start + i) % self.hist.len];
}

/// Push a copy of one row into the history ring, evicting the oldest if full.
fn pushHistory(self: *Grid, line: []const Cell) void {
    self.scrolled_total += 1; // one more row has left the live screen's top
    const dup = self.allocator.dupe(Cell, line) catch return; // drop on OOM
    if (self.hist_len < self.hist.len) {
        self.hist[(self.hist_start + self.hist_len) % self.hist.len] = dup;
        self.hist_len += 1;
    } else {
        self.allocator.free(self.hist[self.hist_start]);
        self.hist[self.hist_start] = dup;
        self.hist_start = (self.hist_start + 1) % self.hist.len;
    }
}

pub fn scrollBack(self: *Grid, n: usize) void {
    self.view = @min(self.view + n, self.hist_len);
}
pub fn scrollForward(self: *Grid, n: usize) void {
    self.view -= @min(self.view, n);
}
pub fn scrollToBottom(self: *Grid) void {
    self.view = 0;
}

/// The cell visible at screen position (x, y) accounting for how far we are
/// scrolled back. When scrolled up, the top `view` rows come from history; the
/// rest from the live screen. History rows captured at a narrower width are
/// padded with blanks.
pub fn visibleAt(self: *const Grid, x: u16, y: u16) Cell {
    if (y < self.view) {
        const r = self.histRow(self.hist_len - self.view + y);
        return if (x < r.len) r[x] else .{};
    }
    const live_y = y - self.view;
    if (live_y >= self.rows or x >= self.cols) return .{};
    return self.cells[live_y * self.cols + x];
}

/// A pointer to the cell at (x, y). Coordinates are assumed in-bounds; callers
/// clamp the cursor before printing.
pub fn at(self: *Grid, x: u16, y: u16) *Cell {
    return &self.row(y)[x];
}

/// Row `y` of the live screen as a slice.
fn row(self: *Grid, y: usize) []Cell {
    return self.cells[y * self.cols ..][0..self.cols];
}

/// Reset the whole grid to blanks (default pen) and home the cursor.
pub fn clear(self: *Grid) void {
    @memset(self.cells, .{});
    self.dropLiveImages();
    self.cx = 0;
    self.cy = 0;
}

/// Remove images anchored on the live screen (absolute row >= scrolled_total),
/// used when the screen is cleared. Images already in scrollback stay put.
fn dropLiveImages(self: *Grid) void {
    var i: usize = 0;
    while (i < self.images.items.len) {
        if (self.images.items[i].anchor >= self.scrolled_total) {
            var gone = self.images.swapRemove(i);
            gone.deinit(self.allocator);
        } else {
            i += 1;
        }
    }
}

/// Resize the grid, preserving the top-left region that still fits. Used when
/// the GUI window is resized. The cursor is clamped back into bounds.
pub fn resize(self: *Grid, rows: u16, cols: u16) !void {
    if (rows == self.rows and cols == self.cols) return;
    const cells = try self.allocator.alloc(Cell, @as(usize, rows) * cols);
    @memset(cells, .{});
    const keep_cols = @min(cols, self.cols);
    for (0..@min(rows, self.rows)) |y| {
        @memcpy(cells[y * cols ..][0..keep_cols], self.row(y)[0..keep_cols]);
    }
    self.allocator.free(self.cells);
    self.cells = cells;
    self.rows = rows;
    self.cols = cols;
    self.cx = @min(self.cx, cols - 1);
    self.cy = @min(self.cy, rows - 1);
}

// --- printing -------------------------------------------------------------

/// Print one code point at the cursor, then advance. Implements the simplest
/// useful autowrap: if the cursor is past the last column, wrap to the next
/// line first. (A fully correct terminal defers the wrap until the *next*
/// printable arrives; doing it eagerly is close enough for normal output.)
pub fn print(self: *Grid, cp: u21) void {
    if (self.cx >= self.cols) {
        self.cx = 0;
        self.lineFeed();
    }
    self.at(self.cx, self.cy).* = .{ .cp = cp, .pen = self.pen };
    self.cx += 1;
}

// --- the C0 control characters --------------------------------------------

/// Line feed: down one row, scrolling the screen if we fall off the bottom.
pub fn lineFeed(self: *Grid) void {
    if (self.cy + 1 >= self.rows) {
        self.scrollUp(1);
    } else {
        self.cy += 1;
    }
}

/// Carriage return: back to column 0 on the same row.
pub fn carriageReturn(self: *Grid) void {
    self.cx = 0;
}

/// Backspace: one column left (without erasing — that's the shell's job).
pub fn backspace(self: *Grid) void {
    if (self.cx > 0) self.cx -= 1;
}

/// Horizontal tab: jump to the next 8-column tab stop.
pub fn tab(self: *Grid) void {
    const next = (self.cx / 8 + 1) * 8;
    self.cx = @min(next, self.cols - 1);
}

// --- cursor movement (CSI A/B/C/D/G/H ...) --------------------------------

pub fn cursorUp(self: *Grid, n: u16) void {
    self.cy -= @min(self.cy, @max(n, 1));
}
pub fn cursorDown(self: *Grid, n: u16) void {
    self.cy = @min(self.rows - 1, self.cy + @max(n, 1));
}
pub fn cursorLeft(self: *Grid, n: u16) void {
    self.cx -= @min(self.cx, @max(n, 1));
}
pub fn cursorRight(self: *Grid, n: u16) void {
    self.cx = @min(self.cols - 1, self.cx + @max(n, 1));
}

/// Move to an absolute (1-based, as escape sequences use) row/column, clamped.
pub fn cursorTo(self: *Grid, y: u16, x: u16) void {
    self.cursorToRow(y);
    self.cursorToCol(x);
}

pub fn cursorToCol(self: *Grid, x: u16) void {
    self.cx = @min(self.cols - 1, x -| 1);
}

pub fn cursorToRow(self: *Grid, y: u16) void {
    self.cy = @min(self.rows - 1, y -| 1);
}

// --- erasing (CSI J / CSI K / CSI X) --------------------------------------

/// Erase within the current line. mode 0: cursor→end, 1: start→cursor, 2: all.
/// Erased regions use the default pen, which is the common-case behaviour and
/// keeps things predictable.
pub fn eraseInLine(self: *Grid, mode: u16) void {
    const line = self.row(self.cy);
    switch (mode) {
        1 => @memset(line[0..@min(self.cx + 1, self.cols)], .{}),
        2 => @memset(line, .{}),
        else => @memset(line[@min(self.cx, self.cols)..], .{}),
    }
}

/// Erase within the whole display. mode 0: cursor→end, 1: start→cursor, 2: all.
pub fn eraseInDisplay(self: *Grid, mode: u16) void {
    const line_start = @as(usize, self.cy) * self.cols;
    switch (mode) {
        2, 3 => {
            @memset(self.cells, .{});
            self.dropLiveImages();
        },
        1 => {
            @memset(self.cells[0..line_start], .{});
            self.eraseInLine(1);
        },
        else => {
            self.eraseInLine(0);
            @memset(self.cells[line_start + self.cols ..], .{});
        },
    }
}

/// Erase `n` cells starting at the cursor (CSI X), without moving the cursor.
pub fn eraseChars(self: *Grid, n: u16) void {
    const line = self.row(self.cy);
    const start = @min(self.cx, self.cols);
    @memset(line[start..@min(self.cols, start + @max(n, 1))], .{});
}

// --- scrolling ------------------------------------------------------------

/// Scroll the whole screen up by `n` rows, filling the bottom with blanks.
/// This is what makes output "flow" upward once the screen fills.
pub fn scrollUp(self: *Grid, n: u16) void {
    const shift = @as(usize, @min(n, self.rows)) * self.cols;
    // The rows about to fall off the top go into scrollback first.
    for (0..@min(n, self.rows)) |y| self.pushHistory(self.row(y));
    // Move surviving rows up, then blank the rows that scrolled in at the bottom.
    const keep = self.cells.len - shift;
    std.mem.copyForwards(Cell, self.cells[0..keep], self.cells[shift..]);
    @memset(self.cells[keep..], .{});
    // Some images may now have scrolled out of even the history; reclaim them.
    if (self.images.items.len > 0) self.pruneImages();
}

// --- inline images --------------------------------------------------------

/// Tell the grid the pixel size of one character cell. Only the GUI knows this,
/// so it calls in once after opening the window. Until then images are dropped
/// (there's no way to size them), which is exactly what the headless modes want.
pub fn setCellPixels(self: *Grid, w: u16, h: u16) void {
    self.cell_px_w = w;
    self.cell_px_h = h;
}

/// Begin collecting an OSC sequence body (the parser calls this on `ESC ]`).
pub fn oscStart(self: *Grid) void {
    self.osc.clearRetainingCapacity();
}

/// Append one byte of the current OSC body, ignoring anything past the cap.
pub fn oscPush(self: *Grid, b: u8) void {
    if (self.osc.items.len >= max_osc) return;
    self.osc.append(self.allocator, b) catch {};
}

/// The OSC body collected so far.
pub fn oscSlice(self: *const Grid) []const u8 {
    return self.osc.items;
}

/// Place a decoded image at the cursor. `want_cols`/`want_rows` are an explicit
/// cell size if the escape sequence asked for one, else null (size from the
/// pixels). Takes ownership of `rgba`: on success the grid frees it later, and
/// on the error path the caller still owns it. The cursor moves to the start of
/// the line just below the image, so following output doesn't overlap it.
pub fn placeImage(self: *Grid, px_w: u32, px_h: u32, rgba: []u8, want_cols: ?u16, want_rows: ?u16) !void {
    if (self.cell_px_w == 0 or self.cell_px_h == 0) return error.NoCellSize;

    const fit = self.imageCells(px_w, px_h, want_cols, want_rows);
    self.pruneImages(); // make room / drop anything already gone
    try self.images.append(self.allocator, .{
        .id = self.next_image_id,
        .anchor = self.scrolled_total + self.cy,
        .col = self.cx,
        .cols = fit.cols,
        .rows = fit.rows,
        .px_w = px_w,
        .px_h = px_h,
        .rgba = rgba,
    });
    self.next_image_id += 1;

    // Reserve vertical space: drop to column 0 and feed one line per image row,
    // scrolling the screen as needed (which also moves the image up with it,
    // since its anchor is absolute).
    self.cx = 0;
    var k: u16 = 0;
    while (k < fit.rows) : (k += 1) self.lineFeed();
}

/// Work out an image's size in cells. We honour an explicit request, otherwise
/// round the pixel size up to whole cells; if only one dimension is given we
/// scale the other to keep the aspect ratio. Everything is clamped to the
/// screen so one image can't be wider or taller than the grid.
fn imageCells(self: *const Grid, px_w: u32, px_h: u32, want_cols: ?u16, want_rows: ?u16) struct { cols: u16, rows: u16 } {
    const cw: u64 = self.cell_px_w;
    const ch: u64 = self.cell_px_h;
    const pw: u64 = px_w;
    const ph: u64 = px_h;

    var cols: u64 = want_cols orelse 0;
    var rows: u64 = want_rows orelse 0;
    if (cols == 0 and rows == 0) { // neither given → round pixels up to cells
        cols = divCeil(pw, cw);
        rows = divCeil(ph, ch);
    } else if (rows == 0) { // width given → derive height from the aspect ratio
        rows = divCeil(ph * (cols * cw), pw * ch);
    } else if (cols == 0) { // height given → derive width
        cols = divCeil(pw * (rows * ch), ph * cw);
    }

    return .{
        .cols = @intCast(std.math.clamp(cols, 1, self.cols)),
        .rows = @intCast(std.math.clamp(rows, 1, self.rows)),
    };
}

/// The image's top edge as a *screen* row (0 = top of the visible area),
/// accounting for how far we're scrolled back. May be negative or past the
/// bottom when the image is partly or wholly off-screen; the caller clips.
pub fn imageScreenRow(self: *const Grid, img: Image) i64 {
    // top live row is absolute `scrolled_total`; scrolling back by `view` shows
    // rows starting `view` earlier, so screen row = anchor - (scrolled_total - view).
    return @as(i64, @intCast(img.anchor)) - @as(i64, @intCast(self.scrolled_total)) + @as(i64, @intCast(self.view));
}

/// Drop images that have scrolled past the end of the history we keep, freeing
/// their pixels. The oldest absolute row still reachable is
/// `scrolled_total - hist_len`; an image entirely above that is gone for good.
fn pruneImages(self: *Grid) void {
    const oldest: i64 = @as(i64, @intCast(self.scrolled_total)) - @as(i64, @intCast(self.hist_len));
    var i: usize = 0;
    while (i < self.images.items.len) {
        const img = self.images.items[i];
        if (@as(i64, @intCast(img.anchor)) + img.rows <= oldest) {
            var gone = self.images.swapRemove(i); // order doesn't matter for images
            gone.deinit(self.allocator);
        } else {
            i += 1;
        }
    }
}

/// Integer ceiling division (rounds up), guarding against a zero denominator.
fn divCeil(num: u64, den: u64) u64 {
    if (den == 0) return 1;
    return (num + den - 1) / den;
}

// --- colours & attributes (CSI m, "SGR") ----------------------------------

/// Apply a Select-Graphic-Rendition sequence. `params` are the numbers from
/// e.g. `ESC [ 1 ; 31 m` → {1, 31}. An empty list means reset, same as 0.
pub fn applySgr(self: *Grid, params: []const u16) void {
    if (params.len == 0) {
        self.pen = .{};
        return;
    }
    var i: usize = 0;
    while (i < params.len) : (i += 1) {
        const p = params[i];
        switch (p) {
            0 => self.pen = .{},
            1 => self.pen.bold = true,
            2 => self.pen.dim = true,
            3 => self.pen.italic = true,
            4 => self.pen.underline = true,
            7 => self.pen.reverse = true,
            22 => {
                self.pen.bold = false;
                self.pen.dim = false;
            },
            23 => self.pen.italic = false,
            24 => self.pen.underline = false,
            27 => self.pen.reverse = false,
            30...37 => self.pen.fg = .{ .indexed = @intCast(p - 30) },
            39 => self.pen.fg = .default,
            40...47 => self.pen.bg = .{ .indexed = @intCast(p - 40) },
            49 => self.pen.bg = .default,
            // Bright foreground/background colours (palette entries 8–15).
            90...97 => self.pen.fg = .{ .indexed = @intCast(p - 90 + 8) },
            100...107 => self.pen.bg = .{ .indexed = @intCast(p - 100 + 8) },
            // Extended colour: 38/48 followed by either `5;N` (palette) or
            // `2;R;G;B` (true colour). We consume the extra params inline.
            38, 48 => {
                const want_fg = (p == 38);
                if (i + 1 >= params.len) break;
                const kind = params[i + 1];
                if (kind == 5 and i + 2 < params.len) {
                    const col: Color = .{ .indexed = @intCast(params[i + 2] & 0xff) };
                    if (want_fg) self.pen.fg = col else self.pen.bg = col;
                    i += 2;
                } else if (kind == 2 and i + 4 < params.len) {
                    const col: Color = .{ .rgb = .{
                        .r = @intCast(params[i + 2] & 0xff),
                        .g = @intCast(params[i + 3] & 0xff),
                        .b = @intCast(params[i + 4] & 0xff),
                    } };
                    if (want_fg) self.pen.fg = col else self.pen.bg = col;
                    i += 4;
                }
            },
            else => {}, // unknown attribute — ignore, like real terminals do
        }
    }
}

// --- tests ----------------------------------------------------------------
// Run with `zig build test`. These exercise the model with no I/O at all.

const testing = std.testing;

test "print advances the cursor and stores cells" {
    var g = try Grid.init(testing.allocator, 3, 10);
    defer g.deinit();
    g.print('h');
    g.print('i');
    try testing.expectEqual(@as(u21, 'h'), g.at(0, 0).cp);
    try testing.expectEqual(@as(u21, 'i'), g.at(1, 0).cp);
    try testing.expectEqual(@as(u16, 2), g.cx);
}

test "carriage return + line feed move like a typewriter" {
    var g = try Grid.init(testing.allocator, 3, 10);
    defer g.deinit();
    g.print('a');
    g.carriageReturn();
    g.lineFeed();
    try testing.expectEqual(@as(u16, 0), g.cx);
    try testing.expectEqual(@as(u16, 1), g.cy);
}

test "printing past the last column wraps to the next line" {
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();
    g.print('a');
    g.print('b');
    g.print('c'); // fills row 0
    g.print('d'); // must wrap to row 1, col 0
    try testing.expectEqual(@as(u16, 1), g.cy);
    try testing.expectEqual(@as(u21, 'd'), g.at(0, 1).cp);
}

test "scrolling drops the top row" {
    var g = try Grid.init(testing.allocator, 2, 3);
    defer g.deinit();
    g.print('x'); // row 0
    g.lineFeed();
    g.carriageReturn();
    g.print('y'); // row 1
    g.lineFeed(); // at bottom → scroll: row 1 becomes row 0
    try testing.expectEqual(@as(u21, 'y'), g.at(0, 0).cp);
    try testing.expectEqual(@as(u21, ' '), g.at(0, 1).cp);
}

test "scrollback keeps evicted rows reachable via visibleAt" {
    var g = try Grid.init(testing.allocator, 2, 3);
    defer g.deinit();
    for ("aaa") |ch| g.print(ch); // row 0
    g.carriageReturn();
    g.lineFeed();
    for ("bbb") |ch| g.print(ch); // row 1
    g.carriageReturn();
    g.lineFeed(); // bottom → "aaa" scrolls into history
    for ("ccc") |ch| g.print(ch); // row 1 is now ccc, row 0 is bbb

    try testing.expectEqual(@as(usize, 1), g.hist_len);
    // Live view (view == 0): rows are bbb / ccc.
    try testing.expectEqual(@as(u21, 'b'), g.visibleAt(0, 0).cp);
    try testing.expectEqual(@as(u21, 'c'), g.visibleAt(0, 1).cp);
    // Scrolled back one row: top row reveals "aaa" from history.
    g.scrollBack(1);
    try testing.expectEqual(@as(u21, 'a'), g.visibleAt(0, 0).cp);
    try testing.expectEqual(@as(u21, 'b'), g.visibleAt(0, 1).cp);
    // Back to the bottom.
    g.scrollToBottom();
    try testing.expectEqual(@as(u21, 'b'), g.visibleAt(0, 0).cp);
}

test "SGR sets and resets the pen" {
    var g = try Grid.init(testing.allocator, 2, 4);
    defer g.deinit();
    g.applySgr(&.{ 1, 31 }); // bold + red foreground
    try testing.expect(g.pen.bold);
    try testing.expectEqual(Color{ .indexed = 1 }, g.pen.fg);
    g.applySgr(&.{0}); // reset
    try testing.expect(!g.pen.bold);
    try testing.expectEqual(Color.default, g.pen.fg);
}

test "an inline image sizes to cells, anchors absolutely, and tracks scrolling" {
    var g = try Grid.init(testing.allocator, 4, 10);
    defer g.deinit();
    g.setCellPixels(8, 16); // 8x16-pixel cells

    // A 16x32-pixel image with no explicit cell size rounds to 2x2 cells.
    const rgba = try testing.allocator.alloc(u8, 16 * 32 * 4);
    try g.placeImage(16, 32, rgba, null, null); // grid now owns rgba

    try testing.expectEqual(@as(usize, 1), g.images.items.len);
    const img = g.images.items[0];
    try testing.expectEqual(@as(u16, 2), img.cols);
    try testing.expectEqual(@as(u16, 2), img.rows);
    try testing.expectEqual(@as(u64, 0), img.anchor); // placed at the top row
    try testing.expectEqual(@as(u16, 2), g.cy); // cursor dropped below the image
    try testing.expectEqual(@as(i64, 0), g.imageScreenRow(img)); // visible at row 0

    // Scroll the screen up once: the anchor is unchanged but the image now sits
    // one row higher on screen (partly above the top edge).
    g.scrollUp(1);
    try testing.expectEqual(@as(i64, -1), g.imageScreenRow(g.images.items[0]));
}

test "images without a known cell size are refused (headless modes)" {
    var g = try Grid.init(testing.allocator, 4, 10);
    defer g.deinit();
    const rgba = try testing.allocator.alloc(u8, 4);
    defer testing.allocator.free(rgba); // on error the caller still owns it
    try testing.expectError(error.NoCellSize, g.placeImage(1, 1, rgba, null, null));
}

test "erase in line clears from the cursor to the end" {
    var g = try Grid.init(testing.allocator, 1, 5);
    defer g.deinit();
    for ("hello") |ch| g.print(ch);
    g.cursorToCol(3); // 1-based: column 3 → index 2
    g.eraseInLine(0);
    try testing.expectEqual(@as(u21, 'h'), g.at(0, 0).cp);
    try testing.expectEqual(@as(u21, 'e'), g.at(1, 0).cp);
    try testing.expectEqual(@as(u21, ' '), g.at(2, 0).cp);
    try testing.expectEqual(@as(u21, ' '), g.at(4, 0).cp);
}

/// Test helper: the characters of row `y` as a string (ASCII only).
fn rowText(g: *Grid, y: u16, buf: []u8) []const u8 {
    for (g.row(y), 0..) |cell, x| buf[x] = @intCast(cell.cp);
    return buf[0..g.cols];
}

test "erase in display before and after the cursor" {
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();
    @memset(g.cells, .{ .cp = 'x' });
    var buf: [3]u8 = undefined;

    g.cursorTo(2, 2); // middle cell
    g.eraseInDisplay(0);
    try testing.expectEqualStrings("xxx", rowText(&g, 0, &buf));
    try testing.expectEqualStrings("x  ", rowText(&g, 1, &buf));
    try testing.expectEqualStrings("   ", rowText(&g, 2, &buf));

    @memset(g.cells, .{ .cp = 'x' });
    g.eraseInDisplay(1);
    try testing.expectEqualStrings("   ", rowText(&g, 0, &buf));
    try testing.expectEqualStrings("  x", rowText(&g, 1, &buf));
    try testing.expectEqualStrings("xxx", rowText(&g, 2, &buf));
}

test "erase chars stops at the end of the line" {
    var g = try Grid.init(testing.allocator, 1, 4);
    defer g.deinit();
    for ("abcd") |ch| g.print(ch);
    g.cursorToCol(2);
    g.eraseChars(10);
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("a   ", rowText(&g, 0, &buf));
}

test "resize keeps the top-left region and clamps the cursor" {
    var g = try Grid.init(testing.allocator, 2, 3);
    defer g.deinit();
    for ("abc") |ch| g.print(ch);
    g.carriageReturn();
    g.lineFeed();
    for ("def") |ch| g.print(ch);
    try g.resize(3, 2);
    var buf: [2]u8 = undefined;
    try testing.expectEqualStrings("ab", rowText(&g, 0, &buf));
    try testing.expectEqualStrings("de", rowText(&g, 1, &buf));
    try testing.expectEqualStrings("  ", rowText(&g, 2, &buf));
    try testing.expectEqual(@as(u16, 1), g.cx);
}
