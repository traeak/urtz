//! Sweeping a box, point or capsule through the collision map, replacing
//! code/qcommon/cm_trace.c: CM_BoxTrace and CM_TransformedBoxTrace for the
//! server, the client and the bots, with the position tests (a move that
//! goes nowhere), the BSP walk, brush clipping, and the capsule shapes
//! (sphere, vertical cylinder, capsule against capsule) for the capsule
//! model handle.
//!
//! The results are cm_trace.c's, bit for bit.  Several of its expressions
//! mix float with double constants (SURFACE_CLIP_EPSILON is a double, as are
//! 1.0 and fabs()), so C computes them in double and rounds when it stores
//! a float; those are written out here in f64, the rest in f32, in the C's
//! order.  Patches are still traced by cm_patch.c, which reads TraceWork,
//! so its layout is traceWork_t's.  The C's assert that a hit plane has a
//! unit normal (Debug builds only) is left out: a damaged map can break it.
//! With no cm_noCurves cvar yet it reads 0 rather than dereferencing NULL.
const std = @import("std");
const cast = @import("cast").cast;
const load = @import("load.zig");
const query = @import("query.zig");
const near = @import("near.zig");

const vec3 = [3]f32;
const Plane = load.Plane;

const BOX_MODEL_HANDLE = 255;
const CAPSULE_MODEL_HANDLE = 254;
const CONTENTS_BODY = 0x2000000;
/// Doubles in cm_local.h and q_shared.h.
const SURFACE_CLIP_EPSILON: f64 = 0.125;
/// A float in cm_trace.c.
const RADIUS_EPSILON: f32 = 1.0;
const MAX_POSITION_LEAFS = 1024;

const cm = &load.cm;
const vec3_origin: vec3 = .{ 0, 0, 0 };

// code/qcommon/q_math.c
extern fn VectorNormalize(v: *vec3) f32;
extern fn AngleVectors(angles: *const vec3, forward: *vec3, right: *vec3, up: *vec3) void;
// code/qcommon/cm_patch.c
extern fn CM_TraceThroughPatchCollide(tw: *TraceWork, pc: ?*const anyopaque) void;
extern fn CM_PositionTestInPatchCollide(tw: *TraceWork, pc: ?*const anyopaque) c_int;

/// trace_t (q_shared.h).
pub const Trace = extern struct {
    allsolid: c_int,
    startsolid: c_int,
    fraction: f32,
    endpos: vec3,
    plane: Plane,
    surfaceFlags: c_int,
    contents: c_int,
    entityNum: c_int,
};

/// sphere_t (cm_local.h): the oriented capsule.
pub const Sphere = extern struct {
    use: c_int,
    radius: f32,
    halfheight: f32,
    offset: vec3,
};

/// traceWork_t (cm_local.h).
pub const TraceWork = extern struct {
    start: vec3,
    end: vec3,
    /// Size of the box being swept through the model.
    size: [2]vec3,
    /// [signbits][x] = either size[0][x] or size[1][x].
    offsets: [8]vec3,
    /// Longest corner length from the origin.
    maxOffset: f32,
    /// Greatest of abs(size[0]) and abs(size[1]).
    extents: vec3,
    /// Enclosing box of start and end, surrounded by size.
    bounds: [2]vec3,
    /// Origin of the model traced through.
    modelOrigin: vec3,
    /// ORed contents of the model traced through.
    contents: c_int,
    isPoint: c_int,
    trace: Trace,
    sphere: Sphere,
};

// ---- basic math (q_shared.h's macros, in their order) ---------------------------

fn dot(a: vec3, b: vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn add(a: vec3, b: vec3) vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: vec3, b: vec3) vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn scale(v: vec3, s: f32) vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// VectorMA: v + b * s.
fn ma(v: vec3, s: f32, b: vec3) vec3 {
    return .{ v[0] + b[0] * s, v[1] + b[1] * s, v[2] + b[2] * s };
}

fn lengthSquared(v: vec3) f32 {
    return v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
}

fn square(x: f32) f32 {
    return x * x;
}

/// (x) * 0.5 in C, a double product stored as a float: the same as the
/// float product, as halving is exact.
fn half(x: f32) f32 {
    return x * 0.5;
}

fn idx(i: c_int) usize {
    return cast(usize, i);
}

fn rotatePoint(point: *vec3, matrix: [3]vec3) void {
    const tvec = point.*;
    point[0] = dot(matrix[0], tvec);
    point[1] = dot(matrix[1], tvec);
    point[2] = dot(matrix[2], tvec);
}

fn transposeMatrix(matrix: [3]vec3) [3]vec3 {
    var t: [3]vec3 = undefined;
    for (0..3) |i| {
        for (0..3) |j| t[i][j] = matrix[j][i];
    }
    return t;
}

fn createRotationMatrix(angles: *const vec3) [3]vec3 {
    var m: [3]vec3 = undefined;
    AngleVectors(angles, &m[0], &m[1], &m[2]);
    m[1] = .{ -m[1][0], -m[1][1], -m[1][2] };
    return m;
}

fn projectPointOntoVector(point: vec3, start: vec3, dir: vec3) vec3 {
    const p = sub(point, start);
    // Project onto the directional vector for this segment.
    return ma(start, dot(p, dir), dir);
}

pub fn distanceFromLineSquared(p: vec3, lp1: vec3, lp2: vec3, dir: vec3) f32 {
    const proj = projectPointOntoVector(p, lp1, dir);
    var j: usize = 0;
    while (j < 3) : (j += 1) {
        if ((lp1[j] < proj[j] and lp2[j] < proj[j]) or (proj[j] < lp1[j] and proj[j] < lp2[j])) break;
    }
    if (j < 3) {
        const t = if (@abs(proj[j] - lp1[j]) < @abs(proj[j] - lp2[j])) sub(p, lp1) else sub(p, lp2);
        return lengthSquared(t);
    }
    return lengthSquared(sub(p, proj));
}

/// The bit trick: an approximate square root.
pub fn squareRootFloat(number: f32) f32 {
    const f: f32 = 1.5;
    const x = number * 0.5;
    const i: i32 = 0x5f3759df -% (@as(i32, @bitCast(number)) >> 1);
    var y: f32 = @bitCast(i);
    y = y * (f - (x * y * y));
    y = y * (f - (x * y * y));
    return number * y;
}

/// The smaller of the capsule's half width and half height.
fn capsuleRadius(halfwidth: f32, halfheight: f32) f32 {
    return if (halfheight < halfwidth) halfheight else halfwidth;
}

fn noCurves() bool {
    return query.cvarInteger(load.cm_noCurves) != 0;
}

fn setSolid(tw: *TraceWork) void {
    tw.trace.startsolid = 1;
    tw.trace.allsolid = 1;
    tw.trace.fraction = 0;
}

// ---- position testing -------------------------------------------------------------

pub fn testBoxInBrush(tw: *TraceWork, brush: *const load.Brush) void {
    if (brush.numsides == 0) return;
    // Special test for axial.
    for (0..3) |i| {
        if (brush.bounds[1][i] < tw.bounds[0][i]) return;
    }
    for (0..3) |i| {
        if (tw.bounds[1][i] < brush.bounds[0][i]) return;
    }
    // The first six planes are the axial planes, so only the rest are tested.
    var i: c_int = 6;
    while (i < brush.numsides) : (i += 1) {
        const plane = brush.sides.?[idx(i)].plane.?;
        const d1 = if (tw.sphere.use != 0) d: {
            // The plane distance adjusted for the radius, from the closest
            // point of the capsule to the plane.
            const dist = plane.dist + tw.sphere.radius;
            const t = dot(plane.normal, tw.sphere.offset);
            const startp = if (0 < t) sub(tw.start, tw.sphere.offset) else add(tw.start, tw.sphere.offset);
            break :d dot(startp, plane.normal) - dist;
        } else d: {
            // The plane distance adjusted for mins/maxs.
            const dist = plane.dist - dot(tw.offsets[plane.signbits], plane.normal);
            break :d dot(tw.start, plane.normal) - dist;
        };
        // Completely in front of the face: no intersection.
        if (0 < d1) return;
    }
    // Inside this brush.
    setSolid(tw);
    tw.trace.contents = brush.contents;
}

fn testInLeaf(tw: *TraceWork, leaf: *const load.Leaf) void {
    // The box against all brushes in the leaf.
    var k: c_int = 0;
    while (k < leaf.numLeafBrushes) : (k += 1) {
        const b = &cm.brushes.?[idx(cm.leafbrushes.?[idx(leaf.firstLeafBrush + k)])];
        if (b.checkcount == cm.checkcount) continue; // already checked this brush in another leaf
        b.checkcount = cm.checkcount;
        if (b.contents & tw.contents == 0) continue;
        testBoxInBrush(tw, b);
        if (tw.trace.allsolid != 0) return;
    }
    // Against all patches.
    if (noCurves()) return;
    k = 0;
    while (k < leaf.numLeafSurfaces) : (k += 1) {
        const patch = cm.surfaces.?[idx(cm.leafsurfaces.?[idx(leaf.firstLeafSurface + k)])] orelse continue;
        if (patch.checkcount == cm.checkcount) continue;
        patch.checkcount = cm.checkcount;
        if (patch.contents & tw.contents == 0) continue;
        if (CM_PositionTestInPatchCollide(tw, patch.pc) != 0) {
            setSolid(tw);
            tw.trace.contents = patch.contents;
            return;
        }
    }
}

/// The capsule of a model's bounds: its center, and its sizes about it.
const ModelCapsule = struct {
    offset: vec3,
    size: [2]vec3,

    fn of(model: c_int) ModelCapsule {
        var mins: vec3 = undefined;
        var maxs: vec3 = undefined;
        load.CM_ModelBounds(model, &mins, &maxs);
        var c: ModelCapsule = undefined;
        for (0..3) |i| {
            c.offset[i] = half(mins[i] + maxs[i]);
            c.size[0][i] = mins[i] - c.offset[i];
            c.size[1][i] = maxs[i] - c.offset[i];
        }
        return c;
    }
};

/// Capsule inside capsule.
fn testCapsuleInCapsule(tw: *TraceWork, model: c_int) void {
    const m = ModelCapsule.of(model);
    var top = add(tw.start, tw.sphere.offset);
    const bottom = sub(tw.start, tw.sphere.offset);
    const halfwidth = m.size[1][0];
    const halfheight = m.size[1][2];
    const radius = capsuleRadius(halfwidth, halfheight);
    const offs = halfheight - radius;

    const r = square(tw.sphere.radius + radius);
    // Do any of the spheres overlap?
    var p1 = m.offset;
    p1[2] += offs;
    if (lengthSquared(sub(p1, top)) < r) setSolid(tw);
    if (lengthSquared(sub(p1, bottom)) < r) setSolid(tw);
    var p2 = m.offset;
    p2[2] -= offs;
    if (lengthSquared(sub(p2, top)) < r) setSolid(tw);
    if (lengthSquared(sub(p2, bottom)) < r) setSolid(tw);
    // Between the cylinder's upper and lower bounds?
    if ((p1[2] <= top[2] and top[2] <= p2[2]) or (p1[2] <= bottom[2] and bottom[2] <= p2[2])) {
        // 2D coordinates: do the cylinders overlap?
        top[2] = 0;
        p1[2] = 0;
        if (lengthSquared(sub(top, p1)) < r) setSolid(tw);
    }
}

/// Swaps the roles for a box against a capsule model: the capsule (at the
/// model's center) is swept against the box, as a temporary box model.
fn boxAsCapsule(tw: *TraceWork, model: c_int) *load.Model {
    const m = ModelCapsule.of(model);
    for (0..3) |i| {
        tw.start[i] -= m.offset[i];
        tw.end[i] -= m.offset[i];
    }
    // Replace the bounding box with the capsule.
    tw.sphere.use = 1;
    tw.sphere.radius = capsuleRadius(m.size[1][0], m.size[1][2]);
    tw.sphere.halfheight = m.size[1][2];
    tw.sphere.offset = .{ 0, 0, m.size[1][2] - tw.sphere.radius };
    // Replace the capsule with the bounding box.
    const h = load.CM_TempBoxModel(&tw.size[0], &tw.size[1], 0);
    return load.CM_ClipHandleToModel(h);
}

fn positionTest(tw: *TraceWork) void {
    var leafs: [MAX_POSITION_LEAFS]c_int = undefined;
    // The leaves touched.
    var ll: query.LeafList = .{
        .count = 0,
        .maxcount = MAX_POSITION_LEAFS,
        .overflowed = 0,
        .list = &leafs,
        .bounds = .{ add(tw.start, tw.size[0]), add(tw.start, tw.size[1]) },
        .lastLeaf = 0,
        .storeLeafs = &query.CM_StoreLeafs,
    };
    for (0..3) |i| {
        ll.bounds[0][i] -= 1;
        ll.bounds[1][i] += 1;
    }
    cm.checkcount +%= 1;
    query.CM_BoxLeafnums_r(&ll, 0);
    cm.checkcount +%= 1;
    // Their contents.
    for (leafs[0..idx(ll.count)]) |leaf| {
        testInLeaf(tw, &cm.leafs.?[idx(leaf)]);
        if (tw.trace.allsolid != 0) break;
    }
}

// ---- tracing ----------------------------------------------------------------------

fn traceThroughPatch(tw: *TraceWork, patch: *const load.Patch) void {
    load.c_patch_traces +%= 1;
    const old = tw.trace.fraction;
    CM_TraceThroughPatchCollide(tw, patch.pc);
    if (tw.trace.fraction < old) {
        tw.trace.surfaceFlags = patch.surfaceFlags;
        tw.trace.contents = patch.contents;
    }
}

pub fn traceThroughBrush(tw: *TraceWork, brush: *const load.Brush) void {
    var enterFrac: f32 = -1;
    var leaveFrac: f32 = 1;
    var clipplane: ?*const Plane = null;
    var leadside: ?*const load.BrushSide = null;

    if (brush.numsides == 0) return;
    load.c_brush_traces +%= 1;

    var getout = false;
    var startout = false;
    // The latest time the trace crosses a plane towards the interior, and
    // the earliest time it crosses one towards the exterior.
    var i: c_int = 0;
    while (i < brush.numsides) : (i += 1) {
        const side = &brush.sides.?[idx(i)];
        const plane = side.plane.?;
        var d1: f32 = undefined;
        var d2: f32 = undefined;
        if (tw.sphere.use != 0) {
            // The plane distance adjusted for the radius, from the closest
            // point of the capsule to the plane.
            const dist = plane.dist + tw.sphere.radius;
            const t = dot(plane.normal, tw.sphere.offset);
            const startp = if (0 < t) sub(tw.start, tw.sphere.offset) else add(tw.start, tw.sphere.offset);
            const endp = if (0 < t) sub(tw.end, tw.sphere.offset) else add(tw.end, tw.sphere.offset);
            d1 = dot(startp, plane.normal) - dist;
            d2 = dot(endp, plane.normal) - dist;
        } else {
            // The plane distance adjusted for mins/maxs.
            const dist = plane.dist - dot(tw.offsets[plane.signbits], plane.normal);
            d1 = dot(tw.start, plane.normal) - dist;
            d2 = dot(tw.end, plane.normal) - dist;
        }
        if (0 < d2) getout = true; // the end point is not in solid
        if (0 < d1) startout = true;

        // Completely in front of the face: no intersection with the brush.
        if (0 < d1 and (SURFACE_CLIP_EPSILON <= @as(f64, d2) or d1 <= d2)) return;
        // Not crossing the plane: it isn't relevant.
        if (d1 <= 0 and d2 <= 0) continue;

        // Crosses the face.
        if (d2 < d1) { // enter
            var f: f32 = cast(f32, (@as(f64, d1) - SURFACE_CLIP_EPSILON) / @as(f64, d1 - d2));
            if (f < 0) f = 0;
            if (enterFrac < f) {
                enterFrac = f;
                clipplane = plane;
                leadside = side;
            }
        } else { // leave
            var f: f32 = cast(f32, (@as(f64, d1) + SURFACE_CLIP_EPSILON) / @as(f64, d1 - d2));
            if (1 < f) f = 1;
            if (f < leaveFrac) leaveFrac = f;
        }
    }

    // All planes have been checked, and the trace was not completely
    // outside the brush.
    if (!startout) { // the start point was inside the brush
        tw.trace.startsolid = 1;
        if (!getout) {
            tw.trace.allsolid = 1;
            tw.trace.fraction = 0;
            tw.trace.contents = brush.contents;
        }
        return;
    }
    if (enterFrac < leaveFrac and -1 < enterFrac and enterFrac < tw.trace.fraction) {
        if (enterFrac < 0) enterFrac = 0;
        tw.trace.fraction = enterFrac;
        tw.trace.plane = clipplane.?.*;
        tw.trace.surfaceFlags = leadside.?.surfaceFlags;
        tw.trace.contents = brush.contents;
    }
}

fn traceThroughLeaf(tw: *TraceWork, leaf: *const load.Leaf) void {
    // The line against all brushes in the leaf.
    var k: c_int = 0;
    while (k < leaf.numLeafBrushes) : (k += 1) {
        const b = &cm.brushes.?[idx(cm.leafbrushes.?[idx(leaf.firstLeafBrush + k)])];
        if (b.checkcount == cm.checkcount) continue; // already checked this brush in another leaf
        b.checkcount = cm.checkcount;
        if (b.contents & tw.contents == 0) continue;
        if (query.CM_BoundsIntersect(&tw.bounds[0], &tw.bounds[1], &b.bounds[0], &b.bounds[1]) == 0) continue;
        traceThroughBrush(tw, b);
        if (tw.trace.fraction == 0) return;
    }
    // Against all patches in the leaf.
    if (noCurves()) return;
    k = 0;
    while (k < leaf.numLeafSurfaces) : (k += 1) {
        const patch = cm.surfaces.?[idx(cm.leafsurfaces.?[idx(leaf.firstLeafSurface + k)])] orelse continue;
        if (patch.checkcount == cm.checkcount) continue; // already checked this patch in another leaf
        patch.checkcount = cm.checkcount;
        if (patch.contents & tw.contents == 0) continue;
        traceThroughPatch(tw, patch);
        if (tw.trace.fraction == 0) return;
    }
}

/// Records a hit on a capsule part at `fraction` of start..end, with the
/// normal from `center` (flattened for a cylinder).
fn hitCapsule(tw: *TraceWork, fraction: f32, start: vec3, end: vec3, center: vec3, radius: f32, flat: bool) void {
    tw.trace.fraction = fraction;
    var intersection = ma(start, fraction, sub(end, start));
    var dir = sub(intersection, center);
    if (flat) dir[2] = 0;
    const s = 1 / (radius + RADIUS_EPSILON);
    tw.trace.plane.normal = scale(dir, s);
    intersection = add(tw.modelOrigin, intersection);
    tw.trace.plane.dist = dot(tw.trace.plane.normal, intersection);
    tw.trace.contents = CONTENTS_BODY;
}

/// Square(radius + SURFACE_CLIP_EPSILON) < l2, in double.
fn beyondEpsilon(radius: f32, l2: f32) bool {
    const r = @as(f64, radius) + SURFACE_CLIP_EPSILON;
    return r * r < @as(f64, l2);
}

/// The first intersection of the ray with the sphere.
pub fn traceThroughSphere(tw: *TraceWork, origin: vec3, radius: f32, start: vec3, end: vec3) void {
    // Inside the sphere?
    if (lengthSquared(sub(start, origin)) < square(radius)) {
        tw.trace.fraction = 0;
        tw.trace.startsolid = 1;
        // All solid?
        if (lengthSquared(sub(end, origin)) < square(radius)) tw.trace.allsolid = 1;
        return;
    }
    var dir = sub(end, start);
    const length = VectorNormalize(&dir);
    const l1 = distanceFromLineSquared(origin, start, end, dir);
    const l2 = lengthSquared(sub(end, origin));
    // No intersection with the sphere, and the end point at least an
    // epsilon away.
    if (square(radius) <= l1 and beyondEpsilon(radius, l2)) return;

    //  | origin - (start + t * dir) | = radius, with dir normalized (a = 1)
    const v1 = sub(start, origin);
    const b = 2.0 * (dir[0] * v1[0] + dir[1] * v1[1] + dir[2] * v1[2]);
    const c = v1[0] * v1[0] + v1[1] * v1[1] + v1[2] * v1[2] - (radius + RADIUS_EPSILON) * (radius + RADIUS_EPSILON);
    const d = b * b - 4.0 * c;
    // d == 0 would slide along the sphere; d < 0 is no intersection.
    if (0 < d) {
        const sqrtd = squareRootFloat(d);
        var fraction = (-b - sqrtd) * 0.5;
        if (fraction < 0) fraction = 0 else fraction /= length;
        if (fraction < tw.trace.fraction) hitCapsule(tw, fraction, start, end, origin, radius, false);
    }
}

/// The first intersection of the ray with the vertical cylinder, which
/// extends `halfheight` above and below `origin`.
pub fn traceThroughVerticalCylinder(tw: *TraceWork, origin: vec3, radius: f32, halfheight: f32, start: vec3, end: vec3) void {
    // 2D coordinates.
    const start2d: vec3 = .{ start[0], start[1], 0 };
    const end2d: vec3 = .{ end[0], end[1], 0 };
    const org2d: vec3 = .{ origin[0], origin[1], 0 };
    // Between the lower and upper bounds, and inside the cylinder?
    if (start[2] <= origin[2] + halfheight and origin[2] - halfheight <= start[2]) {
        if (lengthSquared(sub(start2d, org2d)) < square(radius)) {
            tw.trace.fraction = 0;
            tw.trace.startsolid = 1;
            if (lengthSquared(sub(end2d, org2d)) < square(radius)) tw.trace.allsolid = 1;
            return;
        }
    }
    var dir = sub(end2d, start2d);
    const length = VectorNormalize(&dir);
    const l1 = distanceFromLineSquared(org2d, start2d, end2d, dir);
    const l2 = lengthSquared(sub(end2d, org2d));
    // No intersection with the cylinder, and the end point at least an
    // epsilon away.
    if (square(radius) <= l1 and beyondEpsilon(radius, l2)) return;

    // (v1[0] + t * dir[0]) ^ 2 + (v1[1] + t * dir[1]) ^ 2 = radius ^ 2,
    // with dir normalized (a = 1)
    const v1 = sub(start, origin);
    const b = 2.0 * (v1[0] * dir[0] + v1[1] * dir[1]);
    const c = v1[0] * v1[0] + v1[1] * v1[1] - (radius + RADIUS_EPSILON) * (radius + RADIUS_EPSILON);
    const d = b * b - 4.0 * c;
    if (0 < d) {
        const sqrtd = squareRootFloat(d);
        var fraction = (-b - sqrtd) * 0.5;
        if (fraction < 0) fraction = 0 else fraction /= length;
        if (fraction < tw.trace.fraction) {
            const intersection = ma(start, fraction, sub(end, start));
            // Between the cylinder's lower and upper bounds?
            if (intersection[2] <= origin[2] + halfheight and origin[2] - halfheight <= intersection[2]) {
                hitCapsule(tw, fraction, start, end, origin, radius, true);
            }
        }
    }
}

/// Capsule against capsule (not rotated).
fn traceCapsuleThroughCapsule(tw: *TraceWork, model: c_int) void {
    var mins: vec3 = undefined;
    var maxs: vec3 = undefined;
    load.CM_ModelBounds(model, &mins, &maxs);
    // The trace's bounds against the capsule's.
    for (0..3) |i| {
        if (maxs[i] + RADIUS_EPSILON < tw.bounds[0][i]) return;
    }
    for (0..3) |i| {
        if (tw.bounds[1][i] < mins[i] - RADIUS_EPSILON) return;
    }
    // The top and bottom sphere centers at the start and end of the trace.
    const starttop = add(tw.start, tw.sphere.offset);
    const startbottom = sub(tw.start, tw.sphere.offset);
    const endtop = add(tw.end, tw.sphere.offset);
    const endbottom = sub(tw.end, tw.sphere.offset);

    // The top and bottom spheres of the capsule collided with.
    const m = ModelCapsule.of(model);
    const halfheight = m.size[1][2];
    var radius = capsuleRadius(m.size[1][0], halfheight);
    const offs = halfheight - radius;
    var top = m.offset;
    top[2] += offs;
    var bottom = m.offset;
    bottom[2] -= offs;
    // Expand the radius of the spheres.
    radius += tw.sphere.radius;
    // With horizontal movement, the cylinders, whose combined height is
    // both cylinders' less both spheres' radius.
    if (tw.start[0] != tw.end[0] or tw.start[1] != tw.end[1]) {
        const h = halfheight + tw.sphere.halfheight - radius;
        if (0 < h) traceThroughVerticalCylinder(tw, m.offset, radius, h, tw.start, tw.end);
    }
    // The spheres.
    traceThroughSphere(tw, top, radius, startbottom, endbottom);
    traceThroughSphere(tw, bottom, radius, starttop, endtop);
}

/// traceThroughBrush for a box, with the brush's planes as near.zig has them
pub fn traceThroughFours(tw: *TraceWork, from: *const load.Brush, fours: []const near.Four) void {
    if (fours.len == 0) return;
    load.c_brush_traces +%= 1;

    const V4 = near.V4;
    const none: V4 = @splat(0);
    var enterFrac: f32 = -1;
    var leaveFrac: f32 = 1;
    var lead: usize = 0;
    var getout = false;
    var startout = false;
    for (fours, 0..) |*four, group| {
        // The plane distances adjusted for mins/maxs: tw.offsets' corner.
        var corner: [3]V4 = undefined;
        for (&corner, 0..) |*x, i| {
            x.* = @select(f32, four.normal[i] < none, @as(V4, @splat(tw.size[1][i])), @as(V4, @splat(tw.size[0][i])));
        }
        const dist = four.dist - (corner[0] * four.normal[0] + corner[1] * four.normal[1] + corner[2] * four.normal[2]);
        const d1 = near.dot4(tw.start, &four.normal) - dist;
        const d2 = near.dot4(tw.end, &four.normal) - dist;
        const out1 = four.there & (none < d1);
        const out2 = four.there & (none < d2);
        // Completely in front of one of them (an epsilon is a float too).
        if (@reduce(.Or, out1 & ((@as(V4, @splat(SURFACE_CLIP_EPSILON)) <= d2) | (d1 <= d2)))) return;
        getout = getout or @reduce(.Or, out2);
        startout = startout or @reduce(.Or, out1);

        var crossed: u4 = @bitCast(four.there & ~((d1 <= none) & (d2 <= none)));
        while (crossed != 0) : (crossed &= crossed - 1) {
            const k = @ctz(crossed);
            const a: [4]f32 = d1;
            const z: [4]f32 = d2;
            if (z[k] < a[k]) { // enter
                var f: f32 = cast(f32, (@as(f64, a[k]) - SURFACE_CLIP_EPSILON) / @as(f64, a[k] - z[k]));
                if (f < 0) f = 0;
                if (enterFrac < f) {
                    enterFrac = f;
                    lead = group * 4 + k;
                }
            } else { // leave
                var f: f32 = cast(f32, (@as(f64, a[k]) + SURFACE_CLIP_EPSILON) / @as(f64, a[k] - z[k]));
                if (1 < f) f = 1;
                if (f < leaveFrac) leaveFrac = f;
            }
        }
    }
    if (!startout) {
        tw.trace.startsolid = 1;
        if (!getout) {
            tw.trace.allsolid = 1;
            tw.trace.fraction = 0;
            tw.trace.contents = from.contents;
        }
        return;
    }
    if (enterFrac < leaveFrac and -1 < enterFrac and enterFrac < tw.trace.fraction) {
        if (enterFrac < 0) enterFrac = 0;
        const side = &from.sides.?[lead];
        tw.trace.fraction = enterFrac;
        tw.trace.plane = side.plane.?.*;
        tw.trace.surfaceFlags = side.surfaceFlags;
        tw.trace.contents = from.contents;
    }
}

/// The same as the functions above and below, through the map as near.zig has
/// it.
const Walk = struct {
    tw: *TraceWork,
    n: *const near.Near,
    limits: near.Limits,

    fn init(tw: *TraceWork, n: *const near.Near) Walk {
        return .{ .tw = tw, .n = n, .limits = .of(tw.bounds[0], tw.bounds[1]) };
    }

    /// traceThroughLeaf's brushes; whether the trace is over
    fn brushes(w: *const Walk, list: []const near.Entry) bool {
        for (list) |*e| {
            if (w.limits.apart(e) or e.contents & w.tw.contents == 0) continue;
            const b = &w.n.brushes[e.brush];
            if (b.seen == cm.checkcount) continue; // already checked this brush in another leaf
            b.seen = cm.checkcount;
            const from = &cm.brushes.?[e.brush];
            if (w.tw.sphere.use != 0) traceThroughBrush(w.tw, from) else traceThroughFours(w.tw, from, w.n.foursOf(b));
            if (w.tw.trace.fraction == 0) return true;
        }
        return false;
    }

    /// traceThroughLeaf, for the world's
    fn leaf(w: *const Walk, num: usize) void {
        const tw = w.tw;
        if (w.brushes(w.n.listOf(&cm.leafs.?[num]).?)) return;
        const curves = w.n.curves[num];
        if (curves.count == 0 or noCurves()) return;
        for (w.n.patches[curves.first..][0..curves.count]) |patch| {
            if (patch.checkcount == cm.checkcount) continue;
            patch.checkcount = cm.checkcount;
            if (patch.contents & tw.contents == 0) continue;
            traceThroughPatch(tw, patch);
            if (tw.trace.fraction == 0) return;
        }
    }

    /// traceThroughTree
    fn tree(w: *const Walk, start: c_int, p1f_in: f32, p2f: f32, p1_in: vec3, p2: vec3) void {
        const tw = w.tw;
        var num = start;
        var p1f = p1f_in;
        var p1 = p1_in;
        while (true) {
            if (tw.trace.fraction <= p1f) return; // already hit something nearer
            if (num < 0) return w.leaf(idx(-1 - num));
            const node = &w.n.nodes[idx(num)];
            var t1: f32 = undefined;
            var t2: f32 = undefined;
            var offset: f32 = undefined;
            if (node.type < 3) {
                t1 = p1[node.type] - node.dist;
                t2 = p2[node.type] - node.dist;
                offset = tw.extents[node.type];
            } else {
                t1 = dot(node.normal, p1) - node.dist;
                t2 = dot(node.normal, p2) - node.dist;
                offset = if (tw.isPoint != 0) 0 else 2048;
            }
            if (offset + 1 <= t1 and offset + 1 <= t2) {
                num = node.children[0];
                continue;
            }
            if (t1 < -offset - 1 and t2 < -offset - 1) {
                num = node.children[1];
                continue;
            }
            const cross: Cross = .of(t1, t2, offset);
            // Up to the node, and past it.
            w.tree(node.children[cross.side], p1f, p1f + (p2f - p1f) * cross.frac, p1, between(p1, p2, cross.frac));
            p1 = between(p1, p2, cross.frac2);
            p1f = p1f + (p2f - p1f) * cross.frac2;
            num = node.children[cross.side ^ 1];
        }
    }
};

/// Where a trace crosses a node's plane, SURFACE_CLIP_EPSILON on the near side
const Cross = struct {
    side: usize,
    frac: f32,
    frac2: f32,

    fn of(t1: f32, t2: f32, offset: f32) Cross {
        var x: Cross = .{ .side = 0, .frac = 1, .frac2 = 0 };
        if (t1 < t2) {
            const idist: f32 = cast(f32, 1.0 / @as(f64, t1 - t2));
            x.side = 1;
            x.frac2 = cast(f32, (@as(f64, t1 + offset) + SURFACE_CLIP_EPSILON) * idist);
            x.frac = cast(f32, (@as(f64, t1 - offset) + SURFACE_CLIP_EPSILON) * idist);
        } else if (t2 < t1) {
            const idist: f32 = cast(f32, 1.0 / @as(f64, t1 - t2));
            x.frac2 = cast(f32, (@as(f64, t1 - offset) - SURFACE_CLIP_EPSILON) * idist);
            x.frac = cast(f32, (@as(f64, t1 + offset) + SURFACE_CLIP_EPSILON) * idist);
        }
        if (x.frac < 0) x.frac = 0;
        if (1 < x.frac) x.frac = 1;
        if (x.frac2 < 0) x.frac2 = 0;
        if (1 < x.frac2) x.frac2 = 1;
        return x;
    }
};

fn between(a: vec3, b: vec3, t: f32) vec3 {
    var p: vec3 = undefined;
    for (&p, a, b) |*x, from, to| x.* = from + t * (to - from);
    return p;
}

/// Visits the leaves from start to end.  For a point they come in order;
/// a larger volume can hit something in a later leaf at a smaller fraction.
fn traceThroughTree(tw: *TraceWork, num: c_int, p1f: f32, p2f: f32, p1: vec3, p2: vec3) void {
    if (tw.trace.fraction <= p1f) return; // already hit something nearer
    if (num < 0) { // a leaf
        traceThroughLeaf(tw, &cm.leafs.?[idx(-1 - num)]);
        return;
    }
    // The points' distances to the separating plane, and the offset for
    // the size of the box.
    const node = &cm.nodes.?[idx(num)];
    const plane = node.plane.?;
    var t1: f32 = undefined;
    var t2: f32 = undefined;
    var offset: f32 = undefined;
    if (plane.type < 3) {
        t1 = p1[plane.type] - plane.dist;
        t2 = p2[plane.type] - plane.dist;
        offset = tw.extents[plane.type];
    } else {
        t1 = dot(plane.normal, p1) - plane.dist;
        t2 = dot(plane.normal, p2) - plane.dist;
        offset = if (tw.isPoint != 0) 0 else 2048; // "this is silly"
    }

    // Which sides are needed?
    if (offset + 1 <= t1 and offset + 1 <= t2) {
        traceThroughTree(tw, node.children[0], p1f, p2f, p1, p2);
        return;
    }
    if (t1 < -offset - 1 and t2 < -offset - 1) {
        traceThroughTree(tw, node.children[1], p1f, p2f, p1, p2);
        return;
    }

    const cross: Cross = .of(t1, t2, offset);
    // Up to the node, and past it.
    traceThroughTree(tw, node.children[cross.side], p1f, p1f + (p2f - p1f) * cross.frac, p1, between(p1, p2, cross.frac));
    traceThroughTree(tw, node.children[cross.side ^ 1], p1f + (p2f - p1f) * cross.frac2, p2f, between(p1, p2, cross.frac2), p2);
}

fn trace(results: *Trace, start: *const vec3, end: *const vec3, mins_in: ?*const vec3, maxs_in: ?*const vec3, model: c_int, origin: *const vec3, brushmask: c_int, capsule: c_int, sphere: ?*const Sphere) void {
    const cmod = load.CM_ClipHandleToModel(model);
    cm.checkcount +%= 1; // for multi-check avoidance
    load.c_traces +%= 1; // for statistics, may be zeroed

    // A default trace: the whole distance until shown otherwise.
    var tw = std.mem.zeroes(TraceWork);
    tw.trace.fraction = 1;
    tw.modelOrigin = origin.*;
    if (cm.numNodes == 0) { // map not loaded, shouldn't happen
        results.* = tw.trace;
        return;
    }
    // NULL is 0,0,0.
    const mins = mins_in orelse &vec3_origin;
    const maxs = maxs_in orelse &vec3_origin;
    tw.contents = brushmask;

    // Symmetric mins and maxs, which avoids complications with the plane
    // expansion of rotated brush models.
    for (0..3) |i| {
        const offset = half(mins[i] + maxs[i]);
        tw.size[0][i] = mins[i] - offset;
        tw.size[1][i] = maxs[i] - offset;
        tw.start[i] = start[i] + offset;
        tw.end[i] = end[i] + offset;
    }

    if (sphere) |s| {
        tw.sphere = s.*;
    } else {
        tw.sphere.use = capsule;
        tw.sphere.radius = capsuleRadius(tw.size[1][0], tw.size[1][2]);
        tw.sphere.halfheight = tw.size[1][2];
        tw.sphere.offset = .{ 0, 0, tw.size[1][2] - tw.sphere.radius };
    }

    tw.maxOffset = tw.size[1][0] + tw.size[1][1] + tw.size[1][2];
    // offsets[signbits]: the vector from the origin to the corner.
    for (0..8) |k| {
        for (0..3) |j| tw.offsets[k][j] = tw.size[(k >> @intCast(j)) & 1][j];
    }

    // The bounds.
    for (0..3) |i| {
        const lo = if (tw.start[i] < tw.end[i]) tw.start[i] else tw.end[i];
        const hi = if (tw.start[i] < tw.end[i]) tw.end[i] else tw.start[i];
        if (tw.sphere.use != 0) {
            const off: f64 = @abs(tw.sphere.offset[i]);
            tw.bounds[0][i] = cast(f32, @as(f64, lo) - off - @as(f64, tw.sphere.radius));
            tw.bounds[1][i] = cast(f32, @as(f64, hi) + off + @as(f64, tw.sphere.radius));
        } else {
            tw.bounds[0][i] = lo + tw.size[0][i];
            tw.bounds[1][i] = hi + tw.size[1][i];
        }
    }

    if (start[0] == end[0] and start[1] == end[1] and start[2] == end[2]) {
        // A position test.
        if (model == 0) {
            positionTest(&tw);
        } else if (model == CAPSULE_MODEL_HANDLE) {
            if (tw.sphere.use != 0) {
                testCapsuleInCapsule(&tw, model);
            } else {
                testInLeaf(&tw, &boxAsCapsule(&tw, model).leaf);
            }
        } else {
            testInLeaf(&tw, &cmod.leaf);
        }
    } else {
        // A point?
        if (tw.size[0][0] == 0 and tw.size[0][1] == 0 and tw.size[0][2] == 0) {
            tw.isPoint = 1;
            tw.extents = .{ 0, 0, 0 };
        } else {
            tw.isPoint = 0;
            tw.extents = tw.size[1];
        }
        // Sweeping through the world, or a model.
        if (model == 0) {
            if (near.get()) |n| {
                const w: Walk = .init(&tw, n);
                w.tree(0, 0, 1, tw.start, tw.end);
            } else traceThroughTree(&tw, 0, 0, 1, tw.start, tw.end);
        } else if (model == CAPSULE_MODEL_HANDLE) {
            if (tw.sphere.use != 0) {
                traceCapsuleThroughCapsule(&tw, model);
            } else {
                traceThroughLeaf(&tw, &boxAsCapsule(&tw, model).leaf);
            }
        } else {
            traceThroughLeaf(&tw, &cmod.leaf);
        }
    }

    // The end position from the original, unmodified start and end.
    if (tw.trace.fraction == 1) {
        tw.trace.endpos = end.*;
    } else {
        for (0..3) |i| tw.trace.endpos[i] = start[i] + tw.trace.fraction * (end[i] - start[i]);
    }
    results.* = tw.trace;
}

// ---- the C ABI --------------------------------------------------------------------

pub export fn CM_BoxTrace(results: *Trace, start: *const vec3, end: *const vec3, mins: ?*const vec3, maxs: ?*const vec3, model: c_int, brushmask: c_int, capsule: c_int) void {
    trace(results, start, end, mins, maxs, model, &vec3_origin, brushmask, capsule, null);
}

/// CM_BoxTrace through a model moved to `origin` and turned by `angles`.
pub export fn CM_TransformedBoxTrace(results: *Trace, start: *const vec3, end: *const vec3, mins_in: ?*const vec3, maxs_in: ?*const vec3, model: c_int, brushmask: c_int, origin: *const vec3, angles: *const vec3, capsule: c_int) void {
    const mins = mins_in orelse &vec3_origin;
    const maxs = maxs_in orelse &vec3_origin;

    // Symmetric mins and maxs, as in trace().
    var size: [2]vec3 = undefined;
    var start_l: vec3 = undefined;
    var end_l: vec3 = undefined;
    for (0..3) |i| {
        const offset = half(mins[i] + maxs[i]);
        size[0][i] = mins[i] - offset;
        size[1][i] = maxs[i] - offset;
        start_l[i] = start[i] + offset;
        end_l[i] = end[i] + offset;
    }
    // Less the origin.
    start_l = sub(start_l, origin.*);
    end_l = sub(end_l, origin.*);

    const rotated = model != BOX_MODEL_HANDLE and (angles[0] != 0 or angles[1] != 0 or angles[2] != 0);

    const halfheight = size[1][2];
    var sphere: Sphere = .{
        .use = capsule,
        .radius = capsuleRadius(size[1][0], halfheight),
        .halfheight = halfheight,
        .offset = undefined,
    };
    const t = halfheight - sphere.radius;

    // The trace line (start-end) is rotated, not the model: still wrong for
    // boxes, whose swept box is not rotated (rotating it or the model would
    // spoil the brush bevels), but right for capsules, which rotate too.
    var matrix: [3]vec3 = undefined;
    if (rotated) {
        matrix = createRotationMatrix(angles);
        rotatePoint(&start_l, matrix);
        rotatePoint(&end_l, matrix);
        // The capsule's offset, rotated.
        sphere.offset = .{ matrix[0][2] * t, -matrix[1][2] * t, matrix[2][2] * t };
    } else {
        sphere.offset = .{ 0, 0, t };
    }

    var tr: Trace = undefined;
    trace(&tr, &start_l, &end_l, &size[0], &size[1], model, origin, brushmask, capsule, &sphere);

    // A hit plane of a rotated model, rotated back.
    if (rotated and tr.fraction != 1.0) rotatePoint(&tr.plane.normal, transposeMatrix(matrix));

    // The end position again: trace() may have rotated and offset it.
    for (0..3) |i| tr.endpos[i] = start[i] + tr.fraction * (end[i] - start[i]);
    results.* = tr;
}
