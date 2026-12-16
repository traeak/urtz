//! Native port of the ioq3 curved-surface (patch) collision trace
//! (`cm_patch.c`).
//!
//! A Bezier patch is pre-flattened into a `patchCollide_t`: a set of planes
//! (one surface plane + edge/border planes) grouped into `facet_t`s.  This
//! module ports the *trace* against that representation
//! (`CM_TraceThroughPatchCollide` / `CM_CheckFacetPlane`, cm_patch.c:1318+).
//!
//! The generator (`CM_GeneratePatchCollide`: grid transpose, subdivision,
//! bevels, plane dedup) is a separate ~800-line subsystem and is NOT ported
//! here; tests hand-build `patchCollide_t`s that mirror what the C generator
//! produces for a flat quad.  The oriented-capsule (`tw.sphere`) path is also
//! omitted — pmove uses the box path.

const std = @import("std");
const trace = @import("trace.zig");

pub const Vec3 = [3]f32;
pub const Plane4 = [4]f32; // nx, ny, nz, dist

pub const MAX_FACETS: usize = 1024;
pub const MAX_PATCH_PLANES: usize = 4096;

pub const PatchPlane = extern struct {
    plane: Plane4,
    signbits: c_int, // signx + (signy<<1) + (signz<<2)
};

pub const FACET_MAX_BORDERS: usize = 4 + 6 + 16;

pub const Facet = extern struct {
    surfacePlane: c_int,
    numBorders: c_int,
    borderPlanes: [FACET_MAX_BORDERS]c_int,
    borderInward: [FACET_MAX_BORDERS]c_int,
    borderNoAdjust: [FACET_MAX_BORDERS]u8, // qboolean
};

pub const PatchCollide = extern struct {
    bounds: [2]Vec3,
    numPlanes: c_int,
    planes: ?[*]const PatchPlane,
    numFacets: c_int,
    facets: ?[*]const Facet,
};

const dot = trace.dot;
const SURFACE_CLIP_EPSILON = trace.SURFACE_CLIP_EPSILON;

/// `CM_CheckFacetPlane` (cm_patch.c:1318).  Returns false if the segment is
/// completely in front of the plane (no intersection with the facet), else
/// true with enter/leave fractions updated.  `hit` set when this plane is the
/// new latest entry.
pub fn checkFacetPlane(
    plane: *const Plane4,
    start: Vec3,
    end: Vec3,
    enter_frac: *f32,
    leave_frac: *f32,
    hit: *c_int,
) bool {
    hit.* = 0;

    const d1 = dot(start, plane[0..3].*) - plane[3];
    const d2 = dot(end, plane[0..3].*) - plane[3];

    // completely in front of face → no intersection with the entire facet
    if (d1 > 0 and (d2 >= SURFACE_CLIP_EPSILON or d2 >= d1)) return false;

    // doesn't cross the plane → plane isn't relevant
    if (d1 <= 0 and d2 <= 0) return true;

    if (d1 > d2) { // enter
        var f = (d1 - SURFACE_CLIP_EPSILON) / (d1 - d2);
        if (f < 0) f = 0;
        // always favor previous plane hits and thus the surface plane hit
        if (f > enter_frac.*) {
            enter_frac.* = f;
            hit.* = 1;
        }
    } else { // leave
        var f = (d1 + SURFACE_CLIP_EPSILON) / (d1 - d2);
        if (f > 1) f = 1;
        if (f < leave_frac.*) leave_frac.* = f;
    }
    return true;
}

/// `CM_TraceThroughPatchCollide` (cm_patch.c:1364), box path.  Updates the
/// sweep's running trace result if this patch is hit earlier.
pub fn traceThroughPatchCollide(sw: *trace.BoxSweep, pc: *const PatchCollide) void {
    // bounds cull
    if (!trace.boundsIntersect(sw.bounds[0], sw.bounds[1], pc.bounds[0], pc.bounds[1])) return;

    // point path omitted (CM_TracePointThroughPatchCollide); pmove uses box.
    if (sw.is_point) return;

    const planes = pc.planes orelse return;
    const facets = pc.facets orelse return;

    var i: c_int = 0;
    while (i < pc.numFacets) : (i += 1) {
        const facet = &facets[@intCast(i)];
        var enter_frac: f32 = -1.0;
        var leave_frac: f32 = 1.0;
        var hitnum: c_int = -1;
        var plane: Plane4 = .{ 0, 0, 0, 0 };
        var bestplane: Plane4 = .{ 0, 0, 0, 0 };

        const pcPlanes = &planes[@intCast(facet.surfacePlane)];
        plane = pcPlanes.plane;

        // surface plane: expand by the box corner offset
        const offset = dot(sw.offsets[@intCast(pcPlanes.signbits)], plane[0..3].*);
        plane[3] -= offset;
        const startp = sw.start;
        const endp = sw.end;

        var hit: c_int = 0;
        if (!checkFacetPlane(&plane, startp, endp, &enter_frac, &leave_frac, &hit)) continue;
        if (hit != 0) bestplane = plane;

        var j: c_int = 0;
        while (j < facet.numBorders) : (j += 1) {
            const bp = &planes[@intCast(facet.borderPlanes[@intCast(j)])];
            if (facet.borderInward[@intCast(j)] != 0) {
                plane = .{ -bp.plane[0], -bp.plane[1], -bp.plane[2], -bp.plane[3] };
            } else {
                plane = bp.plane;
            }
            // NOTE: works even if the plane is flipped because the bbox is centered
            const boff = dot(sw.offsets[@intCast(bp.signbits)], plane[0..3].*);
            plane[3] += @abs(boff);

            if (!checkFacetPlane(&plane, startp, endp, &enter_frac, &leave_frac, &hit)) break;
            if (hit != 0) {
                hitnum = j;
                bestplane = plane;
            }
        }
        if (j < facet.numBorders) continue;
        // never clip against the back side
        if (hitnum == facet.numBorders - 1) continue;

        if (enter_frac < leave_frac and enter_frac >= 0) {
            if (enter_frac < sw.fraction) {
                var ef = enter_frac;
                if (ef < 0) ef = 0;
                sw.fraction = ef;
                sw.plane.normal = bestplane[0..3].*;
                sw.plane.dist = bestplane[3];
                sw.trace_contents = 1; // CONTENTS_SOLID (patch contents set by caller in full port)
            }
        }
    }
}

/// `CM_PositionTestInPatchCollide` (cm_patch.c:1505) — is the sweep's start
/// inside any facet of the patch?  Box path only (the C's `isPoint` early-out
/// returns false for points).  Mirrors the trace's border handling.
pub fn positionTestInPatchCollide(sw: *trace.BoxSweep, pc: *const PatchCollide) bool {
    if (sw.is_point) return false;
    const facets = pc.facets orelse return false;
    var i: c_int = 0;
    while (i < pc.numFacets) : (i += 1) {
        const facet = &facets[@intCast(i)];
        const pc_planes = pc.planes orelse return false;
        const sp = &pc_planes[@intCast(facet.surfacePlane)];
        var plane: [4]f32 = sp.plane;
        // box path
        const offset = dot(sw.offsets[@intCast(sp.signbits)], plane[0..3].*);
        plane[3] -= offset;
        const startp = sw.start;
        if (dot(plane[0..3].*, startp) - plane[3] > 0.0) continue;

        var j: c_int = 0;
        while (j < facet.numBorders) : (j += 1) {
            const bp = &pc_planes[@intCast(facet.borderPlanes[@intCast(j)])];
            if (facet.borderInward[@intCast(j)] != 0) {
                plane[0] = -bp.plane[0];
                plane[1] = -bp.plane[1];
                plane[2] = -bp.plane[2];
                plane[3] = -bp.plane[3];
            } else {
                plane = bp.plane;
            }
            const off = dot(sw.offsets[@intCast(bp.signbits)], plane[0..3].*);
            plane[3] += @abs(off);
            if (dot(plane[0..3].*, startp) - plane[3] > 0.0) break;
        }
        if (j < facet.numBorders) continue;
        return true; // inside this patch facet
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests — hand-built flat-quad patch matching the C generator's output.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Build a single-facet patch: a flat wall quad at x=50, y/z in [-100,100],
/// facing -x.  Planes: [0]=surface, [1..4]=borders (outward normals).
fn makeWallPatch(planes: *[5]PatchPlane, facets: *[1]Facet) PatchCollide {
    // surface: normal (-1,0,0), dist -50, signbits 1 (x<0)
    planes[0] = .{ .plane = .{ -1, 0, 0, -50 }, .signbits = 1 };
    // border y-min: outward (0,-1,0), dist 100, signbits 2
    planes[1] = .{ .plane = .{ 0, -1, 0, 100 }, .signbits = 2 };
    // border y-max: outward (0,1,0), dist 100, signbits 0
    planes[2] = .{ .plane = .{ 0, 1, 0, 100 }, .signbits = 0 };
    // border z-min: outward (0,0,-1), dist 100, signbits 4
    planes[3] = .{ .plane = .{ 0, 0, -1, 100 }, .signbits = 4 };
    // border z-max: outward (0,0,1), dist 100, signbits 0
    planes[4] = .{ .plane = .{ 0, 0, 1, 100 }, .signbits = 0 };

    var f: Facet = std.mem.zeroes(Facet);
    f.surfacePlane = 0;
    f.numBorders = 4;
    f.borderPlanes[0..4].* = .{ 1, 2, 3, 4 };
    facets[0] = f;

    return .{
        .bounds = .{ .{ 50, -100, -100 }, .{ 60, 100, 100 } },
        .numPlanes = 5,
        .planes = planes,
        .numFacets = 1,
        .facets = facets,
    };
}

test "box swept into flat patch stops at surface plane" {
    var planes: [5]PatchPlane = undefined;
    var facets: [1]Facet = undefined;
    const pc = makeWallPatch(&planes, &facets);

    var sw = trace.BoxSweep{};
    sw.contents = -1;
    // reuse the trace setup by sweeping via boxTraceBrushes-style setup
    trace.setupSweepPublic(&sw, .{ 0, 0, 0 }, .{ 70, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 });

    traceThroughPatchCollide(&sw, &pc);
    try testing.expect(sw.fraction < 1.0);
    try testing.expectApproxEqAbs(@as(f32, (34.0 - SURFACE_CLIP_EPSILON) / 70.0), sw.fraction, 1e-4);
    try testing.expectEqual(@as(f32, -1), sw.plane.normal[0]);
}

test "box sweep parallel to patch misses" {
    var planes: [5]PatchPlane = undefined;
    var facets: [1]Facet = undefined;
    const pc = makeWallPatch(&planes, &facets);

    var sw = trace.BoxSweep{};
    sw.contents = -1;
    trace.setupSweepPublic(&sw, .{ 0, 0, 0 }, .{ 0, 70, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 });

    traceThroughPatchCollide(&sw, &pc);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}

test "box outside patch bounds culled" {
    var planes: [5]PatchPlane = undefined;
    var facets: [1]Facet = undefined;
    const pc = makeWallPatch(&planes, &facets);

    var sw = trace.BoxSweep{};
    sw.contents = -1;
    // sweep far in +y, outside the patch's y bounds
    trace.setupSweepPublic(&sw, .{ 0, 500, 0 }, .{ 70, 500, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 });

    traceThroughPatchCollide(&sw, &pc);
    try testing.expectEqual(@as(f32, 1.0), sw.fraction);
}
