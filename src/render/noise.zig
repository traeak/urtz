//! The noise that shaders move vertexes and change colours with: random
//! values at the whole numbers of four dimensions, smooth between them.
//! Replaces code/renderer/tr_noise.c, which stays in the tree as the reference
//! of marks_test.zig and shade_test.zig.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const size = 256;
var values: [size]f32 = @splat(0);
var perm: [size]u8 = @splat(0);

/// C's (int) as x86 does it: what doesn't fit, and NaN, is the lowest int.
fn toInt(x: f32) i32 {
    return if (-2147483648.0 <= x and x < 2147483648.0) cast(i32, x) else std.math.minInt(i32);
}

/// From 0 to 1, the next of the C library's (which differ: so does the noise)
fn random() f32 {
    return cast(f32, c.rand()) / cast(f32, c.RAND_MAX);
}

pub export fn R_NoiseInit() void {
    c.srand(1001);
    for (&values, &perm) |*value, *p| {
        value.* = random() * 2.0 - 1.0;
        p.* = cast(u8, random() * 255);
    }
}

fn valueAt(x: i32, y: i32, z: i32, t: i32) f32 {
    var i: u8 = 0;
    for ([_]i32{ t, z, y, x }) |n| i = perm[@as(u8, @truncate(@as(u32, @bitCast(n)))) +% i];
    return values[i];
}

fn lerp(a: f32, b: f32, w: f32) f32 {
    return a * (1.0 - w) + b * w;
}

pub export fn R_NoiseGet4f(x: f32, y: f32, z: f32, t: f32) f32 {
    var i: [4]i32 = undefined;
    var f: [4]f32 = undefined;
    for ([_]f32{ x, y, z, t }, &i, &f) |v, *whole, *part| {
        whole.* = toInt(@floor(v));
        part.* = v - cast(f32, whole.*);
    }
    var in_time: [2]f32 = undefined;
    for (&in_time, [_]i32{ i[3], i[3] +% 1 }) |*value, it| {
        var in_z: [2]f32 = undefined;
        for (&in_z, [_]i32{ i[2], i[2] +% 1 }) |*v, iz| v.* = lerp(
            lerp(valueAt(i[0], i[1], iz, it), valueAt(i[0] +% 1, i[1], iz, it), f[0]),
            lerp(valueAt(i[0], i[1] +% 1, iz, it), valueAt(i[0] +% 1, i[1] +% 1, iz, it), f[0]),
            f[1],
        );
        value.* = lerp(in_z[0], in_z[1], f[2]);
    }
    return lerp(in_time[0], in_time[1], f[3]);
}
