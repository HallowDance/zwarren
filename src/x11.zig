//! x11.zig — the graphical backend: our own window, drawn with X11 + Xft.
//!
//! This file is the *frontend*: it talks to the X server, rasterises glyphs,
//! owns the clipboard, and turns raw X events into the neutral `KeyEvent`s the
//! multiplexer understands. It deliberately holds no application state of its
//! own beyond what's needed to draw — the panes, focus, and modes all live in
//! `Mux`. `render` reads a `*Mux` and paints it; `pump` decodes input and asks
//! `Mux` what to do.
//!
//! Zig/Xlib notes that bit us and are worth remembering:
//!   * `DefaultScreen`/`RootWindow`/... are function-like C macros @cImport
//!     can't translate — call the real `XDefaultScreen`/`XRootWindow`.
//!   * Measure a glyph with `XftTextExtentsUtf8` for the cell width; don't trust
//!     `max_advance_width` (fontconfig inflates it for wide fallback glyphs).

const std = @import("std");
const Grid = @import("Grid.zig");
const Mux = @import("Mux.zig");

const c = @cImport({
    @cInclude("X11/Xlib.h");
    @cInclude("X11/Xatom.h");
    @cInclude("X11/Xft/Xft.h");
    @cInclude("X11/keysym.h");
    @cInclude("fontconfig/fontconfig.h"); // per-glyph font fallback
});

pub const CellSize = struct { rows: u16, cols: u16 };

/// What one `pump` observed for the main loop.
pub const Event = struct {
    redraw: bool,
    resized: ?CellSize,
};

pub const Window = @This();

dpy: *c.Display,
win: c.Window,
screen: c_int,
visual: *c.Visual,
cmap: c.Colormap,
draw: *c.XftDraw,
font: *c.XftFont,

// Double buffering: we render into this off-screen pixmap, then copy it to the
// window in one shot. Drawing straight to the window would show the per-frame
// background clear as a flicker while typing.
gc: c.GC,
pixmap: c.Pixmap,
pix_w: c_uint,
pix_h: c_uint,

cw: u16,
ch: u16,
ascent: u16,
cols: u16,
rows: u16,

palette: [256]c.XftColor,
def_fg: c.XftColor,
def_bg: c.XftColor,

// Fallback fonts discovered (via fontconfig) for glyphs the primary font lacks
// — e.g. the powerline/Nerd-Font symbols in a fancy zsh prompt.
fallbacks: [16]*c.XftFont = undefined,
fb_count: usize = 0,

allocator: std.mem.Allocator,
clip: []u8 = &.{},
a_clipboard: c.Atom = 0,
a_utf8: c.Atom = 0,
a_targets: c.Atom = 0,

pub fn open(allocator: std.mem.Allocator, font_name: [*:0]const u8, title: [*:0]const u8, cols: u16, rows: u16) !Window {
    const dpy = c.XOpenDisplay(null) orelse return error.NoDisplay;
    const screen = c.XDefaultScreen(dpy);
    const visual = c.XDefaultVisual(dpy, screen) orelse return error.NoVisual;
    const cmap = c.XDefaultColormap(dpy, screen);
    const root = c.XRootWindow(dpy, screen);

    const font = c.XftFontOpenName(dpy, screen, font_name) orelse return error.NoFont;
    var ext: c.XGlyphInfo = undefined;
    c.XftTextExtentsUtf8(dpy, font, "M", 1, &ext);
    const cw: u16 = @intCast(@max(1, ext.xOff));
    const ch: u16 = @intCast(@max(1, font.*.ascent + font.*.descent));
    const ascent: u16 = @intCast(font.*.ascent);

    const pix_w: c_uint = @as(c_uint, cw) * cols;
    const pix_h: c_uint = @as(c_uint, ch) * rows;
    const win = c.XCreateSimpleWindow(dpy, root, 0, 0, pix_w, pix_h, 0, 0, 0);
    _ = c.XStoreName(dpy, win, title);
    _ = c.XSelectInput(dpy, win, c.ExposureMask | c.KeyPressMask | c.StructureNotifyMask);
    _ = c.XMapWindow(dpy, win);

    // Off-screen buffer + a plain GC to blit it with.
    const depth: c_uint = @intCast(c.XDefaultDepth(dpy, screen));
    const pixmap = c.XCreatePixmap(dpy, win, pix_w, pix_h, depth);
    const gc = c.XCreateGC(dpy, win, 0, null);
    const draw = c.XftDrawCreate(dpy, pixmap, visual, cmap) orelse return error.NoDraw;

    var self: Window = .{
        .dpy = dpy,
        .win = win,
        .screen = screen,
        .visual = visual,
        .cmap = cmap,
        .draw = draw,
        .font = font,
        .gc = gc,
        .pixmap = pixmap,
        .pix_w = pix_w,
        .pix_h = pix_h,
        .cw = cw,
        .ch = ch,
        .ascent = ascent,
        .cols = cols,
        .rows = rows,
        .palette = undefined,
        .def_fg = undefined,
        .def_bg = undefined,
        .allocator = allocator,
        .a_clipboard = c.XInternAtom(dpy, "CLIPBOARD", 0),
        .a_utf8 = c.XInternAtom(dpy, "UTF8_STRING", 0),
        .a_targets = c.XInternAtom(dpy, "TARGETS", 0),
    };
    self.initColors();
    return self;
}

pub fn close(self: *Window) void {
    if (self.clip.len > 0) self.allocator.free(self.clip);
    for (&self.palette) |*col| c.XftColorFree(self.dpy, self.visual, self.cmap, col);
    c.XftColorFree(self.dpy, self.visual, self.cmap, &self.def_fg);
    c.XftColorFree(self.dpy, self.visual, self.cmap, &self.def_bg);
    c.XftDrawDestroy(self.draw);
    _ = c.XFreePixmap(self.dpy, self.pixmap);
    _ = c.XFreeGC(self.dpy, self.gc);
    var fi: usize = 0;
    while (fi < self.fb_count) : (fi += 1) c.XftFontClose(self.dpy, self.fallbacks[fi]);
    c.XftFontClose(self.dpy, self.font);
    _ = c.XCloseDisplay(self.dpy);
}

/// Recreate the off-screen buffer after the window changed size.
fn resizeBuffer(self: *Window, w: c_uint, h: c_uint) void {
    c.XftDrawDestroy(self.draw);
    _ = c.XFreePixmap(self.dpy, self.pixmap);
    const depth: c_uint = @intCast(c.XDefaultDepth(self.dpy, self.screen));
    self.pixmap = c.XCreatePixmap(self.dpy, self.win, w, h, depth);
    self.draw = c.XftDrawCreate(self.dpy, self.pixmap, self.visual, self.cmap).?;
    self.pix_w = w;
    self.pix_h = h;
}

pub fn fd(self: *Window) i32 {
    return c.XConnectionNumber(self.dpy);
}

pub fn size(self: *Window) CellSize {
    return .{ .rows = self.rows, .cols = self.cols };
}

// --- colours --------------------------------------------------------------

fn allocColor(self: *Window, r: u8, g: u8, b: u8, out: *c.XftColor) void {
    var rc: c.XRenderColor = .{
        .red = @as(u16, r) * 257,
        .green = @as(u16, g) * 257,
        .blue = @as(u16, b) * 257,
        .alpha = 0xffff,
    };
    _ = c.XftColorAllocValue(self.dpy, self.visual, self.cmap, &rc, out);
}

fn initColors(self: *Window) void {
    const base = [16][3]u8{
        .{ 0x00, 0x00, 0x00 }, .{ 0xcd, 0x00, 0x00 }, .{ 0x00, 0xcd, 0x00 }, .{ 0xcd, 0xcd, 0x00 },
        .{ 0x00, 0x00, 0xee }, .{ 0xcd, 0x00, 0xcd }, .{ 0x00, 0xcd, 0xcd }, .{ 0xe5, 0xe5, 0xe5 },
        .{ 0x7f, 0x7f, 0x7f }, .{ 0xff, 0x00, 0x00 }, .{ 0x00, 0xff, 0x00 }, .{ 0xff, 0xff, 0x00 },
        .{ 0x5c, 0x5c, 0xff }, .{ 0xff, 0x00, 0xff }, .{ 0x00, 0xff, 0xff }, .{ 0xff, 0xff, 0xff },
    };
    for (base, 0..) |rgb, i| self.allocColor(rgb[0], rgb[1], rgb[2], &self.palette[i]);

    const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
    var i: usize = 16;
    for (levels) |r| for (levels) |g| for (levels) |b| {
        self.allocColor(r, g, b, &self.palette[i]);
        i += 1;
    };

    var n: u8 = 0;
    while (n < 24) : (n += 1) {
        const v: u8 = 8 + n * 10;
        self.allocColor(v, v, v, &self.palette[232 + n]);
    }

    self.allocColor(0xc0, 0xc0, 0xc0, &self.def_fg);
    self.allocColor(0x10, 0x10, 0x10, &self.def_bg);
}

fn resolve(self: *Window, color: Grid.Color, is_fg: bool, bold: bool, tmp: *c.XftColor, is_tmp: *bool) *c.XftColor {
    is_tmp.* = false;
    switch (color) {
        .default => return if (is_fg) &self.def_fg else &self.def_bg,
        .indexed => |idx| {
            const i: usize = if (bold and idx < 8) idx + 8 else idx;
            return &self.palette[i];
        },
        .rgb => |v| {
            self.allocColor(v.r, v.g, v.b, tmp);
            is_tmp.* = true;
            return tmp;
        },
    }
}

// --- font fallback --------------------------------------------------------

/// Return a font that can draw `cp`: the primary font if it has the glyph,
/// otherwise a fallback discovered through fontconfig (cached). If nothing on
/// the system has it, we return the primary font (so it draws its .notdef box).
fn fontFor(self: *Window, cp: u21) *c.XftFont {
    const ch32: c.FcChar32 = cp;
    if (c.XftCharExists(self.dpy, self.font, ch32) != 0) return self.font;

    var i: usize = 0;
    while (i < self.fb_count) : (i += 1) {
        if (c.XftCharExists(self.dpy, self.fallbacks[i], ch32) != 0) return self.fallbacks[i];
    }
    if (self.fb_count >= self.fallbacks.len) return self.font;

    // Ask fontconfig for a font that contains exactly this character, at our
    // font's pixel size.
    const cs = c.FcCharSetCreate();
    defer c.FcCharSetDestroy(cs);
    _ = c.FcCharSetAddChar(cs, ch32);

    const pat = c.FcPatternCreate() orelse return self.font;
    _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, cs);
    _ = c.FcPatternAddBool(pat, c.FC_SCALABLE, 1);
    var px: f64 = @floatFromInt(self.ch);
    _ = c.FcPatternGetDouble(self.font.*.pattern, c.FC_PIXEL_SIZE, 0, &px);
    _ = c.FcPatternAddDouble(pat, c.FC_PIXEL_SIZE, px);

    var res: c.XftResult = undefined;
    const match = c.XftFontMatch(self.dpy, self.screen, pat, &res);
    c.FcPatternDestroy(pat);
    if (match) |m| {
        if (c.XftFontOpenPattern(self.dpy, m)) |fb| {
            self.fallbacks[self.fb_count] = fb;
            self.fb_count += 1;
            return fb;
        }
        c.FcPatternDestroy(m); // open failed; we still own the pattern
    }
    return self.font;
}

// --- drawing --------------------------------------------------------------

/// Paint the whole window from the multiplexer: every pane, the separators
/// between them, and the focus/activity indicators.
pub fn render(self: *Window, mux: *Mux) void {
    // Clear the whole off-screen buffer, then draw the frame into it.
    c.XftDrawRect(self.draw, &self.def_bg, 0, 0, self.pix_w, self.pix_h);

    var i: usize = 0;
    while (i < mux.count) : (i += 1) self.drawPane(mux, i);
    self.drawSeparators(mux);

    // Blit the finished frame to the window in one operation — no flicker.
    _ = c.XCopyArea(self.dpy, self.pixmap, self.win, self.gc, 0, 0, self.pix_w, self.pix_h, 0, 0);
    _ = c.XFlush(self.dpy);
}

fn drawPane(self: *Window, mux: *Mux, i: usize) void {
    const r = mux.paneRect(i);
    const s = &mux.sessions[i];
    const focused = (i == mux.focus);

    var ry: u16 = 0;
    while (ry < r.rows) : (ry += 1) {
        var rx: u16 = 0;
        while (rx < r.cols) : (rx += 1) {
            const cell = s.grid.visibleAt(rx, ry);
            const invert = focused and mux.mode == .copy and mux.sel.contains(rx, ry);
            self.drawCell(r.x + rx, r.y + ry, cell, invert);
        }
    }

    // Cursor for the focused pane (copy cursor in copy mode; the live block
    // cursor otherwise, but only when not scrolled into history).
    if (focused) {
        if (mux.mode == .copy) {
            self.drawCell(r.x + mux.sel.cx, r.y + mux.sel.cy, s.grid.visibleAt(mux.sel.cx, mux.sel.cy), true);
        } else if (s.grid.view == 0 and s.grid.cx < r.cols and s.grid.cy < r.rows) {
            self.drawCell(r.x + s.grid.cx, r.y + s.grid.cy, s.grid.at(s.grid.cx, s.grid.cy).*, true);
        }
    }

    // A small status digit in the corner: green = focused, yellow = has new
    // output you haven't looked at, grey = idle. Only with multiple panes.
    if (mux.count > 1) {
        const color_idx: usize = if (focused) 10 else if (s.activity) 11 else 8;
        self.drawGlyph(r.x + r.cols - 1, r.y, '1' + @as(u21, @intCast(i)), color_idx);
    }
}

/// Draw one cell. `invert` swaps fg/bg (used for the cursor and selection).
fn drawCell(self: *Window, x: u16, y: u16, cell: Grid.Cell, invert: bool) void {
    const px: c_int = @as(c_int, @intCast(x)) * self.cw;
    const py: c_int = @as(c_int, @intCast(y)) * self.ch;

    const swap = cell.pen.reverse != invert;
    var fg_c = cell.pen.fg;
    var bg_c = cell.pen.bg;
    if (swap) {
        const t = fg_c;
        fg_c = bg_c;
        bg_c = t;
    }

    var tmp_bg: c.XftColor = undefined;
    var bg_tmp = false;
    const bg = self.resolve(bg_c, false, false, &tmp_bg, &bg_tmp);
    if (swap or cell.pen.bg != .default) {
        c.XftDrawRect(self.draw, bg, px, py, self.cw, self.ch);
    }
    if (bg_tmp) c.XftColorFree(self.dpy, self.visual, self.cmap, &tmp_bg);

    if (cell.cp != ' ' and cell.cp != 0) {
        var tmp_fg: c.XftColor = undefined;
        var fg_tmp = false;
        const fg = self.resolve(fg_c, true, cell.pen.bold, &tmp_fg, &fg_tmp);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cell.cp, &buf) catch return;
        c.XftDrawStringUtf8(self.draw, fg, self.fontFor(cell.cp), px, py + self.ascent, &buf, @intCast(n));
        if (fg_tmp) c.XftColorFree(self.dpy, self.visual, self.cmap, &tmp_fg);
    }
}

/// Draw a single glyph in a fixed palette colour over the default background.
/// Used for separators and the pane status digits.
fn drawGlyph(self: *Window, x: u16, y: u16, cp: u21, color_idx: usize) void {
    const px: c_int = @as(c_int, @intCast(x)) * self.cw;
    const py: c_int = @as(c_int, @intCast(y)) * self.ch;
    c.XftDrawRect(self.draw, &self.def_bg, px, py, self.cw, self.ch);
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    c.XftDrawStringUtf8(self.draw, &self.palette[color_idx], self.fontFor(cp), px, py + self.ascent, &buf, @intCast(n));
}

fn drawSeparators(self: *Window, mux: *Mux) void {
    if (mux.count != 4) return;
    // Solid filled lines down/across the middle of the separator cells. Filling
    // a thin rectangle gives a continuous line; stacking '│' glyphs left gaps
    // between rows that looked dashed.
    const vx: c_int = @as(c_int, @intCast(mux.sepCol())) * self.cw + @divTrunc(self.cw, 2);
    const hy: c_int = @as(c_int, @intCast(mux.sepRow())) * self.ch + @divTrunc(self.ch, 2);
    c.XftDrawRect(self.draw, &self.palette[8], vx, 0, 1, self.pix_h);
    c.XftDrawRect(self.draw, &self.palette[8], 0, hy, self.pix_w, 1);
}

// --- input ----------------------------------------------------------------

pub fn pump(self: *Window, mux: *Mux) Event {
    var ev: c.XEvent = undefined;
    var redraw = false;
    var resized: ?CellSize = null;

    while (c.XPending(self.dpy) > 0) {
        _ = c.XNextEvent(self.dpy, &ev);
        switch (ev.type) {
            c.Expose => redraw = true,
            c.ConfigureNotify => {
                const pw: c_uint = @intCast(@max(1, ev.xconfigure.width));
                const ph: c_uint = @intCast(@max(1, ev.xconfigure.height));
                if (pw != self.pix_w or ph != self.pix_h) self.resizeBuffer(pw, ph);
                const new_cols: u16 = @intCast(@max(1, @divTrunc(ev.xconfigure.width, self.cw)));
                const new_rows: u16 = @intCast(@max(1, @divTrunc(ev.xconfigure.height, self.ch)));
                if (new_cols != self.cols or new_rows != self.rows) {
                    self.cols = new_cols;
                    self.rows = new_rows;
                    resized = .{ .rows = new_rows, .cols = new_cols };
                }
            },
            c.KeyPress => {
                const kev = self.decodeKey(&ev.xkey);
                switch (mux.handleKey(kev)) {
                    .none => {},
                    .redraw => redraw = true,
                    .copy => |text| {
                        self.setClipboard(text);
                        self.allocator.free(text);
                        redraw = true;
                    },
                }
            },
            c.SelectionRequest => self.handleSelectionRequest(&ev.xselectionrequest),
            c.SelectionClear => {
                if (self.clip.len > 0) self.allocator.free(self.clip);
                self.clip = &.{};
            },
            else => {},
        }
    }
    return .{ .redraw = redraw, .resized = resized };
}

/// Decode an X key event into the backend-neutral `KeyEvent`.
fn decodeKey(self: *Window, key: *c.XKeyEvent) Mux.KeyEvent {
    _ = self;
    var kev: Mux.KeyEvent = .{};
    const ks = c.XLookupKeysym(key, 0);

    kev.ctrl = key.state & c.ControlMask != 0;
    kev.shift = key.state & c.ShiftMask != 0;
    kev.alt = key.state & c.Mod1Mask != 0;

    // Base letter/digit, independent of modifiers (so Ctrl+Shift+W still reads
    // as 'w' even though the typed bytes would be a control code).
    if (ks >= c.XK_a and ks <= c.XK_z) {
        kev.ch = @intCast('a' + (ks - c.XK_a));
    } else if (ks >= c.XK_A and ks <= c.XK_Z) {
        kev.ch = @intCast('a' + (ks - c.XK_A));
    } else if (ks >= c.XK_0 and ks <= c.XK_9) {
        kev.ch = @intCast('0' + (ks - c.XK_0));
    }

    kev.code = switch (ks) {
        c.XK_Up => .up,
        c.XK_Down => .down,
        c.XK_Left => .left,
        c.XK_Right => .right,
        c.XK_Home => .home,
        c.XK_End => .end,
        c.XK_Page_Up => .page_up,
        c.XK_Page_Down => .page_down,
        c.XK_Delete => .delete,
        c.XK_Return => .enter,
        c.XK_Escape => .escape,
        c.XK_Tab => .tab,
        c.XK_BackSpace => .backspace,
        c.XK_space => .space,
        else => if (kev.ch != 0) .char else .other,
    };

    // The literal bytes to send to the child for normal typing.
    var ks2: c.KeySym = undefined;
    const n = c.XLookupString(key, &kev.tbuf, kev.tbuf.len, &ks2, null);
    if (n > 0) kev.tlen = @intCast(@min(n, @as(c_int, kev.tbuf.len)));
    return kev;
}

// --- clipboard (X selections) ---------------------------------------------

fn setClipboard(self: *Window, text: []const u8) void {
    const dup = self.allocator.dupe(u8, text) catch return;
    if (self.clip.len > 0) self.allocator.free(self.clip);
    self.clip = dup;
    _ = c.XSetSelectionOwner(self.dpy, self.a_clipboard, self.win, c.CurrentTime);
    _ = c.XSetSelectionOwner(self.dpy, c.XA_PRIMARY, self.win, c.CurrentTime);
}

fn handleSelectionRequest(self: *Window, req: *c.XSelectionRequestEvent) void {
    var prop = req.property;
    if (prop == 0) prop = req.target;

    if (req.target == self.a_targets) {
        var targets = [_]c.Atom{ self.a_targets, self.a_utf8, c.XA_STRING };
        _ = c.XChangeProperty(self.dpy, req.requestor, prop, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&targets), targets.len);
    } else if (req.target == self.a_utf8 or req.target == c.XA_STRING) {
        _ = c.XChangeProperty(self.dpy, req.requestor, prop, req.target, 8, c.PropModeReplace, self.clip.ptr, @intCast(self.clip.len));
    } else {
        prop = 0;
    }

    var resp: c.XEvent = std.mem.zeroes(c.XEvent);
    resp.type = c.SelectionNotify;
    resp.xselection.requestor = req.requestor;
    resp.xselection.selection = req.selection;
    resp.xselection.target = req.target;
    resp.xselection.property = prop;
    resp.xselection.time = req.time;
    _ = c.XSendEvent(self.dpy, req.requestor, 0, 0, &resp);
    _ = c.XFlush(self.dpy);
}
