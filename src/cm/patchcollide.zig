//! Collision against curved surfaces, replacing code/qcommon/cm_patch.c and
//! the parts of cm_polylib.c it used: CM_GeneratePatchCollide flattens a
//! Bezier patch into facets (a surface plane bounded by border and bevel
//! planes) when a map loads; CM_TraceThroughPatchCollide and
//! CM_PositionTestInPatchCollide sweep a box, point or capsule against
//! them; CM_DrawDebugSurface draws the facets last hit (r_debugSurface 1).
//!
//! The results are cm_patch.c's, bit for bit: the same float arithmetic in
//! the same order.  Where it compares a float with a double constant (the
//! 0.1 and 0.0001 epsilons, SURFACE_CLIP_EPSILON), halves with 0.5 or adds
//! fabs() of one, C works in double, and so does this; the rest is f32.
//! The windings that cm_polylib.c took from the zone live on the stack.
//!
//! Changed, where the C read or wrote outside its arrays (only degenerate
//! or damaged patches get there):
//! * the edge plane of a grid square with no plane at all (its points on
//!   a line) is none (-1); the C took the plane before planes[0];
//! * a facet with all 26 border slots used is refused (ERR_DROP, "too many
//!   bevels") rather than given its back plane one slot past the end;
//! * a winding chopped into more points than it can hold is refused with
//!   the C's message before it is written rather than after;
//! * a point trace before any map was loaded reads cm_playerCurveClip as 0
//!   rather than dereferencing NULL.
const std = @import("std");
const cast = @import("cast").cast;
const load = @import("load.zig");
const query = @import("query.zig");
const boxtrace = @import("boxtrace.zig");

const vec3 = [3]f32;
const vec4 = [4]f32;
const TraceWork = boxtrace.TraceWork;

pub const MAX_FACETS = 1024;
pub const MAX_PATCH_PLANES = 2048;
pub const MAX_GRID_SIZE = 129;
const MAX_BORDERS = 4 + 6 + 16;
const MAX_POINTS_ON_WINDING = 64;
const MAX_MAP_BOUNDS: f32 = 65535;

const SUBDIVIDE_DISTANCE: f32 = 16;
/// Doubles in cm_patch.h and cm_patch.c.
const PLANE_TRI_EPSILON: f64 = 0.1;
const WRAP_POINT_EPSILON: f64 = 0.1;
const POINT_EPSILON: f64 = 0.1;
const NORMAL_EPSILON: f64 = 0.0001;
const DIST_EPSILON: f64 = 0.02;
const SURFACE_CLIP_EPSILON: f64 = 0.125;
/// The float the chops are given (0.1f).
const CHOP_EPSILON: f32 = 0.1;

const SIDE_FRONT = 0;
const SIDE_BACK = 1;
const SIDE_ON = 2;

const ERR_FATAL = 0;
const ERR_DROP = 1;
const h_high = 0;

/// patchPlane_t (cm_patch.h).
pub const PatchPlane = extern struct {
    plane: vec4,
    /// signx + (signy<<1) + (signz<<2), indexing traceWork_t.offsets.
    signbits: c_int,
};

/// facet_t (cm_patch.h).
pub const Facet = extern struct {
    surfacePlane: c_int,
    /// 3 or 4 borders, up to 6 axial bevels, edge bevels, and the back
    /// plane.
    numBorders: c_int,
    borderPlanes: [MAX_BORDERS]c_int,
    borderInward: [MAX_BORDERS]c_int,
    borderNoAdjust: [MAX_BORDERS]c_int,
};

/// patchCollide_t (cm_patch.h).
pub const PatchCollide = extern struct {
    bounds: [2]vec3,
    numPlanes: c_int,
    planes: [*]PatchPlane,
    numFacets: c_int,
    facets: [*]Facet,
};

/// cGrid_t (cm_patch.h): points[column][row].
const Grid = struct {
    width: c_int,
    height: c_int,
    wrapWidth: bool,
    wrapHeight: bool,
    points: [MAX_GRID_SIZE][MAX_GRID_SIZE]vec3,
};

// ---- the engine -------------------------------------------------------------

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) ?*query.Cvar;
extern fn Hunk_Alloc(size: c_int, preference: c_int) ?*anyopaque;
extern fn VectorNormalize(v: *vec3) f32;
extern fn VectorNormalize2(v: *const vec3, out: *vec3) f32;
extern fn BotDrawDebugPolygons(drawPoly: DrawPoly, value: c_int) void;

const DrawPoly = *const fn (color: c_int, numPoints: c_int, points: [*]f32) callconv(.c) void;

// ---- the globals of cm_patch.c ----------------------------------------------

export var c_totalPatchBlocks: c_int = 0;

var debugPatchCollide: ?*const PatchCollide = null;
var debugFacet: ?*const Facet = null;
var debugBlock = false;
var debugBlockPoints: [4]vec3 = @splat(@splat(0));

/// The planes and facets of the patch being generated, copied to the hunk
/// when it is done.
var numPlanes: c_int = 0;
var planes: [MAX_PATCH_PLANES]PatchPlane = undefined;
var numFacets: c_int = 0;
var facets: [MAX_FACETS]Facet = undefined;
/// Too big for the stack, where the C had them: the grid being built and
/// the planes of its triangles.
var grid: Grid = undefined;
var gridPlanes: [MAX_GRID_SIZE][MAX_GRID_SIZE][2]c_int = undefined;

export fn CM_ClearLevelPatches() void {
    debugPatchCollide = null;
    debugFacet = null;
}

// ---- vector math (q_shared.h's macros, in their order) ------------------------

fn dot(a: []const f32, b: []const f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn sub(a: vec3, b: vec3) vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn add(a: vec3, b: vec3) vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

/// VectorMA: a + b * s.
fn ma(a: vec3, s: f32, b: []const f32) vec3 {
    return .{ a[0] + b[0] * s, a[1] + b[1] * s, a[2] + b[2] * s };
}

fn scale(a: []const f32, s: f32) vec3 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

fn cross(v1: []const f32, v2: []const f32) vec3 {
    return .{
        v1[1] * v2[2] - v1[2] * v2[1],
        v1[2] * v2[0] - v1[0] * v2[2],
        v1[0] * v2[1] - v1[1] * v2[0],
    };
}

fn xyz(p: vec4) vec3 {
    return .{ p[0], p[1], p[2] };
}

/// The plane facing the other way.
fn flip(p: vec4) vec4 {
    return .{ -p[0], -p[1], -p[2], -p[3] };
}

/// fabs(d) < eps, with the float promoted as C does.
fn within(d: f32, eps: f64) bool {
    return @abs(@as(f64, d)) < eps;
}

/// d < -eps || d > eps, in double.
fn outside(d: f32, eps: f64) bool {
    const x: f64 = d;
    return x < -eps or eps < x;
}

fn signbitsForNormal(normal: []const f32) c_int {
    var bits: c_int = 0;
    for (0..3) |j| {
        if (normal[j] < 0) bits |= @as(c_int, 1) << @intCast(j);
    }
    return bits;
}

/// False if the triangle is degenerate.  The normal points out of the
/// clock for clockwise points.
fn planeFromPoints(plane: *vec4, a: vec3, b: vec3, c: vec3) bool {
    const d1 = sub(b, a);
    const d2 = sub(c, a);
    var n = cross(&d2, &d1);
    if (VectorNormalize(&n) == 0) return false;
    plane.* = .{ n[0], n[1], n[2], dot(&a, &n) };
    return true;
}

fn u(i: c_int) usize {
    return cast(usize, i);
}

// ---- windings (cm_polylib.c) ----------------------------------------------------

/// winding_t, with room for whatever a chop of MAX_POINTS_ON_WINDING
/// points can make.
const Winding = struct {
    numpoints: usize = 0,
    p: [2 * MAX_POINTS_ON_WINDING]vec3 = undefined,

    fn points(w: *const Winding) []const vec3 {
        return w.p[0..w.numpoints];
    }
};

fn baseWindingForPlane(normal: []const f32, dist: f32) Winding {
    // the major axis
    var max: f32 = -MAX_MAP_BOUNDS;
    var x: i32 = -1;
    for (0..3) |i| {
        const v: f32 = cast(f32, @abs(@as(f64, normal[i])));
        if (max < v) {
            x = cast(i32, i);
            max = v;
        }
    }
    if (x == -1) Com_Error(ERR_DROP, "BaseWindingForPlane: no axis found");

    var vup: vec3 = .{ 0, 0, 0 };
    if (x == 2) vup[0] = 1 else vup[2] = 1;
    const v = dot(&vup, normal);
    vup = ma(vup, -v, normal);
    _ = VectorNormalize2(&vup, &vup);

    const org = scale(normal, dist);
    var vright = cross(&vup, normal);
    vup = scale(&vup, MAX_MAP_BOUNDS);
    vright = scale(&vright, MAX_MAP_BOUNDS);

    // a really big axis aligned box projected onto the plane
    var w: Winding = .{ .numpoints = 4 };
    w.p[0] = add(sub(org, vright), vup);
    w.p[1] = add(add(org, vright), vup);
    w.p[2] = sub(add(org, vright), vup);
    w.p[3] = sub(sub(org, vright), vup);
    return w;
}

/// Cuts away what lies behind the plane; null if nothing is left.
fn chopWindingInPlace(inout: *?Winding, normal: []const f32, dist: f32, epsilon: f32) void {
    const in = &(inout.* orelse return);
    var dists: [MAX_POINTS_ON_WINDING + 4]f32 = undefined;
    var sides: [MAX_POINTS_ON_WINDING + 4]u8 = undefined;
    var counts: [3]usize = .{ 0, 0, 0 };

    // which side each point is on
    const n = in.numpoints;
    for (0..n) |i| {
        const d = dot(&in.p[i], normal) - dist;
        dists[i] = d;
        sides[i] = if (epsilon < d) SIDE_FRONT else if (d < -epsilon) SIDE_BACK else SIDE_ON;
        counts[sides[i]] += 1;
    }
    sides[n] = sides[0];
    dists[n] = dists[0];

    if (counts[0] == 0) {
        inout.* = null;
        return;
    }
    if (counts[1] == 0) return; // all in front

    // can't use counts[0]+2 because of fp grouping errors
    const maxpts = n + 4;
    var f: Winding = .{};
    for (0..n) |i| {
        const p1 = in.p[i];
        if (sides[i] == SIDE_ON) {
            push(&f, p1, maxpts);
            continue;
        }
        if (sides[i] == SIDE_FRONT) push(&f, p1, maxpts);
        if (sides[i + 1] == SIDE_ON or sides[i + 1] == sides[i]) continue;

        // a split point
        const p2 = in.p[(i + 1) % n];
        const t = dists[i] / (dists[i] - dists[i + 1]);
        var mid: vec3 = undefined;
        for (0..3) |j| {
            // avoid round off error when possible
            mid[j] = if (normal[j] == 1) dist else if (normal[j] == -1) -dist else p1[j] + t * (p2[j] - p1[j]);
        }
        push(&f, mid, maxpts);
    }
    if (MAX_POINTS_ON_WINDING < f.numpoints) Com_Error(ERR_DROP, "ClipWinding: MAX_POINTS_ON_WINDING");
    in.* = f;
}

fn push(w: *Winding, p: vec3, maxpts: usize) void {
    if (maxpts <= w.numpoints) Com_Error(ERR_DROP, "ClipWinding: points exceeded estimate");
    w.p[w.numpoints] = p;
    w.numpoints += 1;
}

fn windingBounds(w: *const Winding, mins: *vec3, maxs: *vec3) void {
    mins.* = @splat(MAX_MAP_BOUNDS);
    maxs.* = @splat(-MAX_MAP_BOUNDS);
    for (w.points()) |p| {
        for (0..3) |j| {
            const v = p[j];
            if (v < mins[j]) mins[j] = v;
            if (maxs[j] < v) maxs[j] = v;
        }
    }
}

// ---- grid subdivision --------------------------------------------------------

/// True if the quadratic curve is not flat enough for collision.
fn needsSubdivision(a: vec3, b: vec3, c: vec3) bool {
    var delta: vec3 = undefined;
    for (0..3) |i| {
        // the linear midpoint, and the curve's (C's 0.5 makes them double)
        const lmid: f32 = cast(f32, 0.5 * @as(f64, a[i] + c[i]));
        const cmid: f32 = cast(f32, 0.5 * (0.5 * @as(f64, a[i] + b[i]) + 0.5 * @as(f64, b[i] + c[i])));
        delta[i] = cmid - lmid;
    }
    const dist: f32 = @sqrt(dot(&delta, &delta));
    return SUBDIVIDE_DISTANCE <= dist;
}

/// a, b and c are control points; the subdivided sequence is a, out1,
/// out2, out3, c.
fn subdivide(a: vec3, b: vec3, c: vec3, out1: *vec3, out2: *vec3, out3: *vec3) void {
    for (0..3) |i| {
        out1[i] = cast(f32, 0.5 * @as(f64, a[i] + b[i]));
        out3[i] = cast(f32, 0.5 * @as(f64, b[i] + c[i]));
        out2[i] = cast(f32, 0.5 * @as(f64, out1[i] + out3[i]));
    }
}

/// Swaps the rows and columns in place.
fn transposeGrid(g: *Grid) void {
    if (g.height < g.width) {
        var i: c_int = 0;
        while (i < g.height) : (i += 1) {
            var j = i + 1;
            while (j < g.width) : (j += 1) {
                if (j < g.height) {
                    std.mem.swap(vec3, &g.points[u(i)][u(j)], &g.points[u(j)][u(i)]);
                } else {
                    g.points[u(i)][u(j)] = g.points[u(j)][u(i)];
                }
            }
        }
    } else {
        var i: c_int = 0;
        while (i < g.width) : (i += 1) {
            var j = i + 1;
            while (j < g.height) : (j += 1) {
                if (j < g.width) {
                    std.mem.swap(vec3, &g.points[u(j)][u(i)], &g.points[u(i)][u(j)]);
                } else {
                    g.points[u(j)][u(i)] = g.points[u(i)][u(j)];
                }
            }
        }
    }
    std.mem.swap(c_int, &g.width, &g.height);
    std.mem.swap(bool, &g.wrapWidth, &g.wrapHeight);
}

/// wrapWidth: the left and right columns are the same.
fn setGridWrapWidth(g: *Grid) void {
    var i: c_int = 0;
    rows: while (i < g.height) : (i += 1) {
        for (0..3) |j| {
            const d = g.points[0][u(i)][j] - g.points[u(g.width - 1)][u(i)][j];
            if (outside(d, WRAP_POINT_EPSILON)) break :rows;
        }
    }
    g.wrapWidth = i == g.height;
}

/// Adds columns until every approximating point is within
/// SUBDIVIDE_DISTANCE of the true curve.
fn subdivideGridColumns(g: *Grid) void {
    var i: c_int = 0;
    while (i < g.width - 2) {
        // points[i][x] and points[i+2][x] interpolate, points[i+1][x]
        // approximates: the column goes if every row is flat enough
        var j: c_int = 0;
        while (j < g.height) : (j += 1) {
            if (needsSubdivision(g.points[u(i)][u(j)], g.points[u(i + 1)][u(j)], g.points[u(i + 2)][u(j)])) break;
        }
        if (j == g.height) {
            removeColumn(g, i + 1);
            // the next curve segment
            i += 1;
            continue;
        }

        // subdivided (a patch too large or too curved for the grid, which
        // only a damaged map has, was subdivided past the end of it)
        if (MAX_GRID_SIZE < g.width + 2) Com_Error(ERR_DROP, "CM_SubdivideGridColumns: MAX_GRID_SIZE");
        j = 0;
        while (j < g.height) : (j += 1) {
            const prev = g.points[u(i)][u(j)];
            const mid = g.points[u(i + 1)][u(j)];
            const next = g.points[u(i + 2)][u(j)];
            // room for two more columns: i+1 is replaced, i+2 becomes i+4
            var k = g.width - 1;
            while (i + 1 < k) : (k -= 1) {
                g.points[u(k + 2)][u(j)] = g.points[u(k)][u(j)];
            }
            subdivide(prev, mid, next, &g.points[u(i + 1)][u(j)], &g.points[u(i + 2)][u(j)], &g.points[u(i + 3)][u(j)]);
        }
        g.width += 2;
        // the new approximating point at i+1 may need to be removed or
        // subdivided farther, so i stays
    }
}

/// Removes a column, moving the later ones down.
fn removeColumn(g: *Grid, col: c_int) void {
    var j: c_int = 0;
    while (j < g.height) : (j += 1) {
        var k = col + 1;
        while (k < g.width) : (k += 1) {
            g.points[u(k - 1)][u(j)] = g.points[u(k)][u(j)];
        }
    }
    g.width -= 1;
}

fn comparePoints(a: vec3, b: vec3) bool {
    for (0..3) |i| {
        if (outside(a[i] - b[i], POINT_EPSILON)) return false;
    }
    return true;
}

/// Removes columns the same as the one before.
fn removeDegenerateColumns(g: *Grid) void {
    var i: c_int = 0;
    while (i < g.width - 1) : (i += 1) {
        var j: c_int = 0;
        while (j < g.height) : (j += 1) {
            if (!comparePoints(g.points[u(i)][u(j)], g.points[u(i + 1)][u(j)])) break;
        }
        if (j != g.height) continue; // not degenerate
        removeColumn(g, i + 1);
        // check against the next column
        i -= 1;
    }
}

// ---- patch collide generation ------------------------------------------------

fn planeEqual(p: *const PatchPlane, plane: vec4, flipped: *c_int) bool {
    if (same(p.plane, plane)) {
        flipped.* = 0;
        return true;
    }
    if (same(p.plane, flip(plane))) {
        flipped.* = 1;
        return true;
    }
    return false;
}

fn same(a: vec4, b: vec4) bool {
    return within(a[0] - b[0], NORMAL_EPSILON) and within(a[1] - b[1], NORMAL_EPSILON) and
        within(a[2] - b[2], NORMAL_EPSILON) and within(a[3] - b[3], DIST_EPSILON);
}

fn snapVector(normal: *vec3) void {
    for (0..3) |i| {
        if (within(normal[i] - 1, NORMAL_EPSILON)) {
            normal.* = .{ 0, 0, 0 };
            normal[i] = 1;
            break;
        }
        if (within(normal[i] - -1, NORMAL_EPSILON)) {
            normal.* = .{ 0, 0, 0 };
            normal[i] = -1;
            break;
        }
    }
}

fn addPlane(plane: vec4) c_int {
    if (numPlanes == MAX_PATCH_PLANES) Com_Error(ERR_DROP, "MAX_PATCH_PLANES");
    planes[u(numPlanes)] = .{ .plane = plane, .signbits = signbitsForNormal(&plane) };
    numPlanes += 1;
    return numPlanes - 1;
}

/// The plane, or the same one either way round, among those so far.
fn findPlane2(plane: vec4, flipped: *c_int) c_int {
    for (planes[0..u(numPlanes)], 0..) |*p, i| {
        if (planeEqual(p, plane, flipped)) return cast(c_int, i);
    }
    flipped.* = 0;
    return addPlane(plane);
}

/// The plane through three points, or one facing the same way that they
/// are near; -1 for a degenerate triangle.
fn findPlane(p1: vec3, p2: vec3, p3: vec3) c_int {
    var plane: vec4 = undefined;
    if (!planeFromPoints(&plane, p1, p2, p3)) return -1;

    for (planes[0..u(numPlanes)], 0..) |*p, i| {
        if (dot(&plane, &p.plane) < 0) continue; // allow backwards planes?
        if (outside(dot(&p1, &p.plane) - p.plane[3], PLANE_TRI_EPSILON)) continue;
        if (outside(dot(&p2, &p.plane) - p.plane[3], PLANE_TRI_EPSILON)) continue;
        if (outside(dot(&p3, &p.plane) - p.plane[3], PLANE_TRI_EPSILON)) continue;
        return cast(c_int, i);
    }
    return addPlane(plane);
}

fn pointOnPlaneSide(p: vec3, planeNum: c_int) c_int {
    if (planeNum == -1) return SIDE_ON;
    const plane = &planes[u(planeNum)].plane;
    const d: f64 = dot(&p, plane) - plane[3];
    if (PLANE_TRI_EPSILON < d) return SIDE_FRONT;
    if (d < -PLANE_TRI_EPSILON) return SIDE_BACK;
    return SIDE_ON;
}

fn gridPlane(i: usize, j: usize, tri: usize) c_int {
    var p = gridPlanes[i][j][tri];
    if (p != -1) return p;
    p = gridPlanes[i][j][1 - tri];
    if (p != -1) return p;
    // should never happen
    Com_Printf("WARNING: CM_GridPlane unresolvable\n");
    return -1;
}

/// The plane standing on edge k of grid square (i, j), square to the
/// square's own plane.
fn edgePlaneNum(g: *const Grid, i: usize, j: usize, k: u32) c_int {
    const E = struct { a: [2]usize, b: [2]usize, tri: usize, swap: bool };
    const e: E = switch (k) {
        0 => .{ .a = .{ i, j }, .b = .{ i + 1, j }, .tri = 0, .swap = false }, // top
        2 => .{ .a = .{ i, j + 1 }, .b = .{ i + 1, j + 1 }, .tri = 1, .swap = true }, // bottom
        3 => .{ .a = .{ i, j }, .b = .{ i, j + 1 }, .tri = 1, .swap = true }, // left
        1 => .{ .a = .{ i + 1, j }, .b = .{ i + 1, j + 1 }, .tri = 0, .swap = false }, // right
        4 => .{ .a = .{ i + 1, j + 1 }, .b = .{ i, j }, .tri = 0, .swap = false }, // diagonal out of triangle 0
        5 => .{ .a = .{ i, j }, .b = .{ i + 1, j + 1 }, .tri = 1, .swap = false }, // diagonal out of triangle 1
        else => Com_Error(ERR_DROP, "CM_EdgePlaneNum: bad k"),
    };
    const p1 = g.points[e.a[0]][e.a[1]];
    const p2 = g.points[e.b[0]][e.b[1]];
    const p = gridPlane(i, j, e.tri);
    // (the C took planes[-1] here)
    if (p == -1) return -1;
    const up = ma(p1, 4, &planes[u(p)].plane);
    return if (e.swap) findPlane(p2, p1, up) else findPlane(p1, p2, up);
}

/// Which way each border faces: inward when the square's points are in
/// front of it.
fn setBorderInward(facet: *Facet, g: *const Grid, i: usize, j: usize, which: c_int) void {
    var pts: [4]vec3 = undefined;
    var n: usize = undefined;
    switch (which) {
        -1 => {
            pts = .{ g.points[i][j], g.points[i + 1][j], g.points[i + 1][j + 1], g.points[i][j + 1] };
            n = 4;
        },
        0 => {
            pts[0..3].* = .{ g.points[i][j], g.points[i + 1][j], g.points[i + 1][j + 1] };
            n = 3;
        },
        1 => {
            pts[0..3].* = .{ g.points[i + 1][j + 1], g.points[i][j + 1], g.points[i][j] };
            n = 3;
        },
        else => Com_Error(ERR_FATAL, "CM_SetBorderInward: bad parameter"),
    }

    for (0..u(facet.numBorders)) |k| {
        var front: usize = 0;
        var back: usize = 0;
        for (pts[0..n]) |p| {
            switch (pointOnPlaneSide(p, facet.borderPlanes[k])) {
                SIDE_FRONT => front += 1,
                SIDE_BACK => back += 1,
                else => {},
            }
        }
        if (front != 0 and back == 0) {
            facet.borderInward[k] = 1;
        } else if (back != 0 and front == 0) {
            facet.borderInward[k] = 0;
        } else if (front == 0 and back == 0) {
            // flat side border
            facet.borderPlanes[k] = -1;
        } else {
            // bisecting side border
            Com_DPrintf("WARNING: CM_SetBorderInward: mixed plane sides\n");
            facet.borderInward[k] = 0;
            if (!debugBlock) {
                debugBlock = true;
                debugBlockPoints = .{ g.points[i][j], g.points[i + 1][j], g.points[i + 1][j + 1], g.points[i][j + 1] };
            }
        }
    }
}

/// A border plane as it bounds the facet: facing out.
fn borderPlane(facet: *const Facet, k: usize) vec4 {
    const p = planes[u(facet.borderPlanes[k])].plane;
    return if (facet.borderInward[k] != 0) p else flip(p);
}

/// False if the facet is not bounded by its borders.
fn validateFacet(facet: *const Facet) bool {
    if (facet.surfacePlane == -1) return false;

    const plane = planes[u(facet.surfacePlane)].plane;
    var w: ?Winding = baseWindingForPlane(&plane, plane[3]);
    for (0..u(facet.numBorders)) |j| {
        if (w == null) break;
        if (facet.borderPlanes[j] == -1) return false;
        const b = borderPlane(facet, j);
        chopWindingInPlace(&w, &b, b[3], CHOP_EPSILON);
    }
    // completely chopped away?
    const ww = &(w orelse return false);

    // unreasonably large?
    var mins: vec3 = undefined;
    var maxs: vec3 = undefined;
    windingBounds(ww, &mins, &maxs);
    for (0..3) |j| {
        if (MAX_MAP_BOUNDS < maxs[j] - mins[j]) return false; // we must be missing a plane
        if (MAX_MAP_BOUNDS <= mins[j]) return false;
        if (maxs[j] <= -MAX_MAP_BOUNDS) return false;
    }
    return true;
}

/// Puts the plane in the next border slot (numBorders is not moved on).
fn addBorder(facet: *Facet, plane: vec4, flipped: *c_int) void {
    // (this only printed, after writing past the arrays)
    if (MAX_BORDERS <= facet.numBorders) Com_Error(ERR_DROP, "CM_AddFacetBevels: too many bevels");
    facet.borderPlanes[u(facet.numBorders)] = findPlane2(plane, flipped);
}

/// True if the plane is the facet's surface or one of its borders, either
/// way round.
fn hasPlane(facet: *const Facet, plane: vec4, flipped: *c_int) bool {
    if (planeEqual(&planes[u(facet.surfacePlane)], plane, flipped)) return true;
    for (facet.borderPlanes[0..u(facet.numBorders)]) |b| {
        if (planeEqual(&planes[u(b)], plane, flipped)) return true;
    }
    return false;
}

fn addFacetBevels(facet: *Facet) void {
    var flipped: c_int = 0;
    var plane = planes[u(facet.surfacePlane)].plane;

    var wo: ?Winding = baseWindingForPlane(&plane, plane[3]);
    for (0..u(facet.numBorders)) |j| {
        if (wo == null) break;
        if (facet.borderPlanes[j] == facet.surfacePlane) continue;
        plane = borderPlane(facet, j);
        chopWindingInPlace(&wo, &plane, plane[3], CHOP_EPSILON);
    }
    const w = &(wo orelse return);

    var mins: vec3 = undefined;
    var maxs: vec3 = undefined;
    windingBounds(w, &mins, &maxs);

    // the axial planes
    for (0..3) |axis| {
        for ([_]f32{ -1, 1 }) |dir| {
            plane = .{ 0, 0, 0, 0 };
            plane[axis] = dir;
            plane[3] = if (dir == 1) maxs[axis] else -mins[axis];
            if (hasPlane(facet, plane, &flipped)) continue;
            addBorder(facet, plane, &flipped);
            const n = u(facet.numBorders);
            facet.borderNoAdjust[n] = 0;
            facet.borderInward[n] = flipped;
            facet.numBorders += 1;
        }
    }

    // the edge bevels: on non-axial edges, the six slanted axials
    for (0..w.numpoints) |j| {
        var vec = sub(w.p[j], w.p[(j + 1) % w.numpoints]);
        // a degenerate edge?
        if (VectorNormalize(&vec) < 0.5) continue;
        snapVector(&vec);
        if (vec[0] == -1 or vec[0] == 1 or vec[1] == -1 or vec[1] == 1 or vec[2] == -1 or vec[2] == 1) continue; // axial

        for (0..3) |axis| {
            for ([_]f32{ -1, 1 }) |dir| {
                var vec2: vec3 = .{ 0, 0, 0 };
                vec2[axis] = dir;
                var normal = cross(&vec, &vec2);
                if (VectorNormalize(&normal) < 0.5) continue;
                plane = .{ normal[0], normal[1], normal[2], dot(&w.p[j], &normal) };

                // a proper edge bevel has every point of the winding behind it
                const behind = for (w.points()) |p| {
                    const d: f64 = dot(&p, &plane) - plane[3];
                    if (0.1 < d) break false; // point in front
                } else true;
                if (!behind) continue;

                if (hasPlane(facet, plane, &flipped)) continue;
                addBorder(facet, plane, &flipped);
                const n = u(facet.numBorders);
                for (facet.borderPlanes[0..n]) |b| {
                    if (facet.borderPlanes[n] == b) Com_Printf("WARNING: bevel plane already used\n");
                }
                facet.borderNoAdjust[n] = 0;
                facet.borderInward[n] = flipped;

                var w2: ?Winding = w.*;
                const newplane = borderPlane(facet, n);
                chopWindingInPlace(&w2, &newplane, newplane[3], CHOP_EPSILON);
                if (w2 == null) {
                    Com_DPrintf("WARNING: CM_AddFacetBevels... invalid bevel\n");
                    continue;
                }
                facet.numBorders += 1;
            }
        }
    }

    // the opposite plane (the C wrote it past the arrays of a full facet)
    if (MAX_BORDERS <= facet.numBorders) Com_Error(ERR_DROP, "CM_AddFacetBevels: too many bevels");
    const n = u(facet.numBorders);
    facet.borderPlanes[n] = facet.surfacePlane;
    facet.borderNoAdjust[n] = 0;
    facet.borderInward[n] = 1;
    facet.numBorders += 1;
}

const EN_TOP = 0;
const EN_RIGHT = 1;
const EN_BOTTOM = 2;
const EN_LEFT = 3;

/// The next facet slot, cleared.
fn newFacet() *Facet {
    if (numFacets == MAX_FACETS) Com_Error(ERR_DROP, "MAX_FACETS");
    const f = &facets[u(numFacets)];
    f.* = std.mem.zeroes(Facet);
    return f;
}

/// Keeps the facet if its borders bound it.
fn finishFacet(facet: *Facet) void {
    if (validateFacet(facet)) {
        addFacetBevels(facet);
        numFacets += 1;
    }
}

fn patchCollideFromGrid(g: *const Grid, pf: *PatchCollide) void {
    numPlanes = 0;
    numFacets = 0;
    const w = u(g.width);
    const h = u(g.height);

    // the planes of each triangle of the grid
    for (0..w -| 1) |i| {
        for (0..h -| 1) |j| {
            gridPlanes[i][j][0] = findPlane(g.points[i][j], g.points[i + 1][j], g.points[i + 1][j + 1]);
            gridPlanes[i][j][1] = findPlane(g.points[i + 1][j + 1], g.points[i][j + 1], g.points[i][j]);
        }
    }

    // the borders of each facet
    for (0..w -| 1) |i| {
        for (0..h -| 1) |j| {
            var borders: [4]c_int = undefined;
            var noAdjust: [4]c_int = undefined;

            borders[EN_TOP] = if (0 < j) gridPlanes[i][j - 1][1] else if (g.wrapHeight) gridPlanes[i][h - 2][1] else -1;
            noAdjust[EN_TOP] = @intFromBool(borders[EN_TOP] == gridPlanes[i][j][0]);
            if (borders[EN_TOP] == -1 or noAdjust[EN_TOP] != 0) borders[EN_TOP] = edgePlaneNum(g, i, j, 0);

            borders[EN_BOTTOM] = if (j + 2 < h) gridPlanes[i][j + 1][0] else if (g.wrapHeight) gridPlanes[i][0][0] else -1;
            noAdjust[EN_BOTTOM] = @intFromBool(borders[EN_BOTTOM] == gridPlanes[i][j][1]);
            if (borders[EN_BOTTOM] == -1 or noAdjust[EN_BOTTOM] != 0) borders[EN_BOTTOM] = edgePlaneNum(g, i, j, 2);

            borders[EN_LEFT] = if (0 < i) gridPlanes[i - 1][j][0] else if (g.wrapWidth) gridPlanes[w - 2][j][0] else -1;
            noAdjust[EN_LEFT] = @intFromBool(borders[EN_LEFT] == gridPlanes[i][j][1]);
            if (borders[EN_LEFT] == -1 or noAdjust[EN_LEFT] != 0) borders[EN_LEFT] = edgePlaneNum(g, i, j, 3);

            borders[EN_RIGHT] = if (i + 2 < w) gridPlanes[i + 1][j][1] else if (g.wrapWidth) gridPlanes[0][j][1] else -1;
            noAdjust[EN_RIGHT] = @intFromBool(borders[EN_RIGHT] == gridPlanes[i][j][0]);
            if (borders[EN_RIGHT] == -1 or noAdjust[EN_RIGHT] != 0) borders[EN_RIGHT] = edgePlaneNum(g, i, j, 1);

            var facet = newFacet();
            if (gridPlanes[i][j][0] == gridPlanes[i][j][1]) {
                if (gridPlanes[i][j][0] == -1) continue; // degenerate
                facet.surfacePlane = gridPlanes[i][j][0];
                facet.numBorders = 4;
                for ([_]usize{ EN_TOP, EN_RIGHT, EN_BOTTOM, EN_LEFT }, 0..) |e, k| {
                    facet.borderPlanes[k] = borders[e];
                    facet.borderNoAdjust[k] = noAdjust[e];
                }
                setBorderInward(facet, g, i, j, -1);
                finishFacet(facet);
            } else {
                // two separate triangles
                facet.surfacePlane = gridPlanes[i][j][0];
                facet.numBorders = 3;
                facet.borderPlanes[0] = borders[EN_TOP];
                facet.borderNoAdjust[0] = noAdjust[EN_TOP];
                facet.borderPlanes[1] = borders[EN_RIGHT];
                facet.borderNoAdjust[1] = noAdjust[EN_RIGHT];
                facet.borderPlanes[2] = gridPlanes[i][j][1];
                if (facet.borderPlanes[2] == -1) {
                    facet.borderPlanes[2] = borders[EN_BOTTOM];
                    if (facet.borderPlanes[2] == -1) facet.borderPlanes[2] = edgePlaneNum(g, i, j, 4);
                }
                setBorderInward(facet, g, i, j, 0);
                finishFacet(facet);

                facet = newFacet();
                facet.surfacePlane = gridPlanes[i][j][1];
                facet.numBorders = 3;
                facet.borderPlanes[0] = borders[EN_BOTTOM];
                facet.borderNoAdjust[0] = noAdjust[EN_BOTTOM];
                facet.borderPlanes[1] = borders[EN_LEFT];
                facet.borderNoAdjust[1] = noAdjust[EN_LEFT];
                facet.borderPlanes[2] = gridPlanes[i][j][0];
                if (facet.borderPlanes[2] == -1) {
                    facet.borderPlanes[2] = borders[EN_TOP];
                    if (facet.borderPlanes[2] == -1) facet.borderPlanes[2] = edgePlaneNum(g, i, j, 5);
                }
                setBorderInward(facet, g, i, j, 1);
                finishFacet(facet);
            }
        }
    }

    // the results, to the hunk
    pf.numPlanes = numPlanes;
    pf.numFacets = numFacets;
    pf.facets = hunk(Facet, u(numFacets));
    @memcpy(pf.facets[0..u(numFacets)], facets[0..u(numFacets)]);
    pf.planes = hunk(PatchPlane, u(numPlanes));
    @memcpy(pf.planes[0..u(numPlanes)], planes[0..u(numPlanes)]);
}

fn hunk(comptime T: type, n: usize) [*]T {
    return @ptrCast(@alignCast(Hunk_Alloc(cast(c_int, n * @sizeOf(T)), h_high)));
}

/// The collision facets of a width by height patch of control points,
/// packed as concatenated rows.
export fn CM_GeneratePatchCollide(width: c_int, height: c_int, points: ?[*]const vec3) *PatchCollide {
    if (width <= 2 or height <= 2 or points == null) {
        Com_Error(ERR_DROP, "CM_GeneratePatchFacets: bad parameters: (%i, %i, %p)", width, height, @as(?*const anyopaque, @ptrCast(points)));
    }
    if ((width & 1) == 0 or (height & 1) == 0) {
        Com_Error(ERR_DROP, "CM_GeneratePatchFacets: even sizes are invalid for quadratic meshes");
    }
    if (MAX_GRID_SIZE < width or MAX_GRID_SIZE < height) {
        Com_Error(ERR_DROP, "CM_GeneratePatchFacets: source is > MAX_GRID_SIZE");
    }

    // a grid
    const g = &grid;
    g.width = width;
    g.height = height;
    g.wrapWidth = false;
    g.wrapHeight = false;
    for (0..u(width)) |i| {
        for (0..u(height)) |j| {
            g.points[i][j] = points.?[j * u(width) + i];
        }
    }

    // subdivided, both ways
    setGridWrapWidth(g);
    subdivideGridColumns(g);
    removeDegenerateColumns(g);
    transposeGrid(g);
    setGridWrapWidth(g);
    subdivideGridColumns(g);
    removeDegenerateColumns(g);

    // a grid of points exactly on the curve: the approximate surface they
    // make is what is collided against
    const pf: *PatchCollide = @ptrCast(@alignCast(Hunk_Alloc(@sizeOf(PatchCollide), h_high)));
    pf.bounds = .{ @splat(99999), @splat(-99999) };
    for (0..u(g.width)) |i| {
        for (0..u(g.height)) |j| {
            const v = g.points[i][j];
            for (0..3) |k| {
                if (v[k] < pf.bounds[0][k]) pf.bounds[0][k] = v[k];
                if (pf.bounds[1][k] < v[k]) pf.bounds[1][k] = v[k];
            }
        }
    }
    c_totalPatchBlocks +%= (g.width - 1) * (g.height - 1);

    patchCollideFromGrid(g, pf);

    // expanded by one unit for epsilon purposes
    for (0..3) |k| {
        pf.bounds[0][k] -= 1;
        pf.bounds[1][k] += 1;
    }
    return pf;
}

// ---- traces -----------------------------------------------------------------

var debugSurfaceUpdate: ?*query.Cvar = null;

/// Remembers the facet hit, for CM_DrawDebugSurface.
fn noteHit(pc: *const PatchCollide, facet: *const Facet) void {
    if (debugSurfaceUpdate == null) debugSurfaceUpdate = Cvar_Get("r_debugSurfaceUpdate", "1", 0);
    if ((debugSurfaceUpdate orelse return).integer != 0) {
        debugPatchCollide = pc;
        debugFacet = facet;
    }
}

/// A point has no volume, so it goes through the planes themselves.
fn tracePointThroughPatchCollide(tw: *TraceWork, pc: *const PatchCollide) void {
    var frontFacing: [MAX_PATCH_PLANES]bool = undefined;
    var intersection: [MAX_PATCH_PLANES]f32 = undefined;

    if (query.cvarInteger(load.cm_playerCurveClip) == 0 or tw.isPoint == 0) return;

    // the trace against every plane
    for (pc.planes[0..u(pc.numPlanes)], 0..) |*p, i| {
        const offset = dot(&tw.offsets[u(p.signbits)], &p.plane);
        const d1 = dot(&tw.start, &p.plane) - p.plane[3] + offset;
        const d2 = dot(&tw.end, &p.plane) - p.plane[3] + offset;
        frontFacing[i] = !(d1 <= 0);
        if (d1 == d2) {
            intersection[i] = 99999;
        } else {
            intersection[i] = d1 / (d1 - d2);
            if (intersection[i] <= 0) intersection[i] = 99999;
        }
    }

    // a surface plane crossed inside its borders
    for (pc.facets[0..u(pc.numFacets)]) |*facet| {
        const s = u(facet.surfacePlane);
        if (!frontFacing[s]) continue;
        const intersect = intersection[s];
        if (intersect < 0) continue; // the surface is behind the start
        if (tw.trace.fraction < intersect) continue; // already hit something closer
        const inside = for (0..u(facet.numBorders)) |j| {
            const k = u(facet.borderPlanes[j]);
            if ((@as(c_int, @intFromBool(frontFacing[k])) ^ facet.borderInward[j]) != 0) {
                if (intersect < intersection[k]) break false;
            } else {
                if (intersection[k] < intersect) break false;
            }
        } else true;
        if (!inside) continue;

        // hit this facet
        noteHit(pc, facet);
        const p = &pc.planes[s];
        // the intersection, with a slight pushoff
        const offset = dot(&tw.offsets[u(p.signbits)], &p.plane);
        const d1 = dot(&tw.start, &p.plane) - p.plane[3] + offset;
        const d2 = dot(&tw.end, &p.plane) - p.plane[3] + offset;
        tw.trace.fraction = cast(f32, (@as(f64, d1) - SURFACE_CLIP_EPSILON) / @as(f64, d1 - d2));
        if (tw.trace.fraction < 0) tw.trace.fraction = 0;
        tw.trace.plane.normal = xyz(p.plane);
        tw.trace.plane.dist = p.plane[3];
    }
}

/// Clips the move to one plane of a facet; false if it is wholly in
/// front, so misses the facet.
fn checkFacetPlane(plane: *const vec4, start: vec3, end: vec3, enterFrac: *f32, leaveFrac: *f32, hit: *bool) bool {
    hit.* = false;
    const d1 = dot(&start, plane) - plane[3];
    const d2 = dot(&end, plane) - plane[3];

    // completely in front of the face: no intersection with the facet
    if (0 < d1 and (SURFACE_CLIP_EPSILON <= @as(f64, d2) or d1 <= d2)) return false;
    // not crossing the plane: it isn't relevant
    if (d1 <= 0 and d2 <= 0) return true;

    if (d2 < d1) {
        // enter
        var f: f32 = cast(f32, (@as(f64, d1) - SURFACE_CLIP_EPSILON) / @as(f64, d1 - d2));
        if (f < 0) f = 0;
        // always favor previous plane hits and thus also the surface plane hit
        if (enterFrac.* < f) {
            enterFrac.* = f;
            hit.* = true;
        }
    } else {
        // leave
        var f: f32 = cast(f32, (@as(f64, d1) + SURFACE_CLIP_EPSILON) / @as(f64, d1 - d2));
        if (1 < f) f = 1;
        if (f < leaveFrac.*) leaveFrac.* = f;
    }
    return true;
}

/// The plane moved out by the shape swept, and the start and end of the
/// point of it that touches the plane first.  The facet's own plane
/// (surface) moves by the box corner facing it; its borders by the
/// corner either way.
fn expand(tw: *const TraceWork, p: *const PatchPlane, plane: *vec4, startp: *vec3, endp: *vec3, surface: bool) void {
    if (tw.sphere.use != 0) {
        // the plane distance adjusted for the radius
        plane[3] += tw.sphere.radius;
        // the closest point on the capsule to the plane
        const t = dot(plane, &tw.sphere.offset);
        if (0.0 < t) {
            startp.* = sub(tw.start, tw.sphere.offset);
            endp.* = sub(tw.end, tw.sphere.offset);
        } else {
            startp.* = add(tw.start, tw.sphere.offset);
            endp.* = add(tw.end, tw.sphere.offset);
        }
    } else {
        const offset = dot(&tw.offsets[u(p.signbits)], plane);
        if (surface) {
            plane[3] -= offset;
        } else {
            // this works even though the plane might be flipped because
            // the bbox is centered
            plane[3] = cast(f32, @as(f64, plane[3]) + @abs(@as(f64, offset)));
        }
        startp.* = tw.start;
        endp.* = tw.end;
    }
}

pub export fn CM_TraceThroughPatchCollide(tw: *TraceWork, pc: *const PatchCollide) void {
    if (query.CM_BoundsIntersect(&tw.bounds[0], &tw.bounds[1], &pc.bounds[0], &pc.bounds[1]) == 0) return;

    if (tw.isPoint != 0) {
        tracePointThroughPatchCollide(tw, pc);
        return;
    }

    var plane: vec4 = .{ 0, 0, 0, 0 };
    var bestplane: vec4 = .{ 0, 0, 0, 0 };
    var startp: vec3 = undefined;
    var endp: vec3 = undefined;
    var hit = false;
    for (pc.facets[0..u(pc.numFacets)]) |*facet| {
        var enterFrac: f32 = -1.0;
        var leaveFrac: f32 = 1.0;
        var hitnum: c_int = -1;

        var p = &pc.planes[u(facet.surfacePlane)];
        plane = p.plane;
        expand(tw, p, &plane, &startp, &endp, true);
        if (!checkFacetPlane(&plane, startp, endp, &enterFrac, &leaveFrac, &hit)) continue;
        if (hit) bestplane = plane;

        const through = for (0..u(facet.numBorders)) |j| {
            p = &pc.planes[u(facet.borderPlanes[j])];
            plane = if (facet.borderInward[j] != 0) flip(p.plane) else p.plane;
            expand(tw, p, &plane, &startp, &endp, false);
            if (!checkFacetPlane(&plane, startp, endp, &enterFrac, &leaveFrac, &hit)) break false;
            if (hit) {
                hitnum = cast(c_int, j);
                bestplane = plane;
            }
        } else true;
        if (!through) continue;
        // never clip against the back side
        if (hitnum == facet.numBorders - 1) continue;

        if (enterFrac < leaveFrac and 0 <= enterFrac) {
            if (enterFrac < tw.trace.fraction) {
                if (enterFrac < 0) enterFrac = 0;
                noteHit(pc, facet);
                tw.trace.fraction = enterFrac;
                tw.trace.plane.normal = xyz(bestplane);
                tw.trace.plane.dist = bestplane[3];
            }
        }
    }
}

// ---- position test ------------------------------------------------------------

pub export fn CM_PositionTestInPatchCollide(tw: *TraceWork, pc: *const PatchCollide) c_int {
    if (tw.isPoint != 0) return 0;

    var plane: vec4 = undefined;
    var startp: vec3 = undefined;
    var endp: vec3 = undefined;
    for (pc.facets[0..u(pc.numFacets)]) |*facet| {
        var p = &pc.planes[u(facet.surfacePlane)];
        plane = p.plane;
        expand(tw, p, &plane, &startp, &endp, true);
        if (0.0 < dot(&plane, &startp) - plane[3]) continue;

        const inside = for (0..u(facet.numBorders)) |j| {
            p = &pc.planes[u(facet.borderPlanes[j])];
            plane = if (facet.borderInward[j] != 0) flip(p.plane) else p.plane;
            expand(tw, p, &plane, &startp, &endp, false);
            if (0.0 < dot(&plane, &startp) - plane[3]) break false;
        } else true;
        // inside this patch facet
        if (inside) return 1;
    }
    return 0;
}

// ---- debugging ----------------------------------------------------------------

var debugSize: ?*query.Cvar = null;
var debugSurface: ?*query.Cvar = null;

/// Draws the facets of the patch last hit, each cut to its borders moved
/// out by a player's box and cm_debugSize (for the renderer, at
/// r_debugSurface 1; other values draw the bots' polygons).
pub export fn CM_DrawDebugSurface(drawPoly: DrawPoly) void {
    const mins: vec3 = .{ -15, -15, -28 };
    const maxs: vec3 = .{ 15, 15, 28 };

    if (debugSurface == null) debugSurface = Cvar_Get("r_debugSurface", "0", 0);
    if (debugSurface.?.integer != 1) {
        BotDrawDebugPolygons(drawPoly, debugSurface.?.integer);
        return;
    }
    const pc = debugPatchCollide orelse return;
    if (debugSize == null) debugSize = Cvar_Get("cm_debugSize", "2", 0);
    const size = debugSize.?.value;

    for (pc.facets[0..u(pc.numFacets)]) |*facet| {
        const n = u(facet.numBorders);
        for (0..n + 1) |k| {
            const planenum = if (k < n) facet.borderPlanes[k] else facet.surfacePlane;
            const inward = k < n and facet.borderInward[k] != 0;
            var plane = pc.planes[u(planenum)].plane;
            if (inward) plane = flip(plane);
            plane[3] += size;
            boxOut(&plane, mins, maxs, 1);

            var w: ?Winding = baseWindingForPlane(&plane, plane[3]);
            for (0..n + 1) |j| {
                if (w == null) break;
                const curplanenum = if (j < n) facet.borderPlanes[j] else facet.surfacePlane;
                const curinward = j < n and facet.borderInward[j] != 0;
                if (curplanenum == planenum) continue;
                plane = pc.planes[u(curplanenum)].plane;
                if (!curinward) plane = flip(plane);
                plane[3] -= size;
                boxOut(&plane, mins, maxs, -1);
                chopWindingInPlace(&w, &plane, plane[3], CHOP_EPSILON);
            }
            if (w) |*ww| {
                const color: c_int = if (debugFacet != null and debugFacet.? == facet) 4 else 1;
                drawPoly(color, cast(c_int, ww.numpoints), @ptrCast(&ww.p));
            } else {
                Com_Printf("winding chopped away by border planes\n");
            }
        }
    }

    // the debug block
    var v: [3]vec3 = .{ debugBlockPoints[0], debugBlockPoints[1], debugBlockPoints[2] };
    drawPoly(2, 3, @ptrCast(&v));
    v = .{ debugBlockPoints[2], debugBlockPoints[3], debugBlockPoints[0] };
    drawPoly(2, 3, @ptrCast(&v));
}

/// Moves the plane by the box corner it faces (sign 1: out, -1: in).
fn boxOut(plane: *vec4, mins: vec3, maxs: vec3, sign: f64) void {
    var v1: vec3 = undefined;
    for (0..3) |i| v1[i] = if (0 < plane[i]) maxs[i] else mins[i];
    const v2: vec3 = .{ -plane[0], -plane[1], -plane[2] };
    plane[3] = cast(f32, @as(f64, plane[3]) + sign * @abs(@as(f64, dot(&v1, &v2))));
}
