//! Pictures in the blocks that graphics cards read (r_compressTextures): 4x4
//! pixels in 8 bytes (BC1), or 16 with an alpha channel (BC3), instead of 64.
//! The card keeps them that way, so it has far less to fetch.
//!
//! A block has two colours of 5, 6 and 5 bits and, for each pixel, which of
//! four steps between them it is; the alpha has two of 8 bits and eight steps.
//! The two colours are the ends of the line that the block's colours lie along,
//! moved once to where they fit the steps chosen best (least squares).
const std = @import("std");
const cast = @import("cast").cast;

const Pixel = [4]u8;
const Block = [16]Pixel;

/// The bytes of a level
pub fn size(w: usize, h: usize, alpha: bool) usize {
    return ((w + 3) / 4) * ((h + 3) / 4) * bytesOf(alpha);
}

fn bytesOf(alpha: bool) usize {
    return if (alpha) 16 else 8;
}

/// Whole blocks at every level: Direct3D 12 can't be sent others.  A small
/// picture is little to fetch as it is.
pub fn fits(w: usize, h: usize) bool {
    return 64 <= @min(w, h) and std.math.isPowerOfTwo(w) and std.math.isPowerOfTwo(h);
}

/// The levels down to where a side is one block
pub fn levels(w: usize, h: usize) u32 {
    return @ctz(@min(w, h)) - 1;
}

/// A level of `w` x `h` RGBA pixels as blocks.  What sticks out of a small one
/// has the pixels at its edge.
pub fn encode(out: []u8, rgba: [*]const u8, w: usize, h: usize, alpha: bool) void {
    const rows = (h + 3) / 4;
    const extra: usize = if (w * h < 256 * 256) 0 else @min(helpers(), 7);
    var threads: [7]?std.Thread = @splat(null);
    const share_of = extra + 1;
    for (threads[0..extra], 1..) |*t, k| {
        const part = [2]usize{ rows * k / share_of, rows * (k + 1) / share_of };
        t.* = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, encodeRows, .{ out, rgba, w, h, alpha, part }) catch null;
        if (t.* == null) encodeRows(out, rgba, w, h, alpha, part);
    }
    encodeRows(out, rgba, w, h, alpha, .{ 0, rows / share_of });
    for (threads[0..extra]) |t| if (t) |thread| thread.join();
}

var processors: usize = 0;

/// The threads besides this one
fn helpers() usize {
    if (processors == 0) processors = std.Thread.getCpuCount() catch 1;
    return processors - 1;
}

fn encodeRows(out: []u8, rgba: [*]const u8, w: usize, h: usize, alpha: bool, rows: [2]usize) void {
    const bytes = bytesOf(alpha);
    const across = (w + 3) / 4;
    const whole = w % 4 == 0 and h % 4 == 0;
    for (rows[0]..rows[1]) |by| {
        for (0..across) |bx| {
            var block: [16]u32 = undefined;
            if (whole) {
                inline for (0..4) |y| block[4 * y ..][0..4].* = @bitCast(rgba[((by * 4 + y) * w + bx * 4) * 4 ..][0..16].*);
            } else for (&block, 0..) |*p, i| {
                p.* = @bitCast(rgba[(@min(by * 4 + i / 4, h - 1) * w + @min(bx * 4 + i % 4, w - 1)) * 4 ..][0..4].*);
            }
            const to = out[(by * across + bx) * bytes ..][0..bytes];
            const pixels: Ints = if (little) block else @byteSwap(@as(Ints, block));
            if (alpha) to[0..8].* = alphas(pixels >> @splat(24));
            to[bytes - 8 ..][0..8].* = colours(pixels);
        }
    }
}

const little = @import("builtin").cpu.arch.endian() == .little;

/// Of the 16 pixels
const Ints = @Vector(16, u32);
const Floats = @Vector(16, f32);
/// Red, green and blue of each
const Colours = [3]Floats;

fn all(x: f32) Floats {
    return @splat(x);
}

/// In halves: @reduce(.Add) goes from one to the next, which is slow
fn sum(v: Floats) f32 {
    const halves: [2]@Vector(8, f32) = @bitCast(v);
    const quarters: [2]@Vector(4, f32) = @bitCast(halves[0] + halves[1]);
    const four = quarters[0] + quarters[1];
    return (four[0] + four[2]) + (four[1] + four[3]);
}

fn extremes(v: Floats) [2]f32 {
    const halves: [2]@Vector(8, f32) = @bitCast(v);
    const low: [2]@Vector(4, f32) = @bitCast(@min(halves[0], halves[1]));
    const high: [2]@Vector(4, f32) = @bitCast(@max(halves[0], halves[1]));
    const l = @min(low[0], low[1]);
    const h = @max(high[0], high[1]);
    return .{ @min(l[0], l[1], l[2], l[3]), @max(h[0], h[1], h[2], h[3]) };
}

// ---- colours ---------------------------------------------------------------

/// How much of the first colour each step has, in thirds
const share = [4]f32{ 1, 0, 2.0 / 3.0, 1.0 / 3.0 };

const Fit = struct { ends: [2]u16, thirds: Floats = all(3), err: f32 };

fn colours(pixels: Ints) [8]u8 {
    const rgb = pixels & @as(Ints, @splat(0xFFFFFF));
    if (@reduce(.And, rgb == @as(Ints, @splat(rgb[0])))) {
        const p = packed565(.{ @floatFromInt(rgb[0] & 255), @floatFromInt(rgb[0] >> 8 & 255), @floatFromInt(rgb[0] >> 16) });
        return write(.{ .ends = .{ p, p }, .err = 0 });
    }
    var v: Colours = undefined;
    inline for (&v, 0..) |*to, k| to.* = @floatFromInt(@as(@Vector(16, i32), @bitCast(rgb >> @splat(8 * k) & @as(Ints, @splat(255)))));

    const line = ends(&v);
    var best = fit(&v, packed565(line[0]), packed565(line[1]));
    // (off by less than 2 of 255 on average, a second try is not worth its time)
    if (16 * 3 * 2 < best.err) if (refined(&v, best.thirds)) |better| {
        const again = fit(&v, packed565(better[0]), packed565(better[1]));
        if (again.err < best.err) best = again;
    };
    return write(best);
}

fn write(f: Fit) [8]u8 {
    // three thirds of the first colour are step 0, none are 1, two 2, one 3
    const one: Ints = @splat(1);
    const thirds: Ints = @bitCast(@as(@Vector(16, i32), @intFromFloat(f.thirds)));
    const half = thirds >> @splat(1);
    const steps = ((thirds ^ half) & one) << @splat(1) | (half ^ one);
    const places: @Vector(16, u5) = comptime blk: {
        var at: [16]u5 = undefined;
        for (&at, 0..) |*a, n| a.* = 2 * n;
        break :blk at;
    };
    var out: [8]u8 = undefined;
    std.mem.writeInt(u16, out[0..2], f.ends[0], .little);
    std.mem.writeInt(u16, out[2..4], f.ends[1], .little);
    std.mem.writeInt(u32, out[4..8], @reduce(.Or, steps << places), .little);
    return out;
}

/// The ends of the line along which the colours differ most
fn ends(v: *const Colours) [2][3]f32 {
    var mean: [3]f32 = undefined;
    var d: Colours = undefined;
    inline for (0..3) |k| {
        mean[k] = sum(v[k]) / 16;
        d[k] = v[k] - all(mean[k]);
    }
    const rr = sum(d[0] * d[0]);
    const rg = sum(d[0] * d[1]);
    const rb = sum(d[0] * d[2]);
    const gg = sum(d[1] * d[1]);
    const gb = sum(d[1] * d[2]);
    const bb = sum(d[2] * d[2]);
    // from the row of the channel that differs most
    var axis: [3]f32 = if (rr <= gg and bb <= gg) .{ rg, gg, gb } else if (rr <= bb) .{ rb, gb, bb } else .{ rr, rg, rb };
    for (0..3) |_| {
        const x = rr * axis[0] + rg * axis[1] + rb * axis[2];
        const y = rg * axis[0] + gg * axis[1] + gb * axis[2];
        const z = rb * axis[0] + gb * axis[1] + bb * axis[2];
        const over = 1 / @max(@abs(x), @abs(y), @abs(z)); // (the colours differ, so neither is 0)
        axis = .{ x * over, y * over, z * over };
    }
    const length = axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2];
    const along = (d[0] * all(axis[0]) + d[1] * all(axis[1]) + d[2] * all(axis[2])) * all(1 / length);
    const last, const first = extremes(along);
    var out: [2][3]f32 = undefined;
    for (0..3) |k| {
        out[0][k] = mean[k] + axis[k] * first;
        out[1][k] = mean[k] + axis[k] * last;
    }
    return out;
}

/// The nearest step for every pixel.  The first colour is the larger number:
/// the other way around, the fourth step would be a hole.
fn fit(v: *const Colours, a: u16, b: u16) Fit {
    const from = unpacked(@max(a, b));
    const to = unpacked(@min(a, b));
    var length: f32 = 0;
    var along = all(0);
    for (0..3) |k| {
        const step = from[k] - to[k];
        length += step * step;
        along += (v[k] - all(to[k])) * all(step);
    }
    // (with one colour twice all have three thirds, the first step)
    const thirds = if (a == b) all(3) else @floor(@min(@max(along * all(3 / length), all(0)), all(3)) + all(0.5));
    var err = all(0);
    for (0..3) |k| {
        const off = v[k] - all(to[k]) - thirds * all((from[k] - to[k]) / 3);
        err += off * off;
    }
    return .{ .ends = .{ @max(a, b), @min(a, b) }, .thirds = thirds, .err = sum(err) };
}

/// The two colours that suit these steps best, if they tell
fn refined(v: *const Colours, thirds: Floats) ?[2][3]f32 {
    const a = thirds * all(1.0 / 3.0);
    const b = all(1) - a;
    const aa = sum(a * a);
    const ab = sum(a * b);
    const bb = sum(b * b);
    const det = aa * bb - ab * ab;
    if (det < 0.01) return null;
    var out: [2][3]f32 = undefined;
    for (0..3) |k| {
        const ap = sum(v[k] * a);
        const bp = sum(v[k] * b);
        out[0][k] = (ap * bb - bp * ab) / det;
        out[1][k] = (bp * aa - ap * ab) / det;
    }
    return out;
}

fn packed565(v: [3]f32) u16 {
    const n = struct {
        fn n(x: f32, most: f32) u16 {
            return @intFromFloat(@min(@max(x, 0), 255) * (most / 255) + 0.5);
        }
    }.n;
    return n(v[0], 31) << 11 | n(v[1], 63) << 5 | n(v[2], 31);
}

fn unpacked(p: u16) [3]f32 {
    const r = p >> 11;
    const g = p >> 5 & 63;
    const b = p & 31;
    return .{ @floatFromInt(r << 3 | r >> 2), @floatFromInt(g << 2 | g >> 4), @floatFromInt(b << 3 | b >> 2) };
}

// ---- alpha -----------------------------------------------------------------

/// The largest and the smallest exactly, and six steps between
fn alphas(a: Ints) [8]u8 {
    const low = @reduce(.Min, a);
    const high = @reduce(.Max, a);
    var bits: u64 = high | low << 8;
    if (low < high) {
        // 0: the largest, 7: the smallest, which has the code 1
        const down = @as(Floats, @floatFromInt(@as(@Vector(16, i32), @bitCast(@as(Ints, @splat(high)) - a)))) * all(7 / @as(f32, @floatFromInt(high - low))) + all(0.5);
        const steps: [16]i32 = @as(@Vector(16, i32), @intFromFloat(down));
        const codes = [8]u64{ 0, 2, 3, 4, 5, 6, 7, 1 };
        for (steps, 0..) |step, i| bits |= codes[cast(usize, step)] << @intCast(16 + 3 * i);
    }
    return @bitCast(std.mem.nativeToLittle(u64, bits));
}

// ---- tests -----------------------------------------------------------------

const Vec = @Vector(3, f32);

/// What a card makes of a block
fn decoded(in: []const u8, alpha: bool) Block {
    var out: Block = undefined;
    const col = in[in.len - 8 ..];
    const a = std.mem.readInt(u16, col[0..2], .little);
    const b = std.mem.readInt(u16, col[2..4], .little);
    const steps = std.mem.readInt(u32, col[4..8], .little);
    for (&out, 0..) |*p, i| {
        const step = (steps >> @intCast(2 * i)) & 3;
        const from: Vec = unpacked(a);
        const to: Vec = unpacked(b);
        // BC3 has no holes, BC1 has if the first isn't the larger
        const holes = !alpha and a <= b;
        const v: Vec = if (step == 0) from else if (step == 1) to else if (!holes) from * @as(Vec, @splat(share[step])) + to * @as(Vec, @splat(1 - share[step])) else if (step == 2) (from + to) / @as(Vec, @splat(2)) else @splat(0);
        const n: [3]u8 = @as(@Vector(3, u8), @intFromFloat(v + @as(Vec, @splat(0.5))));
        p[0..3].* = n;
        p[3] = if (holes and step == 3) 0 else 255;
    }
    if (alpha) {
        const bits = std.mem.readInt(u64, in[0..8], .little);
        const x: u32 = @truncate(bits & 255);
        const y: u32 = @truncate(bits >> 8 & 255);
        for (&out, 0..) |*p, i| {
            const code: u32 = @truncate(bits >> @intCast(16 + 3 * i) & 7);
            p[3] = cast(u8, if (code == 0) x else if (code == 1) y else if (y < x) ((8 - code) * x + (code - 1) * y + 3) / 7 else if (code == 6) 0 else if (code == 7) 255 else ((6 - code) * x + (code - 1) * y + 2) / 5);
        }
    }
    return out;
}

const testing = std.testing;

fn worst(a: Block, b: Block, channels: usize) u32 {
    var most: u32 = 0;
    for (a, b) |p, q| for (0..channels) |k| {
        most = @max(most, @max(p[k], q[k]) - @min(p[k], q[k]));
    };
    return most;
}

test "one colour stays within what 5, 6 and 5 bits can say, with no holes" {
    for (0..256) |n| for ([_]bool{ false, true }) |alpha| {
        const p = Pixel{ cast(u8, n), cast(u8, 255 - n), cast(u8, n ^ 85), if (alpha) cast(u8, n) else 255 };
        const block: Block = @splat(p);
        var out: [16]u8 = undefined;
        const to = out[0..bytesOf(alpha)];
        encode(to, @ptrCast(&block), 4, 4, alpha);
        const got = decoded(to, alpha);
        try testing.expect(worst(got, block, 3) <= 4);
        for (got) |q| try testing.expectEqual(p[3], q[3]);
    };
}

test "any block without alpha is solid" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    for (0..20000) |round| {
        var block: Block = undefined;
        const base = r.int(Pixel4);
        for (&block) |*p| for (p, 0..) |*x, k| {
            x.* = if (round % 3 == 0) r.int(u8) else @as([4]u8, @bitCast(base))[k] +| r.uintLessThan(u8, cast(u8, 1 + round % 40));
        };
        var out: [8]u8 = undefined;
        encode(&out, @ptrCast(&block), 4, 4, false);
        for (decoded(&out, false)) |q| try testing.expectEqual(@as(u8, 255), q[3]);
    }
}

const Pixel4 = u32;

test "a slope between two colours is close" {
    var block: Block = undefined;
    for (&block, 0..) |*p, i| p.* = .{ cast(u8, 40 + 3 * i), cast(u8, 90 + 2 * i), cast(u8, 200 - 4 * i), cast(u8, 17 * i) };
    var out: [16]u8 = undefined;
    encode(&out, @ptrCast(&block), 4, 4, true);
    const got = decoded(&out, true);
    try testing.expect(worst(got, block, 3) <= 14);
    for (got, block) |q, p| try testing.expect(@max(p[3], q[3]) - @min(p[3], q[3]) <= 19);
    try testing.expectEqual(@as(u8, 0), got[0][3]);
    try testing.expectEqual(@as(u8, 255), got[15][3]);
}

test "alpha of all or nothing is exact" {
    var prng = std.Random.DefaultPrng.init(2);
    const r = prng.random();
    for (0..2000) |_| {
        var block: Block = undefined;
        for (&block) |*p| p.* = .{ 1, 2, 3, if (r.boolean()) 255 else 0 };
        var out: [16]u8 = undefined;
        encode(&out, @ptrCast(&block), 4, 4, true);
        for (decoded(&out, true), block) |q, p| try testing.expectEqual(p[3], q[3]);
    }
}

test "the small levels, and nothing written past the end" {
    var pixels: [8 * 8]Pixel = undefined;
    for (&pixels, 0..) |*p, i| p.* = .{ cast(u8, i), 100, 7, 255 };
    for ([_][2]usize{ .{ 1, 1 }, .{ 2, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 8, 2 }, .{ 1, 8 }, .{ 8, 8 }, .{ 4, 8 } }) |s| for ([_]bool{ false, true }) |alpha| {
        var out: [65]u8 = @splat(0xAA);
        const n = size(s[0], s[1], alpha);
        if (64 < n) return error.TooLarge;
        encode(out[0..n], @ptrCast(&pixels), s[0], s[1], alpha);
        try testing.expectEqual(@as(u8, 0xAA), out[n]);
    };
    try testing.expectEqual(@as(usize, 8), size(1, 1, false));
    try testing.expectEqual(@as(usize, 1024 * 1024), size(1024, 1024, true));
    try testing.expect(fits(256, 64) and !fits(432, 266) and !fits(256, 32) and !fits(0, 0));
    try testing.expectEqual(@as(u32, 5), levels(1024, 64)); // 1024x64 to 64x4
}

test "a large picture, which threads share, is the same as its blocks one by one" {
    const w = 512;
    const h = 256;
    const pixels = try testing.allocator.alloc(Pixel, w * h);
    defer testing.allocator.free(pixels);
    var prng = std.Random.DefaultPrng.init(3);
    prng.random().bytes(std.mem.sliceAsBytes(pixels));
    for ([_]bool{ false, true }) |alpha| {
        const out = try testing.allocator.alloc(u8, size(w, h, alpha));
        defer testing.allocator.free(out);
        encode(out, @ptrCast(pixels.ptr), w, h, alpha);
        const n = bytesOf(alpha);
        for (0..w * h / 16) |i| {
            var block: Block = undefined;
            for (&block, 0..) |*p, k| p.* = pixels[(i / (w / 4) * 4 + k / 4) * w + i % (w / 4) * 4 + k % 4];
            var one: [16]u8 = undefined;
            encode(one[0..n], @ptrCast(&block), 4, 4, alpha);
            try testing.expectEqualSlices(u8, one[0..n], out[i * n ..][0..n]);
        }
    }
}
