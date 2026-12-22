//! The vector, angle, plane and bounds math everything shares, in Zig (port of
//! code/qcommon/q_math.c), with its tables: the 162 directions a byte names,
//! and the colours.
//!
//! The same as the C to the bit, which src/qcommon/q_math_test.zig checks:
//! float where the C is float, double where it is double, the C library's
//! sin, cos and atan2, and everything done in its order, since callers pass
//! the same vector in and out.  The C must be built with -ffp-contract=off
//! for that: without it a compiler for a CPU with fused multiply-add uses it
//! where it likes, and the last bit depends on the build.  Zig never fuses.
//!
//! With these bugs fixed the same way in the C:
//!  - AngleSubtract took 360 off again and again: for ever when that no
//!    longer changes the number (infinity, or past about 2^33), long before.
//!    Past 1024 turns it takes them all off at once now.
//!  - Q_log2 never came back from a number below 0; 0 now.
//!  - Floats no int holds, and NaN, were turned into ints (AngleMod,
//!    AngleNormalize360, ColorBytes3 and 4): INT_MIN everywhere now, as x86
//!    had it.  ColorBytes3 left the fourth byte unset; 0 now.
//!
//! ProjectPointOnPlane's assert, of a normal that isn't 0, is left out: it
//! only was there in debug builds; others gave NaN, as this does.
const std = @import("std");
const cast = @import("cast").cast;

extern fn sin(x: f64) f64;
extern fn cos(x: f64) f64;
extern fn atan2(y: f64, x: f64) f64;

const pi: f64 = std.math.pi;
const V = [*c]f32;
const Cv = [*c]const f32;
const Axis = [*c][3]f32;

const pitch = 0;
const yaw = 1;
const roll = 2;

pub const Plane = extern struct {
    normal: [3]f32,
    dist: f32,
    /// 0, 1, 2: along an axis; 3: not
    type: u8,
    /// which of the normal's parts are below 0
    signbits: u8,
    pad: [2]u8,
};

// ---- tables --------------------------------------------------------------

export var vec3_origin: [3]f32 = .{ 0, 0, 0 };
export var axisDefault: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

export var colorBlack: [4]f32 = .{ 0, 0, 0, 1 };
export var colorRed: [4]f32 = .{ 1, 0, 0, 1 };
export var colorGreen: [4]f32 = .{ 0, 1, 0, 1 };
export var colorBlue: [4]f32 = .{ 0, 0, 1, 1 };
export var colorYellow: [4]f32 = .{ 1, 1, 0, 1 };
export var colorMagenta: [4]f32 = .{ 1, 0, 1, 1 };
export var colorCyan: [4]f32 = .{ 0, 1, 1, 1 };
export var colorWhite: [4]f32 = .{ 1, 1, 1, 1 };
export var colorLtGrey: [4]f32 = .{ 0.75, 0.75, 0.75, 1 };
export var colorMdGrey: [4]f32 = .{ 0.5, 0.5, 0.5, 1 };
export var colorDkGrey: [4]f32 = .{ 0.25, 0.25, 0.25, 1 };

/// What ^0 to ^9 are
export var g_color_table: [10][4]f32 = .{
    .{ 0.0, 0.0, 0.0, 1.0 },
    .{ 1.0, 0.0, 0.0, 1.0 },
    .{ 0.0, 1.0, 0.0, 1.0 },
    .{ 1.0, 1.0, 0.0, 1.0 },
    .{ 0.0, 0.5, 1.0, 1.0 }, // tuned for the console's background
    .{ 0.0, 1.0, 1.0, 1.0 },
    .{ 1.0, 0.0, 1.0, 1.0 },
    .{ 1.0, 1.0, 1.0, 1.0 },
    .{ 0.88, 0.31, 0.13, 1.0 },
    .{ 0.29, 0.30, 0.19, 1.0 },
};

export var bytedirs: [162][3]f32 = .{
    .{ -0.525731, 0.000000, 0.850651 },
    .{ -0.442863, 0.238856, 0.864188 },
    .{ -0.295242, 0.000000, 0.955423 },
    .{ -0.309017, 0.500000, 0.809017 },
    .{ -0.162460, 0.262866, 0.951056 },
    .{ 0.000000, 0.000000, 1.000000 },
    .{ 0.000000, 0.850651, 0.525731 },
    .{ -0.147621, 0.716567, 0.681718 },
    .{ 0.147621, 0.716567, 0.681718 },
    .{ 0.000000, 0.525731, 0.850651 },
    .{ 0.309017, 0.500000, 0.809017 },
    .{ 0.525731, 0.000000, 0.850651 },
    .{ 0.295242, 0.000000, 0.955423 },
    .{ 0.442863, 0.238856, 0.864188 },
    .{ 0.162460, 0.262866, 0.951056 },
    .{ -0.681718, 0.147621, 0.716567 },
    .{ -0.809017, 0.309017, 0.500000 },
    .{ -0.587785, 0.425325, 0.688191 },
    .{ -0.850651, 0.525731, 0.000000 },
    .{ -0.864188, 0.442863, 0.238856 },
    .{ -0.716567, 0.681718, 0.147621 },
    .{ -0.688191, 0.587785, 0.425325 },
    .{ -0.500000, 0.809017, 0.309017 },
    .{ -0.238856, 0.864188, 0.442863 },
    .{ -0.425325, 0.688191, 0.587785 },
    .{ -0.716567, 0.681718, -0.147621 },
    .{ -0.500000, 0.809017, -0.309017 },
    .{ -0.525731, 0.850651, 0.000000 },
    .{ 0.000000, 0.850651, -0.525731 },
    .{ -0.238856, 0.864188, -0.442863 },
    .{ 0.000000, 0.955423, -0.295242 },
    .{ -0.262866, 0.951056, -0.162460 },
    .{ 0.000000, 1.000000, 0.000000 },
    .{ 0.000000, 0.955423, 0.295242 },
    .{ -0.262866, 0.951056, 0.162460 },
    .{ 0.238856, 0.864188, 0.442863 },
    .{ 0.262866, 0.951056, 0.162460 },
    .{ 0.500000, 0.809017, 0.309017 },
    .{ 0.238856, 0.864188, -0.442863 },
    .{ 0.262866, 0.951056, -0.162460 },
    .{ 0.500000, 0.809017, -0.309017 },
    .{ 0.850651, 0.525731, 0.000000 },
    .{ 0.716567, 0.681718, 0.147621 },
    .{ 0.716567, 0.681718, -0.147621 },
    .{ 0.525731, 0.850651, 0.000000 },
    .{ 0.425325, 0.688191, 0.587785 },
    .{ 0.864188, 0.442863, 0.238856 },
    .{ 0.688191, 0.587785, 0.425325 },
    .{ 0.809017, 0.309017, 0.500000 },
    .{ 0.681718, 0.147621, 0.716567 },
    .{ 0.587785, 0.425325, 0.688191 },
    .{ 0.955423, 0.295242, 0.000000 },
    .{ 1.000000, 0.000000, 0.000000 },
    .{ 0.951056, 0.162460, 0.262866 },
    .{ 0.850651, -0.525731, 0.000000 },
    .{ 0.955423, -0.295242, 0.000000 },
    .{ 0.864188, -0.442863, 0.238856 },
    .{ 0.951056, -0.162460, 0.262866 },
    .{ 0.809017, -0.309017, 0.500000 },
    .{ 0.681718, -0.147621, 0.716567 },
    .{ 0.850651, 0.000000, 0.525731 },
    .{ 0.864188, 0.442863, -0.238856 },
    .{ 0.809017, 0.309017, -0.500000 },
    .{ 0.951056, 0.162460, -0.262866 },
    .{ 0.525731, 0.000000, -0.850651 },
    .{ 0.681718, 0.147621, -0.716567 },
    .{ 0.681718, -0.147621, -0.716567 },
    .{ 0.850651, 0.000000, -0.525731 },
    .{ 0.809017, -0.309017, -0.500000 },
    .{ 0.864188, -0.442863, -0.238856 },
    .{ 0.951056, -0.162460, -0.262866 },
    .{ 0.147621, 0.716567, -0.681718 },
    .{ 0.309017, 0.500000, -0.809017 },
    .{ 0.425325, 0.688191, -0.587785 },
    .{ 0.442863, 0.238856, -0.864188 },
    .{ 0.587785, 0.425325, -0.688191 },
    .{ 0.688191, 0.587785, -0.425325 },
    .{ -0.147621, 0.716567, -0.681718 },
    .{ -0.309017, 0.500000, -0.809017 },
    .{ 0.000000, 0.525731, -0.850651 },
    .{ -0.525731, 0.000000, -0.850651 },
    .{ -0.442863, 0.238856, -0.864188 },
    .{ -0.295242, 0.000000, -0.955423 },
    .{ -0.162460, 0.262866, -0.951056 },
    .{ 0.000000, 0.000000, -1.000000 },
    .{ 0.295242, 0.000000, -0.955423 },
    .{ 0.162460, 0.262866, -0.951056 },
    .{ -0.442863, -0.238856, -0.864188 },
    .{ -0.309017, -0.500000, -0.809017 },
    .{ -0.162460, -0.262866, -0.951056 },
    .{ 0.000000, -0.850651, -0.525731 },
    .{ -0.147621, -0.716567, -0.681718 },
    .{ 0.147621, -0.716567, -0.681718 },
    .{ 0.000000, -0.525731, -0.850651 },
    .{ 0.309017, -0.500000, -0.809017 },
    .{ 0.442863, -0.238856, -0.864188 },
    .{ 0.162460, -0.262866, -0.951056 },
    .{ 0.238856, -0.864188, -0.442863 },
    .{ 0.500000, -0.809017, -0.309017 },
    .{ 0.425325, -0.688191, -0.587785 },
    .{ 0.716567, -0.681718, -0.147621 },
    .{ 0.688191, -0.587785, -0.425325 },
    .{ 0.587785, -0.425325, -0.688191 },
    .{ 0.000000, -0.955423, -0.295242 },
    .{ 0.000000, -1.000000, 0.000000 },
    .{ 0.262866, -0.951056, -0.162460 },
    .{ 0.000000, -0.850651, 0.525731 },
    .{ 0.000000, -0.955423, 0.295242 },
    .{ 0.238856, -0.864188, 0.442863 },
    .{ 0.262866, -0.951056, 0.162460 },
    .{ 0.500000, -0.809017, 0.309017 },
    .{ 0.716567, -0.681718, 0.147621 },
    .{ 0.525731, -0.850651, 0.000000 },
    .{ -0.238856, -0.864188, -0.442863 },
    .{ -0.500000, -0.809017, -0.309017 },
    .{ -0.262866, -0.951056, -0.162460 },
    .{ -0.850651, -0.525731, 0.000000 },
    .{ -0.716567, -0.681718, -0.147621 },
    .{ -0.716567, -0.681718, 0.147621 },
    .{ -0.525731, -0.850651, 0.000000 },
    .{ -0.500000, -0.809017, 0.309017 },
    .{ -0.238856, -0.864188, 0.442863 },
    .{ -0.262866, -0.951056, 0.162460 },
    .{ -0.864188, -0.442863, 0.238856 },
    .{ -0.809017, -0.309017, 0.500000 },
    .{ -0.688191, -0.587785, 0.425325 },
    .{ -0.681718, -0.147621, 0.716567 },
    .{ -0.442863, -0.238856, 0.864188 },
    .{ -0.587785, -0.425325, 0.688191 },
    .{ -0.309017, -0.500000, 0.809017 },
    .{ -0.147621, -0.716567, 0.681718 },
    .{ -0.425325, -0.688191, 0.587785 },
    .{ -0.162460, -0.262866, 0.951056 },
    .{ 0.442863, -0.238856, 0.864188 },
    .{ 0.162460, -0.262866, 0.951056 },
    .{ 0.309017, -0.500000, 0.809017 },
    .{ 0.147621, -0.716567, 0.681718 },
    .{ 0.000000, -0.525731, 0.850651 },
    .{ 0.425325, -0.688191, 0.587785 },
    .{ 0.587785, -0.425325, 0.688191 },
    .{ 0.688191, -0.587785, 0.425325 },
    .{ -0.955423, 0.295242, 0.000000 },
    .{ -0.951056, 0.162460, 0.262866 },
    .{ -1.000000, 0.000000, 0.000000 },
    .{ -0.850651, 0.000000, 0.525731 },
    .{ -0.955423, -0.295242, 0.000000 },
    .{ -0.951056, -0.162460, 0.262866 },
    .{ -0.864188, 0.442863, -0.238856 },
    .{ -0.951056, 0.162460, -0.262866 },
    .{ -0.809017, 0.309017, -0.500000 },
    .{ -0.864188, -0.442863, -0.238856 },
    .{ -0.951056, -0.162460, -0.262866 },
    .{ -0.809017, -0.309017, -0.500000 },
    .{ -0.681718, 0.147621, -0.716567 },
    .{ -0.681718, -0.147621, -0.716567 },
    .{ -0.850651, 0.000000, -0.525731 },
    .{ -0.688191, 0.587785, -0.425325 },
    .{ -0.587785, 0.425325, -0.688191 },
    .{ -0.425325, 0.688191, -0.587785 },
    .{ -0.425325, -0.688191, -0.587785 },
    .{ -0.587785, -0.425325, -0.688191 },
    .{ -0.688191, -0.587785, -0.425325 },
};

// ---- helpers -------------------------------------------------------------

fn dot(a: Cv, b: Cv) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// One part after the other, as the C, for when out is also an input
fn cross(a: Cv, b: Cv, out: V) void {
    out[0] = a[1] * b[2] - a[2] * b[1];
    out[1] = a[2] * b[0] - a[0] * b[2];
    out[2] = a[0] * b[1] - a[1] * b[0];
}

fn copy(in: Cv, out: V) void {
    out[0] = in[0];
    out[1] = in[1];
    out[2] = in[2];
}

fn sub(a: Cv, b: Cv, out: V) void {
    out[0] = a[0] - b[0];
    out[1] = a[1] - b[1];
    out[2] = a[2] - b[2];
}

fn clear(out: V) void {
    out[0] = 0;
    out[1] = 0;
    out[2] = 0;
}

/// Truncated; INT_MIN for what no int holds and NaN, as x86 does
fn toInt(f: f64) i32 {
    if (-2147483649.0 < f and f < 2147483648.0) return cast(i32, f);
    return std.math.minInt(i32);
}

fn lowByte(f: f32) u8 {
    return @truncate(@as(u32, @bitCast(toInt(f))));
}

// ---- random numbers, small ints ------------------------------------------

export fn Q_rand(seed: *c_int) c_int {
    seed.* = 69069 *% seed.* +% 1;
    return seed.*;
}

export fn Q_random(seed: *c_int) f32 {
    return cast(f32, Q_rand(seed) & 0xffff) / 0x10000;
}

export fn Q_crandom(seed: *c_int) f32 {
    return cast(f32, 2.0 * (@as(f64, Q_random(seed)) - 0.5));
}

export fn ClampChar(i: c_int) i8 {
    return cast(i8, std.math.clamp(i, -128, 127));
}

export fn ClampShort(i: c_int) c_short {
    return cast(c_short, std.math.clamp(i, -32768, 32767));
}

export fn Q_log2(val: c_int) c_int {
    var v = val >> 1;
    var answer: c_int = 0;
    while (0 < v) : (v >>= 1) answer += 1;
    return answer;
}

export fn Q_isnan(x: f32) c_int {
    return @intFromBool(x != x);
}

export fn Q_rsqrt(number: f32) f32 {
    const i: i32 = 0x5f3759df -% (@as(i32, @bitCast(number)) >> 1);
    const y: f32 = @bitCast(i);
    return y * (1.5 - (number * 0.5 * y * y)); // one step of Newton's
}

export fn Q_fabs(f: f32) f32 {
    return @abs(f);
}

// ---- directions and colours in bytes -------------------------------------

/// The nearest of the directions; not cheap
export fn DirToByte(dir: Cv) c_int {
    if (dir == null) return 0;
    var bestd: f32 = 0;
    var best: c_int = 0;
    for (&bytedirs, 0..) |*b, i| {
        const d = dot(dir, b);
        if (bestd < d) {
            bestd = d;
            best = cast(c_int, i);
        }
    }
    return best;
}

export fn ByteToDir(b: c_int, dir: V) void {
    if (b < 0 or bytedirs.len <= b) return copy(&vec3_origin, dir);
    copy(&bytedirs[cast(usize, b)], dir);
}

/// The bytes in memory's order
export fn ColorBytes3(r: f32, g: f32, b: f32) c_uint {
    return @bitCast([4]u8{ lowByte(r * 255), lowByte(g * 255), lowByte(b * 255), 0 });
}

export fn ColorBytes4(r: f32, g: f32, b: f32, a: f32) c_uint {
    return @bitCast([4]u8{ lowByte(r * 255), lowByte(g * 255), lowByte(b * 255), lowByte(a * 255) });
}

/// Scaled so the largest part is 1; what it was
export fn NormalizeColor(in: Cv, out: V) f32 {
    var max = in[0];
    if (max < in[1]) max = in[1];
    if (max < in[2]) max = in[2];
    if (max == 0) {
        clear(out);
    } else {
        out[0] = in[0] / max;
        out[1] = in[1] / max;
        out[2] = in[2] / max;
    }
    return max;
}

// ---- planes --------------------------------------------------------------

/// False if the triangle has no area; the normal points out of the side it
/// is seen clockwise from
export fn PlaneFromPoints(plane: V, a: Cv, b: Cv, c: Cv) c_int {
    var d1: [3]f32 = undefined;
    var d2: [3]f32 = undefined;
    sub(b, a, &d1);
    sub(c, a, &d2);
    cross(&d2, &d1, plane);
    if (VectorNormalize(plane) == 0) return 0;
    plane[3] = dot(a, plane);
    return 1;
}

export fn ProjectPointOnPlane(dst: V, p: Cv, normal: Cv) void {
    const inv_denom = 1.0 / dot(normal, normal);
    const d = dot(normal, p) * inv_denom;
    const n = [3]f32{ normal[0] * inv_denom, normal[1] * inv_denom, normal[2] * inv_denom };
    dst[0] = p[0] - d * n[0];
    dst[1] = p[1] - d * n[1];
    dst[2] = p[2] - d * n[2];
}

export fn SetPlaneSignbits(out: *Plane) void {
    var bits: u8 = 0;
    for (out.normal, 0..) |n, i| {
        if (n < 0) bits |= @as(u8, 1) << @intCast(i);
    }
    out.signbits = bits;
}

/// 1: in front, 2: behind, 3: both
export fn BoxOnPlaneSide(emins: Cv, emaxs: Cv, p: *const Plane) c_int {
    if (p.type < 3) {
        if (p.dist <= emins[p.type]) return 1;
        if (emaxs[p.type] <= p.dist) return 2;
        return 3;
    }
    // the corners furthest along the normal and furthest against it
    var dist1: f32 = 0;
    var dist2: f32 = 0;
    if (p.signbits < 8) {
        const n = &p.normal;
        const s = p.signbits;
        const x1, const x2 = if (s & 1 == 0) .{ emaxs[0], emins[0] } else .{ emins[0], emaxs[0] };
        const y1, const y2 = if (s & 2 == 0) .{ emaxs[1], emins[1] } else .{ emins[1], emaxs[1] };
        const z1, const z2 = if (s & 4 == 0) .{ emaxs[2], emins[2] } else .{ emins[2], emaxs[2] };
        dist1 = n[0] * x1 + n[1] * y1 + n[2] * z1;
        dist2 = n[0] * x2 + n[1] * y2 + n[2] * z2;
    }
    var sides: c_int = 0;
    if (p.dist <= dist1) sides = 1;
    if (dist2 < p.dist) sides |= 2;
    return sides;
}

// ---- turning -------------------------------------------------------------

export fn RotatePointAroundVector(dst: V, dir: Cv, point: Cv, degrees: f32) void {
    const vf = [3]f32{ dir[0], dir[1], dir[2] };
    var vr: [3]f32 = undefined;
    var vup: [3]f32 = undefined;
    PerpendicularVector(&vr, dir);
    cross(&vr, &vf, &vup);

    const im = [3][3]f32{ vr, vup, vf };
    var m: [3][3]f32 = undefined;
    for (&m, 0..) |*row, i| row.* = .{ vr[i], vup[i], vf[i] };

    const rad: f32 = cast(f32, (degrees * pi) / 180.0);
    const s = sin(rad);
    const co: f32 = cast(f32, cos(rad));
    const zrot = [3][3]f32{
        .{ co, cast(f32, s), 0 },
        .{ cast(f32, -s), co, 0 },
        .{ 0, 0, 1 },
    };

    var tmpmat: [3][3]f32 = undefined;
    var rot: [3][3]f32 = undefined;
    MatrixMultiply(&m, &zrot, &tmpmat);
    MatrixMultiply(&tmpmat, &im, &rot);
    for (&rot, 0..) |*row, i| dst[i] = row[0] * point[0] + row[1] * point[1] + row[2] * point[2];
}

/// axis[1] and [2] for axis[0], turned about it by yaw
export fn RotateAroundDirection(axis: Axis, yaw_: f32) void {
    PerpendicularVector(&axis[1], &axis[0]);
    if (yaw_ != 0) {
        const temp = axis[1];
        RotatePointAroundVector(&axis[1], &axis[0], &temp, yaw_);
    }
    cross(&axis[0], &axis[1], &axis[2]);
}

export fn vectoangles(value1: Cv, angles: V) void {
    var y: f32 = undefined;
    var p: f32 = undefined;
    if (value1[1] == 0 and value1[0] == 0) {
        y = 0;
        p = if (0 < value1[2]) 90 else 270;
    } else {
        if (value1[0] != 0) {
            y = cast(f32, atan2(value1[1], value1[0]) * 180 / pi);
        } else {
            y = if (0 < value1[1]) 90 else 270;
        }
        if (y < 0) y += 360;

        const forward = @sqrt(value1[0] * value1[0] + value1[1] * value1[1]);
        p = cast(f32, atan2(value1[2], forward) * 180 / pi);
        if (p < 0) p += 360;
    }
    angles[pitch] = -p;
    angles[yaw] = y;
    angles[roll] = 0;
}

export fn AnglesToAxis(angles: Cv, axis: Axis) void {
    var right: [3]f32 = undefined;
    // the y axis is to the left
    AngleVectors(angles, &axis[0], &right, &axis[2]);
    sub(&vec3_origin, &right, &axis[1]);
}

export fn AxisClear(axis: Axis) void {
    axis[0] = .{ 1, 0, 0 };
    axis[1] = .{ 0, 1, 0 };
    axis[2] = .{ 0, 0, 1 };
}

export fn AxisCopy(in: Axis, out: Axis) void {
    copy(&in[0], &out[0]);
    copy(&in[1], &out[1]);
    copy(&in[2], &out[2]);
}

/// Two more vectors at right angles to it and each other
export fn MakeNormalVectors(forward: Cv, right: V, up: V) void {
    // turned and negated, it can't be along the first
    right[1] = -forward[0];
    right[2] = forward[1];
    right[0] = forward[2];
    const d = dot(right, forward);
    right[0] = right[0] + forward[0] * -d;
    right[1] = right[1] + forward[1] * -d;
    right[2] = right[2] + forward[2] * -d;
    _ = VectorNormalize(right);
    cross(right, forward, up);
}

export fn VectorRotate(in: Cv, matrix: Axis, out: V) void {
    out[0] = dot(in, &matrix[0]);
    out[1] = dot(in, &matrix[1]);
    out[2] = dot(in, &matrix[2]);
}

export fn MatrixMultiply(in1: [*c]const [3]f32, in2: [*c]const [3]f32, out: Axis) void {
    for (0..3) |i| {
        for (0..3) |j| {
            out[i][j] = in1[i][0] * in2[0][j] + in1[i][1] * in2[1][j] + in1[i][2] * in2[2][j];
        }
    }
}

/// Any of the three may be null
export fn AngleVectors(angles: Cv, forward: V, right: V, up: V) void {
    var angle: f32 = cast(f32, angles[yaw] * (pi * 2 / 360));
    const sy: f32 = cast(f32, sin(angle));
    const cy: f32 = cast(f32, cos(angle));
    angle = cast(f32, angles[pitch] * (pi * 2 / 360));
    const sp: f32 = cast(f32, sin(angle));
    const cp: f32 = cast(f32, cos(angle));
    angle = cast(f32, angles[roll] * (pi * 2 / 360));
    const sr: f32 = cast(f32, sin(angle));
    const cr: f32 = cast(f32, cos(angle));

    if (forward != null) {
        forward[0] = cp * cy;
        forward[1] = cp * sy;
        forward[2] = -sp;
    }
    if (right != null) {
        right[0] = -sr * sp * cy + -cr * -sy;
        right[1] = -sr * sp * sy + -cr * cy;
        right[2] = -sr * cp;
    }
    if (up != null) {
        up[0] = cr * sp * cy + -sr * -sy;
        up[1] = cr * sp * sy + -sr * cy;
        up[2] = cr * cp;
    }
}

/// src must be of length 1
export fn PerpendicularVector(dst: V, src: Cv) void {
    // the axis it is least along
    var pos: usize = 0;
    var minelem: f32 = 1;
    for (0..3) |i| {
        if (@abs(src[i]) < minelem) {
            pos = i;
            minelem = @abs(src[i]);
        }
    }
    var temp: [3]f32 = .{ 0, 0, 0 };
    temp[pos] = 1;
    ProjectPointOnPlane(dst, &temp, src);
    _ = VectorNormalize(dst);
}

// ---- angles --------------------------------------------------------------

export fn LerpAngle(from: f32, to_: f32, frac: f32) f32 {
    var to = to_;
    if (180 < to - from) to -= 360;
    if (to - from < -180) to += 360;
    return from + frac * (to - from);
}

/// -180 to 180
export fn AngleSubtract(a1: f32, a2: f32) f32 {
    var a = a1 - a2;
    // far out, taking 360 off again and again takes long or changes nothing
    if (!(-360 * 1024 <= a and a <= 360 * 1024)) return AngleNormalize180(a);
    while (180 < a) a -= 360;
    while (a < -180) a += 360;
    return a;
}

export fn AnglesSubtract(v1: Cv, v2: Cv, v3: V) void {
    for (0..3) |i| v3[i] = AngleSubtract(v1[i], v2[i]);
}

export fn AngleMod(a: f32) f32 {
    return AngleNormalize360(a);
}

/// 0 to 360, in steps of 1/65536 of a turn
export fn AngleNormalize360(angle: f32) f32 {
    const steps: f64 = cast(f64, toInt(angle * @as(f64, 65536.0 / 360.0)) & 65535);
    return cast(f32, @as(f64, 360.0 / 65536.0) * steps);
}

/// -180 (not itself) to 180
export fn AngleNormalize180(angle: f32) f32 {
    const a = AngleNormalize360(angle);
    return if (180 < a) a - 360 else a;
}

export fn AngleDelta(angle1: f32, angle2: f32) f32 {
    return AngleNormalize180(angle1 - angle2);
}

// ---- bounds --------------------------------------------------------------

export fn RadiusFromBounds(mins: Cv, maxs: Cv) f32 {
    var corner: [3]f32 = undefined;
    for (&corner, 0..) |*r, i| {
        const a = @abs(mins[i]);
        const b = @abs(maxs[i]);
        r.* = if (b < a) a else b;
    }
    return @sqrt(dot(&corner, &corner));
}

/// Nothing in them yet
export fn ClearBounds(mins: V, maxs: V) void {
    for (0..3) |i| mins[i] = 99999;
    for (0..3) |i| maxs[i] = -99999;
}

export fn AddPointToBounds(v: Cv, mins: V, maxs: V) void {
    for (0..3) |i| {
        if (v[i] < mins[i]) mins[i] = v[i];
        if (maxs[i] < v[i]) maxs[i] = v[i];
    }
}

export fn BoundsIntersect(mins: Cv, maxs: Cv, mins2: Cv, maxs2: Cv) c_int {
    for (0..3) |i| {
        if (maxs[i] < mins2[i] or maxs2[i] < mins[i]) return 0;
    }
    return 1;
}

export fn BoundsIntersectSphere(mins: Cv, maxs: Cv, origin: Cv, radius: f32) c_int {
    for (0..3) |i| {
        if (maxs[i] < origin[i] - radius or origin[i] + radius < mins[i]) return 0;
    }
    return 1;
}

export fn BoundsIntersectPoint(mins: Cv, maxs: Cv, origin: Cv) c_int {
    for (0..3) |i| {
        if (maxs[i] < origin[i] or origin[i] < mins[i]) return 0;
    }
    return 1;
}

// ---- vectors -------------------------------------------------------------

/// Its length before
export fn VectorNormalize(v: V) f32 {
    const length = @sqrt(dot(v, v));
    if (length != 0) {
        const ilength = 1 / length;
        v[0] *= ilength;
        v[1] *= ilength;
        v[2] *= ilength;
    }
    return length;
}

export fn VectorNormalize2(v: Cv, out: V) f32 {
    const length = @sqrt(dot(v, v));
    if (length != 0) {
        const ilength = 1 / length;
        out[0] = v[0] * ilength;
        out[1] = v[1] * ilength;
        out[2] = v[2] * ilength;
    } else {
        clear(out);
    }
    return length;
}

export fn _VectorMA(a: Cv, scale: f32, b: Cv, out: V) void {
    out[0] = a[0] + scale * b[0];
    out[1] = a[1] + scale * b[1];
    out[2] = a[2] + scale * b[2];
}

export fn _DotProduct(a: Cv, b: Cv) f32 {
    return dot(a, b);
}

export fn _VectorSubtract(a: Cv, b: Cv, out: V) void {
    sub(a, b, out);
}

export fn _VectorAdd(a: Cv, b: Cv, out: V) void {
    out[0] = a[0] + b[0];
    out[1] = a[1] + b[1];
    out[2] = a[2] + b[2];
}

export fn _VectorCopy(in: Cv, out: V) void {
    copy(in, out);
}

export fn _VectorScale(in: Cv, scale: f32, out: V) void {
    out[0] = in[0] * scale;
    out[1] = in[1] * scale;
    out[2] = in[2] * scale;
}

export fn Vector4Scale(in: Cv, scale: f32, out: V) void {
    for (0..4) |i| out[i] = in[i] * scale;
}
