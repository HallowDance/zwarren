//! png.zig — a tiny PNG decoder, just enough to show inline images.
//!
//! Terminals can be told "here is a picture" via escape sequences (see the
//! iTerm2 handling in `Parser.zig`). The picture arrives as the bytes of an
//! image *file* — and the most common format for that is PNG. Something has to
//! turn those file bytes into raw pixels we can paint, and that something is
//! this file.
//!
//! We could have linked a C library (libpng, stb_image) and called it a day.
//! Decoding PNG ourselves keeps zwarren's dependency list short and — more to
//! the point here — it's a genuinely nice tour of Zig: byte slicing, big-endian
//! integers, in-place buffer reconstruction, and the standard library's
//! streaming decompressor. A PNG is, in order:
//!
//!   1. an 8-byte signature                         (proves it's a PNG)
//!   2. a sequence of *chunks*: length, 4-char type, data, CRC
//!        IHDR  — the header: width, height, bit depth, colour type
//!        IDAT  — the pixels, zlib-compressed (often split across many chunks)
//!        IEND  — end marker
//!   3. inside the decompressed IDAT: one *filter* byte per row, then the row's
//!      samples. Filters let the encoder store deltas (this pixel minus the one
//!      to the left, or above) which compress better; we undo them here.
//!
//! Scope on purpose: 8-bit channels, non-interlaced, colour types grayscale,
//! RGB, grayscale+alpha, and RGBA. That covers what `chafa`, `imgcat`,
//! matplotlib and friends actually emit. Palette images (colour type 3),
//! 16-bit samples, and interlacing return `error.Unsupported` rather than
//! guessing — a clear failure beats a garbled picture.

const std = @import("std");

/// A decoded image: tightly-packed 8-bit RGBA, row-major, `width*height*4`
/// bytes. The caller owns `rgba` and frees it via `deinit`.
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Image) void {
        self.allocator.free(self.rgba);
    }
};

pub const Error = error{
    NotPng, // missing/!wrong signature — probably not a PNG at all
    Truncated, // a chunk claims more bytes than the file has
    Unsupported, // a valid PNG we chose not to handle (palette, 16-bit, ...)
    BadData, // malformed: bad filter byte, broken zlib stream, ...
    TooLarge, // dimensions beyond our sanity cap
} || std.mem.Allocator.Error;

/// The fixed 8 bytes every PNG starts with.
const signature = [8]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };

/// Refuse anything bigger than this many pixels, so a corrupt or hostile header
/// can't make us try to allocate gigabytes.
const max_pixels: u64 = 16 * 1024 * 1024;

/// Decode `bytes` (a whole PNG file) into RGBA pixels.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], &signature)) {
        return error.NotPng;
    }

    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;

    // The compressed pixel stream, gathered from every IDAT chunk in order.
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);

    // Walk the chunks. Each is: 4-byte length, 4-byte type, `length` bytes of
    // data, 4-byte CRC. We don't verify the CRC — a truncated read will fail
    // later anyway, and skipping it keeps the loop simple.
    var pos: usize = signature.len;
    while (pos + 8 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const ctype = bytes[pos + 4 .. pos + 8];
        const data_start = pos + 8;
        // length + type + data + CRC must all be present.
        if (@as(u64, data_start) + len + 4 > bytes.len) return error.Truncated;
        const data = bytes[data_start .. data_start + len];

        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (len < 13) return error.BadData;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            bit_depth = data[8];
            color_type = data[9];
            // data[10] = compression, data[11] = filter method (both always 0);
            // data[12] = interlace method, which we don't support.
            if (data[12] != 0) return error.Unsupported;
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(allocator, data);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
        // Other chunks (gAMA, tEXt, ...) we simply skip over.

        pos = data_start + len + 4; // advance past data + CRC
    }

    // Validate the header and work out how the samples are laid out.
    if (width == 0 or height == 0) return error.BadData;
    if (@as(u64, width) * height > max_pixels) return error.TooLarge;
    if (bit_depth != 8) return error.Unsupported; // 1/2/4/16-bit not handled
    const channels: usize = switch (color_type) {
        0 => 1, // grayscale
        2 => 3, // RGB
        4 => 2, // grayscale + alpha
        6 => 4, // RGBA
        else => return error.Unsupported, // 3 = palette
    };

    // The decompressed data is, per row, one filter byte followed by
    // `width*channels` sample bytes. We know the exact size, so we can allocate
    // it precisely and read straight into it.
    const stride: usize = @as(usize, width) * channels; // sample bytes per row
    const row_len = stride + 1; // + the leading filter byte
    const raw = try allocator.alloc(u8, row_len * height);
    defer allocator.free(raw);

    inflate(idat.items, raw) catch return error.BadData;

    // Undo the per-row filtering, in place, top to bottom. After this, each
    // row's `stride` bytes hold the real samples.
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const off = y * row_len;
        const filter = raw[off];
        if (filter > 4) return error.BadData;
        const cur = raw[off + 1 .. off + 1 + stride];
        const prev: ?[]const u8 = if (y == 0) null else raw[(y - 1) * row_len + 1 ..][0..stride];
        reconstruct(filter, cur, prev, channels);
    }

    // Expand whatever colour type we have into uniform RGBA.
    const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
    errdefer allocator.free(rgba);
    toRgba(raw, row_len, width, height, color_type, rgba);

    return .{ .width = width, .height = height, .rgba = rgba, .allocator = allocator };
}

// --- zlib decompression ---------------------------------------------------

/// Inflate a zlib stream into `out`, expecting it to fill `out` exactly.
/// `std.compress.flate` does the real work; we just wire a reader over the
/// input bytes and stream the decompressed bytes straight into `out`. Passing an
/// empty window buffer puts the decompressor in its "direct" mode — no 32 KB
/// history buffer to allocate, since `out` itself holds everything decoded so
/// far. Direct mode only works when streaming into a writer; reading through
/// `dec.reader` needs a real window buffer.
fn inflate(compressed: []const u8, out: []u8) !void {
    var in: std.Io.Reader = .fixed(compressed);
    var dec = std.compress.flate.Decompress.init(&in, .zlib, &.{});
    var w: std.Io.Writer = .fixed(out);
    try dec.reader.streamExact(&w, out.len);
}

// --- un-filtering ----------------------------------------------------------

/// Undo one row's filter, writing reconstructed samples back into `cur`.
/// `bpp` is the number of bytes per pixel, i.e. how far "left" is. Each of the
/// five PNG filters predicts a byte from already-reconstructed neighbours —
/// `a` left, `b` above, `c` above-left — and stored only the difference, so we
/// add the prediction back. All arithmetic is modulo 256 (`@truncate`).
fn reconstruct(filter: u8, cur: []u8, prev: ?[]const u8, bpp: usize) void {
    var i: usize = 0;
    while (i < cur.len) : (i += 1) {
        const a: u32 = if (i >= bpp) cur[i - bpp] else 0;
        const b: u32 = if (prev) |p| p[i] else 0;
        const c: u32 = if (prev) |p| (if (i >= bpp) p[i - bpp] else 0) else 0;
        const predict: u32 = switch (filter) {
            0 => 0, // None
            1 => a, // Sub
            2 => b, // Up
            3 => (a + b) / 2, // Average
            4 => paeth(a, b, c), // Paeth
            else => unreachable, // filter was range-checked by the caller
        };
        cur[i] = @truncate(@as(u32, cur[i]) + predict);
    }
}

/// The Paeth predictor: pick whichever of left/above/above-left is closest to
/// `a + b - c` (the gradient). It's the cleverest of the PNG filters and the
/// one most worth reading twice.
fn paeth(a: u32, b: u32, c: u32) u32 {
    const p: i64 = @as(i64, a) + @as(i64, b) - @as(i64, c);
    const pa = @abs(p - @as(i64, a));
    const pb = @abs(p - @as(i64, b));
    const pc = @abs(p - @as(i64, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

// --- colour expansion ------------------------------------------------------

/// Copy the reconstructed samples into `rgba`, filling in a full opaque alpha
/// where the source has none. `row_len` is the stride *including* the filter
/// byte, so the samples for row `y` start at `y*row_len + 1`.
fn toRgba(raw: []const u8, row_len: usize, width: u32, height: u32, color_type: u8, rgba: []u8) void {
    var y: usize = 0;
    while (y < height) : (y += 1) {
        var x: usize = 0;
        while (x < width) : (x += 1) {
            const o = (y * width + x) * 4;
            const dst = rgba[o .. o + 4];
            switch (color_type) {
                0 => { // grayscale: one sample → R=G=B, opaque
                    const v = raw[y * row_len + 1 + x];
                    dst[0] = v;
                    dst[1] = v;
                    dst[2] = v;
                    dst[3] = 255;
                },
                2 => { // RGB → opaque
                    const s = raw[y * row_len + 1 + x * 3 ..];
                    dst[0] = s[0];
                    dst[1] = s[1];
                    dst[2] = s[2];
                    dst[3] = 255;
                },
                4 => { // grayscale + alpha
                    const s = raw[y * row_len + 1 + x * 2 ..];
                    dst[0] = s[0];
                    dst[1] = s[0];
                    dst[2] = s[0];
                    dst[3] = s[1];
                },
                else => { // 6 = RGBA: straight copy
                    const s = raw[y * row_len + 1 + x * 4 ..];
                    dst[0] = s[0];
                    dst[1] = s[1];
                    dst[2] = s[2];
                    dst[3] = s[3];
                },
            }
        }
    }
}

// --- tests ----------------------------------------------------------------
// Run with `zig build test`.

const testing = std.testing;

test "paeth picks the nearest neighbour to the gradient" {
    // a + b - c = 10 + 20 - 10 = 20; closest of {10,20,10} is b (20).
    try testing.expectEqual(@as(u32, 20), paeth(10, 20, 10));
    // Flat: all equal → predicts a.
    try testing.expectEqual(@as(u32, 7), paeth(7, 7, 7));
}

test "the Up filter adds the row above" {
    var cur = [_]u8{ 5, 5, 5 };
    const prev = [_]u8{ 10, 20, 30 };
    reconstruct(2, &cur, &prev, 1); // filter 2 = Up
    try testing.expectEqualSlices(u8, &.{ 15, 25, 35 }, &cur);
}

test "the Sub filter adds the pixel to the left" {
    // bpp = 1, so each byte adds its already-reconstructed left neighbour:
    // 1, 1+1=2, 2+1=3.
    var cur = [_]u8{ 1, 1, 1 };
    reconstruct(1, &cur, null, 1); // filter 1 = Sub
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &cur);
}

test "non-PNG bytes are rejected" {
    try testing.expectError(error.NotPng, decode(testing.allocator, "not a png at all"));
}

test "round-trips a hand-built 2x1 RGB PNG" {
    // Build the smallest real PNG we can and decode it. The pixels are red then
    // green. To avoid pulling in a compressor, the IDAT uses a zlib *stored*
    // (uncompressed) block, which we're allowed to emit by hand.
    const a = testing.allocator;

    // One scanline: filter byte 0 (None) + RGB(255,0,0) + RGB(0,255,0).
    const scan = [_]u8{ 0, 255, 0, 0, 0, 255, 0 };

    // A zlib stream wrapping `scan` in a single stored deflate block.
    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(a);
    try zlib.appendSlice(a, &.{ 0x78, 0x01 }); // zlib header (CMF, FLG)
    try zlib.append(a, 0x01); // BFINAL=1, BTYPE=00 (stored)
    const n: u16 = scan.len;
    try zlib.appendSlice(a, &.{ @intCast(n & 0xff), @intCast(n >> 8) }); // LEN
    try zlib.appendSlice(a, &.{ @intCast(~n & 0xff), @intCast(~n >> 8) }); // ~LEN
    try zlib.appendSlice(a, &scan);
    const adler = adler32(&scan);
    try zlib.appendSlice(a, &.{
        @intCast(adler >> 24 & 0xff), @intCast(adler >> 16 & 0xff),
        @intCast(adler >> 8 & 0xff),  @intCast(adler & 0xff),
    });

    // Assemble the file: signature + IHDR + IDAT + IEND.
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(a);
    try png.appendSlice(a, &signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], 2, .big); // width
    std.mem.writeInt(u32, ihdr[4..8], 1, .big); // height
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // colour type 2 = RGB
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try appendChunk(a, &png, "IHDR", &ihdr);
    try appendChunk(a, &png, "IDAT", zlib.items);
    try appendChunk(a, &png, "IEND", &.{});

    var img = try decode(a, png.items);
    defer img.deinit();
    try testing.expectEqual(@as(u32, 2), img.width);
    try testing.expectEqual(@as(u32, 1), img.height);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.rgba[0..4]); // red
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, img.rgba[4..8]); // green
}

/// Append a PNG chunk (length, type, data, CRC) — test helper.
fn appendChunk(a: std.mem.Allocator, out: *std.ArrayList(u8), ctype: []const u8, data: []const u8) !void {
    var len4: [4]u8 = undefined;
    std.mem.writeInt(u32, &len4, @intCast(data.len), .big);
    try out.appendSlice(a, &len4);
    try out.appendSlice(a, ctype);
    try out.appendSlice(a, data);
    // CRC covers the type and the data.
    var crc = std.hash.Crc32.init();
    crc.update(ctype);
    crc.update(data);
    var crc4: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc4, crc.final(), .big);
    try out.appendSlice(a, &crc4);
}

/// Adler-32, the checksum zlib appends — test helper.
fn adler32(data: []const u8) u32 {
    var s1: u32 = 1;
    var s2: u32 = 0;
    for (data) |b| {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}
