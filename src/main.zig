//! main.zig — wiring it all together.
//!
//! The pieces:
//!   sys.zig      talks to the OS (spawn a child on a PTY, read/write fds)
//!   Grid.zig     the model of the screen
//!   Parser.zig   turns the child's byte stream into Grid operations
//!   Session.zig  one pane: child + grid + parser
//!   Mux.zig      panes, focus and key modes for the windowed backends
//!   x11.zig      our own window, drawn with Xft
//!
//! main.zig is the conductor. It spawns a child on a pseudoterminal, then runs
//! an event loop: bytes from the child go through the parser into the grid and
//! get drawn; keystrokes from the user go back to the child. The modes:
//!
//!   zwarren                 run your $SHELL, drawn into the current terminal
//!   zwarren ls -l           same, with a command
//!   zwarren --dump ls -l    headless: run a command, then print the final screen
//!                           as plain text and exit (no escape codes, no raw mode)
//!   zwarren --gui           own X11 window, one pane
//!   zwarren --quad          own X11 window, four panes in a 2x2 grid
//!
//! The `--dump` mode is the one to start with when learning: it exercises the
//! PTY + parser + grid without any of the interactive-terminal trickery, and it
//! is exactly what the automated test uses to prove the emulator works.

const std = @import("std");
const posix = std.posix;
const sys = @import("sys.zig");
const Grid = @import("Grid.zig");
const Parser = @import("Parser.zig");
const x11 = @import("x11.zig");
const Mux = @import("Mux.zig");

const Mode = enum { interactive, dump, gui, quad };

/// The command-line flags that pick a mode. Only recognised as the first argument.
const mode_flags = std.StaticStringMap(Mode).initComptime(.{
    .{ "--dump", .dump },
    .{ "--gui", .gui },
    .{ "--quad", .quad },
});

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // --- parse the command line ---------------------------------------
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next(); // skip our own program name

    var argv_buf: [64][*:0]const u8 = undefined;
    var argc: usize = 0;
    var mode: Mode = .interactive;
    while (args.next()) |arg| {
        if (argc == 0 and mode == .interactive) {
            if (mode_flags.get(arg)) |m| {
                mode = m;
                continue;
            }
        }
        if (argc < argv_buf.len) {
            argv_buf[argc] = arg.ptr;
            argc += 1;
        }
    }

    // With no command, run the user's shell.
    if (argc == 0) {
        const shell: [:0]const u8 = sys.getenv("SHELL") orelse "/bin/sh";
        argv_buf[0] = shell.ptr;
        argc = 1;
    }
    const argv = argv_buf[0..argc];

    switch (mode) {
        // The windowed backends manage their own size, so they open the window
        // first and spawn children to match.
        .gui => return runMux(allocator, argv, 1),
        .quad => return runMux(allocator, argv, 4),
        .dump, .interactive => {},
    }

    const size = sys.getWinSize(0);
    const child = try sys.spawn(argv, size);

    var grid = try Grid.init(allocator, size.rows, size.cols);
    defer grid.deinit();
    var parser: Parser = .{};

    switch (mode) {
        .dump => try runDump(allocator, &grid, &parser, child),
        else => try runInteractive(allocator, &grid, &parser, child),
    }
}

// --- windowed mode (own window, 1 or 4 panes) -----------------------------

/// Open our own X11 window, create `count` panes (each a Session running
/// `argv`), and run the event loop: each pane's output flows into its grid and
/// gets drawn; key events go through the multiplexer, which routes them to the
/// focused pane or interprets them as copy/pane-mode commands.
fn runMux(allocator: std.mem.Allocator, argv: []const [*:0]const u8, count: usize) !void {
    const font = sys.getenv("ZWARREN_FONT") orelse "monospace:pixelsize=16";
    const title = sys.getenv("ZWARREN_TITLE") orelse "zwarren";

    var win = x11.Window.open(allocator, font.ptr, title.ptr, 80, 24) catch |err| {
        std.debug.print("zwarren: could not open a window: {s}\n", .{@errorName(err)});
        std.debug.print("       (need a running X server; $DISPLAY is required)\n", .{});
        return err;
    };
    defer win.close();

    const cells = win.size();
    var mux = try Mux.init(allocator, argv, count, cells.cols, cells.rows);
    defer mux.deinit();

    // Inline images need to know the pixel size of a cell to scale themselves;
    // only the window knows that, so pass it to each pane's grid now.
    for (mux.panes()) |*s| s.grid.setCellPixels(win.cw, win.ch);

    // We poll every pane's PTY master plus the X connection, all at once: the
    // first `count` entries are panes, the one after them is X.
    var fds_buf: [5]posix.pollfd = undefined;
    const fds = fds_buf[0 .. count + 1];
    for (mux.panes(), fds[0..count]) |s, *pfd| pfd.* = pollIn(s.child.master);
    fds[count] = pollIn(win.fd());

    win.render(&mux);
    while (true) {
        _ = posix.poll(fds, -1) catch break;

        var dirty = false;
        for (fds[0..count], 0..) |*pfd, i| {
            // When a child exits, its PTY reports HUP (often without IN). The
            // read then fails, which is how the pane learns it is dead.
            if (pfd.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) == 0) continue;
            switch (mux.pumpPane(i)) {
                .data => dirty = true,
                .dead => {
                    dirty = true;
                    pfd.fd = -1; // poll ignores negative fds; stop watching it
                },
                .idle => {},
            }
        }

        if (fds[count].revents & posix.POLL.IN != 0) {
            const ev = win.pump(&mux);
            if (ev.resized) |sz| {
                mux.resize(sz.cols, sz.rows);
                dirty = true;
            }
            if (ev.redraw) dirty = true;
        }

        if (dirty) win.render(&mux);
        if (mux.allDead()) break;
    }

    for (mux.panes()) |*s| s.reap();
}

fn pollIn(fd: posix.fd_t) posix.pollfd {
    return .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
}

// --- headless dump mode ---------------------------------------------------

/// Run the child to completion, feeding everything it prints into the grid,
/// then print the final screen as plain text. No raw mode, no escape codes —
/// just the characters, which makes the output easy to eyeball and to test.
fn runDump(
    allocator: std.mem.Allocator,
    grid: *Grid,
    parser: *Parser,
    child: sys.Child,
) !void {
    var buf: [4096]u8 = undefined;
    while (true) {
        switch (sys.read(child.master, &buf)) {
            .data => |n| parser.feed(grid, buf[0..n]),
            .again => {},
            .eof => break,
        }
    }
    _ = sys.reap(child.pid);

    const text = try gridToText(allocator, grid);
    defer allocator.free(text);
    sys.writeAll(1, text);
}

/// Render the grid as plain UTF-8 text: each row trimmed of trailing spaces,
/// and trailing blank rows dropped. Caller owns the returned buffer.
fn gridToText(allocator: std.mem.Allocator, grid: *Grid) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var end: usize = 0; // length of the output up to the last non-blank row
    for (0..grid.rows) |y| {
        const line_begin = out.items.len;
        for (0..grid.cols) |x| {
            var enc: [4]u8 = undefined;
            const n = encode(grid.at(@intCast(x), @intCast(y)).cp, &enc);
            try out.appendSlice(allocator, enc[0..n]);
        }
        const line = std.mem.trimEnd(u8, out.items[line_begin..], " ");
        out.shrinkRetainingCapacity(line_begin + line.len);
        try out.append(allocator, '\n');
        if (line.len > 0) end = out.items.len;
    }

    out.shrinkRetainingCapacity(end);
    return out.toOwnedSlice(allocator);
}

/// UTF-8 encode a cell's code point into `buf`, returning the length. Control
/// characters (which never belong on screen) come out as a space.
fn encode(cp: u21, buf: *[4]u8) usize {
    return std.unicode.utf8Encode(if (cp < 0x20) ' ' else cp, buf) catch 1;
}

// --- interactive mode -----------------------------------------------------

/// The real terminal: put the host terminal in raw mode, switch to the
/// alternate screen, and pump bytes both ways until the child exits.
fn runInteractive(
    allocator: std.mem.Allocator,
    grid: *Grid,
    parser: *Parser,
    child: sys.Child,
) !void {
    const orig_termios = enableRawMode();
    defer if (orig_termios) |t| restoreMode(t);

    // Alternate screen buffer (so we don't clobber the user's scrollback),
    // clear it, and home the cursor.
    sys.writeAll(1, "\x1b[?1049h\x1b[2J\x1b[H");
    defer sys.writeAll(1, "\x1b[?1049l");

    // A scratch buffer for building each frame in one write (less flicker).
    const frame = try allocator.alloc(u8, @as(usize, grid.rows) * grid.cols * 40 + 1024);
    defer allocator.free(frame);

    var buf: [4096]u8 = undefined;
    var fds = [_]posix.pollfd{
        .{ .fd = child.master, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
    };

    render(frame, grid); // draw the initial (blank) screen

    while (true) {
        _ = posix.poll(&fds, -1) catch break;

        // Output from the child → parser → grid → redraw.
        if (fds[0].revents & posix.POLL.IN != 0) {
            switch (sys.read(child.master, &buf)) {
                .data => |n| {
                    parser.feed(grid, buf[0..n]);
                    render(frame, grid);
                },
                .again => {},
                .eof => break,
            }
        }
        // The child closed its terminal (exited).
        if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) break;

        // Keystrokes from the user → straight to the child.
        if (fds[1].revents & posix.POLL.IN != 0) {
            switch (sys.read(0, &buf)) {
                .data => |n| sys.writeAll(child.master, buf[0..n]),
                .again => {},
                .eof => {},
            }
        }
    }

    _ = sys.reap(child.pid);
}

/// Build one full frame into `frame` and write it to the host terminal. We
/// redraw the whole grid each time — simple, and fine for the small programs
/// this emulator targets.
fn render(frame: []u8, grid: *Grid) void {
    var w = Appender{ .buf = frame };
    w.str("\x1b[H"); // cursor home on the host terminal

    var prev: ?Grid.Pen = null;
    for (0..grid.rows) |y| {
        if (y > 0) w.str("\r\n");
        for (0..grid.cols) |x| {
            const cell = grid.at(@intCast(x), @intCast(y)).*;
            // Only emit a new SGR sequence when the pen actually changes; this
            // also keeps the frame short.
            if (prev == null or !std.meta.eql(prev.?, cell.pen)) {
                emitPen(&w, cell.pen);
                prev = cell.pen;
            }
            var enc: [4]u8 = undefined;
            w.str(enc[0..encode(cell.cp, &enc)]);
        }
    }
    w.str("\x1b[0m"); // reset attributes
    // Put the host cursor where the grid's cursor is (1-based coordinates).
    w.fmt("\x1b[{d};{d}H", .{ grid.cy + 1, grid.cx + 1 });

    sys.writeAll(1, w.written());
}

/// Translate a Pen into an SGR escape sequence on the host terminal. Because
/// the host terminal speaks the same colour codes, we can pass indexed and
/// true colours straight through.
fn emitPen(w: *Appender, pen: Grid.Pen) void {
    w.str("\x1b[0"); // reset, then add each active attribute
    if (pen.bold) w.str(";1");
    if (pen.dim) w.str(";2");
    if (pen.italic) w.str(";3");
    if (pen.underline) w.str(";4");
    if (pen.reverse) w.str(";7");
    emitColor(w, pen.fg, true);
    emitColor(w, pen.bg, false);
    w.str("m");
}

fn emitColor(w: *Appender, color: Grid.Color, fg: bool) void {
    const extended: u16 = if (fg) 38 else 48;
    switch (color) {
        .default => {},
        .indexed => |idx| {
            if (idx < 8) {
                w.fmt(";{d}", .{@as(u16, if (fg) 30 else 40) + idx});
            } else if (idx < 16) {
                w.fmt(";{d}", .{@as(u16, if (fg) 90 else 100) + (idx - 8)});
            } else {
                w.fmt(";{d};5;{d}", .{ extended, idx });
            }
        },
        .rgb => |c| w.fmt(";{d};2;{d};{d};{d}", .{ extended, c.r, c.g, c.b }),
    }
}

// --- small helpers --------------------------------------------------------

/// A bare-bones appender over a fixed buffer. We avoid the std I/O writer
/// machinery here to keep the rendering path dead simple and allocation-free.
const Appender = struct {
    buf: []u8,
    len: usize = 0,

    fn str(self: *Appender, bytes: []const u8) void {
        if (self.len + bytes.len > self.buf.len) return; // never overflow
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    fn fmt(self: *Appender, comptime f: []const u8, a: anytype) void {
        const s = std.fmt.bufPrint(self.buf[self.len..], f, a) catch return;
        self.len += s.len;
    }
    fn written(self: *Appender) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Put the host terminal into "raw" mode: characters arrive immediately, one at
/// a time, without echo or line editing, so the child program is fully in
/// control. Returns the previous settings to restore on exit (or null if stdin
/// isn't a terminal, e.g. under a test harness).
fn enableRawMode() ?posix.termios {
    if (!sys.isatty(0)) return null;
    const orig = posix.tcgetattr(0) catch return null;
    var raw = orig;
    raw.lflag.ECHO = false; // don't echo typed characters
    raw.lflag.ICANON = false; // deliver bytes immediately, not line-by-line
    raw.lflag.ISIG = false; // let the child handle Ctrl-C / Ctrl-Z
    raw.lflag.IEXTEN = false; // no input processing extensions
    raw.iflag.IXON = false; // pass Ctrl-S / Ctrl-Q through
    raw.iflag.ICRNL = false; // don't translate CR to NL on input
    raw.oflag.OPOST = false; // don't post-process our output
    posix.tcsetattr(0, .FLUSH, raw) catch return null;
    return orig;
}

fn restoreMode(orig: posix.termios) void {
    posix.tcsetattr(0, .FLUSH, orig) catch {};
}

// `zig build test` only sees tests in files the test root references from a
// test, so pull in every module that has some.
test {
    _ = Grid;
    _ = Parser;
    _ = Mux;
    _ = @import("Select.zig");
}
