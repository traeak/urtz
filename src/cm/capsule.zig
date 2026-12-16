//! Port of the ioq3 oriented-capsule collision primitives (`cm_trace.c`):
//! ray-vs-sphere, ray-vs-vertical-cylinder, and capsule-vs-capsule.  These
//! back the `CAPSULE_MODEL_HANDLE` / player-vs-player traces.
//!
//! The sweeper's capsule is `tw.sphere` (a `trace.Capsule`); the target
//! capsule is given by its model bounds (mins/maxs).  Faithful to
//! `CM_TraceThroughSphere` (737), `CM_TraceThroughVerticalCylinder` (826),
//! and `CM_TraceCapsuleThroughCapsule` (930).

const std = @import("std");
const trace = @import("trace.zig");

pub const Vec3 = [3]f32;
pub const RADIUS_EPSILON: f32 = 1.0;
pub const CONTENTS_BODY: i32 = 0x2000000;

const dot = trace.dot;

fn square(f: f32) f32 {
    return f * f;
}

fn lengthSq(v: Vec3) f32 {
    return dot(v, v);
}

fn length(v: Vec3) f32 {
    return @sqrt(dot(v, v));
}

fn normalize(v: *Vec3) f32 {
    const len = length(v.*);
    if (len > 0) {
        const inv = 1.0 / len;
        v[0] *= inv;
        v[1] *= inv;
        v[2] *= inv;
    }
    return len;
}

/// `CM_ProjectPointOntoVector` (cm_trace.c:~1035).
fn projectPointOntoVector(point: Vec3, vstart: Vec3, vdir: Vec3) Vec3 {
    const pv: Vec3 = .{ point[0] - vstart[0], point[1] - vstart[1], point[2] - vstart[2] };
    const d = dot(pv, vdir);
    return .{ vstart[0] + d * vdir[0], vstart[1] + d * vdir[1], vstart[2] + d * vdir[2] };
}

/// `CM_DistanceFromLineSquared` (cm_trace.c:96).
fn distanceFromLineSquared(p: Vec3, lp1: Vec3, lp2: Vec3, dir: Vec3) f32 {
    const proj = projectPointOntoVector(p, lp1, dir);
    var j: usize = 0;
    while (j < 3) : (j += 1) {
        if ((proj[j] > lp1[j] and proj[j] > lp2[j]) or (proj[j] < lp1[j] and proj[j] < lp2[j])) break;
    }
    var t: Vec3 = undefined;
    if (j < 3) {
        if (@abs(proj[j] - lp1[j]) < @abs(proj[j] - lp2[j])) {
            t = .{ p[0] - lp1[0], p[1] - lp1[1], p[2] - lp1[2] };
        } else {
            t = .{ p[0] - lp2[0], p[1] - lp2[1], p[2] - lp2[2] };
        }
        return lengthSq(t);
    }
    t = .{ p[0] - proj[0], p[1] - proj[1], p[2] - proj[2] };
    return lengthSq(t);
}

/// `CM_TraceThroughSphere` (cm_trace.c:737).  Updates the sweep's running
/// trace result if the ray (start→end) enters the sphere sooner.
pub fn traceThroughSphere(sw: *trace.BoxSweep, origin: Vec3, radius: f32, start: Vec3, end: Vec3) void {
    // if inside the sphere
    var dir: Vec3 = .{ start[0] - origin[0], start[1] - origin[1], start[2] - origin[2] };
    if (lengthSq(dir) < square(radius)) {
        sw.fraction = 0;
        sw.startsolid = true;
        const d2: Vec3 = .{ end[0] - origin[0], end[1] - origin[1], end[2] - origin[2] };
        if (lengthSq(d2) < square(radius)) sw.allsolid = true;
        return;
    }

    dir = .{ end[0] - start[0], end[1] - start[1], end[2] - start[2] };
    const seglen = normalize(&dir);

    const l1 = distanceFromLineSquared(origin, start, end, dir);
    const v1: Vec3 = .{ end[0] - origin[0], end[1] - origin[1], end[2] - origin[2] };
    const l2 = lengthSq(v1);
    if (l1 >= square(radius) and l2 > square(radius + trace.SURFACE_CLIP_EPSILON)) return;

    const w: Vec3 = .{ start[0] - origin[0], start[1] - origin[1], start[2] - origin[2] };
    const b = 2.0 * (dir[0] * w[0] + dir[1] * w[1] + dir[2] * w[2]);
    const c = w[0] * w[0] + w[1] * w[1] + w[2] * w[2] - square(radius + RADIUS_EPSILON);

    const d = b * b - 4.0 * c;
    if (d > 0) {
        const sqrtd = @sqrt(d);
        var fraction = (-b - sqrtd) * 0.5;
        if (fraction < 0) {
            fraction = 0;
        } else {
            fraction /= seglen;
        }
        if (fraction < sw.fraction) {
            sw.fraction = fraction;
            const sdir: Vec3 = .{ end[0] - start[0], end[1] - start[1], end[2] - start[2] };
            const inter: Vec3 = .{
                start[0] + fraction * sdir[0],
                start[1] + fraction * sdir[1],
                start[2] + fraction * sdir[2],
            };
            var n: Vec3 = .{ inter[0] - origin[0], inter[1] - origin[1], inter[2] - origin[2] };
            const scale = 1.0 / (radius + RADIUS_EPSILON);
            n = .{ n[0] * scale, n[1] * scale, n[2] * scale };
            sw.plane.normal = n;
            const wi: Vec3 = .{
                sw.model_origin[0] + inter[0],
                sw.model_origin[1] + inter[1],
                sw.model_origin[2] + inter[2],
            };
            sw.plane.dist = dot(n, wi);
            sw.trace_contents = CONTENTS_BODY;
        }
    }
}

/// `CM_TraceThroughVerticalCylinder` (cm_trace.c:826).
pub fn traceThroughVerticalCylinder(sw: *trace.BoxSweep, origin: Vec3, radius: f32, halfheight: f32, start: Vec3, end: Vec3) void {
    const start2d: Vec3 = .{ start[0], start[1], 0 };
    const end2d: Vec3 = .{ end[0], end[1], 0 };
    const org2d: Vec3 = .{ origin[0], origin[1], 0 };

    // if between lower and upper cylinder bounds
    if (start[2] <= origin[2] + halfheight and start[2] >= origin[2] - halfheight) {
        const dir: Vec3 = .{ start2d[0] - org2d[0], start2d[1] - org2d[1], 0 };
        if (lengthSq(dir) < square(radius)) {
            sw.fraction = 0;
            sw.startsolid = true;
            const d2: Vec3 = .{ end2d[0] - org2d[0], end2d[1] - org2d[1], 0 };
            if (lengthSq(d2) < square(radius)) sw.allsolid = true;
            return;
        }
    }

    var dir: Vec3 = .{ end2d[0] - start2d[0], end2d[1] - start2d[1], 0 };
    const seglen = normalize(&dir);

    const l1 = distanceFromLineSquared(org2d, start2d, end2d, dir);
    const v1: Vec3 = .{ end2d[0] - org2d[0], end2d[1] - org2d[1], 0 };
    const l2 = lengthSq(v1);
    if (l1 >= square(radius) and l2 > square(radius + trace.SURFACE_CLIP_EPSILON)) return;

    const w: Vec3 = .{ start[0] - origin[0], start[1] - origin[1], start[2] - origin[2] };
    const b = 2.0 * (w[0] * dir[0] + w[1] * dir[1]);
    const c = w[0] * w[0] + w[1] * w[1] - square(radius + RADIUS_EPSILON);

    const d = b * b - 4.0 * c;
    if (d > 0) {
        const sqrtd = @sqrt(d);
        var fraction = (-b - sqrtd) * 0.5;
        if (fraction < 0) {
            fraction = 0;
        } else {
            fraction /= seglen;
        }
        if (fraction < sw.fraction) {
            const sdir: Vec3 = .{ end[0] - start[0], end[1] - start[1], end[2] - start[2] };
            const inter: Vec3 = .{
                start[0] + fraction * sdir[0],
                start[1] + fraction * sdir[1],
                start[2] + fraction * sdir[2],
            };
            // if the intersection is between the cylinder lower and upper bound
            if (inter[2] <= origin[2] + halfheight and inter[2] >= origin[2] - halfheight) {
                sw.fraction = fraction;
                var n: Vec3 = .{ inter[0] - origin[0], inter[1] - origin[1], 0 };
                const scale = 1.0 / (radius + RADIUS_EPSILON);
                n = .{ n[0] * scale, n[1] * scale, 0 };
                sw.plane.normal = n;
                const wi: Vec3 = .{
                    sw.model_origin[0] + inter[0],
                    sw.model_origin[1] + inter[1],
                    sw.model_origin[2] + inter[2],
                };
                sw.plane.dist = dot(n, wi);
                sw.trace_contents = CONTENTS_BODY;
            }
        }
    }
}

/// `CM_TraceCapsuleThroughCapsule` (cm_trace.c:930).  Sweeps the box's
/// capsule (`sw.sphere`) through a target capsule defined by `mins`/`maxs`.
pub fn traceCapsuleThroughCapsule(sw: *trace.BoxSweep, mins: Vec3, maxs: Vec3) void {
    // test trace bounds vs. capsule bounds
    if (sw.bounds[0][0] > maxs[0] + RADIUS_EPSILON or
        sw.bounds[0][1] > maxs[1] + RADIUS_EPSILON or
        sw.bounds[0][2] > maxs[2] + RADIUS_EPSILON or
        sw.bounds[1][0] < mins[0] - RADIUS_EPSILON or
        sw.bounds[1][1] < mins[1] - RADIUS_EPSILON or
        sw.bounds[1][2] < mins[2] - RADIUS_EPSILON) return;

    var starttop: Vec3 = undefined;
    var startbottom: Vec3 = undefined;
    var endtop: Vec3 = undefined;
    var endbottom: Vec3 = undefined;
    for (0..3) |i| {
        starttop[i] = sw.start[i] + sw.sphere.offset[i];
        startbottom[i] = sw.start[i] - sw.sphere.offset[i];
        endtop[i] = sw.end[i] + sw.sphere.offset[i];
        endbottom[i] = sw.end[i] - sw.sphere.offset[i];
    }

    // top/bottom of the target capsule's spheres
    var offset: Vec3 = undefined;
    var sym: [2]Vec3 = undefined;
    for (0..3) |i| {
        offset[i] = (mins[i] + maxs[i]) * 0.5;
        sym[0][i] = mins[i] - offset[i];
        sym[1][i] = maxs[i] - offset[i];
    }
    const halfwidth = sym[1][0];
    const halfheight = sym[1][2];
    var radius: f32 = if (halfwidth > halfheight) halfheight else halfwidth;
    const offs = halfheight - radius;
    var top: Vec3 = offset;
    top[2] += offs;
    var bottom: Vec3 = offset;
    bottom[2] -= offs;
    // expand radius by the sweeper's sphere radius
    radius += sw.sphere.radius;

    // horizontal movement → cylinder-vs-cylinder
    if (sw.start[0] != sw.end[0] or sw.start[1] != sw.end[1]) {
        const h = halfheight + sw.sphere.halfheight - radius;
        if (h > 0) {
            traceThroughVerticalCylinder(sw, offset, radius, h, sw.start, sw.end);
        }
    }
    // sphere-vs-sphere at both ends
    traceThroughSphere(sw, top, radius, startbottom, endbottom);
    traceThroughSphere(sw, bottom, radius, starttop, endtop);
}

/// The `tw->sphere.use` branch of `CM_TraceThroughBrush` (cm_trace.c:510-580):
/// capsule-vs-convex-brush.  Sweeps the box's capsule (`sw.sphere`) against a
/// brush and updates the running trace result.
pub fn traceThroughBrushSphere(sw: *trace.BoxSweep, brush: *const trace.Brush) void {
    var enter_frac: f32 = -1.0;
    var leave_frac: f32 = 1.0;
    var clipplane: ?*const trace.Plane = null;
    var leadside: ?*const trace.BrushSide = null;
    if (brush.numsides == 0) return;

    var getout = false;
    var startout = false;
    const sides = brush.sides orelse return;

    var i: c_int = 0;
    while (i < brush.numsides) : (i += 1) {
        const side = &sides[@intCast(i)];
        const plane = side.plane orelse continue;

        const dist = plane.dist + sw.sphere.radius;
        const t = dot(plane.normal, sw.sphere.offset);
        var startp: Vec3 = undefined;
        var endp: Vec3 = undefined;
        if (t > 0) {
            startp = sub(sw.start, sw.sphere.offset);
            endp = sub(sw.end, sw.sphere.offset);
        } else {
            startp = addv(sw.start, sw.sphere.offset);
            endp = addv(sw.end, sw.sphere.offset);
        }

        const d1 = dot(startp, plane.normal) - dist;
        const d2 = dot(endp, plane.normal) - dist;
        if (d2 > 0) getout = true;
        if (d1 > 0) startout = true;
        if (d1 > 0 and (d2 >= trace.SURFACE_CLIP_EPSILON or d2 >= d1)) return;
        if (d1 <= 0 and d2 <= 0) continue;

        if (d1 > d2) { // enter
            var f = (d1 - trace.SURFACE_CLIP_EPSILON) / (d1 - d2);
            if (f < 0) f = 0;
            if (f > enter_frac) {
                enter_frac = f;
                clipplane = plane;
                leadside = side;
            }
        } else { // leave
            var f = (d1 + trace.SURFACE_CLIP_EPSILON) / (d1 - d2);
            if (f > 1) f = 1;
            if (f < leave_frac) leave_frac = f;
        }
    }

    if (!startout) {
        sw.startsolid = true;
        if (!getout) {
            sw.allsolid = true;
            sw.fraction = 0;
            sw.trace_contents = brush.contents;
        }
        return;
    }
    if (enter_frac < leave_frac and enter_frac > -1 and enter_frac < sw.fraction) {
        if (enter_frac < 0) enter_frac = 0;
        sw.fraction = enter_frac;
        if (clipplane) |cp| sw.plane = cp.*;
        if (leadside) |ls| sw.surface_flags = ls.surfaceFlags;
        sw.trace_contents = brush.contents;
    }
}

fn addv(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

/// `CM_TestCapsuleInCapsule` (cm_trace.c:304) — position test: is the
/// sweeper capsule (`sw.sphere` at `sw.start`) inside the target capsule
/// (`mins`/`maxs`)?  Sets startsolid/allsolid/fraction=0 on overlap.
pub fn testCapsuleInCapsule(sw: *trace.BoxSweep, mins: Vec3, maxs: Vec3) void {
    var top = addv(sw.start, sw.sphere.offset);
    const bottom = sub(sw.start, sw.sphere.offset);
    var offset: Vec3 = undefined;
    var sym: [2]Vec3 = undefined;
    for (0..3) |i| {
        offset[i] = (mins[i] + maxs[i]) * 0.5;
        sym[0][i] = mins[i] - offset[i];
        sym[1][i] = maxs[i] - offset[i];
    }
    const halfwidth = sym[1][0];
    const halfheight = sym[1][2];
    const radius: f32 = if (halfwidth > halfheight) halfheight else halfwidth;
    const offs = halfheight - radius;
    const r = square(sw.sphere.radius + radius);

    var p1 = offset;
    p1[2] += offs;
    var p2 = offset;
    p2[2] -= offs;

    const setSolid = struct {
        fn f(s: *trace.BoxSweep) void {
            s.startsolid = true;
            s.allsolid = true;
            s.fraction = 0;
        }
    }.f;

    if (lengthSq(sub(p1, top)) < r) setSolid(sw);
    if (lengthSq(sub(p1, bottom)) < r) setSolid(sw);
    if (lengthSq(sub(p2, top)) < r) setSolid(sw);
    if (lengthSq(sub(p2, bottom)) < r) setSolid(sw);

    // if between cylinder up and lower bounds
    if ((top[2] >= p1[2] and top[2] <= p2[2]) or (bottom[2] >= p1[2] and bottom[2] <= p2[2])) {
        top[2] = 0;
        p1[2] = 0;
        if (lengthSq(sub(top, p1)) < r) setSolid(sw);
    }
}

/// `CM_TraceBoundingBoxThroughCapsule` (cm_trace.c:992) — sweep the box
/// (`sw.size`) through a target capsule (`mins`/`maxs`).  Reduces to
/// capsule-vs-brush: the target capsule becomes the sweeper's sphere, the
/// sweeper's box becomes a temp box brush.
pub fn traceBoundingBoxThroughCapsule(sw: *trace.BoxSweep, mins: Vec3, maxs: Vec3) void {
    var offset: Vec3 = undefined;
    var size: [2]Vec3 = undefined;
    for (0..3) |i| {
        offset[i] = (mins[i] + maxs[i]) * 0.5;
        size[0][i] = mins[i] - offset[i];
        size[1][i] = maxs[i] - offset[i];
        sw.start[i] -= offset[i];
        sw.end[i] -= offset[i];
    }
    // replace the bounding box with the capsule
    sw.sphere.use = true;
    sw.sphere.radius = if (size[1][0] > size[1][2]) size[1][2] else size[1][0];
    sw.sphere.halfheight = size[1][2];
    sw.sphere.offset = .{ 0, 0, size[1][2] - sw.sphere.radius };

    // replace the capsule with the bounding box (temp box brush from sw.size)
    var sides: [6]trace.BrushSide = undefined;
    var planes: [6]trace.Plane = undefined;
    const temp_box = trace.makeBoxBrush(size[0], size[1], &sides, &planes);
    traceThroughBrushSphere(sw, &temp_box);

    // move the hit plane back out of the local frame
    sw.plane.dist += dot(sw.plane.normal, offset);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A sweeper capsule: radius 16, halfheight 28, offset (0,0,12) — the player
/// capsule (matches the box 32x32x56 with the capsule inset).
fn playerCapsule() trace.Capsule {
    return .{ .use = true, .radius = 16, .halfheight = 28, .offset = .{ 0, 0, 12 } };
}

fn makeSweep(start: Vec3, end: Vec3) trace.BoxSweep {
    var sw = trace.BoxSweep{};
    sw.start = start;
    sw.end = end;
    sw.sphere = playerCapsule();
    // bounds: start/end envelope grown by the capsule extents
    for (0..3) |i| {
        sw.bounds[0][i] = @min(start[i], end[i]) - 16;
        sw.bounds[1][i] = @max(start[i], end[i]) + 16;
    }
    return sw;
}

test "capsule vs sphere: head-on stops at surface" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 100, 0, 0 });
    // target sphere at (60,0,0) radius 10
    traceThroughSphere(&sw, .{ 60, 0, 0 }, 10, sw.start, sw.end);
    try testing.expect(sw.fraction < 1.0);
    // hit point ~ (60-10-eps)/100
    try testing.expect(sw.fraction > 0.4 and sw.fraction < 0.5);
    try testing.expectEqual(CONTENTS_BODY, sw.trace_contents);
}

test "capsule vs sphere: miss passes through" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 100, 0, 0 });
    // sphere far off in y
    traceThroughSphere(&sw, .{ 60, 500, 0 }, 10, sw.start, sw.end);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "capsule vs vertical cylinder: side hit" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 100, 0, 0 });
    // cylinder at (60,0,0) radius 10 halfheight 50
    traceThroughVerticalCylinder(&sw, .{ 60, 0, 0 }, 10, 50, sw.start, sw.end);
    try testing.expect(sw.fraction < 1.0);
    try testing.expect(sw.plane.normal[0] < 0); // normal points back at -x
}

test "capsule through capsule: player into a standing capsule" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 100, 0, 0 });
    // target capsule bounds: a 32x32x56 box centered at (60,0,0)
    traceCapsuleThroughCapsule(&sw, .{ 44, -16, -28 }, .{ 76, 16, 28 });
    try testing.expect(sw.fraction < 1.0);
    try testing.expectEqual(CONTENTS_BODY, sw.trace_contents);
}

test "capsule through capsule: miss when offset in y" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 100, 0, 0 });
    // target capsule far in y
    traceCapsuleThroughCapsule(&sw, .{ 44, 500, -28 }, .{ 76, 532, 28 });
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "testCapsuleInCapsule: overlapping capsules are allsolid" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 0, 0, 0 });
    // target capsule centered at origin (same as sweeper) → overlap
    testCapsuleInCapsule(&sw, .{ -16, -16, -28 }, .{ 16, 16, 28 });
    try testing.expect(sw.startsolid);
    try testing.expect(sw.allsolid);
    try testing.expectEqual(@as(f32, 0), sw.fraction);
}

test "testCapsuleInCapsule: far capsules do not overlap" {
    var sw = makeSweep(.{ 0, 0, 0 }, .{ 0, 0, 0 });
    // target capsule far in +x
    testCapsuleInCapsule(&sw, .{ 500, -16, -28 }, .{ 532, 16, 28 });
    try testing.expect(!sw.startsolid);
    try testing.expect(!sw.allsolid);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "traceBoundingBoxThroughCapsule: box into capsule stops" {
    var sw = trace.BoxSweep{};
    sw.size = .{ .{ -16, -16, -24 }, .{ 16, 16, 32 } };
    sw.start = .{ 0, 0, 0 };
    sw.end = .{ 100, 0, 0 };
    // target capsule centered at (60,0,0), 32x32x56
    traceBoundingBoxThroughCapsule(&sw, .{ 44, -16, -28 }, .{ 76, 16, 28 });
    try testing.expect(sw.fraction < 1.0);
    // the temp box brush carries CONTENTS_SOLID (1); the sphere path copies it
    try testing.expectEqual(@as(i32, 1), sw.trace_contents);
}

test "traceBoundingBoxThroughCapsule: box misses capsule" {
    var sw = trace.BoxSweep{};
    sw.size = .{ .{ -16, -16, -24 }, .{ 16, 16, 32 } };
    sw.start = .{ 0, 0, 0 };
    sw.end = .{ 100, 0, 0 };
    // target capsule far in +y
    traceBoundingBoxThroughCapsule(&sw, .{ 44, 500, -28 }, .{ 76, 532, 28 });
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}
