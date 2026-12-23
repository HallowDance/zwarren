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
//!   * `DefaultScreen`/`RootWindow`/... are function-like C macros translate-c
//!     can't turn into functions — call the real `XDefaultScreen`/`XRootWindow`.
//!   * Measure a glyph with `XftTextExtentsUtf8` for the cell width; don't trust
//!     `max_advance_width` (fontconfig inflates it for wide fallback glyphs).

const std = @import("std");
const Grid = @import("Grid.zig");
const Mux = @import("Mux.zig");

const c = @import("c");

pub const CellSize = struct { rows: u16, cols: u16 };

/// One cached, fully-scaled image: pixels packed for the X visual, sized to the
/// `w`x`h` box it was scaled to. `pixels` is owned by the Window.
const ImageCacheEntry = struct {
    id: u64 = 0,
    w: i64 = 0,
    h: i64 = 0,
    pixels: []u32 = &.{},
};
const image_cache_len = 8;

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

// Cache of scaled, composited image pixels, so a redraw (which happens on every
// keystroke) doesn't re-scale every on-screen image. Keyed by the image's
// stable id and its target pixel size; an entry is rebuilt only if that target
// changes. A small ring is plenty — only a handful of images are ever visible.
img_cache: [image_cache_len]ImageCacheEntry = @splat(.{}),
cache_next: usize = 0, // round-robin eviction slot

allocator: std.mem.Allocator,
clip: []u8 = &.{},
a_clipboard: c.Atom = 0,
a_utf8: c.Atom = 0,
a_targets: c.Atom = 0,

pub fn open(allocator: std.mem.Allocator, font_name: [*:0]const u8, title: [*:0]const u8, cols: u16, rows: u16) !Window {
    const dpy = c.XOpenDisplay(null) orelse return error.NoDisplay;
    errdefer _ = c.XCloseDisplay(dpy); // also frees every server-side resource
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
    for (&self.img_cache) |*e| if (e.pixels.len > 0) self.allocator.free(e.pixels);
    if (self.clip.len > 0) self.allocator.free(self.clip);
    for (&self.palette) |*col| c.XftColorFree(self.dpy, self.visual, self.cmap, col);
    c.XftColorFree(self.dpy, self.visual, self.cmap, &self.def_fg);
    c.XftColorFree(self.dpy, self.visual, self.cmap, &self.def_bg);
    c.XftDrawDestroy(self.draw);
    _ = c.XFreePixmap(self.dpy, self.pixmap);
    _ = c.XFreeGC(self.dpy, self.gc);
    for (self.fallbacks[0..self.fb_count]) |fb| c.XftFontClose(self.dpy, fb);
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

/// A colour ready to draw with. Default and palette colours are allocated once
/// up front; true colours are allocated on the spot and must be `release`d.
const Ink = struct { color: c.XftColor, owned: bool = false };

/// Turn a cell colour into an Xft colour. Bold brightens the 8 basic colours.
fn ink(self: *Window, color: Grid.Color, is_fg: bool, bold: bool) Ink {
    switch (color) {
        .default => return .{ .color = if (is_fg) self.def_fg else self.def_bg },
        .indexed => |idx| return .{ .color = self.palette[if (bold and idx < 8) idx + 8 else idx] },
        .rgb => |v| {
            var out: Ink = .{ .color = undefined, .owned = true };
            self.allocColor(v.r, v.g, v.b, &out.color);
            return out;
        },
    }
}

fn release(self: *Window, in: *Ink) void {
    if (in.owned) c.XftColorFree(self.dpy, self.visual, self.cmap, &in.color);
}

// --- font fallback --------------------------------------------------------

/// Return a font that can draw `cp`: the primary font if it has the glyph,
/// otherwise a fallback discovered through fontconfig (cached). If nothing on
/// the system has it, we return the primary font (so it draws its .notdef box).
fn fontFor(self: *Window, cp: u21) *c.XftFont {
    const ch32: c.FcChar32 = cp;
    if (c.XftCharExists(self.dpy, self.font, ch32) != 0) return self.font;
    for (self.fallbacks[0..self.fb_count]) |fb| {
        if (c.XftCharExists(self.dpy, fb, ch32) != 0) return fb;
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

    for (0..mux.count) |i| self.drawPane(mux, i);
    self.drawSeparators(mux);

    // Blit the finished frame to the window in one operation — no flicker.
    _ = c.XCopyArea(self.dpy, self.pixmap, self.win, self.gc, 0, 0, self.pix_w, self.pix_h, 0, 0);
    _ = c.XFlush(self.dpy);
}

fn drawPane(self: *Window, mux: *Mux, i: usize) void {
    const r = mux.paneRect(i);
    const s = &mux.sessions[i];
    const focused = (i == mux.focus);

    const selecting = focused and mux.mode == .copy;
    for (0..r.rows) |ry_| {
        const ry: u16 = @intCast(ry_);
        for (0..r.cols) |rx_| {
            const rx: u16 = @intCast(rx_);
            const invert = selecting and mux.sel.contains(rx, ry);
            self.drawCell(r.x + rx, r.y + ry, s.grid.visibleAt(rx, ry), invert);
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

    // Inline images sit on top of the text cells they occupy.
    for (s.grid.images.items) |img| self.drawImage(&s.grid, img, r);

    // A small status digit in the corner: green = focused, yellow = has new
    // output you haven't looked at, grey = idle. Only with multiple panes.
    if (mux.count > 1) {
        const color_idx: usize = if (focused) 10 else if (s.activity) 11 else 8;
        self.drawGlyph(r.x + r.cols - 1, r.y, '1' + @as(u21, @intCast(i)), color_idx);
    }
}

/// The pixel position of the top-left corner of cell (x, y).
const Point = struct { x: c_int, y: c_int };

fn cellOrigin(self: *Window, x: u16, y: u16) Point {
    return .{ .x = @as(c_int, x) * self.cw, .y = @as(c_int, y) * self.ch };
}

/// Draw one cell. `invert` swaps fg/bg (used for the cursor and selection).
fn drawCell(self: *Window, x: u16, y: u16, cell: Grid.Cell, invert: bool) void {
    const at = self.cellOrigin(x, y);
    const swap = cell.pen.reverse != invert;
    const fg_c = if (swap) cell.pen.bg else cell.pen.fg;
    const bg_c = if (swap) cell.pen.fg else cell.pen.bg;

    // The whole buffer was already cleared to the default background, so only
    // paint cells whose background differs from it.
    if (bg_c != .default or swap) {
        var bg = self.ink(bg_c, false, false);
        defer self.release(&bg);
        c.XftDrawRect(self.draw, &bg.color, at.x, at.y, self.cw, self.ch);
    }

    if (cell.cp != ' ' and cell.cp != 0) {
        var fg = self.ink(fg_c, true, cell.pen.bold);
        defer self.release(&fg);
        self.drawChar(at, cell.cp, &fg.color);
    }
}

/// Draw a single glyph in a fixed palette colour over the default background.
/// Used for the pane status digits.
fn drawGlyph(self: *Window, x: u16, y: u16, cp: u21, color_idx: usize) void {
    const at = self.cellOrigin(x, y);
    c.XftDrawRect(self.draw, &self.def_bg, at.x, at.y, self.cw, self.ch);
    self.drawChar(at, cp, &self.palette[color_idx]);
}

/// Draw `cp` with its baseline in the cell whose top-left corner is `at`.
fn drawChar(self: *Window, at: Point, cp: u21, color: *const c.XftColor) void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    c.XftDrawStringUtf8(self.draw, color, self.fontFor(cp), at.x, at.y + self.ascent, &buf, @intCast(n));
}

// --- inline images --------------------------------------------------------

/// Paint one inline image into the off-screen pixmap. The expensive part —
/// scaling the source pixels to the cell box and compositing their alpha over
/// the background — is done once and cached (see `scaledImage`); here we just
/// clip to the pane/window and blit the visible sub-rectangle straight from the
/// cached buffer. So a redraw with an image already on screen costs one
/// `XPutImage`, not a re-scale.
fn drawImage(self: *Window, g: *const Grid, img: Grid.Image, r: Mux.Rect) void {
    // This pixel packing assumes a 24/32-bit TrueColor visual (the norm on
    // Linux). On anything else we skip the image rather than draw garbage.
    const depth: c_uint = @intCast(c.XDefaultDepth(self.dpy, self.screen));
    if (depth != 24 and depth != 32) return;

    const cw: i64 = self.cw;
    const ch: i64 = self.ch;

    // Where the image wants to go, in window pixels (before clipping).
    const dst_x0: i64 = (@as(i64, r.x) + img.col) * cw;
    const dst_y0: i64 = (@as(i64, r.y) + g.imageScreenRow(img)) * ch;
    const dst_w: i64 = @as(i64, img.cols) * cw;
    const dst_h: i64 = @as(i64, img.rows) * ch;

    // The pane's pixel box — we never draw outside it.
    const pane_x0: i64 = @as(i64, r.x) * cw;
    const pane_y0: i64 = @as(i64, r.y) * ch;
    const pane_x1: i64 = pane_x0 + @as(i64, r.cols) * cw;
    const pane_y1: i64 = pane_y0 + @as(i64, r.rows) * ch;

    // Visible rectangle = destination ∩ pane ∩ window.
    const vx0 = @max(@max(dst_x0, pane_x0), 0);
    const vy0 = @max(@max(dst_y0, pane_y0), 0);
    const vx1 = @min(@min(dst_x0 + dst_w, pane_x1), @as(i64, @intCast(self.pix_w)));
    const vy1 = @min(@min(dst_y0 + dst_h, pane_y1), @as(i64, @intCast(self.pix_h)));
    if (vx1 <= vx0 or vy1 <= vy0) return; // wholly off-screen

    const pixels = self.scaledImage(img, dst_w, dst_h) orelse return;

    // Wrap the cached buffer in an XImage (its row stride is the full scaled
    // width) and copy out just the visible sub-rectangle. `data` points into the
    // cache, so we null it before freeing the XImage struct.
    const ximg = c.XCreateImage(self.dpy, self.visual, depth, c.ZPixmap, 0, @ptrCast(pixels.ptr), @intCast(dst_w), @intCast(dst_h), 32, 0) orelse return;
    _ = c.XPutImage(
        self.dpy,
        self.pixmap,
        self.gc,
        ximg,
        @intCast(vx0 - dst_x0), // src x within the scaled image
        @intCast(vy0 - dst_y0), // src y
        @intCast(vx0), // dest x on the pixmap
        @intCast(vy0), // dest y
        @intCast(vx1 - vx0), // width
        @intCast(vy1 - vy0), // height
    );
    ximg.*.data = null;
    if (ximg.*.f.destroy_image) |destroy| _ = destroy(ximg);
}

/// Return image `img` scaled to a `dst_w`x`dst_h` pixel buffer, packed for the
/// X visual with alpha composited over the terminal background. Cached by
/// (id, size): the heavy nearest-neighbour scale runs once, and later frames
/// reuse the result. Returns null only if the buffer can't be allocated.
fn scaledImage(self: *Window, img: Grid.Image, dst_w: i64, dst_h: i64) ?[]u32 {
    for (self.img_cache) |e| {
        if (e.id == img.id and e.w == dst_w and e.h == dst_h and e.pixels.len > 0) return e.pixels;
    }

    const dw: usize = @intCast(dst_w);
    const dh: usize = @intCast(dst_h);
    const buf = self.allocator.alloc(u32, dw * dh) catch return null;

    // Background to composite transparent pixels over (XftColor is 16-bit).
    const bg_r: u32 = self.def_bg.color.red >> 8;
    const bg_g: u32 = self.def_bg.color.green >> 8;
    const bg_b: u32 = self.def_bg.color.blue >> 8;
    // A TrueColor visual gives each channel a contiguous bit mask; the channel's
    // shift is the number of trailing zeros in its mask.
    const r_shift: u5 = @intCast(@ctz(self.visual.*.red_mask));
    const g_shift: u5 = @intCast(@ctz(self.visual.*.green_mask));
    const b_shift: u5 = @intCast(@ctz(self.visual.*.blue_mask));

    const pw: usize = img.px_w;
    const ph: usize = img.px_h;
    var dy: usize = 0;
    while (dy < dh) : (dy += 1) {
        const sy = @min(ph - 1, dy * ph / dh); // nearest-neighbour source row
        var dx: usize = 0;
        while (dx < dw) : (dx += 1) {
            const sx = @min(pw - 1, dx * pw / dw);
            const sp = (sy * pw + sx) * 4;
            const sr: u32 = img.rgba[sp];
            const sg: u32 = img.rgba[sp + 1];
            const sb: u32 = img.rgba[sp + 2];
            const sa: u32 = img.rgba[sp + 3];
            // Alpha over background: out = src*a/255 + bg*(255-a)/255.
            const out_r = (sr * sa + bg_r * (255 - sa)) / 255;
            const out_g = (sg * sa + bg_g * (255 - sa)) / 255;
            const out_b = (sb * sa + bg_b * (255 - sa)) / 255;
            buf[dy * dw + dx] = (out_r << r_shift) | (out_g << g_shift) | (out_b << b_shift);
        }
    }

    // Store in the next ring slot, freeing whatever it held.
    const slot = &self.img_cache[self.cache_next];
    if (slot.pixels.len > 0) self.allocator.free(slot.pixels);
    slot.* = .{ .id = img.id, .w = dst_w, .h = dst_h, .pixels = buf };
    self.cache_next = (self.cache_next + 1) % self.img_cache.len;
    return buf;
}

fn drawSeparators(self: *Window, mux: *Mux) void {
    if (mux.count != 4) return;
    // Solid filled lines down/across the middle of the separator cells. Filling
    // a thin rectangle gives a continuous line; stacking '│' glyphs left gaps
    // between rows that looked dashed.
    const corner = self.cellOrigin(mux.sepCol(), mux.sepRow());
    const vx = corner.x + self.cw / 2;
    const hy = corner.y + self.ch / 2;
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
                switch (mux.handleKey(decodeKey(&ev.xkey))) {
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
fn decodeKey(key: *c.XKeyEvent) Mux.KeyEvent {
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
