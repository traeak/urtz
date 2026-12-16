//! Port of the ioq3 patch-collide *generator* (`cm_patch.c`): turns raw Bezier
//! control points into the `patchCollide_t` that `patch.traceThroughPatchCollide`
//! consumes.
//!
//! Pipeline (faithful to `CM_GeneratePatchCollide`, cm_patch.c:1135):
//!   build grid → wrap/subdivide/remove-degenerate → transpose → repeat
//!   → compute bounds → `CM_PatchCollideFromGrid` (per-cell planes, borders,
//!   inward flags, validation, bevels) → copy out.
//!
//! The grid is heap-allocated (MAX_GRID_SIZE² points ≈ 200 KB) to keep it off
//! the stack.  `PatchGen` likewise.  Errors that the C raises via `Com_Error`
//! become Zig errors.

const std = @import("std");
const patch = @import("patch.zig");
const winding = @import("winding.zig");

pub const Vec3 = [3]f32;
pub const Plane4 = [4]f32;

pub const MAX_GRID_SIZE: usize = 129;
pub const SUBDIVIDE_DISTANCE: f32 = 16;
pub const PLANE_TRI_EPSILON: f32 = 0.1;
pub const WRAP_POINT_EPSILON: f32 = 0.1;
pub const POINT_EPSILON: f32 = 0.1;
pub const NORMAL_EPSILON: f32 = 0.0001;
pub const DIST_EPSILON: f32 = 0.02;

pub const Error = error{
    BadParameters,
    EvenSizes,
    TooLarge,
    MaxPatchPlanes,
    MaxFacets,
    TooManyBevels,
} || std.mem.Allocator.Error;

const dot3 = winding.dot3;
const cross = winding.cross;

/// The mutable generation state (C's module-global `planes`/`facets`).
pub const PatchGen = struct {
    planes: []patch.PatchPlane,
    num_planes: c_int = 0,
    facets: []patch.Facet,
    num_facets: c_int = 0,

    pub fn init(alloc: std.mem.Allocator) Error!PatchGen {
        const planes = try alloc.alloc(patch.PatchPlane, patch.MAX_PATCH_PLANES);
        const facets = try alloc.alloc(patch.Facet, patch.MAX_FACETS);
        return .{
            .planes = planes,
            .num_planes = 0,
            .facets = facets,
            .num_facets = 0,
        };
    }

    pub fn deinit(self: *PatchGen, alloc: std.mem.Allocator) void {
        alloc.free(self.planes);
        alloc.free(self.facets);
    }
};

/// A working grid of points (heap-allocated, flat [width*MAX_GRID_SIZE + height]).
pub const Grid = struct {
    width: usize,
    height: usize,
    wrap_width: bool = false,
    wrap_height: bool = false,
    points: [MAX_GRID_SIZE * MAX_GRID_SIZE]Vec3,

    pub fn at(self: *const Grid, i: usize, j: usize) Vec3 {
        return self.points[i * MAX_GRID_SIZE + j];
    }
    pub fn set(self: *Grid, i: usize, j: usize, v: Vec3) void {
        self.points[i * MAX_GRID_SIZE + j] = v;
    }
};

fn signbitsForNormal(normal: Plane4) c_int {
    var s: c_int = 0;
    if (normal[0] < 0) s |= 1;
    if (normal[1] < 0) s |= 2;
    if (normal[2] < 0) s |= 4;
    return s;
}

/// `CM_PlaneFromPoints` (cm_patch.c:86).  Returns false for degenerate triangles.
fn planeFromPoints(out: *Plane4, a: Vec3, b: Vec3, c: Vec3) bool {
    const v1: Vec3 = .{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
    const v2: Vec3 = .{ c[0] - a[0], c[1] - a[1], c[2] - a[2] };
    var normal = cross(v2, v1);
    const len = winding.normalize(&normal);
    if (len == 0) return false;
    out[0] = normal[0];
    out[1] = normal[1];
    out[2] = normal[2];
    out[3] = dot3(normal, a);
    return true;
}

/// `CM_NeedsSubdivision` (cm_patch.c:117).
fn needsSubdivision(a: Vec3, b: Vec3, c: Vec3) bool {
    var lmid: Vec3 = undefined;
    var cmid: Vec3 = undefined;
    for (0..3) |i| lmid[i] = 0.5 * (a[i] + c[i]);
    for (0..3) |i| cmid[i] = 0.5 * (0.5 * (a[i] + b[i]) + 0.5 * (b[i] + c[i]));
    const delta: Vec3 = .{ cmid[0] - lmid[0], cmid[1] - lmid[1], cmid[2] - lmid[2] };
    return winding.length(delta) >= SUBDIVIDE_DISTANCE;
}

/// `CM_Subdivide` (cm_patch.c:149).
fn subdivide(a: Vec3, b: Vec3, c: Vec3, out1: *Vec3, out2: *Vec3, out3: *Vec3) void {
    for (0..3) |i| {
        out1.*[i] = 0.5 * (a[i] + b[i]);
        out3.*[i] = 0.5 * (b[i] + c[i]);
        out2.*[i] = 0.5 * (out1.*[i] + out3.*[i]);
    }
}

/// `CM_TransposeGrid` (cm_patch.c:166).
fn transposeGrid(grid: *Grid) void {
    if (grid.width > grid.height) {
        var i: usize = 0;
        while (i < grid.height) : (i += 1) {
            var j: usize = i + 1;
            while (j < grid.width) : (j += 1) {
                if (j < grid.height) {
                    const temp = grid.at(i, j);
                    grid.set(i, j, grid.at(j, i));
                    grid.set(j, i, temp);
                } else {
                    grid.set(i, j, grid.at(j, i));
                }
            }
        }
    } else {
        var i: usize = 0;
        while (i < grid.width) : (i += 1) {
            var j: usize = i + 1;
            while (j < grid.height) : (j += 1) {
                if (j < grid.width) {
                    const temp = grid.at(j, i);
                    grid.set(j, i, grid.at(i, j));
                    grid.set(i, j, temp);
                } else {
                    grid.set(j, i, grid.at(i, j));
                }
            }
        }
    }
    const l = grid.width;
    grid.width = grid.height;
    grid.height = l;
    const tw = grid.wrap_width;
    grid.wrap_width = grid.wrap_height;
    grid.wrap_height = tw;
}

/// `CM_SetGridWrapWidth` (cm_patch.c:217).
fn setGridWrapWidth(grid: *Grid) void {
    grid.wrap_width = false;
    var i: usize = 0;
    while (i < grid.height) : (i += 1) {
        var j: usize = 0;
        while (j < 3) : (j += 1) {
            const d = grid.at(0, i)[j] - grid.at(grid.width - 1, i)[j];
            if (d < -WRAP_POINT_EPSILON or d > WRAP_POINT_EPSILON) break;
        }
        if (j != 3) break;
    }
    if (i == grid.height) grid.wrap_width = true;
}

/// `CM_SubdivideGridColumns` (cm_patch.c:248).
fn subdivideGridColumns(grid: *Grid) void {
    var i: usize = 0;
    while (i < grid.width - 2) {
        var j: usize = 0;
        while (j < grid.height) : (j += 1) {
            if (needsSubdivision(grid.at(i, j), grid.at(i + 1, j), grid.at(i + 2, j))) break;
        }
        if (j == grid.height) {
            // collapse the approximating column away
            var jj: usize = 0;
            while (jj < grid.height) : (jj += 1) {
                var k: usize = i + 2;
                while (k < grid.width) : (k += 1) {
                    grid.set(k - 1, jj, grid.at(k, jj));
                }
            }
            grid.width -= 1;
            i += 1;
            continue;
        }
        // subdivide the curve
        var jj: usize = 0;
        while (jj < grid.height) : (jj += 1) {
            const prev = grid.at(i, jj);
            const mid = grid.at(i + 1, jj);
            const next = grid.at(i + 2, jj);
            var k: usize = grid.width - 1;
            while (k > i + 1) : (k -= 1) {
                grid.set(k + 2, jj, grid.at(k, jj));
            }
            var o1: Vec3 = undefined;
            var o2: Vec3 = undefined;
            var o3: Vec3 = undefined;
            subdivide(prev, mid, next, &o1, &o2, &o3);
            grid.set(i + 1, jj, o1);
            grid.set(i + 2, jj, o2);
            grid.set(i + 3, jj, o3);
        }
        grid.width += 2;
        // don't advance i
    }
}

fn comparePoints(a: Vec3, b: Vec3) bool {
    for (0..3) |i| {
        const d = a[i] - b[i];
        if (d < -POINT_EPSILON or d > POINT_EPSILON) return false;
    }
    return true;
}

/// `CM_RemoveDegenerateColumns` (cm_patch.c:341).
fn removeDegenerateColumns(grid: *Grid) void {
    var i: usize = 0;
    while (i < grid.width - 1) : (i += 1) {
        var j: usize = 0;
        while (j < grid.height) : (j += 1) {
            if (!comparePoints(grid.at(i, j), grid.at(i + 1, j))) break;
        }
        if (j != grid.height) continue;
        var jj: usize = 0;
        while (jj < grid.height) : (jj += 1) {
            var k: usize = i + 2;
            while (k < grid.width) : (k += 1) {
                grid.set(k - 1, jj, grid.at(k, jj));
            }
        }
        grid.width -= 1;
        if (i > 0) i -= 1; // check against the next column
    }
}

fn planeEqual(p: *const patch.PatchPlane, plane: *const Plane4, flipped: *c_int) bool {
    if (@abs(p.plane[0] - plane[0]) < NORMAL_EPSILON and
        @abs(p.plane[1] - plane[1]) < NORMAL_EPSILON and
        @abs(p.plane[2] - plane[2]) < NORMAL_EPSILON and
        @abs(p.plane[3] - plane[3]) < DIST_EPSILON)
    {
        flipped.* = 0;
        return true;
    }
    const inv: Plane4 = .{ -plane[0], -plane[1], -plane[2], -plane[3] };
    if (@abs(p.plane[0] - inv[0]) < NORMAL_EPSILON and
        @abs(p.plane[1] - inv[1]) < NORMAL_EPSILON and
        @abs(p.plane[2] - inv[2]) < NORMAL_EPSILON and
        @abs(p.plane[3] - inv[3]) < DIST_EPSILON)
    {
        flipped.* = 1;
        return true;
    }
    return false;
}

/// `CM_SnapVector` (cm_patch.c:424).
fn snapVector(normal: *Vec3) void {
    for (0..3) |i| {
        if (@abs(normal[i] - 1) < NORMAL_EPSILON) {
            normal.* = .{ 0, 0, 0 };
            normal[i] = 1;
            break;
        }
        if (@abs(normal[i] + 1) < NORMAL_EPSILON) {
            normal.* = .{ 0, 0, 0 };
            normal[i] = -1;
            break;
        }
    }
}

/// `CM_FindPlane2` (cm_patch.c:449).
fn findPlane2(g: *PatchGen, plane: *const Plane4, flipped: *c_int) Error!c_int {
    var i: c_int = 0;
    while (i < g.num_planes) : (i += 1) {
        if (planeEqual(&g.planes[@intCast(i)], plane, flipped)) return i;
    }
    if (g.num_planes == patch.MAX_PATCH_PLANES) return Error.MaxPatchPlanes;
    g.planes[@intCast(g.num_planes)] = .{ .plane = plane.*, .signbits = signbitsForNormal(plane.*) };
    g.num_planes += 1;
    flipped.* = 0;
    return g.num_planes - 1;
}

/// `CM_FindPlane` (cm_patch.c:477).
fn findPlane(g: *PatchGen, p1: Vec3, p2: Vec3, p3: Vec3) Error!c_int {
    var plane: Plane4 = undefined;
    if (!planeFromPoints(&plane, p1, p2, p3)) return -1;

    var i: c_int = 0;
    while (i < g.num_planes) : (i += 1) {
        const ip = &g.planes[@intCast(i)];
        if (dot3(plane[0..3].*, ip.plane[0..3].*) < 0) continue; // allow backwards planes?
        var d = dot3(p1, ip.plane[0..3].*) - ip.plane[3];
        if (d < -PLANE_TRI_EPSILON or d > PLANE_TRI_EPSILON) continue;
        d = dot3(p2, ip.plane[0..3].*) - ip.plane[3];
        if (d < -PLANE_TRI_EPSILON or d > PLANE_TRI_EPSILON) continue;
        d = dot3(p3, ip.plane[0..3].*) - ip.plane[3];
        if (d < -PLANE_TRI_EPSILON or d > PLANE_TRI_EPSILON) continue;
        return i;
    }
    if (g.num_planes == patch.MAX_PATCH_PLANES) return Error.MaxPatchPlanes;
    g.planes[@intCast(g.num_planes)] = .{ .plane = plane, .signbits = signbitsForNormal(plane) };
    g.num_planes += 1;
    return g.num_planes - 1;
}

fn pointOnPlaneSide(g: *const PatchGen, p: Vec3, plane_num: c_int) c_int {
    if (plane_num == -1) return winding.SIDE_ON;
    const plane = g.planes[@intCast(plane_num)].plane;
    const d = dot3(p, plane[0..3].*) - plane[3];
    if (d > PLANE_TRI_EPSILON) return winding.SIDE_FRONT;
    if (d < -PLANE_TRI_EPSILON) return winding.SIDE_BACK;
    return winding.SIDE_ON;
}

/// `CM_EdgePlaneNum` (cm_patch.c:578).  `gp` is the gridPlanes[i][j][tri] lookup.
fn edgePlaneNum(g: *PatchGen, grid: *const Grid, gp: [MAX_GRID_SIZE][MAX_GRID_SIZE][2]c_int, i: usize, j: usize, k: c_int) Error!c_int {
    var up: Vec3 = undefined;
    switch (k) {
        0 => { // top border
            const p1 = grid.at(i, j);
            const p2 = grid.at(i + 1, j);
            const p = gridPlane(gp, i, j, 0);
            if (p == -1) return -1;
            up = ma(p1, 4, g.planes[@intCast(p)].plane);
            return findPlane(g, p1, p2, up);
        },
        2 => { // bottom border
            const p1 = grid.at(i, j + 1);
            const p2 = grid.at(i + 1, j + 1);
            const p = gridPlane(gp, i, j, 1);
            if (p == -1) return -1;
            up = ma(p1, 4, g.planes[@intCast(p)].plane);
            return findPlane(g, p2, p1, up);
        },
        3 => { // left border
            const p1 = grid.at(i, j);
            const p2 = grid.at(i, j + 1);
            const p = gridPlane(gp, i, j, 1);
            if (p == -1) return -1;
            up = ma(p1, 4, g.planes[@intCast(p)].plane);
            return findPlane(g, p2, p1, up);
        },
        1 => { // right border
            const p1 = grid.at(i + 1, j);
            const p2 = grid.at(i + 1, j + 1);
            const p = gridPlane(gp, i, j, 0);
            if (p == -1) return -1;
            up = ma(p1, 4, g.planes[@intCast(p)].plane);
            return findPlane(g, p1, p2, up);
        },
        4 => { // diagonal out of triangle 0
            const p1 = grid.at(i + 1, j + 1);
            const p2 = grid.at(i, j);
            const p = gridPlane(gp, i, j, 0);
            if (p == -1) return -1;
            up = ma(p1, 4, g.planes[@intCast(p)].plane);
            return findPlane(g, p1, p2, up);
        },
        5 => { // diagonal out of triangle 1
            const p1 = grid.at(i, j);
            const p2 = grid.at(i + 1, j + 1);
            const p = gridPlane(gp, i, j, 1);
            if (p == -1) return -1;
            up = ma(p1, 4, g.planes[@intCast(p)].plane);
            return findPlane(g, p1, p2, up);
        },
        else => return Error.BadParameters,
    }
}

fn gridPlane(gp: [MAX_GRID_SIZE][MAX_GRID_SIZE][2]c_int, i: usize, j: usize, tri: usize) c_int {
    const p = gp[i][j][tri];
    if (p != -1) return p;
    const q = gp[i][j][1 - tri];
    if (q != -1) return q;
    return -1;
}

/// VectorMA: out = a + scale*b
fn ma(a: Vec3, scale: f32, b: Plane4) Vec3 {
    return .{ a[0] + scale * b[0], a[1] + scale * b[1], a[2] + scale * b[2] };
}

/// `CM_SetBorderInward` (cm_patch.c:655).
fn setBorderInward(g: *const PatchGen, facet: *patch.Facet, grid: *const Grid, i: usize, j: usize, which: c_int) void {
    var points: [4]Vec3 = undefined;
    var num_points: usize = 0;
    switch (which) {
        -1 => {
            points[0] = grid.at(i, j);
            points[1] = grid.at(i + 1, j);
            points[2] = grid.at(i + 1, j + 1);
            points[3] = grid.at(i, j + 1);
            num_points = 4;
        },
        0 => {
            points[0] = grid.at(i, j);
            points[1] = grid.at(i + 1, j);
            points[2] = grid.at(i + 1, j + 1);
            num_points = 3;
        },
        1 => {
            points[0] = grid.at(i + 1, j + 1);
            points[1] = grid.at(i, j + 1);
            points[2] = grid.at(i, j);
            num_points = 3;
        },
        else => return,
    }

    var k: usize = 0;
    while (k < @as(usize, @intCast(facet.numBorders))) : (k += 1) {
        var front: usize = 0;
        var back: usize = 0;
        var l: usize = 0;
        while (l < num_points) : (l += 1) {
            const side = pointOnPlaneSide(g, points[l], facet.borderPlanes[k]);
            if (side == winding.SIDE_FRONT) front += 1;
            if (side == winding.SIDE_BACK) back += 1;
        }
        if (front != 0 and back == 0) {
            facet.borderInward[k] = 1;
        } else if (back != 0 and front == 0) {
            facet.borderInward[k] = 0;
        } else if (front == 0 and back == 0) {
            facet.borderPlanes[k] = -1; // flat side border
        } else {
            facet.borderInward[k] = 0; // bisecting side border
        }
    }
}

/// `CM_ValidateFacet` (cm_patch.c:733).
fn validateFacet(g: *const PatchGen, facet: *const patch.Facet) bool {
    if (facet.surfacePlane == -1) return false;
    var plane: Plane4 = g.planes[@intCast(facet.surfacePlane)].plane;
    var w = winding.baseWindingForPlane(plane[0..3].*, plane[3]);
    var j: usize = 0;
    while (j < @as(usize, @intCast(facet.numBorders)) and w.alive()) : (j += 1) {
        if (facet.borderPlanes[j] == -1) return false;
        plane = g.planes[@intCast(facet.borderPlanes[j])].plane;
        if (facet.borderInward[j] == 0) {
            plane = .{ -plane[0], -plane[1], -plane[2], -plane[3] };
        }
        winding.chopWindingInPlace(&w, plane[0..3].*, plane[3], 0.1);
    }
    if (!w.alive()) return false;

    var mins: Vec3 = undefined;
    var maxs: Vec3 = undefined;
    winding.windingBounds(&w, &mins, &maxs);
    for (0..3) |jj| {
        if (maxs[jj] - mins[jj] > winding.MAX_MAP_BOUNDS) return false;
        if (mins[jj] >= winding.MAX_MAP_BOUNDS) return false;
        if (maxs[jj] <= -winding.MAX_MAP_BOUNDS) return false;
    }
    return true;
}

/// `CM_AddFacetBevels` (cm_patch.c:785).
fn addFacetBevels(g: *PatchGen, facet: *patch.Facet) Error!void {
    var plane: Plane4 = g.planes[@intCast(facet.surfacePlane)].plane;
    var w = winding.baseWindingForPlane(plane[0..3].*, plane[3]);
    var j: usize = 0;
    while (j < @as(usize, @intCast(facet.numBorders)) and w.alive()) : (j += 1) {
        if (facet.borderPlanes[j] == facet.surfacePlane) continue;
        plane = g.planes[@intCast(facet.borderPlanes[j])].plane;
        if (facet.borderInward[j] == 0) {
            plane = .{ -plane[0], -plane[1], -plane[2], -plane[3] };
        }
        winding.chopWindingInPlace(&w, plane[0..3].*, plane[3], 0.1);
    }
    if (!w.alive()) return;

    var mins: Vec3 = undefined;
    var maxs: Vec3 = undefined;
    winding.windingBounds(&w, &mins, &maxs);

    // add the axial planes
    var axis: usize = 0;
    while (axis < 3) : (axis += 1) {
        var dir: f32 = -1;
        while (dir <= 1) : (dir += 2) {
            var p: Plane4 = .{ 0, 0, 0, 0 };
            p[axis] = dir;
            p[3] = if (dir == 1) maxs[axis] else -mins[axis];
            var flipped: c_int = 0;
            if (planeEqual(&g.planes[@intCast(facet.surfacePlane)], &p, &flipped)) continue;
            var i: usize = 0;
            while (i < @as(usize, @intCast(facet.numBorders))) : (i += 1) {
                if (planeEqual(&g.planes[@intCast(facet.borderPlanes[i])], &p, &flipped)) break;
            }
            if (i == @as(usize, @intCast(facet.numBorders))) {
                if (facet.numBorders >= 4 + 6 + 16) return Error.TooManyBevels;
                const pn = try findPlane2(g, &p, &flipped);
                facet.borderPlanes[@intCast(facet.numBorders)] = pn;
                facet.borderNoAdjust[@intCast(facet.numBorders)] = 0;
                facet.borderInward[@intCast(facet.numBorders)] = flipped;
                facet.numBorders += 1;
            }
        }
    }

    // add the edge bevels
    var jj: usize = 0;
    while (jj < w.numpoints) : (jj += 1) {
        const kk = (jj + 1) % w.numpoints;
        var vec: Vec3 = .{ w.p[jj][0] - w.p[kk][0], w.p[jj][1] - w.p[kk][1], w.p[jj][2] - w.p[kk][2] };
        if (winding.normalize(&vec) < 0.5) continue;
        snapVector(&vec);
        var axial = false;
        for (0..3) |k| {
            if (vec[k] == -1 or vec[k] == 1) {
                axial = true;
                break;
            }
        }
        if (axial) continue; // only test non-axial edges

        var axis2: usize = 0;
        while (axis2 < 3) : (axis2 += 1) {
            var dir: f32 = -1;
            while (dir <= 1) : (dir += 2) {
                var vec2: Vec3 = .{ 0, 0, 0 };
                vec2[axis2] = dir;
                var pl: Plane4 = .{ 0, 0, 0, 0 };
                const c = cross(vec, vec2);
                pl[0] = c[0];
                pl[1] = c[1];
                pl[2] = c[2];
                var cnorm: Vec3 = c;
                if (winding.normalize(&cnorm) < 0.5) continue;
                pl[0] = cnorm[0];
                pl[1] = cnorm[1];
                pl[2] = cnorm[2];
                pl[3] = dot3(w.p[jj], cnorm);

                var l: usize = 0;
                while (l < w.numpoints) : (l += 1) {
                    const d = dot3(w.p[l], pl[0..3].*) - pl[3];
                    if (d > 0.1) break; // point in front
                }
                if (l < w.numpoints) continue;

                var flipped: c_int = 0;
                if (planeEqual(&g.planes[@intCast(facet.surfacePlane)], &pl, &flipped)) continue;
                var i: usize = 0;
                while (i < @as(usize, @intCast(facet.numBorders))) : (i += 1) {
                    if (planeEqual(&g.planes[@intCast(facet.borderPlanes[i])], &pl, &flipped)) break;
                }
                if (i == @as(usize, @intCast(facet.numBorders))) {
                    if (facet.numBorders >= 4 + 6 + 16) return Error.TooManyBevels;
                    const pn = try findPlane2(g, &pl, &flipped);
                    facet.borderNoAdjust[@intCast(facet.numBorders)] = 0;
                    facet.borderInward[@intCast(facet.numBorders)] = flipped;
                    facet.borderPlanes[@intCast(facet.numBorders)] = pn;

                    var newplane: Plane4 = g.planes[@intCast(pn)].plane;
                    if (facet.borderInward[@intCast(facet.numBorders)] == 0) {
                        newplane = .{ -newplane[0], -newplane[1], -newplane[2], -newplane[3] };
                    }
                    var w2 = winding.copyWinding(&w);
                    winding.chopWindingInPlace(&w2, newplane[0..3].*, newplane[3], 0.1);
                    if (!w2.alive()) continue;
                    facet.numBorders += 1;
                }
            }
        }
    }

    // add opposite plane (the back side of the surface)
    if (facet.numBorders >= 4 + 6 + 16) return Error.TooManyBevels;
    facet.borderPlanes[@intCast(facet.numBorders)] = facet.surfacePlane;
    facet.borderNoAdjust[@intCast(facet.numBorders)] = 0;
    facet.borderInward[@intCast(facet.numBorders)] = 1;
    facet.numBorders += 1;
}

const EN_TOP: usize = 0;
const EN_RIGHT: usize = 1;
const EN_BOTTOM: usize = 2;
const EN_LEFT: usize = 3;

/// `CM_PatchCollideFromGrid` (cm_patch.c:967).
fn patchCollideFromGrid(g: *PatchGen, grid: *const Grid, pf: *patch.PatchCollide) Error!void {
    g.num_planes = 0;
    g.num_facets = 0;

    const gp = try std.heap.page_allocator.alloc([MAX_GRID_SIZE][MAX_GRID_SIZE][2]c_int, 1);
    defer std.heap.page_allocator.free(gp);
    for (0..MAX_GRID_SIZE) |ii| {
        for (0..MAX_GRID_SIZE) |jj| {
            gp[0][ii][jj][0] = -1;
            gp[0][ii][jj][1] = -1;
        }
    }

    // find the planes for each triangle of the grid
    var i: usize = 0;
    while (i < grid.width - 1) : (i += 1) {
        var j: usize = 0;
        while (j < grid.height - 1) : (j += 1) {
            gp[0][i][j][0] = try findPlane(g, grid.at(i, j), grid.at(i + 1, j), grid.at(i + 1, j + 1));
            gp[0][i][j][1] = try findPlane(g, grid.at(i + 1, j + 1), grid.at(i, j + 1), grid.at(i, j));
        }
    }

    // create the borders for each facet
    i = 0;
    while (i < grid.width - 1) : (i += 1) {
        var j: usize = 0;
        while (j < grid.height - 1) : (j += 1) {
            var borders: [4]c_int = .{ -1, -1, -1, -1 };
            var no_adjust: [4]u8 = .{ 0, 0, 0, 0 };

            borders[EN_TOP] = -1;
            if (j > 0) borders[EN_TOP] = gp[0][i][j - 1][1] else if (grid.wrap_height) borders[EN_TOP] = gp[0][i][grid.height - 2][1];
            no_adjust[EN_TOP] = @intFromBool(borders[EN_TOP] == gp[0][i][j][0]);
            if (borders[EN_TOP] == -1 or no_adjust[EN_TOP] != 0) borders[EN_TOP] = try edgePlaneNum(g, grid, gp[0], i, j, 0);

            borders[EN_BOTTOM] = -1;
            if (j < grid.height - 2) borders[EN_BOTTOM] = gp[0][i][j + 1][0] else if (grid.wrap_height) borders[EN_BOTTOM] = gp[0][i][0][0];
            no_adjust[EN_BOTTOM] = @intFromBool(borders[EN_BOTTOM] == gp[0][i][j][1]);
            if (borders[EN_BOTTOM] == -1 or no_adjust[EN_BOTTOM] != 0) borders[EN_BOTTOM] = try edgePlaneNum(g, grid, gp[0], i, j, 2);

            borders[EN_LEFT] = -1;
            if (i > 0) borders[EN_LEFT] = gp[0][i - 1][j][0] else if (grid.wrap_width) borders[EN_LEFT] = gp[0][grid.width - 2][j][0];
            no_adjust[EN_LEFT] = @intFromBool(borders[EN_LEFT] == gp[0][i][j][1]);
            if (borders[EN_LEFT] == -1 or no_adjust[EN_LEFT] != 0) borders[EN_LEFT] = try edgePlaneNum(g, grid, gp[0], i, j, 3);

            borders[EN_RIGHT] = -1;
            if (i < grid.width - 2) borders[EN_RIGHT] = gp[0][i + 1][j][1] else if (grid.wrap_width) borders[EN_RIGHT] = gp[0][0][j][1];
            no_adjust[EN_RIGHT] = @intFromBool(borders[EN_RIGHT] == gp[0][i][j][0]);
            if (borders[EN_RIGHT] == -1 or no_adjust[EN_RIGHT] != 0) borders[EN_RIGHT] = try edgePlaneNum(g, grid, gp[0], i, j, 1);

            if (g.num_facets == patch.MAX_FACETS) return Error.MaxFacets;
            const facet = &g.facets[@intCast(g.num_facets)];
            facet.* = std.mem.zeroes(patch.Facet);

            if (gp[0][i][j][0] == gp[0][i][j][1]) {
                if (gp[0][i][j][0] == -1) continue; // degenerate
                facet.surfacePlane = gp[0][i][j][0];
                facet.numBorders = 4;
                facet.borderPlanes[0] = borders[EN_TOP];
                facet.borderNoAdjust[0] = no_adjust[EN_TOP];
                facet.borderPlanes[1] = borders[EN_RIGHT];
                facet.borderNoAdjust[1] = no_adjust[EN_RIGHT];
                facet.borderPlanes[2] = borders[EN_BOTTOM];
                facet.borderNoAdjust[2] = no_adjust[EN_BOTTOM];
                facet.borderPlanes[3] = borders[EN_LEFT];
                facet.borderNoAdjust[3] = no_adjust[EN_LEFT];
                setBorderInward(g, facet, grid, i, j, -1);
                if (validateFacet(g, facet)) {
                    try addFacetBevels(g, facet);
                    g.num_facets += 1;
                }
            } else {
                // two separate triangles
                facet.surfacePlane = gp[0][i][j][0];
                facet.numBorders = 3;
                facet.borderPlanes[0] = borders[EN_TOP];
                facet.borderNoAdjust[0] = no_adjust[EN_TOP];
                facet.borderPlanes[1] = borders[EN_RIGHT];
                facet.borderNoAdjust[1] = no_adjust[EN_RIGHT];
                facet.borderPlanes[2] = gp[0][i][j][1];
                if (facet.borderPlanes[2] == -1) {
                    facet.borderPlanes[2] = borders[EN_BOTTOM];
                    if (facet.borderPlanes[2] == -1) facet.borderPlanes[2] = try edgePlaneNum(g, grid, gp[0], i, j, 4);
                }
                setBorderInward(g, facet, grid, i, j, 0);
                if (validateFacet(g, facet)) {
                    try addFacetBevels(g, facet);
                    g.num_facets += 1;
                }

                if (g.num_facets == patch.MAX_FACETS) return Error.MaxFacets;
                const f2 = &g.facets[@intCast(g.num_facets)];
                f2.* = std.mem.zeroes(patch.Facet);
                f2.surfacePlane = gp[0][i][j][1];
                f2.numBorders = 3;
                f2.borderPlanes[0] = borders[EN_BOTTOM];
                f2.borderNoAdjust[0] = no_adjust[EN_BOTTOM];
                f2.borderPlanes[1] = borders[EN_LEFT];
                f2.borderNoAdjust[1] = no_adjust[EN_LEFT];
                f2.borderPlanes[2] = gp[0][i][j][0];
                if (f2.borderPlanes[2] == -1) {
                    f2.borderPlanes[2] = borders[EN_TOP];
                    if (f2.borderPlanes[2] == -1) f2.borderPlanes[2] = try edgePlaneNum(g, grid, gp[0], i, j, 5);
                }
                setBorderInward(g, f2, grid, i, j, 1);
                if (validateFacet(g, f2)) {
                    try addFacetBevels(g, f2);
                    g.num_facets += 1;
                }
            }
        }
    }

    pf.numPlanes = g.num_planes;
    pf.numFacets = g.num_facets;
    pf.facets = g.facets.ptr;
    pf.planes = g.planes.ptr;
}

/// `CM_GeneratePatchCollide` (cm_patch.c:1135).  `points` is row-major
/// `height` rows of `width` vec3s.
pub fn generatePatchCollide(alloc: std.mem.Allocator, g: *PatchGen, width: usize, height: usize, points: []const Vec3) Error!patch.PatchCollide {
    if (width <= 2 or height <= 2 or points.len < width * height) return Error.BadParameters;
    if (width & 1 == 0 or height & 1 == 0) return Error.EvenSizes;
    if (width > MAX_GRID_SIZE or height > MAX_GRID_SIZE) return Error.TooLarge;

    const grid = try alloc.create(Grid);
    defer alloc.destroy(grid);
    grid.* = .{ .width = width, .height = height, .points = undefined };
    for (0..width) |i| {
        for (0..height) |j| {
            grid.set(i, j, points[j * width + i]);
        }
    }

    setGridWrapWidth(grid);
    subdivideGridColumns(grid);
    removeDegenerateColumns(grid);
    transposeGrid(grid);
    setGridWrapWidth(grid);
    subdivideGridColumns(grid);
    removeDegenerateColumns(grid);

    var pf = std.mem.zeroes(patch.PatchCollide);
    // ClearBounds then AddPointToBounds over all grid points
    var bmin: Vec3 = .{ winding.MAX_MAP_BOUNDS, winding.MAX_MAP_BOUNDS, winding.MAX_MAP_BOUNDS };
    var bmax: Vec3 = .{ -winding.MAX_MAP_BOUNDS, -winding.MAX_MAP_BOUNDS, -winding.MAX_MAP_BOUNDS };
    for (0..grid.width) |i| {
        for (0..grid.height) |j| {
            const p = grid.at(i, j);
            for (0..3) |ax| {
                if (p[ax] < bmin[ax]) bmin[ax] = p[ax];
                if (p[ax] > bmax[ax]) bmax[ax] = p[ax];
            }
        }
    }
    pf.bounds[0] = bmin;
    pf.bounds[1] = bmax;

    try patchCollideFromGrid(g, grid, &pf);

    // expand by one unit for epsilon
    for (0..3) |ax| {
        pf.bounds[0][ax] -= 1;
        pf.bounds[1][ax] += 1;
    }
    return pf;
}

// ---------------------------------------------------------------------------
// Tests — generate a flat patch from control points, then trace a box into it.
// ---------------------------------------------------------------------------

const testing = std.testing;
const trace = @import("trace.zig");

test "generate flat wall patch and trace hits surface plane" {
    var g = try PatchGen.init(testing.allocator);
    defer g.deinit(testing.allocator);

    // 3x3 flat grid at x=50, wound so the surface normal faces -x (toward
    // the player).  Row-major: points[j*width + i].
    const pts = [9]Vec3{
        .{ 50, 100, -100 }, .{ 50, 0, -100 }, .{ 50, -100, -100 },
        .{ 50, 100, 0 },    .{ 50, 0, 0 },    .{ 50, -100, 0 },
        .{ 50, 100, 100 },  .{ 50, 0, 100 },  .{ 50, -100, 100 },
    };
    const pc = try generatePatchCollide(testing.allocator, &g, 3, 3, &pts);
    try testing.expect(pc.numFacets >= 1);
    try testing.expect(pc.numPlanes >= 1);

    // trace a box sweeping +x into the wall
    var sw = trace.BoxSweep{};
    sw.contents = -1;
    trace.setupSweepPublic(&sw, .{ 0, 0, 0 }, .{ 70, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 });
    patch.traceThroughPatchCollide(&sw, &pc);
    try testing.expect(sw.fraction < 1.0);
    try testing.expectApproxEqAbs(@as(f32, (34.0 - trace.SURFACE_CLIP_EPSILON) / 70.0), sw.fraction, 1e-3);
    try testing.expectEqual(@as(f32, -1), sw.plane.normal[0]);
}

test "generate flat patch: box parallel misses" {
    var g = try PatchGen.init(testing.allocator);
    defer g.deinit(testing.allocator);
    const pts = [9]Vec3{
        .{ 50, 100, -100 }, .{ 50, 0, -100 }, .{ 50, -100, -100 },
        .{ 50, 100, 0 },    .{ 50, 0, 0 },    .{ 50, -100, 0 },
        .{ 50, 100, 100 },  .{ 50, 0, 100 },  .{ 50, -100, 100 },
    };
    const pc = try generatePatchCollide(testing.allocator, &g, 3, 3, &pts);
    var sw = trace.BoxSweep{};
    sw.contents = -1;
    trace.setupSweepPublic(&sw, .{ 0, 0, 0 }, .{ 0, 70, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 });
    patch.traceThroughPatchCollide(&sw, &pc);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "generate rejects even sizes and tiny grids" {
    var g = try PatchGen.init(testing.allocator);
    defer g.deinit(testing.allocator);
    const pts = [4]Vec3{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 } };
    try testing.expectError(Error.BadParameters, generatePatchCollide(testing.allocator, &g, 2, 2, &pts));
    var pts12: [12]Vec3 = undefined;
    @memset(&pts12, .{ 0, 0, 0 });
    try testing.expectError(Error.EvenSizes, generatePatchCollide(testing.allocator, &g, 4, 3, &pts12));
}
