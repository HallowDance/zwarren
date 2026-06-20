//! Select.zig — keyboard-driven selection ("copy mode").
//!
//! This is the pure, I/O-free logic behind copy mode: where the selection
//! cursor is, where the selection was anchored, which cells are selected, and
//! how to turn a selected region into text. Like `Grid`, it knows nothing about
//! X11 or the clipboard, so it can be unit-tested directly (see the bottom).
//!
//! The selection is a "stream" selection, the kind you get when you drag across
//! a terminal: it runs in reading order from the anchor to the cursor, wrapping
//! across line ends — not a rectangular block. Copying trims trailing spaces on
//! each line, which is almost always what you want.

const std = @import("std");
const Grid = @import("Grid.zig");
const Select = @This();

/// Are we in copy mode at all?
active: bool = false,
/// Has the user anchored a selection (pressed v / Space), or are they just
/// moving the cursor around before marking?
marking: bool = false,
/// The moving selection cursor.
cx: u16 = 0,
cy: u16 = 0,
/// Where the selection was anchored when marking began.
ax: u16 = 0,
ay: u16 = 0,

/// Enter copy mode with the cursor at a starting cell (usually the terminal's
/// own cursor position).
pub fn enter(self: *Select, x: u16, y: u16) void {
    self.* = .{ .active = true, .cx = x, .cy = y };
}

/// Leave copy mode entirely.
pub fn cancel(self: *Select) void {
    self.* = .{};
}

/// Toggle the anchor on/off. Turning it on starts a selection at the current
/// cursor; turning it off discards it.
pub fn toggleMark(self: *Select) void {
    if (self.marking) {
        self.marking = false;
    } else {
        self.marking = true;
        self.ax = self.cx;
        self.ay = self.cy;
    }
}

/// Move the cursor, clamped to the grid.
pub fn move(self: *Select, dx: i32, dy: i32, cols: u16, rows: u16) void {
    self.cx = clamp(self.cx, dx, cols);
    self.cy = clamp(self.cy, dy, rows);
}

fn clamp(v: u16, d: i32, limit: u16) u16 {
    const r = @as(i32, v) + d;
    if (r < 0) return 0;
    if (r >= limit) return limit - 1;
    return @intCast(r);
}

/// The normalized selection rectangle in reading order: start is the earlier of
/// anchor/cursor, end is the later. Null when we aren't marking.
pub const Bounds = struct { sx: u16, sy: u16, ex: u16, ey: u16 };

pub fn bounds(self: *const Select) ?Bounds {
    if (!self.marking) return null;
    // "Earlier" means smaller row, or same row and smaller column.
    const anchor_first = self.ay < self.cy or (self.ay == self.cy and self.ax <= self.cx);
    if (anchor_first) {
        return .{ .sx = self.ax, .sy = self.ay, .ex = self.cx, .ey = self.cy };
    }
    return .{ .sx = self.cx, .sy = self.cy, .ex = self.ax, .ey = self.ay };
}

/// Is cell (x, y) part of the current selection? Used to highlight while
/// drawing. Stream semantics: everything between start and end in reading order.
pub fn contains(self: *const Select, x: u16, y: u16) bool {
    const b = self.bounds() orelse return false;
    const after_start = y > b.sy or (y == b.sy and x >= b.sx);
    const before_end = y < b.ey or (y == b.ey and x <= b.ex);
    return after_start and before_end;
}

/// Extract the selected text as UTF-8. Each grid row contributes the cells
/// inside the selection on that row, with trailing spaces trimmed; rows are
/// joined with '\n'. Caller owns the returned buffer.
pub fn extract(self: *const Select, grid: *Grid, allocator: std.mem.Allocator) ![]u8 {
    const b = self.bounds() orelse return allocator.alloc(u8, 0);

    var out = std.array_list.Managed(u8).init(allocator);
    defer out.deinit();

    var y = b.sy;
    while (y <= b.ey) : (y += 1) {
        const row_start: u16 = if (y == b.sy) b.sx else 0;
        const row_end: u16 = if (y == b.ey) b.ex else grid.cols - 1;

        // Collect the row, then trim trailing spaces before appending.
        const line_begin = out.items.len;
        var x = row_start;
        while (x <= row_end and x < grid.cols) : (x += 1) {
            var enc: [4]u8 = undefined;
            // Use the *visible* cell so selections reach into scrollback.
            const cp = grid.visibleAt(x, y).cp;
            const n = std.unicode.utf8Encode(if (cp < 0x20) ' ' else cp, &enc) catch 1;
            try out.appendSlice(enc[0..n]);
        }
        // Trim trailing spaces on this line.
        while (out.items.len > line_begin and out.items[out.items.len - 1] == ' ') {
            _ = out.pop();
        }
        if (y != b.ey) try out.append('\n');
    }

    return allocator.dupe(u8, out.items);
}

// --- tests ----------------------------------------------------------------

const testing = std.testing;

test "bounds normalize regardless of drag direction" {
    var s: Select = .{ .active = true, .marking = true, .ax = 5, .ay = 2, .cx = 1, .cy = 1 };
    const b = s.bounds().?;
    try testing.expectEqual(@as(u16, 1), b.sx);
    try testing.expectEqual(@as(u16, 1), b.sy);
    try testing.expectEqual(@as(u16, 5), b.ex);
    try testing.expectEqual(@as(u16, 2), b.ey);
}

test "contains uses reading-order stream semantics" {
    var s: Select = .{ .active = true, .marking = true, .ax = 2, .ay = 0, .cx = 1, .cy = 1 };
    // Row 0 from col 2 onward, all of the middle, row 1 up to col 1.
    try testing.expect(!s.contains(1, 0)); // before start on first row
    try testing.expect(s.contains(2, 0)); // start
    try testing.expect(s.contains(9, 0)); // rest of first row
    try testing.expect(s.contains(0, 1)); // second row, before end
    try testing.expect(s.contains(1, 1)); // end
    try testing.expect(!s.contains(2, 1)); // after end
}

test "extract pulls selected text and trims trailing spaces" {
    var g = try Grid.init(testing.allocator, 2, 10);
    defer g.deinit();
    var p = @import("Parser.zig").init();
    p.feed(&g, "hello"); // row 0
    g.carriageReturn();
    g.lineFeed();
    p.feed(&g, "world"); // row 1

    var s: Select = .{ .active = true, .marking = true, .ax = 0, .ay = 0, .cx = 4, .cy = 1 };
    const text = try s.extract(&g, testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("hello\nworld", text);
}

test "not marking selects nothing" {
    var s: Select = .{ .active = true, .marking = false, .cx = 3, .cy = 3 };
    try testing.expect(s.bounds() == null);
    try testing.expect(!s.contains(3, 3));
}
