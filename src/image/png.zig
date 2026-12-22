//! PNG loading, replacing LoadPNG of code/renderer/tr_image.c (and with it
//! code/qcommon/puff.c, its inflate): every colour type and bit depth,
//! both interlace methods, PLTE and tRNS, as RGBA with 16-bit samples cut
//! to their high byte.  A file it cannot load gives no image and no
//! message, as before.  The pixels are LoadPNG's, except where LoadPNG
//! was wrong:
//!
//!   * an RGB 8-bit tRNS colour matched on blue against the next pixel's
//!     first byte; it is matched on blue;
//!   * in an Adam7 image less than 5 pixels wide or high, LoadPNG stepped
//!     over filter bytes of passes that have no pixels and decoded the
//!     passes after them from the wrong place; they are decoded right;
//!   * a zero-length chunk (an empty tEXt, say) threw its chunk walk out of
//!     step, so it seldom found the pixel data; such files load now.
//!
//! and where it trusted the file with its memory: a PLTE of over 256
//! entries overflowed its palette on the stack; chunk lengths of 2 GB and
//! more were negative ints that walked its read pointer backwards or
//! looped forever; width x height x 4 and the size of the pixel data
//! wrapped in 32 bits, so a small buffer took a large image; less than 6
//! bytes of compressed data made a negative length.  Those files are
//! refused, as are images of over 0x1FFFFFFF pixels (LoadJPG's limit).
//!
//! As before the zlib header and checksum and the chunk CRCs are not
//! checked, the image data must be one run of IDAT chunks, and it must
//! inflate to exactly the image's size.  The data is inflated, and checked,
//! before the image is allocated.
const std = @import("std");
const cast = @import("cast").cast;
const flate = std.compress.flate;
const common = @import("common.zig");
const Report = common.Report;

const signature = "\x89PNG\r\n\x1a\n";

fn chunkType(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}
const ihdr = chunkType("IHDR");
const plte = chunkType("PLTE");
const idat = chunkType("IDAT");
const trns = chunkType("tRNS");

const Chunk = struct {
    type: u32,
    /// Offset of the data.
    data: usize,
    len: u32,

    /// Offset of the next chunk.
    fn end(c: Chunk) u64 {
        return @as(u64, c.data) + c.len + 4;
    }
};

/// The chunk at `pos`, if its header is there.
fn chunkAt(file: []const u8, pos: u64) ?Chunk {
    if (file.len < pos + 8) return null;
    const p: usize = cast(usize, pos);
    return .{
        .len = std.mem.readInt(u32, file[p..][0..4], .big),
        .type = std.mem.readInt(u32, file[p + 4 ..][0..4], .big),
        .data = p + 8,
    };
}

/// The chunk's data and CRC are in the file.
fn whole(file: []const u8, c: Chunk) bool {
    return c.end() <= file.len;
}

/// The first chunk of `type` from `pos` on (FindChunk).
fn findChunk(file: []const u8, start: u64, @"type": u32) ?Chunk {
    var pos = start;
    while (chunkAt(file, pos)) |c| {
        if (c.type == @"type") return c;
        if (!whole(file, c)) return null;
        pos = c.end();
    }
    return null;
}

const Header = struct {
    width: u32,
    height: u32,
    depth: u8,
    colour: u8,
    interlaced: bool,
    /// Bytes per pixel for filtering (at least 1), pixels per byte.
    bpp: u32,
    ppb: u32,
};

fn header(file: []const u8) ?Header {
    if (!std.mem.startsWith(u8, file, signature)) return null;
    const c = chunkAt(file, signature.len) orelse return null;
    if (c.type != ihdr or c.len != 13 or !whole(file, c)) return null;
    const d = file[c.data..][0..13];
    var h: Header = .{
        .width = std.mem.readInt(u32, d[0..4], .big),
        .height = std.mem.readInt(u32, d[4..8], .big),
        .depth = d[8],
        .colour = d[9],
        .interlaced = d[12] == 1,
        .bpp = 0,
        .ppb = 1,
    };
    if (h.width == 0 or h.height == 0) return null;
    if (d[10] != 0 or d[11] != 0 or 1 < d[12]) return null; // compression, filter, interlace
    const components: u32 = switch (h.colour) {
        0 => 1, // grey
        2 => 3, // RGB
        3 => 1, // palette
        4 => 2, // grey, alpha
        6 => 4, // RGBA
        else => return null,
    };
    const ok = switch (h.colour) {
        0 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8 or h.depth == 16,
        3 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8,
        else => h.depth == 8 or h.depth == 16,
    };
    if (!ok) return null;
    if (h.depth < 8) {
        h.bpp = 1;
        h.ppb = 8 / h.depth;
    } else {
        h.bpp = h.depth / 8 * components;
    }
    if (0x1FFFFFFF < @as(u64, h.width) * h.height) return null;
    return h;
}

/// The Adam7 passes; a plain image is one pass.
const Pass = struct { x0: u32, y0: u32, dx: u32, dy: u32 };
const adam7 = [7]Pass{
    .{ .x0 = 0, .y0 = 0, .dx = 8, .dy = 8 }, .{ .x0 = 4, .y0 = 0, .dx = 8, .dy = 8 },
    .{ .x0 = 0, .y0 = 4, .dx = 4, .dy = 8 }, .{ .x0 = 2, .y0 = 0, .dx = 4, .dy = 4 },
    .{ .x0 = 0, .y0 = 2, .dx = 2, .dy = 4 }, .{ .x0 = 1, .y0 = 0, .dx = 2, .dy = 2 },
    .{ .x0 = 0, .y0 = 1, .dx = 1, .dy = 2 },
};
const plain = [1]Pass{.{ .x0 = 0, .y0 = 0, .dx = 1, .dy = 1 }};

fn passSize(full: u32, start: u32, step: u32) u32 {
    return if (start < full) (full - start + step - 1) / step else 0;
}

fn scanline(h: Header, width: u32) u64 {
    return (@as(u64, width) * h.bpp + h.ppb - 1) / h.ppb;
}

/// The size of the filtered image data.
fn dataSize(h: Header) u64 {
    var total: u64 = 0;
    for (if (h.interlaced) adam7[0..] else plain[0..]) |p| {
        const w = passSize(h.width, p.x0, p.dx);
        const n = passSize(h.height, p.y0, p.dy);
        if (w == 0) continue;
        total += (scanline(h, w) + 1) * n;
    }
    return total;
}

const Transparency = struct {
    /// tRNS for grey or RGB: the colour, as stored (16 bits a sample).
    colour: ?[6]u8 = null,
};

pub fn load(gpa: std.mem.Allocator, scratch: std.mem.Allocator, file: []const u8, rep: *Report) common.Error!common.Image {
    const h = header(file) orelse return error.Failed;
    var pos: u64 = signature.len + 8 + 13 + 4;

    // The palette: 256 entries, opaque black unless the file says else.
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 0xff });
    if (h.colour == 3) {
        const c = findChunk(file, pos, plte) orelse return error.Failed;
        if (c.len == 0 or c.len % 3 != 0 or 768 < c.len or !whole(file, c)) return error.Failed;
        for (0..c.len / 3) |i| palette[i] = .{ file[c.data + 3 * i], file[c.data + 3 * i + 1], file[c.data + 3 * i + 2], 0xff };
        pos = c.end();
    }
    var trans: Transparency = .{};
    if (findChunk(file, pos, trns)) |c| {
        // (LoadPNG could not read zero bytes either.)
        if (c.len == 0 or !whole(file, c)) return error.Failed;
        const d = file[c.data..][0..c.len];
        switch (h.colour) {
            0 => {
                if (c.len != 2) return error.Failed;
                trans.colour = .{ d[0], d[1], 0xff, 0xff, 0xff, 0xff };
            },
            2 => {
                if (c.len != 6) return error.Failed;
                trans.colour = d[0..6].*;
            },
            3 => {
                if (256 < c.len) return error.Failed;
                for (d, 0..) |a, i| palette[i][3] = a;
            },
            else => return error.Failed,
        }
    }

    // The compressed data: one run of IDAT chunks.
    const first = findChunk(file, signature.len, idat) orelse return error.Failed;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(scratch);
    var c = first;
    while (true) {
        if (!whole(file, c)) return error.Failed;
        try compressed.appendSlice(scratch, file[c.data..][0..c.len]);
        c = chunkAt(file, c.end()) orelse return error.Failed;
        if (c.type != idat) break;
    }
    // Without the zlib header and check value, which are not looked at.
    if (compressed.items.len < 6) return error.Failed;
    const deflated = compressed.items[2 .. compressed.items.len - 4];

    const size = dataSize(h);
    if (size == 0) return error.Failed;
    const raw = try inflate(scratch, deflated, size);
    defer scratch.free(raw);

    const out = try gpa.alloc(u8, @as(usize, h.width) * h.height * 4);
    errdefer gpa.free(out);
    decode(h, raw, out, &palette, trans) catch return error.Failed;
    _ = rep;
    return .{ .width = h.width, .height = h.height, .pixels = out };
}

/// The inflated data, if it is exactly `size` bytes and the stream is
/// sound to its end.
fn inflate(scratch: std.mem.Allocator, deflated: []const u8, size: u64) common.Error![]u8 {
    var in: std.Io.Reader = .fixed(deflated);
    var window: [flate.max_window_len]u8 = undefined;
    var dec: flate.Decompress = .init(&in, .raw, &window);
    // Grow with what arrives, not with what the header claims.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(scratch);
    while (true) {
        const want = @min(size + 1 - out.items.len, 1 << 16);
        try out.ensureUnusedCapacity(scratch, cast(usize, want));
        const n = dec.reader.readSliceShort(out.unusedCapacitySlice()[0..cast(usize, want)]) catch return error.Failed;
        out.items.len += n;
        if (n < want) break; // end of stream
        if (size < out.items.len) return error.Failed;
    }
    if (out.items.len != size) return error.Failed;
    return out.toOwnedSlice(scratch);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Unfilters `raw` in place, pass by pass, and converts it to RGBA.
fn decode(h: Header, raw: []u8, out: []u8, palette: *const [256][4]u8, trans: Transparency) error{BadFilter}!void {
    var at: usize = 0;
    for (if (h.interlaced) adam7[0..] else plain[0..]) |p| {
        const pw = passSize(h.width, p.x0, p.dx);
        const ph = passSize(h.height, p.y0, p.dy);
        if (pw == 0) continue;
        const len: usize = cast(usize, scanline(h, pw));
        var prev: ?[]const u8 = null;
        for (0..ph) |y| {
            const filter = raw[at];
            const line = raw[at + 1 ..][0..len];
            at += 1 + len;
            const bpp = h.bpp;
            switch (filter) {
                0 => {},
                1 => for (bpp..len) |i| {
                    line[i] +%= line[i - bpp];
                },
                2 => if (prev) |up| for (line, up) |*x, u| {
                    x.* +%= u;
                },
                3 => for (line, 0..) |*x, i| {
                    const left: u16 = if (bpp <= i) line[i - bpp] else 0;
                    const up: u16 = if (prev) |u| u[i] else 0;
                    x.* +%= cast(u8, (left + up) / 2);
                },
                4 => for (line, 0..) |*x, i| {
                    const left = if (bpp <= i) line[i - bpp] else 0;
                    const up = if (prev) |u| u[i] else 0;
                    const up_left = if (prev != null and bpp <= i) prev.?[i - bpp] else 0;
                    x.* +%= paeth(left, up, up_left);
                },
                else => return error.BadFilter,
            }
            prev = line;

            const oy = @as(usize, y) * p.dy + p.y0;
            for (0..pw) |x| {
                const ox = @as(usize, x) * p.dx + p.x0;
                const px = out[(oy * h.width + ox) * 4 ..][0..4];
                if (1 < h.ppb) {
                    const shift: u3 = @intCast((h.ppb - 1 - x % h.ppb) * h.depth);
                    const mask: u8 = cast(u8, (@as(u16, 1) << @intCast(h.depth)) - 1);
                    const v = (line[x / h.ppb] >> shift) & mask;
                    if (h.colour == 3) {
                        px.* = palette[v];
                    } else {
                        const g = v * (0xff / mask);
                        px.* = .{ g, g, g, 0xff };
                        if (trans.colour) |t| {
                            if (t[1] == v) px[3] = 0;
                        }
                    }
                } else {
                    convert(h, line[x * h.bpp ..][0..h.bpp], px, palette, trans);
                }
            }
        }
    }
}

fn convert(h: Header, s: []const u8, px: *[4]u8, palette: *const [256][4]u8, trans: Transparency) void {
    const wide = h.depth == 16;
    switch (h.colour) {
        0 => {
            px.* = .{ s[0], s[0], s[0], 0xff };
            if (trans.colour) |t| {
                const match = if (wide) t[0] == s[0] and t[1] == s[1] else t[1] == s[0];
                if (match) px[3] = 0;
            }
        },
        2 => {
            const step: usize = if (wide) 2 else 1;
            px.* = .{ s[0], s[step], s[2 * step], 0xff };
            if (trans.colour) |t| {
                const match = if (wide) std.mem.eql(u8, &t, s[0..6]) else t[1] == s[0] and t[3] == s[1] and t[5] == s[2];
                if (match) px[3] = 0;
            }
        },
        3 => px.* = palette[s[0]],
        4 => px.* = if (wide) .{ s[0], s[0], s[0], s[2] } else .{ s[0], s[0], s[0], s[1] },
        else => px.* = if (wide) .{ s[0], s[2], s[4], s[6] } else .{ s[0], s[1], s[2], s[3] },
    }
}
