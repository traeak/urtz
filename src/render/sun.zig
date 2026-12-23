//! Where the sun is in the picture of a map's sky, for r_sunShafts.  Many maps
//! say it's somewhere else (q3map_sun, which their light comes from), or don't
//! say.  It can be the moon, too.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const Vec3 = [3]f32;

/// Of a side's picture, how bright `size` by `size` parts of it are, and the
/// brightest pixel of each (image.zig); false if there is none
extern fn R_ImageBrightness(name: [*:0]const u8, size: c_int, out: [*]f32, peaks: [*]f32) bool;

/// Parts of a picture in each direction: three degrees each
const size = 32;
/// Right, left, back, front, up: the sun isn't below
const side_count = 5;
const Side = [size * size]f32;
const count = side_count * size * size;

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn unit(v: Vec3) Vec3 {
    const length = @sqrt(dot(v, v));
    return .{ v[0] / length, v[1] / length, v[2] / length };
}

/// Which way the middle of a part of a side is (sky.zig's box)
fn direction(side: usize, column: usize, row: usize) Vec3 {
    const axes = [side_count][3]i8{ .{ 3, -1, 2 }, .{ -3, 1, 2 }, .{ 1, 3, 2 }, .{ -1, -3, 2 }, .{ -2, -1, 3 } };
    const b: Vec3 = .{ middle(column), -middle(row), 1 };
    var v: Vec3 = undefined;
    for (&v, axes[side]) |*x, axis| x.* = if (axis < 0) -b[@abs(axis) - 1] else b[@abs(axis) - 1];
    return unit(v);
}

fn middle(i: usize) f32 {
    return (cast(f32, i) + 0.5) * 2 / size - 1;
}

fn degrees(comptime x: comptime_float) f32 {
    return @cos(x * std.math.pi / 180.0);
}

/// The spot above the horizon, of about ten degrees, that is brighter than the
/// sky at some distance around it by the most, if it is by much: a bright
/// horizon isn't
pub fn find(sides: *const [side_count]Side, peaks: *const [side_count]Side) ?Vec3 {
    var ways: [count]Vec3 = undefined;
    for (&ways, 0..) |*way, i| way.* = direction(i / (size * size), i % size, i / size % size);
    const bright: *const [count]f32 = @ptrCast(sides);

    var most: f32 = 0;
    for (ways, bright) |way, b| {
        if (0 < way[2]) most = @max(most, b);
    }
    var near: Vec3 = undefined;
    var around: f32 = 0;
    var best: f32 = 0.15;
    for (ways, bright) |way, b| {
        // the middle of the spot is one of its brighter parts, and lower than
        // ten degrees there are buildings, too
        if (way[2] < @sin(10 * std.math.pi / 180.0) or b < most * 0.8) continue;
        const spot = mean(&ways, bright, way, degrees(5), 2) orelse continue;
        if (spot <= best) continue;
        const other = mean(&ways, bright, way, degrees(35), degrees(20)) orelse continue;
        if (spot - other <= best) continue;
        best = spot - other;
        around = other;
        near = way;
    }
    if (best == 0.15 or best + around - beside(&ways, bright, near) < 0.1) return null;

    // The sun is the middle of what is brightest there.  The glow around it can
    // be nearly as bright, and be cut off by trees and hills, so that its own
    // middle is far above a low sun.
    const pixels: *const [count]f32 = @ptrCast(peaks);
    var top: f32 = 0;
    for (ways, pixels) |way, p| {
        if (low <= way[2] and degrees(20) < dot(way, near)) top = @max(top, p);
    }
    var sum: Vec3 = .{ 0, 0, 0 };
    for (ways, pixels) |way, p| {
        const over = p - (top - 0.03);
        if (way[2] < low or dot(way, near) <= degrees(20) or over <= 0) continue;
        for (&sum, way) |*x, w| x.* += w * over * over;
    }
    return unit(sum);
}

/// The sun can be this low: three degrees
const low = @sin(3 * std.math.pi / 180.0);

/// How bright the sky is around `at`, from the cosine `least` to below `most`
fn mean(ways: *const [count]Vec3, bright: *const [count]f32, at: Vec3, least: f32, most: f32) ?f32 {
    var sum: f32 = 0;
    var n: f32 = 0;
    for (ways, bright) |way, b| {
        const cosine = dot(way, at);
        if (way[2] <= 0 or cosine < least or most <= cosine) continue;
        sum += b;
        n += 1;
    }
    return if (n == 0) null else sum / n;
}

/// How bright the sky is 25 degrees to the left and to the right of `at`, the
/// darker of them: as bright as there, if it's part of a bright horizon
fn beside(ways: *const [count]Vec3, bright: *const [count]f32, at: Vec3) f32 {
    const flat = @sqrt(at[0] * at[0] + at[1] * at[1]);
    const left: Vec3 = if (flat < 0.001) .{ 1, 0, 0 } else .{ -at[1] / flat, at[0] / flat, 0 };
    var least: f32 = 1;
    for ([2]f32{ -1, 1 }) |sign| {
        var to: Vec3 = undefined;
        for (&to, at, left) |*x, a, l| x.* = a * degrees(25) + sign * l * @sin(25 * std.math.pi / 180.0);
        least = @min(least, mean(ways, bright, to, degrees(5), 2) orelse 0);
    }
    return least;
}

/// The map is loaded: sets tr.sunSeen, all 0 without a sun
pub export fn R_FindSun() void {
    const tr = &c.tr;
    tr.sunSeen = .{ 0, 0, 0 };
    if (tr.world == null) return;
    const world = tr.world;
    var last: ?*c.shader_t = null;
    for (world.*.surfaces[0..cast(usize, @max(world.*.numsurfaces, 0))]) |*surface| {
        const shader = surface.shader;
        if (shader == null or shader.*.isSky == 0 or shader == last) continue;
        last = shader;
        if (inSky(shader)) |sun| {
            tr.sunSeen = sun;
            c.ri.Printf.?(c.PRINT_DEVELOPER, "the sun is seen at %g %g %g\n", sun[0], sun[1], sun[2]);
            return;
        }
    }
}

fn inSky(shader: *const c.shader_t) ?Vec3 {
    var sides: [side_count]Side = undefined;
    var peaks: [side_count]Side = undefined;
    for (&sides, &peaks, [side_count]usize{ 0, 2, 1, 3, 4 }) |*side, *peak, picture| {
        const image = shader.sky.outerbox[picture];
        if (image == null or image == c.tr.defaultImage or !R_ImageBrightness(@ptrCast(&image.*.imgName), size, side, peak)) {
            if (picture != 4) return null;
            side.* = @splat(0); // some skies have nothing above
            peak.* = @splat(0);
        }
    }
    return find(&sides, &peaks);
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

/// A grey sky with something of `radius` degrees that is brighter
fn testSky(at: Vec3, radius: f32, grey: f32, bright: f32) [side_count]Side {
    var sides: [side_count]Side = undefined;
    for (&sides, 0..) |*side, s| for (side, 0..) |*b, i| {
        const far = std.math.radiansToDegrees(std.math.acos(@min(dot(direction(s, i % size, i / size), at), 1)));
        b.* = if (far < radius) bright else grey;
    };
    return sides;
}

/// With the parts all of one brightness
fn findIn(sides: *const [side_count]Side) ?Vec3 {
    return find(sides, sides);
}

test "a low sun under its own glow, which trees cut off" {
    const at: Vec3 = .{ @cos(12.0 * std.math.pi / 180.0), 0, @sin(12.0 * std.math.pi / 180.0) };
    var sides: [side_count]Side = undefined;
    var peaks: [side_count]Side = undefined;
    for (&sides, &peaks, 0..) |*side, *peak, s| for (side, peak, 0..) |*b, *p, i| {
        const way = direction(s, i % size, i / size);
        const far = std.math.radiansToDegrees(std.math.acos(@min(dot(way, at), 1)));
        b.* = if (way[2] < @sin(10.0 * std.math.pi / 180.0)) 0.1 else if (far < 20) 0.95 else 0.4;
        p.* = if (far < 4) 0.99 else b.*;
    };
    const sun = find(&sides, &peaks) orelse return error.NoSun;
    try testing.expect(degrees(3) < dot(sun, at));
}

test "the sun is found wherever it is" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    for (0..60) |_| {
        const up = 0.25 + 0.75 * r.float(f32);
        const a = r.float(f32) * 2 * std.math.pi;
        const flat = @sqrt(1 - up * up);
        const at: Vec3 = .{ flat * @cos(a), flat * @sin(a), up };
        const sky = testSky(at, 6, 0.4, 0.95);
        const sun = findIn(&sky) orelse return error.NoSun;
        try testing.expect(degrees(2.5) < dot(sun, at));
    }
}

test "no sun: an even sky, black, hardly brighter, something below, a bright horizon" {
    try testing.expect(findIn(&testSky(.{ 0, 0, 1 }, 6, 0.5, 0.5)) == null);
    try testing.expect(findIn(&testSky(.{ 0, 0, 1 }, 6, 0, 0)) == null);
    try testing.expect(findIn(&testSky(.{ 0, 0, 1 }, 6, 0.5, 0.6)) == null);
    try testing.expect(findIn(&testSky(.{ 0.8, 0, -0.6 }, 6, 0.4, 1)) == null);
    try testing.expect(findIn(&testSky(.{ 0.995, 0, 0.1 }, 3, 0.4, 1)) == null); // a building
    // brighter all around, as far as 8 degrees up
    var sides: [side_count]Side = undefined;
    for (&sides, 0..) |*side, s| for (side, 0..) |*b, i| {
        b.* = if (direction(s, i % size, i / size)[2] < @sin(8 * std.math.pi / 180.0)) 0.7 else 0.4;
    };
    try testing.expect(findIn(&sides) == null);
    // and with a sun above it
    const sun = testSky(.{ 0.8, 0, 0.6 }, 6, 0, 1);
    for (&sides, sun) |*side, with| for (side, with) |*b, w| {
        b.* = @max(b.*, w);
    };
    try testing.expect(degrees(3) < dot(findIn(&sides) orelse return error.NoSun, .{ 0.8, 0, 0.6 }));
}

test "the sides are where sky.zig draws them" {
    // the middle of each: right is +x, left -x, back +y, front -y
    const half = size / 2;
    for ([side_count]Vec3{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 } }, 0..) |want, side|
        try testing.expect(0.99 < dot(direction(side, half, half), want));
    // the first row is the upper one
    try testing.expect(0.5 < direction(0, half, 0)[2]);
    try testing.expect(direction(0, half, size - 1)[2] < -0.5);
}
