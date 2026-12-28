//! Baseline JPEG: the decoder behind texture loading (tr_image.c LoadJPG)
//! and the encoder behind screenshotJPEG and motion-JPEG video capture,
//! replacing the IJG JPEG library 6 (code/jpeg-6) as Quake 3 configured it.
//!
//! Output is bit-for-bit what that library produces.  The arithmetic is
//! ported step for step, including its quirks:
//!   - the float AA&N inverse DCT (jidctflt.c) with its column short cut,
//!     the post-IDCT range table and the dequantisation multipliers of
//!     jddctmgr.c;
//!   - "fancy" triangle-filter upsampling (jdsample.c), which reads the row
//!     above or below, duplicated at the image edges (jdmainct.c);
//!   - the fixed-point YCbCr tables of jdcolor.c and jccolor.c;
//!   - on the encoder side, jcsample.c's alternating rounding bias, edge
//!     replication (jcprepct.c) and dummy blocks (jccoefct.c), the float
//!     forward DCT and its quantiser rounding (jfdctflt.c, jcdctmgr.c), the
//!     standard Huffman tables and jcmarker.c's header layout.
//! jpeg-6 keeps quantisation tables in zigzag order; so does this file.
//!
//! The decoder does that arithmetic on eight or sixteen values at once
//! (the inverse DCT, upsampling and colours), and reads most coefficients
//! with one look at a table: 2.5 times as fast, with the same result.
//!
//! The C code's float expressions are written in one statement each, and
//! clang fuses `a * b + c` there into a fused multiply-add when the target
//! has one (all arm64; x86 with FMA, e.g. -mcpu=native).  `mulAdd` below
//! does the same so the result still matches the C library built for the
//! same target.
//!
//! Decoding covers what jpeg-6 was built to decode: baseline and extended
//! sequential Huffman (SOF0/SOF1), a single interleaved scan, grayscale,
//! YCbCr, CMYK or YCCK, any integral sampling factors.  Progressive and
//! arithmetic-coded files are refused, as they were.  Unlike jpeg-6 every
//! read is bounds-checked (Q3's data source read past the buffer), a file
//! that ends early decodes as if padded with zero bits, a Huffman table
//! with more codes than fit is an error, and 3-component RGB files (Adobe
//! transform 0), which Q3's build of jpeg-6 refused, are decoded.  Refused
//! although jpeg-6 took them: a scan listing the components out of frame
//! order, and 2-component files (which LoadJPG turned into garbage).
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// no SOI marker at the start
    NotJpeg,
    /// progressive, arithmetic-coded, multi-scan, 12-bit, unusual layout
    Unsupported,
    /// malformed or truncated headers or tables
    Corrupt,
    /// wider or taller than 65500 (JPEG_MAX_DIMENSION)
    TooLarge,
    OutOfMemory,
};

/// zigzag index -> natural (row-major) index.  The 16 extra entries absorb
/// zero runs that corrupt data pushes past the end of a block (jutils.c).
const natural_order: [64 + 16]u8 = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
} ++ @as([16]u8, @splat(63));

/// natural index -> zigzag index
const zigzag_order: [64]u8 = blk: {
    var z: [64]u8 = undefined;
    for (0..64) |i| z[natural_order[i]] = i;
    break :blk z;
};

/// cos(k*pi/16) * sqrt(2), k = 0 gives 1 (jddctmgr.c, jcdctmgr.c)
const aanscale = [8]f64{ 1.0, 1.387039845, 1.306562965, 1.175875602, 1.0, 0.785694958, 0.541196100, 0.275899379 };

/// Whether clang contracts `a * b + c` in the C library for this target.
const fused = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .fma),
    .aarch64, .aarch64_be => true,
    else => false,
};

inline fn mulAdd(a: f32, b: f32, c: f32) f32 {
    return if (fused) @mulAdd(f32, a, b, c) else a * b + c;
}

/// A C double constant cast to float, as `(FAST_FLOAT) 1.414213562` is.
fn flt(comptime x: f64) f32 {
    return cast(f32, x);
}

/// SCALEBITS fixed point (jdcolor.c, jccolor.c)
fn fix(comptime x: f64) i32 {
    return cast(i32, x * 65536.0 + 0.5);
}
const one_half: i32 = 1 << 15;

// ---------------------------------------------------------------------
// Decoder
// ---------------------------------------------------------------------

const ColorSpace = enum { gray, ycc, rgb, cmyk, ycck };

const Upsample = enum { full, h2v1_fancy, h2v2_fancy, int };

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    tq: u8,
    td: u8 = 0,
    ta: u8 = 0,
    /// blocks per row / column of the component
    wib: u32 = 0,
    hib: u32 = 0,
    /// samples per row / column before upsampling
    dw: u32 = 0,
    dh: u32 = 0,
    method: Upsample = .full,
    h_expand: u8 = 1,
    v_expand: u8 = 1,
    mult: [64]f32 = undefined,
    plane: []u8 = &.{},
};

const HuffTable = struct {
    bits: [17]u8 = @splat(0),
    vals: [256]u8 = @splat(0),
};

/// jpeg_make_d_derived_tbl's tables
const Derived = struct {
    maxcode: [18]i32,
    valoff: [17]i32,
    look_nbits: [256]u8,
    look_sym: [256]u8,
    vals: *const [256]u8,
    /// for AC tables (see initAc)
    short: [1 << short_bits]Short,

    /// How many bits `short` looks at: most coefficients of real files fit.
    const short_bits = 9;

    /// A run of zeros and the coefficient after it, code and value bits
    /// together.  `bits` is 0 if they don't fit in `short_bits`; the end of
    /// the block is a run of `end_run`.
    const Short = struct { value: i16, run: u8, bits: u8 };
    const end_run = 64;

    /// init, and what `short` holds for the codes of AC coefficients.
    fn initAc(t: *const HuffTable) Error!Derived {
        var d = try init(t);
        for (&d.short, 0..) |*e, i| {
            e.* = .{ .value = 0, .run = 0, .bits = 0 };
            const n = d.look_nbits[i >> (short_bits - 8)];
            if (n == 0) continue;
            const rs = d.look_sym[i >> (short_bits - 8)];
            const size: u5 = @intCast(rs & 15);
            if (size == 0) {
                if (rs >> 4 != 15) e.* = .{ .value = 0, .run = end_run, .bits = n };
                continue;
            }
            const left = @as(u32, short_bits) - n;
            if (left < size) continue;
            const v = cast(u32, i) >> @intCast(left - size) & ((@as(u32, 1) << size) - 1);
            e.* = .{ .value = cast(i16, extend(v, size)), .run = rs >> 4, .bits = n + size };
        }
        return d;
    }

    fn init(t: *const HuffTable) Error!Derived {
        var d: Derived = .{ .maxcode = undefined, .valoff = @splat(0), .look_nbits = @splat(0), .look_sym = @splat(0), .vals = &t.vals, .short = undefined };
        var size: [257]u8 = undefined;
        var code: [257]u32 = undefined;
        var p: usize = 0;
        for (1..17) |l| {
            for (0..t.bits[l]) |_| {
                size[p] = cast(u8, l);
                p += 1;
            }
        }
        size[p] = 0;
        // Figure C.2, rejecting tables whose codes overflow their length
        var c: u32 = 0;
        var si: u32 = size[0];
        p = 0;
        while (size[p] != 0) {
            while (size[p] == si) {
                code[p] = c;
                p += 1;
                c += 1;
            }
            if ((@as(u32, 1) << @intCast(si)) < c) return error.Corrupt;
            c <<= 1;
            si += 1;
        }
        p = 0;
        for (1..17) |l| {
            if (t.bits[l] != 0) {
                // valoff + code = index into vals
                d.valoff[l] = cast(i32, p) - cast(i32, code[p]);
                p += t.bits[l];
                d.maxcode[l] = cast(i32, code[p - 1]);
            } else d.maxcode[l] = -1;
        }
        d.maxcode[17] = 0xFFFFF;
        p = 0;
        for (1..9) |l| {
            for (0..t.bits[l]) |_| {
                var look = code[p] << @intCast(8 - l);
                for (0..@as(u32, 1) << @intCast(8 - l)) |_| {
                    d.look_nbits[look] = cast(u8, l);
                    d.look_sym[look] = t.vals[p];
                    look += 1;
                }
                p += 1;
            }
        }
        return d;
    }
};

/// Entropy-coded data: bytes up to the next marker, then zero bits for as
/// long as asked (jdhuff.c's jpeg_fill_bit_buffer).  The end of the input
/// counts as an EOI marker.
const BitReader = struct {
    data: []const u8,
    pos: usize,
    buf: u64 = 0,
    bits: u32 = 0,
    /// marker found in the data, 0 for none (cinfo->unread_marker)
    marker: u8 = 0,

    fn fill(r: *BitReader) void {
        // eight bytes at once when no 0xFF is among them
        if (r.bits <= 56 and r.marker == 0 and 8 <= r.data.len - r.pos) {
            const w = std.mem.readInt(u64, r.data[r.pos..][0..8], .big);
            const ones = 0x0101010101010101;
            if ((~w -% ones) & w & (ones << 7) == 0) {
                const n: u6 = @intCast((64 - r.bits) >> 3); // 1 to 8 of them
                r.buf = if (n == 8) w else r.buf << (n * 8) | w >> @intCast(64 - @as(u32, n) * 8);
                r.pos += n;
                r.bits += @as(u32, n) * 8;
                return;
            }
        }
        while (r.bits <= 56) {
            var c: u8 = 0;
            if (r.marker == 0) {
                if (r.data.len <= r.pos) {
                    r.marker = 0xD9;
                } else {
                    c = r.data[r.pos];
                    r.pos += 1;
                    if (c == 0xFF) {
                        var c2: u8 = 0xFF;
                        while (c2 == 0xFF and r.pos < r.data.len) {
                            c2 = r.data[r.pos];
                            r.pos += 1;
                        }
                        if (c2 == 0) {
                            c = 0xFF;
                        } else {
                            r.marker = if (c2 == 0xFF) 0xD9 else c2;
                            c = 0;
                        }
                    }
                }
            }
            r.buf = (r.buf << 8) | c;
            r.bits += 8;
        }
    }

    inline fn peek(r: *BitReader, n: u5) u32 {
        if (r.bits < n) r.fill();
        return cast(u32, (r.buf >> @intCast(r.bits - n)) & ((@as(u64, 1) << n) - 1));
    }

    inline fn drop(r: *BitReader, n: u5) void {
        r.bits -= n;
    }

    inline fn get(r: *BitReader, n: u5) u32 {
        const v = r.peek(n);
        r.drop(n);
        return v;
    }

    /// HUFF_DECODE: an 8-bit lookahead, then one bit at a time from 9.
    fn decode(r: *BitReader, d: *const Derived) u8 {
        const look = r.peek(8);
        const nb = d.look_nbits[look];
        if (nb != 0) {
            r.drop(@intCast(nb));
            return d.look_sym[look];
        }
        const ahead = r.peek(17);
        var l: u5 = 9;
        var code: i32 = cast(i32, ahead >> 8);
        while (d.maxcode[l] < code) {
            l += 1;
            code = cast(i32, ahead >> (17 - l));
        }
        r.drop(l);
        // garbage input can reach the sentinel l = 17: fake a zero
        if (16 < l) return 0;
        const i = d.valoff[l] + code;
        return if (0 <= i and i < 256) d.vals[cast(usize, i)] else 0;
    }

    /// jdmarker.c next_marker, within entropy-coded data
    fn nextMarker(r: *BitReader) void {
        while (true) {
            while (r.pos < r.data.len and r.data[r.pos] != 0xFF) r.pos += 1;
            while (r.pos < r.data.len and r.data[r.pos] == 0xFF) r.pos += 1;
            if (r.data.len <= r.pos) {
                r.marker = 0xD9;
                return;
            }
            const c = r.data[r.pos];
            r.pos += 1;
            if (c != 0) {
                r.marker = c;
                return;
            }
        }
    }
};

/// HUFF_EXTEND
inline fn extend(v: u32, s: u5) i32 {
    const x: i32 = cast(i32, v);
    return if (x < (@as(i32, 1) << (s - 1))) x + ((@as(i32, -1) << s) + 1) else x;
}

pub const Decoder = struct {
    data: []const u8,
    width: u32 = 0,
    height: u32 = 0,
    comps: [4]Component = undefined,
    ncomp: u8 = 0,
    color: ColorSpace = .gray,
    max_h: u8 = 1,
    max_v: u8 = 1,
    restart_interval: u32 = 0,
    qt: [4]?[64]u16 = @splat(null),
    dc: [4]?HuffTable = @splat(null),
    ac: [4]?HuffTable = @splat(null),
    /// offset of the entropy-coded data
    scan_start: usize = 0,

    const Reader = struct {
        data: []const u8,
        pos: usize,

        fn byte(r: *Reader) Error!u8 {
            if (r.data.len <= r.pos) return error.Corrupt;
            defer r.pos += 1;
            return r.data[r.pos];
        }

        fn word(r: *Reader) Error!u16 {
            return @as(u16, try r.byte()) << 8 | try r.byte();
        }

        fn skip(r: *Reader, n: i64) void {
            if (0 < n) r.pos = @min(r.data.len, r.pos +| cast(usize, n));
        }

        /// jdmarker.c next_marker: skip garbage and fill bytes
        fn marker(r: *Reader) Error!u8 {
            while (true) {
                var c = try r.byte();
                while (c != 0xFF) c = try r.byte();
                c = try r.byte();
                while (c == 0xFF) c = try r.byte();
                if (c != 0) return c;
            }
        }
    };

    /// Reads the markers up to the start of the scan: everything that
    /// jpeg_read_header and jpeg_start_decompress check.
    pub fn init(data: []const u8) Error!Decoder {
        var d: Decoder = .{ .data = data };
        var r: Reader = .{ .data = data, .pos = 0 };
        if (data.len < 2 or data[0] != 0xFF or data[1] != 0xD8) return error.NotJpeg;
        r.pos = 2;
        var saw_sof = false;
        var jfif = false;
        var adobe = false;
        var adobe_transform: u8 = 0;
        var scan: [4]u8 = undefined;
        var nscan: usize = 0;
        while (true) {
            const m = try r.marker();
            switch (m) {
                0xD8 => return error.Corrupt, // second SOI
                0xC0, 0xC1 => {
                    if (saw_sof) return error.Corrupt;
                    saw_sof = true;
                    const len = try r.word();
                    const prec = try r.byte();
                    d.height = try r.word();
                    d.width = try r.word();
                    const n = try r.byte();
                    if (d.width == 0 or d.height == 0 or n == 0) return error.Corrupt;
                    if (len != @as(u32, n) * 3 + 8) return error.Corrupt;
                    if (65500 < d.width or 65500 < d.height) return error.TooLarge;
                    if (prec != 8) return error.Unsupported;
                    if (d.comps.len < n) return error.Unsupported;
                    d.ncomp = n;
                    for (d.comps[0..n]) |*c| {
                        const id = try r.byte();
                        const hv = try r.byte();
                        c.* = .{ .id = id, .h = hv >> 4, .v = hv & 15, .tq = try r.byte() };
                        if (c.h == 0 or 4 < c.h or c.v == 0 or 4 < c.v) return error.Corrupt;
                    }
                },
                0xC2, 0xC3, 0xC5...0xC7, 0xC8...0xCB, 0xCD...0xCF => return error.Unsupported,
                0xC4 => { // DHT
                    var len = @as(i32, try r.word()) - 2;
                    while (0 < len) {
                        const index = try r.byte();
                        var t: HuffTable = .{};
                        var count: u32 = 0;
                        for (1..17) |i| {
                            t.bits[i] = try r.byte();
                            count += t.bits[i];
                        }
                        len -= 17;
                        if (256 < count or len < count) return error.Corrupt;
                        for (t.vals[0..count]) |*v| v.* = try r.byte();
                        len -= cast(i32, count);
                        const slot = index & 0x0F;
                        if (index & 0xEC != 0 or 4 <= slot) return error.Corrupt;
                        if (index & 0x10 != 0) d.ac[slot] = t else d.dc[slot] = t;
                    }
                },
                0xDB => { // DQT
                    var len = @as(i32, try r.word()) - 2;
                    while (0 < len) {
                        const n = try r.byte();
                        const prec = n >> 4;
                        if (4 <= n & 15) return error.Corrupt;
                        var q: [64]u16 = undefined;
                        for (&q) |*v| v.* = if (prec != 0) try r.word() else try r.byte();
                        d.qt[n & 15] = q;
                        len -= 65;
                        if (prec != 0) len -= 64;
                    }
                },
                0xDD => { // DRI
                    if (try r.word() != 4) return error.Corrupt;
                    d.restart_interval = try r.word();
                },
                0xE0, 0xEE => { // APP0, APP14
                    var len = @as(i64, try r.word()) - 2;
                    const want: usize = if (m == 0xE0) 14 else 12;
                    if (want <= len) {
                        var b: [14]u8 = undefined;
                        for (b[0..want]) |*x| x.* = try r.byte();
                        len -= cast(i64, want);
                        if (m == 0xE0 and std.mem.eql(u8, b[0..5], "JFIF\x00")) jfif = true;
                        if (m == 0xEE and std.mem.eql(u8, b[0..5], "Adobe")) {
                            adobe = true;
                            adobe_transform = b[11];
                        }
                    }
                    r.skip(len);
                },
                0xE1...0xED, 0xEF, 0xFE, 0xDC, 0xCC => { // APPn, COM, DNL, DAC
                    r.skip(@as(i64, try r.word()) - 2);
                },
                0xD0...0xD7, 0x01 => {}, // RSTn, TEM
                0xD9 => return error.Corrupt, // EOI before any image
                0xDA => { // SOS
                    if (!saw_sof) return error.Corrupt;
                    const len = try r.word();
                    const n = try r.byte();
                    if (len != @as(u32, n) * 2 + 6 or n < 1 or 4 < n) return error.Corrupt;
                    for (0..n) |i| {
                        const cc = try r.byte();
                        const t = try r.byte();
                        const ci = for (d.comps[0..d.ncomp], 0..) |c, j| {
                            if (c.id == cc) break j;
                        } else return error.Corrupt;
                        d.comps[ci].td = t >> 4;
                        d.comps[ci].ta = t & 15;
                        scan[i] = cast(u8, ci);
                    }
                    nscan = n;
                    r.skip(3); // Ss, Se, Ah/Al: not checked by jpeg-6
                    if (data.len < r.pos) return error.Corrupt;
                    d.scan_start = r.pos;
                    break;
                },
                else => return error.Corrupt,
            }
        }
        // jpeg-6 was built without multi-scan support: one scan holding all
        // components, which keeps them in frame order.
        if (nscan != d.ncomp) return error.Unsupported;
        for (scan[0..nscan], 0..) |ci, i| if (ci != i) return error.Unsupported;

        // jdapimin.c default_decompress_parms
        d.color = switch (d.ncomp) {
            1 => .gray,
            3 => if (jfif) .ycc else if (adobe) (if (adobe_transform == 0) .rgb else .ycc) else if (d.comps[0].id == 82 and d.comps[1].id == 71 and d.comps[2].id == 66) .rgb else .ycc,
            4 => if (adobe and adobe_transform != 0) .ycck else .cmyk,
            else => return error.Unsupported,
        };

        // jdinput.c initial_setup and per_scan_setup, jdsample.c
        for (d.comps[0..d.ncomp]) |c| {
            d.max_h = @max(d.max_h, c.h);
            d.max_v = @max(d.max_v, c.v);
        }
        var blocks: u32 = 0;
        for (d.comps[0..d.ncomp]) |*c| {
            c.wib = divRoundUp(d.width * c.h, @as(u32, d.max_h) * 8);
            c.hib = divRoundUp(d.height * c.v, @as(u32, d.max_v) * 8);
            c.dw = divRoundUp(d.width * c.h, d.max_h);
            c.dh = divRoundUp(d.height * c.v, d.max_v);
            blocks += @as(u32, c.h) * c.v;
            if (c.h == d.max_h and c.v == d.max_v) {
                c.method = .full;
            } else if (c.h * 2 == d.max_h and c.v == d.max_v and 2 < c.dw) {
                c.method = .h2v1_fancy;
            } else if (c.h * 2 == d.max_h and c.v * 2 == d.max_v and 2 < c.dw) {
                c.method = .h2v2_fancy;
            } else if (d.max_h % c.h == 0 and d.max_v % c.v == 0) {
                c.method = .int;
                c.h_expand = d.max_h / c.h;
                c.v_expand = d.max_v / c.v;
            } else return error.Unsupported;
            if (4 <= c.tq) return error.Corrupt;
            const q = d.qt[c.tq] orelse return error.Corrupt;
            for (0..8) |row| for (0..8) |col| {
                const i = row * 8 + col;
                c.mult[i] = cast(f32, cast(f64, q[zigzag_order[i]]) * aanscale[row] * aanscale[col]);
            };
            if (4 <= c.td or d.dc[c.td] == null) return error.Corrupt;
            if (4 <= c.ta or d.ac[c.ta] == null) return error.Corrupt;
        }
        if (1 < d.ncomp and 10 < blocks) return error.Corrupt;
        return d;
    }

    /// Decodes into `out`, width * height RGBA pixels top down, alpha 255.
    /// `gpa` holds the component planes meanwhile.
    pub fn decode(d: *Decoder, gpa: Allocator, out: []u8) Error!void {
        std.debug.assert(out.len == @as(usize, d.width) * d.height * 4);
        const comps = d.comps[0..d.ncomp];
        defer for (comps) |*c| {
            gpa.free(c.plane);
            c.plane = &.{};
        };
        for (comps) |*c| c.plane = try gpa.alloc(u8, @as(usize, c.wib) * 8 * c.hib * 8);
        // upsampled rows; fancy upsampling writes 2 * dw <= width + 1
        const rowbuf = try gpa.alloc(u8, (@as(usize, d.width) + 2) * d.ncomp);
        defer gpa.free(rowbuf);

        var dc_tbl: [4]Derived = undefined;
        var ac_tbl: [4]Derived = undefined;
        for (comps) |c| {
            dc_tbl[c.td] = try Derived.init(&d.dc[c.td].?);
            ac_tbl[c.ta] = try Derived.initAc(&d.ac[c.ta].?);
        }

        var r: BitReader = .{ .data = d.data, .pos = d.scan_start };
        var pred: [4]i32 = @splat(0);
        var restarts_to_go = d.restart_interval;
        var next_restart: u8 = 0;
        const interleaved = 1 < d.ncomp;
        const mcus_x = if (interleaved) divRoundUp(d.width, @as(u32, d.max_h) * 8) else comps[0].wib;
        const mcus_y = if (interleaved) divRoundUp(d.height, @as(u32, d.max_v) * 8) else comps[0].hib;
        var block: [64]i16 = @splat(0);
        for (0..mcus_y) |my| for (0..mcus_x) |mx| {
            if (d.restart_interval != 0) {
                if (restarts_to_go == 0) {
                    // jdhuff.c process_restart, jdmarker.c read_restart_marker
                    r.bits = 0;
                    if (r.marker == 0) r.nextMarker();
                    if (r.marker == 0xD0 + next_restart) r.marker = 0 else resync(&r, next_restart);
                    next_restart = (next_restart + 1) & 7;
                    pred = @splat(0);
                    restarts_to_go = d.restart_interval;
                }
                restarts_to_go -= 1;
            }
            for (comps, 0..) |*c, ci| {
                const bw: u32 = if (interleaved) c.h else 1;
                const bh: u32 = if (interleaved) c.v else 1;
                for (0..bh) |by| for (0..bw) |bx| {
                    // DC
                    const s = r.decode(&dc_tbl[c.td]);
                    var diff: i32 = 0;
                    if (s != 0) {
                        if (15 < s) return error.Corrupt;
                        diff = extend(r.get(@intCast(s)), @intCast(s));
                    }
                    pred[ci] +%= diff;
                    block[0] = @truncate(pred[ci]);
                    // AC
                    var k: u32 = 1;
                    const ac = &ac_tbl[c.ta];
                    var coded = false;
                    while (k < 64) : (k += 1) {
                        // enough for any code and its value
                        if (r.bits < 32) r.fill();
                        const e = ac.short[r.peek(Derived.short_bits)];
                        if (e.bits != 0) {
                            r.drop(@intCast(e.bits));
                            if (e.run == Derived.end_run) break;
                            k += e.run;
                            block[natural_order[k]] = e.value;
                            coded = true;
                            continue;
                        }
                        const rs = r.decode(ac);
                        const run = rs >> 4;
                        const size: u5 = @intCast(rs & 15);
                        if (size != 0) {
                            k += run;
                            block[natural_order[k]] = cast(i16, extend(r.get(size), size));
                            coded = true;
                        } else {
                            if (run != 15) break;
                            k += 15;
                        }
                    }
                    const col = mx * bw + bx;
                    const row = my * bh + by;
                    if (col < c.wib and row < c.hib) {
                        const stride = @as(usize, c.wib) * 8;
                        const plane = c.plane[row * 8 * stride + col * 8 ..];
                        if (coded) idct(&block, &c.mult, plane, stride) else idctFlat(block[0], c.mult[0], plane, stride);
                    }
                    if (coded) block = @splat(0);
                };
            }
        };
        d.convert(out, rowbuf);
    }

    /// jdmarker.c jpeg_resync_to_restart
    fn resync(r: *BitReader, desired: u8) void {
        while (true) {
            const m = r.marker;
            const action: u2 = if (m < 0xC0)
                2
            else if (m < 0xD0 or 0xD7 < m)
                3
            else if (m == 0xD0 + ((desired + 1) & 7) or m == 0xD0 + ((desired + 2) & 7))
                3
            else if (m == 0xD0 + ((desired -% 1) & 7) or m == 0xD0 + ((desired -% 2) & 7))
                2
            else
                1;
            switch (action) {
                1 => {
                    r.marker = 0;
                    return;
                },
                2 => r.nextMarker(),
                else => return,
            }
        }
    }

    /// Upsampling (jdsample.c) and colour conversion (jdcolor.c), a row
    /// at a time.
    fn convert(d: *Decoder, out: []u8, rowbuf: []u8) void {
        const w = d.width;
        var rows: [4][]const u8 = undefined;
        for (0..d.height) |y| {
            for (d.comps[0..d.ncomp], 0..) |*c, ci| {
                const stride = @as(usize, c.wib) * 8;
                const dst = rowbuf[ci * (w + 2) ..][0 .. w + 2];
                switch (c.method) {
                    .full => {
                        rows[ci] = c.plane[y * stride ..][0..w];
                        continue;
                    },
                    .h2v1_fancy => fancyH2V1(c.plane[y * stride ..][0..c.dw], dst),
                    .h2v2_fancy => {
                        const iy = y / 2;
                        const ny = if (y & 1 == 0) iy -| 1 else @min(iy + 1, c.dh - 1);
                        fancyH2V2(c.plane[iy * stride ..][0..c.dw], c.plane[ny * stride ..][0..c.dw], dst);
                    },
                    .int => {
                        const src = c.plane[(y / c.v_expand) * stride ..];
                        for (0..w) |x| dst[x] = src[x / c.h_expand];
                    },
                }
                rows[ci] = dst[0..w];
            }
            const o = out[y * w * 4 ..][0 .. w * 4];
            switch (d.color) {
                .gray => for (0..w) |x| {
                    const g = rows[0][x];
                    o[x * 4 ..][0..4].* = .{ g, g, g, 255 };
                },
                .rgb => for (0..w) |x| {
                    o[x * 4 ..][0..4].* = .{ rows[0][x], rows[1][x], rows[2][x], 255 };
                },
                .cmyk => for (0..w) |x| {
                    o[x * 4 ..][0..4].* = .{ rows[0][x], rows[1][x], rows[2][x], 255 };
                },
                .ycc => ycc.row(false, rows[0][0..w], rows[1][0..w], rows[2][0..w], o),
                .ycck => ycc.row(true, rows[0][0..w], rows[1][0..w], rows[2][0..w], o),
            }
        }
    }
};

/// jdcolor.c build_ycc_rgb_table and ycc_rgb_convert
const ycc = struct {
    /// One row to RGBA; `inv` for the inks of YCCK.
    fn row(comptime inv: bool, ys: []const u8, cbs: []const u8, crs: []const u8, o: []u8) void {
        const w = ys.len;
        const n = 16;
        var x: usize = 0;
        while (x + n <= w) : (x += n) {
            const rgb = pixels(n, ys[x..][0..n].*, cbs[x..][0..n].*, crs[x..][0..n].*);
            var c: [3]@Vector(n, u8) = undefined;
            for (&c, rgb) |*to, v| to.* = narrow(n, if (inv) @as(@Vector(n, i16), @splat(255)) - v else v);
            const rg = interlace(n, c[0], c[1]);
            const ba = interlace(n, c[2], @splat(255));
            for (0..2) |half| {
                const p: @Vector(n, u16) = interlace(n / 2, @as([2]@Vector(n / 2, u16), @bitCast(rg))[half], @as([2]@Vector(n / 2, u16), @bitCast(ba))[half]);
                o[(x + half * n / 2) * 4 ..][0 .. n * 2].* = @bitCast(p);
            }
        }
        while (x < w) : (x += 1) {
            const yy: i32 = ys[x];
            const cb = cbs[x];
            const cr = crs[x];
            var rgb = [3]i32{
                yy + cr_r[cr],
                yy + ((cb_g[cb] + cr_g[cr]) >> 16),
                yy + cb_b[cb],
            };
            if (inv) {
                for (&rgb) |*v| v.* = 255 - v.*;
            }
            o[x * 4 ..][0..4].* = .{ clamp(rgb[0]), clamp(rgb[1]), clamp(rgb[2]), 255 };
        }
    }

    /// What the tables hold, worked out in 16 bits: a factor over 1 is a
    /// whole number and a fraction, and a rounded shift by 16 is one by 15,
    /// then plus 1 and by 1.
    inline fn pixels(comptime n: usize, y8: @Vector(n, u8), cb8: @Vector(n, u8), cr8: @Vector(n, u8)) [3]@Vector(n, i16) {
        const V = @Vector(n, i16);
        const W = @Vector(n, i32);
        const mid: V = @splat(128);
        const one: V = @splat(1);
        const y: V = y8;
        const cb = @as(V, cb8) - mid;
        const cr = @as(V, cr8) - mid;
        const r = cr + ((high(n, cr + cr, fix(1.40200) - 65536) + one) >> @splat(1));
        const b = cb + cb + ((high(n, cb + cb, fix(1.77200) - 2 * 65536) + one) >> @splat(1));
        const g: V = @truncate((@as(W, cb) * @as(W, @splat(-fix(0.34414))) + @as(W, cr) * @as(W, @splat(65536 - fix(0.71414))) + @as(W, @splat(one_half))) >> @splat(16));
        return .{ y + r, y - cr + g, y + b };
    }

    /// The upper half of the product.
    inline fn high(comptime n: usize, a: @Vector(n, i16), comptime by: i16) @Vector(n, i16) {
        const W = @Vector(n, i32);
        return @truncate((@as(W, a) * @as(W, @splat(by))) >> @splat(16));
    }

    const cr_r = table(fix(1.40200), true);
    const cb_b = table(fix(1.77200), true);
    const cr_g = table(-fix(0.71414), false);
    const cb_g = blk: {
        var t = table(-fix(0.34414), false);
        for (&t) |*v| v.* += one_half;
        break :blk t;
    };

    fn table(comptime f: i32, comptime round: bool) [256]i32 {
        @setEvalBranchQuota(10000);
        var t: [256]i32 = undefined;
        for (0..256) |i| {
            const x = cast(i32, i) - 128;
            t[i] = if (round) (f * x + one_half) >> 16 else f * x;
        }
        return t;
    }
};

inline fn clamp(v: i32) u8 {
    return cast(u8, std.math.clamp(v, 0, 255));
}

fn divRoundUp(a: u32, b: u32) u32 {
    return cast(u32, (@as(u64, a) + b - 1) / b);
}

/// Clamped to a byte.
inline fn narrow(comptime n: usize, v: @Vector(n, i16)) @Vector(n, u8) {
    const top: @Vector(n, i16) = @splat(255);
    const zero: @Vector(n, i16) = @splat(0);
    return @intCast(@min(@max(v, zero), top));
}

/// a0 b0 a1 b1 ...
inline fn interlace(comptime n: usize, a: anytype, b: @TypeOf(a)) @Vector(2 * n, @typeInfo(@TypeOf(a)).vector.child) {
    comptime var mask: [2 * n]i32 = undefined;
    comptime for (0..n) |i| {
        mask[2 * i] = i;
        mask[2 * i + 1] = ~@as(i32, i);
    };
    return @shuffle(@typeInfo(@TypeOf(a)).vector.child, a, b, mask);
}

/// How many samples the upsamplers take at once.
const up_lanes = 16;
const Up = @Vector(up_lanes, u16);

inline fn upLoad(p: []const u8) Up {
    return @as(@Vector(up_lanes, u8), p[0..up_lanes].*);
}

inline fn upSplat(v: u16) Up {
    return @splat(v);
}

/// h2v1_fancy_upsample: 3/4 nearer + 1/4 further sample.
fn fancyH2V1(in: []const u8, out: []u8) void {
    const n = in.len;
    out[0] = in[0];
    out[1] = cast(u8, (@as(u32, in[0]) * 3 + in[1] + 2) >> 2);
    var i: usize = 1;
    while (i + up_lanes < n) : (i += up_lanes) {
        const v = upLoad(in[i..]) * upSplat(3);
        const even: @Vector(up_lanes, u8) = @intCast((v + upLoad(in[i - 1 ..]) + upSplat(1)) >> @splat(2));
        const odd: @Vector(up_lanes, u8) = @intCast((v + upLoad(in[i + 1 ..]) + upSplat(2)) >> @splat(2));
        out[2 * i ..][0 .. 2 * up_lanes].* = interlace(up_lanes, even, odd);
    }
    while (i < n - 1) : (i += 1) {
        const v = @as(u32, in[i]) * 3;
        out[2 * i] = cast(u8, (v + in[i - 1] + 1) >> 2);
        out[2 * i + 1] = cast(u8, (v + in[i + 1] + 2) >> 2);
    }
    const last = @as(u32, in[n - 1]);
    out[2 * n - 2] = cast(u8, (last * 3 + in[n - 2] + 1) >> 2);
    out[2 * n - 1] = cast(u8, last);
}

/// h2v2_fancy_upsample for one output row: `near` is the input row it
/// lies in, `far` the one above or below it.
fn fancyH2V2(near: []const u8, far: []const u8, out: []u8) void {
    const n = near.len;
    const mix = struct {
        near: []const u8,
        far: []const u8,

        inline fn at(m: @This(), i: usize) u32 {
            return @as(u32, m.near[i]) * 3 + m.far[i];
        }
        inline fn many(m: @This(), i: usize) Up {
            return upLoad(m.near[i..]) * upSplat(3) + upLoad(m.far[i..]);
        }
    }{ .near = near, .far = far };
    out[0] = cast(u8, (mix.at(0) * 4 + 8) >> 4);
    out[1] = cast(u8, (mix.at(0) * 3 + mix.at(1) + 7) >> 4);
    var i: usize = 1;
    while (i + up_lanes < n) : (i += up_lanes) {
        const v = mix.many(i) * upSplat(3);
        const even: @Vector(up_lanes, u8) = @intCast((v + mix.many(i - 1) + upSplat(8)) >> @splat(4));
        const odd: @Vector(up_lanes, u8) = @intCast((v + mix.many(i + 1) + upSplat(7)) >> @splat(4));
        out[2 * i ..][0 .. 2 * up_lanes].* = interlace(up_lanes, even, odd);
    }
    while (i < n - 1) : (i += 1) {
        out[2 * i] = cast(u8, (mix.at(i) * 3 + mix.at(i - 1) + 8) >> 4);
        out[2 * i + 1] = cast(u8, (mix.at(i) * 3 + mix.at(i + 1) + 7) >> 4);
    }
    out[2 * n - 2] = cast(u8, (mix.at(n - 1) * 3 + mix.at(n - 2) + 8) >> 4);
    out[2 * n - 1] = cast(u8, (mix.at(n - 1) * 4 + 7) >> 4);
}

/// (INT32) of a float: truncation; out of range gives what x86 gives.
inline fn toI32(x: f32) i32 {
    return if (-2147483904.0 < x and x < 2147483648.0) cast(i32, x) else std.math.minInt(i32);
}

const F8 = @Vector(8, f32);

inline fn mulAdd8(a: F8, b: f32, c: F8) F8 {
    const by: F8 = @splat(b);
    return if (fused) @mulAdd(F8, a, by, c) else a * by + c;
}

/// jidctflt.c butterfly, the same for columns and rows, on eight of them at
/// once: v[i] holds the i-th sample of each.
inline fn idctPass(v: [8]F8) [8]F8 {
    // even part
    const tmp10 = v[0] + v[4];
    const tmp11 = v[0] - v[4];
    const tmp13 = v[2] + v[6];
    const tmp12 = mulAdd8(v[2] - v[6], flt(1.414213562), -tmp13);
    const tmp0 = tmp10 + tmp13;
    const tmp3 = tmp10 - tmp13;
    const tmp1 = tmp11 + tmp12;
    const tmp2 = tmp11 - tmp12;
    // odd part
    const z13 = v[5] + v[3];
    const z10 = v[5] - v[3];
    const z11 = v[1] + v[7];
    const z12 = v[1] - v[7];
    const tmp7 = z11 + z13;
    const o11 = (z11 - z13) * @as(F8, @splat(flt(1.414213562)));
    const z5 = (z10 + z12) * @as(F8, @splat(flt(1.847759065)));
    const o10 = mulAdd8(z12, flt(1.082392200), -z5);
    const o12 = mulAdd8(z10, flt(-2.613125930), z5);
    const tmp6 = o12 - tmp7;
    const tmp5 = o11 - tmp6;
    const tmp4 = o10 + tmp5;
    return .{ tmp0 + tmp7, tmp1 + tmp6, tmp2 + tmp5, tmp3 - tmp4, tmp3 + tmp4, tmp2 - tmp5, tmp1 - tmp6, tmp0 - tmp7 };
}

/// Rows to columns.
inline fn transpose(comptime T: type, m: [8]@Vector(8, T)) [8]@Vector(8, T) {
    const lo = [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3) };
    const hi = [8]i32{ 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) };
    var a = m;
    // three rounds of interlacing row i with row i + 4
    inline for (0..3) |_| {
        var b: [8]@Vector(8, T) = undefined;
        inline for (0..4) |i| {
            b[2 * i] = @shuffle(T, a[i], a[i + 4], lo);
            b[2 * i + 1] = @shuffle(T, a[i], a[i + 4], hi);
        }
        a = b;
    }
    return a;
}

/// toI32 of eight.
inline fn toI32x8(x: F8) @Vector(8, i32) {
    const low: F8 = @splat(-2147483648.0);
    const high: F8 = @splat(2147483648.0);
    const in = @select(bool, low <= x, x < high, @as(@Vector(8, bool), @splat(false)));
    const safe = @select(f32, in, x, low);
    return @intFromFloat(safe);
}

/// The descaling and jdmaster.c's range-limit table as seen from the IDCT:
/// values are centred on 0 and wrap at 1024, so a little overshoot clamps
/// and wild values wrap.
inline fn postIdct(x: F8) @Vector(8, i16) {
    const v: @Vector(8, i16) = @truncate((toI32x8(x) +% @as(@Vector(8, i32), @splat(4))) >> @splat(3));
    // the low ten bits, signed
    return ((v << @splat(6)) >> @splat(6)) + @as(@Vector(8, i16), @splat(128));
}

/// jpeg_idct_float: dequantise, inverse DCT, descale and range-limit one
/// block into `out` (rows `stride` apart).  The C's short cut for a column
/// of one coefficient gives what the whole pass does.
fn idct(coef: *const [64]i16, mult: *const [64]f32, out: []u8, stride: usize) void {
    var v: [8]F8 = undefined;
    inline for (0..8) |r| {
        const row: @Vector(8, i16) = coef[r * 8 ..][0..8].*;
        const by: F8 = mult[r * 8 ..][0..8].*;
        v[r] = @as(F8, @floatFromInt(row)) * by;
    }
    const columns = idctPass(transpose(f32, idctPass(v)));
    var px: [8]@Vector(8, i16) = undefined;
    inline for (0..8) |i| px[i] = postIdct(columns[i]);
    px = transpose(i16, px);
    inline for (0..8) |r| out[r * stride ..][0..8].* = narrow(8, px[r]);
}

/// idct of a block with nothing but its first coefficient: all one value.
fn idctFlat(coef: i16, mult: f32, out: []u8, stride: usize) void {
    const px = narrow(8, postIdct(@splat(cast(f32, coef) * mult)));
    for (0..8) |r| out[r * stride ..][0..8].* = px;
}

// ---------------------------------------------------------------------
// Encoder
// ---------------------------------------------------------------------

const std_luminance_quant = [64]u16{
    16,  11,  12,  14,  12,  10,  16,  14,
    13,  14,  18,  17,  16,  19,  24,  40,
    26,  24,  22,  22,  24,  49,  35,  37,
    29,  40,  58,  51,  61,  60,  57,  51,
    56,  55,  64,  72,  92,  78,  64,  68,
    87,  69,  55,  56,  80,  109, 81,  87,
    95,  98,  103, 104, 103, 62,  77,  113,
    121, 112, 100, 120, 92,  101, 103, 99,
};
const std_chrominance_quant: [64]u16 = [16]u16{
    17, 18, 18, 24, 21, 24, 47, 26,
    26, 47, 99, 66, 56, 66, 99, 99,
} ++ @as([48]u16, @splat(99));

const StdHuff = struct { bits: [17]u8, vals: []const u8 };
const dc_luminance: StdHuff = .{
    .bits = .{ 0, 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 },
    .vals = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
const dc_chrominance: StdHuff = .{
    .bits = .{ 0, 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 },
    .vals = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
const ac_luminance: StdHuff = .{
    .bits = .{ 0, 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d },
    .vals = &.{
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
        0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
        0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};
const ac_chrominance: StdHuff = .{
    .bits = .{ 0, 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 },
    .vals = &.{
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
        0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
        0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
        0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
        0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
        0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};

/// jchuff.c jpeg_make_c_derived_tbl
const Codes = struct {
    code: [256]u16 = @splat(0),
    size: [256]u8 = @splat(0),

    fn init(comptime t: StdHuff) Codes {
        @setEvalBranchQuota(20000);
        var e: Codes = .{};
        var c: u32 = 0;
        var p: usize = 0;
        for (1..17) |l| {
            for (0..t.bits[l]) |_| {
                e.code[t.vals[p]] = c;
                e.size[t.vals[p]] = l;
                c += 1;
                p += 1;
            }
            c <<= 1;
        }
        return e;
    }
};
const codes = [2][2]Codes{
    .{ Codes.init(dc_luminance), Codes.init(ac_luminance) },
    .{ Codes.init(dc_chrominance), Codes.init(ac_chrominance) },
};

/// Output with bounds: past the end it only counts.
const Writer = struct {
    out: []u8,
    len: usize = 0,
    acc: u32 = 0,
    nbits: u5 = 0,
    /// a symbol without a code (jpeg-6: JERR_HUFF_MISSING_CODE)
    missing: bool = false,

    fn byte(w: *Writer, b: u8) void {
        if (w.len < w.out.len) w.out[w.len] = b;
        w.len += 1;
    }

    fn word(w: *Writer, v: u16) void {
        w.byte(cast(u8, v >> 8));
        w.byte(@truncate(v));
    }

    fn marker(w: *Writer, m: u8) void {
        w.byte(0xFF);
        w.byte(m);
    }

    /// emit_bits: MSB first, a zero stuffed after each 0xFF
    fn bits(w: *Writer, code: u32, size: u5) void {
        if (size == 0) {
            w.missing = true;
            return;
        }
        w.acc = (w.acc << size) | (code & ((@as(u32, 1) << size) - 1));
        w.nbits += size;
        while (8 <= w.nbits) {
            w.nbits -= 8;
            const c: u8 = @truncate(w.acc >> w.nbits);
            w.byte(c);
            if (c == 0xFF) w.byte(0);
        }
        w.acc &= (@as(u32, 1) << w.nbits) - 1;
    }

    /// flush_bits: pad the last byte with ones
    fn flush(w: *Writer) void {
        w.bits(0x7F, 7);
        w.nbits = 0;
        w.acc = 0;
    }
};

/// jpeg_fdct_float
fn fdctPass(d: [8]f32) [8]f32 {
    const tmp0 = d[0] + d[7];
    const tmp7 = d[0] - d[7];
    const tmp1 = d[1] + d[6];
    const tmp6 = d[1] - d[6];
    const tmp2 = d[2] + d[5];
    const tmp5 = d[2] - d[5];
    const tmp3 = d[3] + d[4];
    const tmp4 = d[3] - d[4];
    // even part
    var tmp10 = tmp0 + tmp3;
    const tmp13 = tmp0 - tmp3;
    var tmp11 = tmp1 + tmp2;
    var tmp12 = tmp1 - tmp2;
    var o: [8]f32 = undefined;
    o[0] = tmp10 + tmp11;
    o[4] = tmp10 - tmp11;
    const z1 = (tmp12 + tmp13) * flt(0.707106781);
    o[2] = tmp13 + z1;
    o[6] = tmp13 - z1;
    // odd part
    tmp10 = tmp4 + tmp5;
    tmp11 = tmp5 + tmp6;
    tmp12 = tmp6 + tmp7;
    const z5 = (tmp10 - tmp12) * flt(0.382683433);
    const z2 = mulAdd(flt(0.541196100), tmp10, z5);
    const z4 = mulAdd(flt(1.306562965), tmp12, z5);
    const z3 = tmp11 * flt(0.707106781);
    const z11 = tmp7 + z3;
    const z13 = tmp7 - z3;
    o[5] = z13 + z2;
    o[3] = z13 - z2;
    o[1] = z11 + z4;
    o[7] = z11 - z4;
    return o;
}

/// forward_DCT_float for one block of `plane` (rows `stride` apart)
fn fdct(plane: []const u8, stride: usize, div: *const [64]f32, out: *[64]i16) void {
    var ws: [64]f32 = undefined;
    for (0..8) |r| {
        var v: [8]f32 = undefined;
        for (0..8) |x| v[x] = cast(f32, @as(i32, plane[r * stride + x]) - 128);
        ws[r * 8 ..][0..8].* = fdctPass(v);
    }
    for (0..8) |c| {
        var v: [8]f32 = undefined;
        for (0..8) |r| v[r] = ws[r * 8 + c];
        const o = fdctPass(v);
        for (0..8) |r| ws[r * 8 + c] = o[r];
    }
    for (0..64) |i| {
        const t = ws[i] * div[i];
        out[i] = @truncate(toI32(t + 16384.5) -% 16384);
    }
}

/// jcparam.c jpeg_quality_scaling + jpeg_add_quant_table, force_baseline
fn qualityTable(basic: *const [64]u16, quality: i32) [64]u16 {
    var q = std.math.clamp(quality, 1, 100);
    q = if (q < 50) @divTrunc(5000, q) else 200 - q * 2;
    var t: [64]u16 = undefined;
    for (basic, &t) |b, *o| o.* = cast(u16, std.math.clamp(@divTrunc(@as(i32, b) * q + 50, 100), 1, 255));
    return t;
}

pub const EncodeError = error{ OutOfMemory, NoSpaceLeft, Unsupported };

/// Compresses `rgba` (width * height pixels, rows bottom up when
/// `bottom_up`, as the renderer reads them back) into `out` the way
/// SaveJPG and SaveJPGToBuffer drove jpeg-6: JFIF, YCbCr, standard tables
/// scaled by `quality`, 2x2-subsampled chroma below quality 85.  Returns
/// the length.
pub fn encode(gpa: Allocator, out: []u8, quality: i32, width: u32, height: u32, rgba: []const u8, bottom_up: bool) EncodeError!usize {
    if (width == 0 or height == 0 or 65535 < width or 65535 < height) return error.Unsupported;
    std.debug.assert(@as(usize, width) * height * 4 <= rgba.len);
    const samp: u32 = if (85 <= quality) 1 else 2; // luminance factors
    const qt = [2][64]u16{ qualityTable(&std_luminance_quant, quality), qualityTable(&std_chrominance_quant, quality) };
    var div: [2][64]f32 = undefined;
    for (0..2) |t| for (0..8) |row| for (0..8) |col| {
        const i = row * 8 + col;
        div[t][i] = cast(f32, 1.0 / (cast(f64, qt[t][zigzag_order[i]]) * aanscale[row] * aanscale[col] * 8.0));
    };

    // jccolor.c rgb_ycc_convert into full-size planes
    const n = @as(usize, width) * height;
    const ycc_planes = try gpa.alloc(u8, n * 3);
    defer gpa.free(ycc_planes);
    for (0..height) |y| {
        const src = rgba[(if (bottom_up) height - 1 - y else y) * width * 4 ..];
        for (0..width) |x| {
            const r: i32 = src[x * 4];
            const g: i32 = src[x * 4 + 1];
            const b: i32 = src[x * 4 + 2];
            const i = y * width + x;
            ycc_planes[i] = cast(u8, (fix(0.29900) * r + fix(0.58700) * g + fix(0.11400) * b + one_half) >> 16);
            ycc_planes[n + i] = cast(u8, (-fix(0.16874) * r - fix(0.33126) * g + fix(0.50000) * b + (128 << 16) + one_half - 1) >> 16);
            ycc_planes[2 * n + i] = cast(u8, (fix(0.50000) * r - fix(0.41869) * g - fix(0.08131) * b + (128 << 16) + one_half - 1) >> 16);
        }
    }

    // jcsample.c into component planes of whole blocks; jcprepct.c
    // replicates the last row and column outwards.
    const max_s = samp;
    const mcus_x = divRoundUp(width, max_s * 8);
    const mcus_y = divRoundUp(height, max_s * 8);
    const Comp = struct { s: u32, wib: u32, hib: u32, plane: []u8 };
    var comps: [3]Comp = @splat(.{ .s = 0, .wib = 0, .hib = 0, .plane = &.{} });
    defer for (&comps) |c| gpa.free(c.plane);
    for (&comps, 0..) |*c, ci| {
        c.s = if (ci == 0) samp else 1;
        c.wib = divRoundUp(width * c.s, max_s * 8);
        c.hib = divRoundUp(height * c.s, max_s * 8);
        const cw = @as(usize, c.wib) * 8;
        const ch = @as(usize, c.hib) * 8;
        c.plane = try gpa.alloc(u8, cw * ch);
        const src = ycc_planes[ci * n ..][0..n];
        // rows produced from whole row groups of max_s image rows
        const produced = @as(usize, divRoundUp(height, max_s)) * c.s;
        for (0..produced) |row| {
            const dst = c.plane[row * cw ..][0..cw];
            if (c.s == max_s) {
                const sy = @min(row, height - 1);
                for (0..cw) |x| dst[x] = src[sy * width + @min(x, width - 1)];
            } else {
                // h2v2_downsample, bias 1, 2, 1, 2, ...
                const r0 = src[@min(row * 2, height - 1) * width ..];
                const r1 = src[@min(row * 2 + 1, height - 1) * width ..];
                var bias: u32 = 1;
                for (0..cw) |x| {
                    const a = @min(2 * x, width - 1);
                    const b = @min(2 * x + 1, width - 1);
                    dst[x] = cast(u8, (@as(u32, r0[a]) + r0[b] + r1[a] + r1[b] + bias) >> 2);
                    bias ^= 3;
                }
            }
        }
        for (produced..ch) |row| @memcpy(c.plane[row * cw ..][0..cw], c.plane[(produced - 1) * cw ..][0..cw]);
    }

    // jcmarker.c headers
    var w: Writer = .{ .out = out };
    w.marker(0xD8);
    w.marker(0xE0);
    w.word(16);
    for ("JFIF\x00\x01\x01\x00") |b| w.byte(b);
    w.word(1);
    w.word(1);
    w.byte(0);
    w.byte(0);
    for (0..2) |t| {
        w.marker(0xDB);
        w.word(67);
        w.byte(cast(u8, t));
        for (qt[t]) |v| w.byte(cast(u8, v));
    }
    w.marker(0xC0);
    w.word(17);
    w.byte(8);
    w.word(cast(u16, height));
    w.word(cast(u16, width));
    w.byte(3);
    for (comps, 0..) |c, ci| {
        w.byte(cast(u8, ci + 1));
        w.byte(cast(u8, c.s << 4 | c.s));
        w.byte(if (ci == 0) 0 else 1);
    }
    for ([_]StdHuff{ dc_luminance, ac_luminance, dc_chrominance, ac_chrominance }, [_]u8{ 0x00, 0x10, 0x01, 0x11 }) |t, index| {
        w.marker(0xC4);
        var count: u16 = 0;
        for (t.bits[1..]) |b| count += b;
        w.word(count + 19);
        w.byte(index);
        for (t.bits[1..]) |b| w.byte(b);
        for (t.vals) |v| w.byte(v);
    }
    w.marker(0xDA);
    w.word(12);
    w.byte(3);
    for (0..3) |ci| {
        w.byte(cast(u8, ci + 1));
        w.byte(if (ci == 0) 0x00 else 0x11);
    }
    w.byte(0);
    w.byte(63);
    w.byte(0);

    // jccoefct.c compress_data + jchuff.c encode_mcu_huff
    var last_dc: [3]i32 = @splat(0);
    var blocks: [4][64]i16 = undefined;
    for (0..mcus_y) |my| for (0..mcus_x) |mx| {
        for (&comps, 0..) |*c, ci| {
            const t = @intFromBool(ci != 0);
            const cw = @as(usize, c.wib) * 8;
            const bs = c.s;
            for (0..bs) |by| {
                for (0..bs) |bx| {
                    const b = &blocks[by * bs + bx];
                    const row = my * bs + by;
                    const col = mx * bs + bx;
                    if (row < c.hib and col < c.wib) {
                        fdct(c.plane[row * 8 * cw + col * 8 ..], cw, &div[t], b);
                    } else {
                        // dummy block: no AC, the DC of the block before it
                        // in the MCU (for a dummy row, the previous row's
                        // last)
                        const prev = if (row < c.hib) blocks[by * bs + bx - 1][0] else blocks[by * bs - 1][0];
                        b.* = @splat(0);
                        b[0] = prev;
                    }
                }
            }
            for (blocks[0 .. bs * bs]) |*b| {
                encodeBlock(&w, b, last_dc[ci], &codes[t][0], &codes[t][1]);
                last_dc[ci] = b[0];
            }
        }
    };
    w.flush();
    w.marker(0xD9);
    if (w.missing) return error.Unsupported;
    if (out.len < w.len) return error.NoSpaceLeft;
    return w.len;
}

/// jchuff.c encode_one_block
fn encodeBlock(w: *Writer, b: *const [64]i16, last_dc: i32, dc: *const Codes, ac: *const Codes) void {
    var temp: i32 = b[0] - last_dc;
    var temp2 = temp;
    if (temp < 0) {
        temp = -temp;
        temp2 -= 1;
    }
    var nbits: u5 = 0;
    while (temp != 0) : (temp >>= 1) nbits += 1;
    w.bits(dc.code[nbits], @intCast(dc.size[nbits]));
    if (nbits != 0) w.bits(@bitCast(temp2), nbits);
    var r: u32 = 0;
    for (1..64) |k| {
        temp = b[natural_order[k]];
        if (temp == 0) {
            r += 1;
            continue;
        }
        while (15 < r) : (r -= 16) w.bits(ac.code[0xF0], @intCast(ac.size[0xF0]));
        temp2 = temp;
        if (temp < 0) {
            temp = -temp;
            temp2 -= 1;
        }
        nbits = 1;
        temp >>= 1;
        while (temp != 0) : (temp >>= 1) nbits += 1;
        const i = (r << 4) + nbits;
        w.bits(ac.code[i], @intCast(ac.size[i]));
        w.bits(@bitCast(temp2), nbits);
        r = 0;
    }
    if (0 < r) w.bits(ac.code[0], @intCast(ac.size[0]));
}

// ---------------------------------------------------------------------
// C ABI for tr_image.c
// ---------------------------------------------------------------------

fn message(e: anyerror) [*:0]const u8 {
    return switch (e) {
        error.NotJpeg => "not a JPEG file",
        error.Unsupported => "unsupported JPEG format (progressive, arithmetic or unusual layout)",
        error.TooLarge => "image too large",
        error.OutOfMemory => "out of memory",
        else => "corrupt JPEG data",
    };
}

/// Reads the size of the image.  Returns null, or an error message.
export fn JPG_Info(data: [*]const u8, len: c_int, width: *c_int, height: *c_int) ?[*:0]const u8 {
    const d = Decoder.init(data[0..cast(usize, @max(len, 0))]) catch |e| return message(e);
    width.* = cast(c_int, d.width);
    height.* = cast(c_int, d.height);
    return null;
}

/// Decodes into `out`, width * height * 4 bytes of RGBA as JPG_Info gave.
export fn JPG_Decode(data: [*]const u8, len: c_int, out: [*]u8) ?[*:0]const u8 {
    var d = Decoder.init(data[0..cast(usize, @max(len, 0))]) catch |e| return message(e);
    d.decode(std.heap.c_allocator, out[0 .. @as(usize, d.width) * d.height * 4]) catch |e| return message(e);
    return null;
}

/// Compresses bottom-up RGBA into `out`; returns the length, or 0 if it
/// does not fit or memory runs out.
export fn JPG_Encode(out: [*]u8, out_size: c_int, quality: c_int, width: c_int, height: c_int, rgba: [*]const u8) c_int {
    if (width <= 0 or height <= 0 or out_size <= 0) return 0;
    const w: u32 = cast(u32, width);
    const h: u32 = cast(u32, height);
    const len = encode(std.heap.c_allocator, out[0..cast(usize, out_size)], quality, w, h, rgba[0 .. @as(usize, w) * h * 4], true) catch return 0;
    return cast(c_int, len);
}
