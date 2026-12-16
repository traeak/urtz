//! Native port of the ioq3 clip-model box trace (`cm_trace.c`).
//!
//! Core collision primitive: sweep an axis-aligned box through a convex brush
//! (`CM_TraceThroughBrush`) and walk the BSP clip tree (`CM_TraceThroughTree` /
//! `CM_TraceThroughLeaf`) to find the entry fraction / clip plane.
//!
//! The clip-model types here mirror `load.zig` (identical `extern struct`
//! layout) so the port is self-contained and testable without the engine's C
//! link graph.  When wiring to a real loaded map, pass `load.zig`'s `cm`
//! fields into `ClipMap`.  Patch (curve) tracing and the oriented-capsule /
//! transformed-brush paths remain in C.

const std = @import("std");

pub const SURFACE_CLIP_EPSILON: f32 = 0.125;

const Vec3 = [3]f32;

// --- clip-model type mirrors (layout-identical to load.zig) ------------------

pub const Plane = extern struct {
    normal: Vec3,
    dist: f32,
    type: u8,
    signbits: u8,
    pad: [2]u8,
};

pub const BrushSide = extern struct {
    plane: ?*const Plane,
    surfaceFlags: c_int,
    shaderNum: c_int,
};

pub const Brush = extern struct {
    shaderNum: c_int,
    contents: c_int,
    bounds: [2]Vec3,
    numsides: c_int,
    sides: ?[*]const BrushSide,
    checkcount: c_int,
};

pub const Node = extern struct {
    plane: ?*const Plane,
    children: [2]c_int,
};

pub const Leaf = extern struct {
    cluster: c_int,
    area: c_int,
    firstLeafBrush: c_int,
    numLeafBrushes: c_int,
    firstLeafSurface: c_int,
    numLeafSurfaces: c_int,
};

/// Traces a box sweep against one patch-collide (opaque pointer to a
/// `patch.PatchCollide`).  Lets `trace.zig` visit patches without importing
/// `patch.zig` (avoids a circular import).
pub const PatchTraceFn = *const fn (sw: *BoxSweep, pc: *const anyopaque) void;

/// The subset of `cm_s` (load.zig `ClipMap`) the trace needs.  Pass the real
/// loaded map's fields here.
pub const ClipMap = struct {
    numNodes: c_int = 0,
    nodes: ?[*]const Node = null,
    numLeafs: c_int = 0,
    leafs: ?[*]const Leaf = null,
    numLeafBrushes: c_int = 0,
    leafbrushes: ?[*]const c_int = null,
    numBrushes: c_int = 0,
    brushes: ?[*]Brush = null,
    checkcount: c_int = 0,
    // patch (curve) data — optional; when patch_trace is null, patches are skipped
    numLeafSurfaces: c_int = 0,
    leafsurfaces: ?[*]const c_int = null,
    numSurfaces: c_int = 0,
    surfaces: ?[*]const ?*anyopaque = null,
    patch_trace: ?PatchTraceFn = null,
    // position-test (pointcontents) hook + per-surface contents mask
    surface_contents: ?[*]const i32 = null,
    patch_pos_test: ?PatchPosTestFn = null,
};

/// Position test against one patch-collide (opaque `*patch.PatchCollide`).
/// Returns true if the sweep's start is inside the patch.
pub const PatchPosTestFn = *const fn (sw: *BoxSweep, pc: *const anyopaque) bool;

/// Oriented-capsule parameters (the C's `sphere_t`).  When `use` is true the
/// swept volume is a capsule (two spheres + a cylinder) rather than a box.
pub const Capsule = struct {
    use: bool = false,
    radius: f32 = 0,
    halfheight: f32 = 0,
    offset: Vec3 = .{ 0, 0, 0 },
};

/// Mirrors `traceWork_t`'s box-sweep fields (sphere/capsule path omitted —
/// pmove uses the box path).
pub const BoxSweep = struct {
    start: Vec3 = .{ 0, 0, 0 },
    end: Vec3 = .{ 0, 0, 0 },
    size: [2]Vec3 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    offsets: [8]Vec3 = undefined,
    max_offset: f32 = 0,
    extents: Vec3 = .{ 0, 0, 0 },
    bounds: [2]Vec3 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    is_point: bool = false,
    contents: i32 = 0,
    model_origin: Vec3 = .{ 0, 0, 0 },
    // running trace result
    fraction: f32 = 1.0,
    plane: Plane = .{ .normal = .{ 0, 0, 0 }, .dist = 0, .type = 0, .signbits = 0, .pad = .{ 0, 0 } },
    surface_flags: i32 = 0,
    trace_contents: i32 = 0,
    startsolid: bool = false,
    allsolid: bool = false,
    sphere: Capsule = .{},
};

pub fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// AABB overlap with the clip epsilon, as `CM_BoundsIntersect`.
pub fn boundsIntersect(a_min: Vec3, a_max: Vec3, b_min: Vec3, b_max: Vec3) bool {
    if (a_max[0] < b_min[0] - SURFACE_CLIP_EPSILON) return false;
    if (a_max[1] < b_min[1] - SURFACE_CLIP_EPSILON) return false;
    if (a_max[2] < b_min[2] - SURFACE_CLIP_EPSILON) return false;
    if (a_min[0] > b_max[0] + SURFACE_CLIP_EPSILON) return false;
    if (a_min[1] > b_max[1] + SURFACE_CLIP_EPSILON) return false;
    if (a_min[2] > b_max[2] + SURFACE_CLIP_EPSILON) return false;
    return true;
}

/// The 8 corner-offset vectors from the symmetric box size: `offsets[signbits]`
/// picks `size[0]`/`size[1]` per axis (bit0=x, bit1=y, bit2=z).
pub fn setupOffsets(sw: *BoxSweep) void {
    sw.max_offset = sw.size[1][0] + sw.size[1][1] + sw.size[1][2];
    var s: usize = 0;
    while (s < 8) : (s += 1) {
        sw.offsets[s][0] = sw.size[s & 1][0];
        sw.offsets[s][1] = sw.size[(s >> 1) & 1][1];
        sw.offsets[s][2] = sw.size[(s >> 2) & 1][2];
    }
}

/// Faithful port of `CM_TraceThroughBrush` (box path, cm_trace.c:583+).
pub fn traceThroughBrush(sw: *BoxSweep, brush: *const Brush) void {
    var enter_frac: f32 = -1.0;
    var leave_frac: f32 = 1.0;
    var clipplane: ?*const Plane = null;
    var leadside: ?*const BrushSide = null;

    if (brush.numsides == 0) return;

    var getout = false;
    var startout = false;

    const sides = brush.sides orelse return;
    var i: c_int = 0;
    while (i < brush.numsides) : (i += 1) {
        const side = &sides[@intCast(i)];
        const plane = side.plane orelse continue;

        const dist = plane.dist - dot(sw.offsets[plane.signbits], plane.normal);
        const d1 = dot(sw.start, plane.normal) - dist;
        const d2 = dot(sw.end, plane.normal) - dist;

        if (d2 > 0) getout = true;
        if (d1 > 0) startout = true;

        // completely in front of face → no intersection with the whole brush
        if (d1 > 0 and (d2 >= SURFACE_CLIP_EPSILON or d2 >= d1)) return;
        // doesn't cross the plane → irrelevant
        if (d1 <= 0 and d2 <= 0) continue;

        if (d1 > d2) { // enter
            var f = (d1 - SURFACE_CLIP_EPSILON) / (d1 - d2);
            if (f < 0) f = 0;
            if (f > enter_frac) {
                enter_frac = f;
                clipplane = plane;
                leadside = side;
            }
        } else { // leave
            var f = (d1 + SURFACE_CLIP_EPSILON) / (d1 - d2);
            if (f > 1) f = 1;
            if (f < leave_frac) leave_frac = f;
        }
    }

    if (!startout) { // original point inside brush
        sw.startsolid = true;
        if (!getout) {
            sw.allsolid = true;
            sw.fraction = 0;
            sw.trace_contents = brush.contents;
        }
        return;
    }

    if (enter_frac < leave_frac) {
        if (enter_frac > -1 and enter_frac < sw.fraction) {
            if (enter_frac < 0) enter_frac = 0;
            sw.fraction = enter_frac;
            if (clipplane) |cp| sw.plane = cp.*;
            if (leadside) |ls| sw.surface_flags = ls.surfaceFlags;
            sw.trace_contents = brush.contents;
        }
    }
}

/// `CM_TraceThroughLeaf` (cm_trace.c:669) — clip against every brush and
/// patch in the leaf.
fn traceThroughLeaf(map: *const ClipMap, sw: *BoxSweep, leaf: *const Leaf) void {
    if (map.leafbrushes) |leafbrushes| {
        if (map.brushes) |brushes| {
            var k: c_int = 0;
            while (k < leaf.numLeafBrushes) : (k += 1) {
                const brushnum = leafbrushes[@intCast(leaf.firstLeafBrush + k)];
                const b = &brushes[@intCast(brushnum)];
                if (b.checkcount == map.checkcount) continue; // already checked
                b.checkcount = map.checkcount;
                if (b.contents & sw.contents == 0) continue;
                if (!boundsIntersect(sw.bounds[0], sw.bounds[1], b.bounds[0], b.bounds[1])) continue;
                traceThroughBrush(sw, b);
                if (sw.fraction == 0) return;
            }
        }
    }

    // patches (curves) — only when a patch tracer is wired
    if (map.patch_trace) |pt| {
        if (map.leafsurfaces) |leafsurfaces| {
            if (map.surfaces) |surfaces| {
                var k: c_int = 0;
                while (k < leaf.numLeafSurfaces) : (k += 1) {
                    const surfidx = leafsurfaces[@intCast(leaf.firstLeafSurface + k)];
                    const surf = surfaces[@intCast(surfidx)] orelse continue;
                    // `surfaces` entries are PatchCollide pointers (the
                    // integration extracts `pc` from each load.Patch).
                    pt(sw, surf);
                    if (sw.fraction == 0) return;
                }
            }
        }
    }
}

/// `CM_TraceThroughTree` (cm_trace.c:1035) — recursive BVH walk.
fn traceThroughTree(map: *const ClipMap, sw: *BoxSweep, num: c_int, p1f: f32, p2f: f32, p1: Vec3, p2: Vec3) void {
    if (sw.fraction <= p1f) return; // already hit nearer

    if (num < 0) {
        const leafs = map.leafs orelse return;
        traceThroughLeaf(map, sw, &leafs[@intCast(-1 - num)]);
        return;
    }

    const nodes = map.nodes orelse return;
    const node = &nodes[@intCast(num)];
    const plane = node.plane orelse return;

    var t1: f32 = undefined;
    var t2: f32 = undefined;
    var offset: f32 = undefined;
    if (plane.type < 3) {
        t1 = p1[plane.type] - plane.dist;
        t2 = p2[plane.type] - plane.dist;
        offset = sw.extents[plane.type];
    } else {
        t1 = dot(plane.normal, p1) - plane.dist;
        t2 = dot(plane.normal, p2) - plane.dist;
        offset = if (sw.is_point) 0 else 2048;
    }

    if (t1 >= offset + 1 and t2 >= offset + 1) {
        traceThroughTree(map, sw, node.children[0], p1f, p2f, p1, p2);
        return;
    }
    if (t1 < -offset - 1 and t2 < -offset - 1) {
        traceThroughTree(map, sw, node.children[1], p1f, p2f, p1, p2);
        return;
    }

    var side: c_int = undefined;
    var frac: f32 = undefined;
    var frac2: f32 = undefined;
    if (t1 < t2) {
        const idist = 1.0 / (t1 - t2);
        side = 1;
        frac2 = (t1 + offset + SURFACE_CLIP_EPSILON) * idist;
        frac = (t1 - offset + SURFACE_CLIP_EPSILON) * idist;
    } else if (t1 > t2) {
        const idist = 1.0 / (t1 - t2);
        side = 0;
        frac2 = (t1 - offset - SURFACE_CLIP_EPSILON) * idist;
        frac = (t1 + offset + SURFACE_CLIP_EPSILON) * idist;
    } else {
        side = 0;
        frac = 1;
        frac2 = 0;
    }

    frac = @max(0, @min(1, frac));
    var mid: Vec3 = undefined;
    for (0..3) |i| mid[i] = p1[i] + frac * (p2[i] - p1[i]);
    const midf = p1f + (p2f - p1f) * frac;
    traceThroughTree(map, sw, node.children[@intCast(side)], p1f, midf, p1, mid);

    frac2 = @max(0, @min(1, frac2));
    for (0..3) |i| mid[i] = p1[i] + frac2 * (p2[i] - p1[i]);
    const midf2 = p1f + (p2f - p1f) * frac2;
    traceThroughTree(map, sw, node.children[@intCast(side ^ 1)], midf2, p2f, mid, p2);
}

/// Compute the box-sweep setup (size, offsets, extents, bounds) shared by the
/// brush-list and map-backed traces.  Mirrors the `CM_Trace` preamble.
pub fn setupSweepPublic(sw: *BoxSweep, start: Vec3, end: Vec3, mins: Vec3, maxs: Vec3) void {
    var offset: Vec3 = undefined;
    var size: [2]Vec3 = undefined;
    for (0..3) |i| {
        offset[i] = (mins[i] + maxs[i]) * 0.5;
        size[0][i] = mins[i] - offset[i];
        size[1][i] = maxs[i] - offset[i];
    }
    // start/end in the centered-box frame (origin shifted by the box center)
    var ls: Vec3 = undefined;
    var le: Vec3 = undefined;
    for (0..3) |i| {
        ls[i] = start[i] + offset[i];
        le[i] = end[i] + offset[i];
    }
    setupFromLocal(sw, ls, le, size);
}

/// Set up the sweep from an already-local start/end and symmetric size.  Used
/// by the transformed (bmodel) trace where start/end are in the model frame.
fn setupFromLocal(sw: *BoxSweep, start_l: Vec3, end_l: Vec3, size: [2]Vec3) void {
    sw.size = size;
    sw.start = start_l;
    sw.end = end_l;
    setupOffsets(sw);
    sw.is_point = sw.size[0][0] == 0 and sw.size[0][1] == 0 and sw.size[0][2] == 0;
    for (0..3) |i| {
        const a = @abs(sw.size[0][i]);
        const b = @abs(sw.size[1][i]);
        sw.extents[i] = if (a > b) a else b;
    }
    for (0..3) |i| {
        sw.bounds[0][i] = @min(sw.start[i], sw.end[i]) + sw.size[0][i];
        sw.bounds[1][i] = @max(sw.start[i], sw.end[i]) + sw.size[1][i];
    }
}

// --- rotation helpers (cm_trace.c:44-86) -----------------------------------

/// `AngleVectors` for the rotation matrix rows: forward/right/up from angles
/// (pitch, yaw, roll) in degrees.
fn angleVectors(angles: Vec3, forward: *Vec3, right: *Vec3, up: *Vec3) void {
    const deg_to_rad = std.math.pi / 180.0;
    const a0 = angles[0] * deg_to_rad; // pitch
    const a1 = angles[1] * deg_to_rad; // yaw
    const a2 = angles[2] * deg_to_rad; // roll
    const cp = @cos(a0);
    const sp = @sin(a0);
    const cy = @cos(a1);
    const sy = @sin(a1);
    const cr = @cos(a2);
    const sr = @sin(a2);
    forward.* = .{ cp * cy, cp * sy, -sp };
    right.* = .{ sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, sr * cp };
    up.* = .{ -(cr * sp * cy + sr * sy), (sr * sp * cy - cr * sy) * -1, cr * cp };
    // recompute up cleanly as cross(forward, right) to avoid sign slips
    up.* = cross(forward.*, right.*);
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// `CreateRotationMatrix` (cm_trace.c:72): rows = forward, -right, up.
fn createRotationMatrix(angles: Vec3) [3]Vec3 {
    var f: Vec3 = undefined;
    var r: Vec3 = undefined;
    var u: Vec3 = undefined;
    angleVectors(angles, &f, &r, &u);
    return .{ f, .{ -r[0], -r[1], -r[2] }, u };
}

/// `RotatePoint` (cm_trace.c:44): project point onto the matrix rows.
fn rotatePoint(point: Vec3, matrix: [3]Vec3) Vec3 {
    return .{ dot(matrix[0], point), dot(matrix[1], point), dot(matrix[2], point) };
}

/// `TransposeMatrix` (cm_trace.c:58).
fn transposeMatrix(matrix: [3]Vec3) [3]Vec3 {
    var t: [3]Vec3 = undefined;
    for (0..3) |i| {
        for (0..3) |j| t[i][j] = matrix[j][i];
    }
    return t;
}

/// `CM_TransformedBoxTrace` (cm_trace.c:1380) for a brush model (bmodel).
/// Traces the box against `model_leaf`'s brushes/patches in the model's local
/// frame (origin subtracted, start/end rotated by the inverse angles), then
/// rotates the hit plane normal back to world space.
pub fn transformedBoxTrace(
    map: *ClipMap,
    start: Vec3,
    end: Vec3,
    mins: Vec3,
    maxs: Vec3,
    model_leaf: *const Leaf,
    origin: Vec3,
    angles: Vec3,
    contents: i32,
) BoxSweep {
    var sw = BoxSweep{};
    sw.contents = contents;

    // symmetrize mins/maxs around their center
    var offset: Vec3 = undefined;
    var size: [2]Vec3 = undefined;
    for (0..3) |i| {
        offset[i] = (mins[i] + maxs[i]) * 0.5;
        size[0][i] = mins[i] - offset[i];
        size[1][i] = maxs[i] - offset[i];
    }

    // start_l/end_l = start+end offset, then subtract model origin
    var start_l: Vec3 = undefined;
    var end_l: Vec3 = undefined;
    for (0..3) |i| {
        start_l[i] = start[i] + offset[i] - origin[i];
        end_l[i] = end[i] + offset[i] - origin[i];
    }

    // rotate into the model's frame of reference if it has angles
    const rotated = angles[0] != 0 or angles[1] != 0 or angles[2] != 0;
    var matrix: [3]Vec3 = undefined;
    if (rotated) {
        matrix = createRotationMatrix(angles);
        start_l = rotatePoint(start_l, matrix);
        end_l = rotatePoint(end_l, matrix);
    }

    setupFromLocal(&sw, start_l, end_l, size);

    map.checkcount += 1;
    traceThroughLeaf(map, &sw, model_leaf);

    // rotate the collision plane normal back to world space
    if (rotated and sw.fraction != 1.0) {
        const transpose = transposeMatrix(matrix);
        sw.plane.normal = rotatePoint(sw.plane.normal, transpose);
    }

    // recompute endpos from the ORIGINAL (unmodified) start/end
    if (sw.fraction == 1.0) {
        sw.end = end;
    } else {
        for (0..3) |i| sw.end[i] = start[i] + sw.fraction * (end[i] - start[i]);
    }
    return sw;
}

/// Sweep a box against an explicit brush list (no BSP tree).
pub fn boxTraceBrushes(start: Vec3, end: Vec3, mins: Vec3, maxs: Vec3, brushes: []const Brush) BoxSweep {
    var sw = BoxSweep{};
    sw.contents = -1;
    setupSweepPublic(&sw, start, end, mins, maxs);
    for (brushes) |*b| traceThroughBrush(&sw, b);
    return sw;
}

/// Map-backed box trace: sweep the box through a loaded clip model from node 0.
/// This is the real `CM_BoxTrace` for the world model.
pub fn boxTrace(map: *ClipMap, start: Vec3, end: Vec3, mins: Vec3, maxs: Vec3, contents: i32) BoxSweep {
    var sw = BoxSweep{};
    sw.contents = contents;
    setupSweepPublic(&sw, start, end, mins, maxs);
    map.checkcount += 1;
    if (map.numNodes == 0) return sw; // map not loaded
    traceThroughTree(map, &sw, 0, 0, 1, sw.start, sw.end);
    return sw;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Build an axis-aligned box brush from mins/maxs with 6 outward planes.
pub fn makeBoxBrush(mins: Vec3, maxs: Vec3, sides: *[6]BrushSide, planes: *[6]Plane) Brush {
    const normals = [6]Vec3{
        .{ -1, 0, 0 }, .{ 1, 0, 0 },
        .{ 0, -1, 0 }, .{ 0, 1, 0 },
        .{ 0, 0, -1 }, .{ 0, 0, 1 },
    };
    const dists = [6]f32{ -mins[0], maxs[0], -mins[1], maxs[1], -mins[2], maxs[2] };
    for (0..6) |i| {
        var sb: u8 = 0;
        if (normals[i][0] < 0) sb |= 1;
        if (normals[i][1] < 0) sb |= 2;
        if (normals[i][2] < 0) sb |= 4;
        planes[i] = .{ .normal = normals[i], .dist = dists[i], .type = 0, .signbits = sb, .pad = .{ 0, 0 } };
        sides[i] = .{ .plane = &planes[i], .surfaceFlags = 0, .shaderNum = 0 };
    }
    return .{
        .shaderNum = 0,
        .contents = 1, // CONTENTS_SOLID
        .bounds = .{ mins, maxs },
        .numsides = 6,
        .sides = sides,
        .checkcount = 0,
    };
}

test "transformedBoxTrace unrotated bmodel hits at world offset" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    const leafbrushes = [1]c_int{0};
    const leaf = Leaf{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 };
    var map = ClipMap{
        .numBrushes = 1,
        .brushes = &brushes,
        .numLeafBrushes = 1,
        .leafbrushes = &leafbrushes,
    };
    // model origin at (100,0,0): wall lives at world x in [150,160]
    const sw = transformedBoxTrace(&map, .{ 0, 0, 0 }, .{ 200, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, &leaf, .{ 100, 0, 0 }, .{ 0, 0, 0 }, -1);
    try testing.expect(sw.fraction < 1.0);
    // box front (16) hits world x=150 at start x=134 → (134 - eps)/200
    try testing.expectApproxEqAbs(@as(f32, (134.0 - SURFACE_CLIP_EPSILON) / 200.0), sw.fraction, 1e-3);
    try testing.expectEqual(@as(f32, -1), sw.plane.normal[0]);
    // endpos in world space
    try testing.expectApproxEqAbs(@as(f32, 134.0 - SURFACE_CLIP_EPSILON), sw.end[0], 1e-2);
}

test "transformedBoxTrace rotated bmodel rotates normal back to world" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    const leafbrushes = [1]c_int{0};
    const leaf = Leaf{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 };
    var map = ClipMap{
        .numBrushes = 1,
        .brushes = &brushes,
        .numLeafBrushes = 1,
        .leafbrushes = &leafbrushes,
    };
    // rotate the model 90 deg yaw about origin: local -x face now points
    // along world -y.  Sweep in +y should hit it.
    const sw = transformedBoxTrace(&map, .{ 0, 0, 0 }, .{ 0, 200, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, &leaf, .{ 0, 0, 0 }, .{ 0, 90, 0 }, -1);
    try testing.expect(sw.fraction < 1.0);
    // local (-1,0,0) under 90 yaw → world (0,-1,0)
    try testing.expectApproxEqAbs(@as(f32, 0), sw.plane.normal[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1), sw.plane.normal[1], 1e-3);
}

test "transformedBoxTrace misses when box not aimed at bmodel" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    const leafbrushes = [1]c_int{0};
    const leaf = Leaf{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 };
    var map = ClipMap{
        .numBrushes = 1,
        .brushes = &brushes,
        .numLeafBrushes = 1,
        .leafbrushes = &leafbrushes,
    };
    // sweep along y, wall is in +x local → no hit
    const sw = transformedBoxTrace(&map, .{ 0, 0, 0 }, .{ 0, 200, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, &leaf, .{ 0, 0, 0 }, .{ 0, 0, 0 }, -1);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "setupOffsets corner mapping" {
    var sw = BoxSweep{};
    sw.size[0] = .{ -1, -2, -3 };
    sw.size[1] = .{ 4, 5, 6 };
    setupOffsets(&sw);
    try testing.expectEqualSlices(f32, &[_]f32{ -1, -2, -3 }, &sw.offsets[0]);
    try testing.expectEqualSlices(f32, &[_]f32{ 4, -2, -3 }, &sw.offsets[1]);
    try testing.expectEqualSlices(f32, &[_]f32{ -1, 5, -3 }, &sw.offsets[2]);
    try testing.expectEqualSlices(f32, &[_]f32{ 4, 5, 6 }, &sw.offsets[7]);
}

test "box swept into wall stops at face" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    const sw = boxTraceBrushes(.{ 0, 0, 0 }, .{ 70, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, &brushes);
    try testing.expect(sw.fraction < 1.0);
    try testing.expectApproxEqAbs(@as(f32, (34.0 - SURFACE_CLIP_EPSILON) / 70.0), sw.fraction, 1e-4);
    try testing.expectEqual(@as(f32, -1), sw.plane.normal[0]);
}

test "box sweep misses wall entirely" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    const sw = boxTraceBrushes(.{ 0, 0, 0 }, .{ 0, 70, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, &brushes);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "box starting inside brush is allsolid" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ -10, -10, -10 }, .{ 10, 10, 10 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    const sw = boxTraceBrushes(.{ 0, 0, 0 }, .{ 5, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, &brushes);
    try testing.expect(sw.startsolid);
    try testing.expect(sw.allsolid);
    try testing.expectEqual(@as(f32, 0), sw.fraction);
}

/// Populate a minimal synthetic clip map: root node splits at x=50; leaf 0
/// holds the wall brush (index 0), leaf 1 is empty.  The constant arrays live
/// at module scope so the returned ClipMap's pointers stay valid.
const synth_leaf_arr = [_]Leaf{
    .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
    .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 0, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
};
const synth_leafbrushes = [_]c_int{0};
const synth_node_plane = Plane{ .normal = .{ 1, 0, 0 }, .dist = 50, .type = 0, .signbits = 0, .pad = .{ 0, 0 } };
const synth_nodes = [_]Node{.{ .plane = &synth_node_plane, .children = .{ -1, -2 } }};

fn synthMap(brushes: *[1]Brush) ClipMap {
    return .{
        .numNodes = 1,
        .nodes = &synth_nodes,
        .numLeafs = 2,
        .leafs = &synth_leaf_arr,
        .numLeafBrushes = 1,
        .leafbrushes = &synth_leafbrushes,
        .numBrushes = 1,
        .brushes = brushes,
    };
}

test "map-backed boxTrace hits wall brush" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    var map = synthMap(&brushes);
    const sw = boxTrace(&map, .{ 0, 0, 0 }, .{ 70, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, -1);
    try testing.expect(sw.fraction < 1.0);
    try testing.expectApproxEqAbs(@as(f32, (34.0 - SURFACE_CLIP_EPSILON) / 70.0), sw.fraction, 1e-4);
    try testing.expectEqual(@as(f32, -1), sw.plane.normal[0]);
}

test "map-backed boxTrace misses when brush not in path" {
    var sides: [6]BrushSide = undefined;
    var planes: [6]Plane = undefined;
    const wall = makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]Brush{wall};
    var map = synthMap(&brushes);
    const sw = boxTrace(&map, .{ 0, 0, 0 }, .{ 0, 70, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, -1);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}
