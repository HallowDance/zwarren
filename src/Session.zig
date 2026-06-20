//! Session.zig — one terminal in a pane.
//!
//! A session bundles the three things that make up a single running terminal: a
//! child process on a pseudoterminal (`child`), the screen model it draws into
//! (`grid`), and the escape-sequence parser that connects them (`parser`). The
//! multiplexer (`Mux`) holds an array of these — one per pane — so four AI
//! agents can each run in their own independent terminal inside one window.
//!
//! Because `Parser` no longer stores a pointer to its grid (it takes one per
//! call), a `Session` can own both a `Grid` and a `Parser` by value with no
//! dangling-pointer hazard, even when stored inside an array.

const std = @import("std");
const sys = @import("sys.zig");
const Grid = @import("Grid.zig");
const Parser = @import("Parser.zig");
const Session = @This();

allocator: std.mem.Allocator,
child: sys.Child,
grid: Grid,
parser: Parser = .{},
/// False once the child process has exited.
alive: bool = true,
/// Set when output arrives while this pane is *not* focused — the "this agent
/// is working" indicator. Cleared when the user focuses the pane.
activity: bool = false,

/// Spawn `argv` on a new PTY sized to `rows`x`cols` and wire up its grid.
pub fn init(allocator: std.mem.Allocator, argv: []const [*:0]const u8, rows: u16, cols: u16) !Session {
    const grid = try Grid.init(allocator, rows, cols);
    const child = try sys.spawn(argv, .{ .rows = rows, .cols = cols });
    return .{ .allocator = allocator, .child = child, .grid = grid };
}

pub fn deinit(self: *Session) void {
    self.grid.deinit();
}

/// The result of trying to read this session's output once.
pub const Pumped = enum { data, idle, dead };

/// Read whatever output is ready and feed it through the parser into the grid.
pub fn pump(self: *Session) Pumped {
    var buf: [8192]u8 = undefined;
    switch (sys.read(self.child.master, &buf)) {
        .data => |n| {
            self.parser.feed(&self.grid, buf[0..n]);
            return .data;
        },
        .again => return .idle,
        .eof => {
            self.alive = false;
            return .dead;
        },
    }
}

/// Send bytes (keystrokes) to the child, and snap the view back to the live
/// bottom — typing should always bring you to "now".
pub fn write(self: *Session, bytes: []const u8) void {
    sys.writeAll(self.child.master, bytes);
    self.grid.scrollToBottom();
}

/// Resize this session's grid and tell the kernel/child about the new size.
pub fn resize(self: *Session, rows: u16, cols: u16) void {
    self.grid.resize(rows, cols) catch {};
    sys.setWinSize(self.child.master, .{ .rows = rows, .cols = cols });
}

pub fn reap(self: *Session) void {
    _ = sys.reap(self.child.pid);
}
