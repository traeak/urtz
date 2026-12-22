//! Differential test: the Zig JPEG codec (jpeg.zig) against the IJG JPEG
//! library 6 (code/jpeg-6, no longer built into the game), driven as the
//! renderer drove it (test/jpeg_ref.c).
//!
//! Decoder: files made by jpeg-6's encoder with every sampling layout it
//! handles, grayscale, restart intervals, qualities 1-100 and awkward sizes,
//! also truncated and with corrupted entropy-coded data; the pixels must be
//! identical.  Encoder: SaveJPG's settings, the bytes must be identical.
//! Malformed headers only run through the Zig decoder (jpeg-6 reads out of
//! bounds on them), which must fail cleanly.
//!
//! JPEG_CORPUS=dir also decodes dir/00001.jpg, 00002.jpg, ... both ways.
const std = @import("std");
const cast = @import("cast").cast;
const jpeg = @import("jpeg.zig");

extern fn ref_decode(data: [*]const u8, width: *c_int, height: *c_int, code: *c_int) ?[*]u8;
extern fn ref_encode(buf: [*]u8, size: c_int, quality: c_int, width: c_int, height: c_int, rgba: [*]const u8, bottom_up: c_int, save_jpg: c_int, mode: Mode, samp: ?[*]const c_int, restart: c_int) c_int;
const Mode = enum(c_int) { ycc, gray, cmyk, ycck, rgb };
extern fn ref_load(path: [*:0]const u8, len: *c_int) ?[*]u8;

const gpa = std.testing.allocator;

/// Test images: noise, smooth gradients, hard-edged blocks, black/white
/// checks (overshoot and range-limit paths).
fn makeImage(r: std.Random, w: usize, h: usize, kind: u8) ![]u8 {
    const px = try gpa.alloc(u8, w * h * 4);
    const base = [3]u8{ r.int(u8), r.int(u8), r.int(u8) };
    for (0..h) |y| for (0..w) |x| {
        const p = px[(y * w + x) * 4 ..][0..4];
        for (0..3) |c| p[c] = switch (kind % 4) {
            0 => r.int(u8),
            1 => @truncate(base[c] +% x * (c + 1) * 3 +% y * (3 - c) * 2 +% r.uintLessThan(u8, 8)),
            2 => if ((x / 5 + y / 3 + c) % 3 == 0) base[c] else 255 - base[c],
            else => if ((x + y) % 2 == 0) 0 else 255,
        };
        p[3] = r.int(u8);
    };
    return px;
}

/// Pads with zeros: jpeg-6's data source reads past the end.
fn padded(data: []const u8) ![]u8 {
    const buf = try gpa.alloc(u8, data.len + 65536);
    @memcpy(buf[0..data.len], data);
    @memset(buf[data.len..], 0);
    return buf;
}

const Outcome = enum { same, both_failed };

/// Decodes both ways and compares.
fn compareDecode(data: []const u8) !Outcome {
    const buf = try padded(data);
    defer gpa.free(buf);
    var w: c_int = 0;
    var h: c_int = 0;
    var code: c_int = 0;
    const ref = ref_decode(buf.ptr, &w, &h, &code);
    defer if (ref) |p| std.c.free(p);

    var d = jpeg.Decoder.init(data) catch |e| {
        if (ref == null) return .both_failed;
        std.debug.print("Zig decoder failed ({t}), jpeg-6 decoded {d}x{d}\n", .{ e, w, h });
        return error.TestUnexpectedResult;
    };
    if (ref == null) {
        std.debug.print("jpeg-6 failed (message {d}), Zig decoded {d}x{d}\n", .{ code, d.width, d.height });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(cast(u32, w), d.width);
    try std.testing.expectEqual(cast(u32, h), d.height);
    const out = try gpa.alloc(u8, d.width * d.height * 4);
    defer gpa.free(out);
    try d.decode(gpa, out);
    const want = ref.?[0..out.len];
    if (!std.mem.eql(u8, want, out)) {
        const i = std.mem.indexOfDiff(u8, want, out).?;
        var n: usize = 0;
        for (want, out) |a, b| n += @intFromBool(a != b);
        std.debug.print("{d}x{d}: {d} bytes differ, first at pixel ({d},{d}) channel {d}: jpeg-6 {d}, Zig {d}\n", .{ w, h, n, i / 4 % d.width, i / 4 / d.width, i % 4, want[i], out[i] });
        return error.TestUnexpectedResult;
    }
    return .same;
}

/// Offset of the entropy-coded data, after the SOS header.
fn scanStart(data: []const u8) usize {
    const d = jpeg.Decoder.init(data) catch unreachable;
    return d.scan_start;
}

const sizes = [_][2]u16{
    .{ 1, 1 },   .{ 1, 2 },   .{ 2, 1 },    .{ 2, 2 },     .{ 3, 3 },    .{ 4, 5 },   .{ 5, 7 },  .{ 7, 5 },
    .{ 8, 8 },   .{ 9, 9 },   .{ 15, 17 },  .{ 16, 16 },   .{ 17, 15 },  .{ 23, 31 }, .{ 31, 1 }, .{ 1, 31 },
    .{ 33, 65 }, .{ 64, 64 }, .{ 100, 37 }, .{ 129, 131 }, .{ 257, 13 }, .{ 6, 40 },  .{ 40, 6 }, .{ 48, 33 },
};

/// Colour space and h, v sampling factors of the first three components.
/// The last two are fractional and both decoders must refuse them.
const Layout = struct { mode: Mode = .ycc, samp: [6]c_int };
const samplings = [_]Layout{
    .{ .mode = .gray, .samp = .{ 1, 1, 1, 1, 1, 1 } },
    .{ .mode = .gray, .samp = .{ 2, 2, 1, 1, 1, 1 } },
    .{ .samp = .{ 1, 1, 1, 1, 1, 1 } },
    .{ .samp = .{ 2, 2, 1, 1, 1, 1 } },
    .{ .samp = .{ 2, 1, 1, 1, 1, 1 } },
    .{ .samp = .{ 1, 2, 1, 1, 1, 1 } },
    .{ .samp = .{ 1, 1, 2, 2, 1, 1 } },
    .{ .samp = .{ 2, 2, 1, 2, 2, 1 } },
    .{ .samp = .{ 4, 1, 1, 1, 1, 1 } },
    .{ .samp = .{ 3, 1, 1, 1, 1, 1 } },
    .{ .samp = .{ 4, 2, 1, 1, 1, 1 } },
    .{ .samp = .{ 2, 2, 2, 1, 1, 2 } },
    .{ .mode = .cmyk, .samp = .{ 1, 1, 1, 1, 1, 1 } },
    .{ .mode = .cmyk, .samp = .{ 2, 2, 1, 1, 1, 1 } },
    .{ .mode = .ycck, .samp = .{ 1, 1, 1, 1, 1, 1 } },
    .{ .mode = .ycck, .samp = .{ 2, 2, 1, 1, 1, 1 } },
    .{ .samp = .{ 3, 2, 2, 1, 1, 1 } },
    .{ .samp = .{ 3, 1, 2, 1, 1, 1 } },
};

/// Every test input: sizes x samplings x qualities x restart intervals.
const Inputs = struct {
    prng: std.Random.DefaultPrng = .init(1234),
    i: usize = 0,
    buf: []u8,

    const qualities = [_]c_int{ 1, 30, 75, 90, 100 };
    const restarts = [_]c_int{ 0, 1, 2, 5 };
    const count = sizes.len * samplings.len * qualities.len * restarts.len;

    fn init() !Inputs {
        return .{ .buf = try gpa.alloc(u8, 4 << 20) };
    }
    fn deinit(it: *Inputs) void {
        gpa.free(it.buf);
    }

    /// The next file, with its restart interval.
    fn next(it: *Inputs) !?struct { []u8, c_int } {
        if (it.i == count) return null;
        var k = it.i;
        it.i += 1;
        const size = sizes[k % sizes.len];
        k /= sizes.len;
        const samp = samplings[k % samplings.len];
        k /= samplings.len;
        const q = qualities[k % qualities.len];
        k /= qualities.len;
        const restart = restarts[k];
        const r = it.prng.random();
        const px = try makeImage(r, size[0], size[1], r.int(u8));
        defer gpa.free(px);
        const len = ref_encode(it.buf.ptr, cast(c_int, it.buf.len), q, size[0], size[1], px.ptr, 0, 0, samp.mode, &samp.samp, restart);
        if (len < 0) {
            // jpeg-6's encoder refuses fractional sampling too: hand the
            // decoders the 2x1 file with the SOF patched
            if (samp.samp[0] != 3) return error.TestUnexpectedResult;
            const len2 = ref_encode(it.buf.ptr, cast(c_int, it.buf.len), q, size[0], size[1], px.ptr, 0, 0, .ycc, &[6]c_int{ 2, 1, 1, 1, 1, 1 }, restart);
            const f = it.buf[0..cast(usize, len2)];
            const sof = std.mem.indexOf(u8, f, &.{ 0xFF, 0xC0 }).?;
            f[sof + 11] = cast(u8, samp.samp[0] << 4 | samp.samp[1]);
            f[sof + 14] = cast(u8, samp.samp[2] << 4 | samp.samp[3]);
            return .{ f, restart };
        }
        return .{ it.buf[0..cast(usize, len)], restart };
    }
};

test "decoder matches jpeg-6" {
    var it = try Inputs.init();
    defer it.deinit();
    var same: usize = 0;
    var failed: usize = 0;
    while (try it.next()) |f| {
        switch (compareDecode(f[0]) catch |e| {
            std.debug.print("input {d}\n", .{it.i - 1});
            return e;
        }) {
            .same => same += 1,
            .both_failed => failed += 1,
        }
    }
    // the fractional layouts, and nothing else
    try std.testing.expectEqual(sizes.len * 2 * Inputs.qualities.len * Inputs.restarts.len, failed);
    std.debug.print("decoder: {d} files identical, {d} refused by both\n", .{ same, failed });
}

test "damaged entropy-coded data decodes as jpeg-6 does" {
    var it = try Inputs.init();
    defer it.deinit();
    var r = std.Random.DefaultPrng.init(99);
    const rand = r.random();
    var n: usize = 0;
    while (try it.next()) |f| {
        const data = f[0];
        if (jpeg.Decoder.init(data)) |_| {} else |_| continue;
        const start = scanStart(data);
        if (data.len < start + 4) continue;
        // truncated (jpeg-6 runs off the end looking for a marker when a
        // restart is due, so only without restarts)
        if (f[1] == 0) {
            var cut = start + rand.uintLessThan(usize, data.len - start - 2);
            while (start < cut and data[cut - 1] == 0xFF) cut -= 1;
            _ = try compareDecode(data[0..cut]);
            n += 1;
        }
        // bytes overwritten, EOI kept
        const copy = try gpa.dupe(u8, data);
        defer gpa.free(copy);
        for (0..1 + rand.uintLessThan(usize, 4)) |_| {
            copy[start + rand.uintLessThan(usize, data.len - 2 - start)] = if (rand.boolean()) rand.int(u8) else 0xFF;
        }
        _ = try compareDecode(copy);
        n += 1;
    }
    std.debug.print("damaged: {d} files identical\n", .{n});
}

test "malformed files fail cleanly" {
    var it = try Inputs.init();
    defer it.deinit();
    var r = std.Random.DefaultPrng.init(7);
    const rand = r.random();
    const out = try gpa.alloc(u8, 300 * 300 * 4);
    defer gpa.free(out);
    var ok: usize = 0;
    var refused: usize = 0;
    while (try it.next()) |f| {
        if (it.i % 3 != 0) continue;
        const data = f[0];
        for (0..8) |_| {
            const copy = try gpa.dupe(u8, data[0 .. data.len - rand.uintLessThan(usize, @min(data.len, 40))]);
            defer gpa.free(copy);
            const hdr = @min(copy.len, scanStartLoose(data));
            for (0..1 + rand.uintLessThan(usize, 3)) |_| {
                if (hdr == 0) break;
                copy[rand.uintLessThan(usize, hdr)] = rand.int(u8);
            }
            var d = jpeg.Decoder.init(copy) catch {
                refused += 1;
                continue;
            };
            if (300 * 300 < d.width * d.height) continue;
            if (d.decode(gpa, out[0 .. d.width * d.height * 4])) |_| ok += 1 else |_| refused += 1;
        }
    }
    std.debug.print("malformed: {d} decoded, {d} refused\n", .{ ok, refused });
}

fn scanStartLoose(data: []const u8) usize {
    const d = jpeg.Decoder.init(data) catch return data.len;
    return d.scan_start;
}

// jpeg-6 as built for Quake 3 refuses RGB files (Adobe transform 0, or
// component ids 'R', 'G', 'B'): its output pixels are 4 bytes and it has
// no 4-byte RGB copy.  The Zig decoder takes them.  The test file is a
// gray image's YCbCr file relabelled, so it decodes to (Y, ~128, ~128).
test "RGB files decode" {
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    const px = try makeImage(r, 37, 21, 1);
    defer gpa.free(px);
    for (0..37 * 21) |i| @memset(px[i * 4 + 1 ..][0..2], px[i * 4]);
    const len = ref_encode(buf.ptr, cast(c_int, buf.len), 100, 37, 21, px.ptr, 0, 0, .ycc, null, 0);
    try std.testing.expect(0 < len);
    const f = buf[0..cast(usize, len)];
    f[6] = 'X'; // JFIF -> XFIF
    const sof = std.mem.indexOf(u8, f, &.{ 0xFF, 0xC0 }).?;
    const sos = std.mem.indexOf(u8, f, &.{ 0xFF, 0xDA }).?;
    for ([_]u8{ 'R', 'G', 'B' }, 0..) |id, i| {
        f[sof + 10 + 3 * i] = id;
        f[sos + 5 + 2 * i] = id;
    }
    var w: c_int = 0;
    var h: c_int = 0;
    var code: c_int = 0;
    const padded_buf = try padded(f);
    defer gpa.free(padded_buf);
    try std.testing.expect(ref_decode(padded_buf.ptr, &w, &h, &code) == null);
    var d = try jpeg.Decoder.init(f);
    const out = try gpa.alloc(u8, 37 * 21 * 4);
    defer gpa.free(out);
    try d.decode(gpa, out);
    for (0..37 * 21) |i| {
        const o = out[i * 4 ..][0..4];
        try std.testing.expect(@abs(@as(i16, px[i * 4]) - o[0]) <= 2);
        try std.testing.expect(@abs(@as(i16, 128) - o[1]) <= 1);
        try std.testing.expect(@abs(@as(i16, 128) - o[2]) <= 1);
        try std.testing.expectEqual(255, o[3]);
    }
}

test "encoder matches jpeg-6" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    const qualities = [_]i32{ -5, 1, 10, 50, 75, 84, 85, 90, 100, 150 };
    var n: usize = 0;
    for (0..400) |i| {
        const w: usize = if (i < 380) 1 + r.uintLessThan(usize, 70) else 200 + r.uintLessThan(usize, 300);
        const h: usize = if (i < 380) 1 + r.uintLessThan(usize, 70) else 100 + r.uintLessThan(usize, 300);
        const px = try makeImage(r, w, h, @truncate(i));
        defer gpa.free(px);
        const size = w * h * 8 + 4096; // noise at quality 100 takes over 4 bytes a pixel
        const want = try gpa.alloc(u8, size);
        defer gpa.free(want);
        const got = try gpa.alloc(u8, size);
        defer gpa.free(got);
        const q = qualities[i % qualities.len];
        const ref_len = ref_encode(want.ptr, cast(c_int, size), q, cast(c_int, w), cast(c_int, h), px.ptr, 1, 1, .ycc, null, 0);
        if (ref_len <= 0) std.debug.print("ref_encode {d}x{d} q{d}: {d}\n", .{ w, h, q, ref_len });
        try std.testing.expect(0 < ref_len);
        const len = try jpeg.encode(gpa, got, q, cast(u32, w), cast(u32, h), px, true);
        if (!std.mem.eql(u8, want[0..cast(usize, ref_len)], got[0..len])) {
            std.debug.print("{d}x{d} quality {d}: jpeg-6 {d} bytes, Zig {d}, first difference at {?d}\n", .{ w, h, q, ref_len, len, std.mem.indexOfDiff(u8, want[0..cast(usize, ref_len)], got[0..len]) });
            return error.TestUnexpectedResult;
        }
        n += 1;
    }
    // too small a buffer is an error, not an overrun
    var tiny: [100]u8 = undefined;
    const px = try makeImage(r, 16, 16, 0);
    defer gpa.free(px);
    try std.testing.expectError(error.NoSpaceLeft, jpeg.encode(gpa, &tiny, 90, 16, 16, px, true));
    std.debug.print("encoder: {d} files identical\n", .{n});
}

test "corpus (JPEG_CORPUS=dir)" {
    const dir = std.c.getenv("JPEG_CORPUS") orelse return error.SkipZigTest;
    var n: usize = 0;
    var failed: usize = 0;
    var path: [4096]u8 = undefined;
    for (1..1_000_000) |i| {
        const p = try std.fmt.bufPrintSentinel(&path, "{s}/{d:0>5}.jpg", .{ dir, i }, 0);
        var len: c_int = 0;
        const buf = ref_load(p, &len) orelse break;
        defer std.c.free(buf);
        const outcome = compareDecode(buf[0..cast(usize, len)]) catch |e| {
            std.debug.print("{s}\n", .{p});
            return e;
        };
        failed += @intFromBool(outcome == .both_failed);
        n += 1;
    }
    std.debug.print("corpus: {d} files, {d} refused by both, the rest identical\n", .{ n, failed });
}
