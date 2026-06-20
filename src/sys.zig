//! sys.zig — the thin layer between us and the operating system.
//!
//! Everything that needs C/POSIX functions the Zig standard library does not
//! expose (forkpty, ioctl winsize, isatty, waitpid) lives here, wrapped in
//! Zig-friendly signatures. Centralizing the single `@cImport` matters: each
//! `@cImport` is its own translation unit, so a `struct_winsize` from one
//! import is a *different type* from another import's. Import C once, here, and
//! re-export it as `sys.c` so the whole program shares one set of C types.

const std = @import("std");
const posix = std.posix;

/// The one and only C import for the whole project.
pub const c = @cImport({
    @cInclude("pty.h"); // forkpty
    @cInclude("sys/ioctl.h"); // ioctl, TIOCGWINSZ, struct winsize
    @cInclude("sys/wait.h"); // waitpid
    @cInclude("unistd.h"); // write, execvp, isatty, _exit
    @cInclude("stdlib.h"); // getenv
    @cInclude("errno.h"); // __errno_location
});

/// Read the C `errno` thread-local. `errno` is a macro in C; Zig's translate-c
/// turns it into a call to `__errno_location()` returning a pointer we deref.
fn errno() c_int {
    return c.__errno_location().*;
}

/// A terminal size in character cells.
pub const WinSize = struct { rows: u16, cols: u16 };

/// The outcome of trying to read from a file descriptor. Modeling the three
/// real possibilities as a tagged union (instead of "return -1 and inspect
/// errno") is the Zig way: the caller must handle each case explicitly.
pub const ReadResult = union(enum) {
    /// `n` bytes were read into the front of the buffer.
    data: usize,
    /// No data right now, try again later (the fd is non-blocking).
    again,
    /// The other end is gone. For a PTY master this is how a child exit shows
    /// up: Linux reports EIO rather than a clean end-of-file.
    eof,
};

/// Read whatever is available from `fd` into `buf`, without blocking forever on
/// a dead child. We lean on `std.posix.read` and translate its error set into
/// our `ReadResult`, so the rest of the program never touches errno.
pub fn read(fd: posix.fd_t, buf: []u8) ReadResult {
    const n = posix.read(fd, buf) catch |err| switch (err) {
        error.WouldBlock => return .again,
        // EIO on a PTY master means the slave side closed (child exited).
        error.InputOutput => return .eof,
        else => return .eof,
    };
    if (n == 0) return .eof;
    return .{ .data = n };
}

/// Write *all* of `bytes` to `fd`, retrying on partial writes and EINTR. We use
/// the libc `write` directly because std.posix.write is not exposed in 0.16.
pub fn writeAll(fd: posix.fd_t, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            if (errno() == c.EINTR) continue; // interrupted — just retry
            return; // give up on real errors; nothing useful to do here
        }
        off += @intCast(n);
    }
}

/// Is `fd` connected to a real terminal? (False when stdout is a pipe, e.g.
/// under our test harness.) Used to decide whether to enter raw mode.
pub fn isatty(fd: posix.fd_t) bool {
    return c.isatty(fd) != 0;
}

/// Ask the kernel how big the terminal on `fd` is. Falls back to 80x24 — the
/// classic default — when `fd` is not a terminal.
pub fn getWinSize(fd: posix.fd_t) WinSize {
    var ws: c.struct_winsize = std.mem.zeroes(c.struct_winsize);
    if (c.ioctl(fd, c.TIOCGWINSZ, &ws) != 0 or ws.ws_col == 0) {
        return .{ .rows = 24, .cols = 80 };
    }
    return .{ .rows = ws.ws_row, .cols = ws.ws_col };
}

/// Tell the kernel the terminal attached to `fd` has a new size. This also
/// makes the kernel send SIGWINCH to the child, so programs like the shell
/// know to reflow. Used by the GUI backend when its window is resized.
pub fn setWinSize(fd: posix.fd_t, size: WinSize) void {
    var ws: c.struct_winsize = std.mem.zeroes(c.struct_winsize);
    ws.ws_row = size.rows;
    ws.ws_col = size.cols;
    _ = c.ioctl(fd, c.TIOCSWINSZ, &ws);
}

/// Look up an environment variable, returning a Zig slice or null.
pub fn getenv(name: [*:0]const u8) ?[:0]const u8 {
    const v = c.getenv(name) orelse return null;
    return std.mem.span(v);
}

/// A spawned child process attached to a pseudoterminal.
pub const Child = struct {
    /// The master side of the PTY. We read the child's output from here and
    /// write the user's keystrokes into here.
    master: posix.fd_t,
    pid: c.pid_t,
};

/// Spawn `argv` as a child process on a fresh pseudoterminal of the given size.
///
/// `forkpty` does a lot in one call: it opens a PTY pair, forks, and in the
/// child makes the slave side its controlling terminal and dups it onto
/// stdin/stdout/stderr. So the parent just gets a master fd, and the child only
/// has to exec the program.
pub fn spawn(argv: []const [*:0]const u8, size: WinSize) !Child {
    var ws: c.struct_winsize = std.mem.zeroes(c.struct_winsize);
    ws.ws_row = size.rows;
    ws.ws_col = size.cols;

    var master: c_int = undefined;
    const pid = c.forkpty(&master, null, null, &ws);
    if (pid < 0) return error.ForkFailed;

    if (pid == 0) {
        // ---- child process ----
        // Build a null-terminated argv array for execvp on the stack. This is
        // safe because we are about to replace this process image entirely.
        var cargv: [256:null]?[*:0]const u8 = undefined;
        const n = @min(argv.len, cargv.len - 1);
        for (0..n) |i| cargv[i] = argv[i];
        cargv[n] = null;
        _ = c.execvp(argv[0], @ptrCast(&cargv));
        // execvp only returns on failure (e.g. command not found).
        c._exit(127);
    }

    // ---- parent process ----
    return .{ .master = master, .pid = pid };
}

/// Wait for the child to finish and return its exit code (best effort).
pub fn reap(pid: c.pid_t) u8 {
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    // WIFEXITED/WEXITSTATUS are macros; replicate their bit math directly.
    if (status & 0x7f == 0) return @intCast((status >> 8) & 0xff);
    return 1;
}
