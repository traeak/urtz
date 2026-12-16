//! Port of the ioq3 polygon-winding primitives (`cm_polylib.c`) used by the
//! patch-collide generator.  Fixed-size windings (no heap), since the C's
//! `MAX_POINTS_ON_WINDING` is 64 and the generator only needs small ones.

const std = @import("std");

pub const Vec3 = [3]f32;
pub const MAX_POINTS_ON_WINDING: usize = 64;
pub const MAX_MAP_BOUNDS: f32 = 8_388_608; // 2^23

pub const SIDE_FRONT: c_int = 0;
pub const SIDE_BACK: c_int = 1;
pub const SIDE_ON: c_int = 2;

pub const Winding = struct {
    numpoints: usize = 0,
    p: [MAX_POINTS_ON_WINDING]Vec3 = undefined,

    pub fn alive(w: *const Winding) bool {
        return w.numpoints > 0;
    }
};

pub fn dot3(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

pub fn length(v: Vec3) f32 {
    return @sqrt(dot3(v, v));
}

/// VectorNormalize: returns the length; zeroes the vector if length < 1e-10.
pub fn normalize(v: *Vec3) f32 {
    const len = length(v.*);
    if (len > 0) {
        const inv = 1.0 / len;
        v[0] *= inv;
        v[1] *= inv;
        v[2] *= inv;
        return len;
    }
    v.* = .{ 0, 0, 0 };
    return 0;
}

/// `BaseWindingForPlane` (cm_polylib.c:202) — a huge axis-aligned quad
/// projected onto the plane.
pub fn baseWindingForPlane(normal: Vec3, dist: f32) Winding {
    var w = Winding{};
    var max: f32 = -MAX_MAP_BOUNDS;
    var x: i32 = -1;
    for (0..3) |i| {
        const v = @abs(normal[i]);
        if (v > max) {
            x = @intCast(i);
            max = v;
        }
    }
    if (x == -1) return w;

    var vup: Vec3 = .{ 0, 0, 0 };
    if (x == 0 or x == 1) {
        vup[2] = 1;
    } else {
        vup[0] = 1;
    }
    const v = dot3(vup, normal);
    for (0..3) |i| vup[i] -= v * normal[i];
    _ = normalize(&vup);

    var org: Vec3 = undefined;
    for (0..3) |i| org[i] = normal[i] * dist;
    var vright = cross(vup, normal);

    for (0..3) |i| vup[i] *= MAX_MAP_BOUNDS;
    for (0..3) |i| vright[i] *= MAX_MAP_BOUNDS;

    w.p[0] = .{ org[0] - vright[0] + vup[0], org[1] - vright[1] + vup[1], org[2] - vright[2] + vup[2] };
    w.p[1] = .{ org[0] + vright[0] + vup[0], org[1] + vright[1] + vup[1], org[2] + vright[2] + vup[2] };
    w.p[2] = .{ org[0] + vright[0] - vup[0], org[1] + vright[1] - vup[1], org[2] + vright[2] - vup[2] };
    w.p[3] = .{ org[0] - vright[0] - vup[0], org[1] - vright[1] - vup[1], org[2] - vright[2] - vup[2] };
    w.numpoints = 4;
    return w;
}

/// `CopyWinding` (cm_polylib.c:273).
pub fn copyWinding(w: *const Winding) Winding {
    var c = Winding{};
    c.numpoints = w.numpoints;
    for (0..w.numpoints) |i| c.p[i] = w.p[i];
    return c;
}

/// `WindingBounds` (cm_polylib.c:158).
pub fn windingBounds(w: *const Winding, mins: *[3]f32, maxs: *[3]f32) void {
    mins.* = .{ MAX_MAP_BOUNDS, MAX_MAP_BOUNDS, MAX_MAP_BOUNDS };
    maxs.* = .{ -MAX_MAP_BOUNDS, -MAX_MAP_BOUNDS, -MAX_MAP_BOUNDS };
    for (0..w.numpoints) |i| {
        for (0..3) |j| {
            const v = w.p[i][j];
            if (v < mins[j]) mins[j] = v;
            if (v > maxs[j]) maxs[j] = v;
        }
    }
}

/// `ChopWindingInPlace` (cm_polylib.c:421).  Sets `w.numpoints = 0` if the
/// winding is entirely chopped away (the C's NULL).
pub fn chopWindingInPlace(w: *Winding, normal: Vec3, dist: f32, epsilon: f32) void {
    var dists: [MAX_POINTS_ON_WINDING + 4]f32 = undefined;
    var sides: [MAX_POINTS_ON_WINDING + 4]c_int = undefined;
    var counts = [3]c_int{ 0, 0, 0 };

    const n = w.numpoints;
    if (n == 0) return;

    for (0..n) |i| {
        const d = dot3(w.p[i], normal) - dist;
        dists[i] = d;
        if (d > epsilon) {
            sides[i] = SIDE_FRONT;
        } else if (d < -epsilon) {
            sides[i] = SIDE_BACK;
        } else {
            sides[i] = SIDE_ON;
        }
        counts[@intCast(sides[i])] += 1;
    }
    sides[n] = sides[0];
    dists[n] = dists[0];

    if (counts[SIDE_FRONT] == 0) { // chopped away
        w.numpoints = 0;
        return;
    }
    if (counts[SIDE_BACK] == 0) return; // stays the same

    const maxpts = n + 4;
    var f = Winding{};
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const p1 = w.p[i];
        if (sides[i] == SIDE_ON) {
            f.p[f.numpoints] = p1;
            f.numpoints += 1;
            continue;
        }
        if (sides[i] == SIDE_FRONT) {
            f.p[f.numpoints] = p1;
            f.numpoints += 1;
        }
        if (sides[i + 1] == SIDE_ON or sides[i + 1] == sides[i]) continue;

        const p2 = w.p[(i + 1) % n];
        const dot = dists[i] / (dists[i] - dists[i + 1]);
        var mid: Vec3 = undefined;
        for (0..3) |j| {
            if (normal[j] == 1) {
                mid[j] = dist;
            } else if (normal[j] == -1) {
                mid[j] = -dist;
            } else {
                mid[j] = p1[j] + dot * (p2[j] - p1[j]);
            }
        }
        f.p[f.numpoints] = mid;
        f.numpoints += 1;
    }

    if (f.numpoints > maxpts) @panic("ClipWinding: points exceeded estimate");
    if (f.numpoints > MAX_POINTS_ON_WINDING) @panic("ClipWinding: MAX_POINTS_ON_WINDING");
    w.* = f;
}
