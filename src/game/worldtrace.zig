//! Bridge between the native clip-model trace (`cm/trace.zig` + `cm/patch.zig`)
//! and `pmove`'s `TraceFn` callback interface.
//!
//! `pmove` calls a context-free `TraceFn`.  The active world is held in a
//! module-global (mirroring the C's `cm` global), installed once after the map
//! is loaded via `setWorld`.  Each trace walks the BVH, clipping against both
//! brushes and (when present) generated patch-collides, and fills a
//! `pmove.TraceResult`.

const std = @import("std");
const cm = @import("cm");
const trace = cm.trace;
const patch = cm.patch;
const pmove = @import("pmove.zig");

pub const Vec3 = [3]f32;

/// The active world clip map.  Installed by `setWorld` after load.
var world: trace.ClipMap = .{};

/// Patch tracer: cast the opaque `pc` (a `*patch.PatchCollide`) and run the
/// box-vs-patch clip.
fn patchTrace(sw: *trace.BoxSweep, pc: *const anyopaque) void {
    const coll = @as(*const patch.PatchCollide, @ptrCast(@alignCast(pc)));
    patch.traceThroughPatchCollide(sw, coll);
}

/// Patch position tester: cast the opaque `pc` and run the box-vs-patch
/// position test (pointcontents path).
fn patchPosTest(sw: *trace.BoxSweep, pc: *const anyopaque) bool {
    const coll = @as(*const patch.PatchCollide, @ptrCast(@alignCast(pc)));
    return patch.positionTestInPatchCollide(sw, coll);
}

/// Install a world clip map for subsequent `traceFn` calls.  The caller must
/// have populated `leafsurfaces`/`surfaces` (with `pc` pointing at generated
/// `PatchCollide`s) and set `patch_trace = patchTrace` if curves should be
/// collided against.
pub fn setWorld(map: trace.ClipMap) void {
    world = map;
    world.patch_trace = patchTrace;
    world.patch_pos_test = patchPosTest;
}

pub fn getWorld() *trace.ClipMap {
    return &world;
}

/// A brush model (func_static / moving platform) registered for tracing.
/// Its geometry lives in `leaf` (the cmodel's leaf); `origin`/`angles` place
/// it in the world.
pub const BModel = struct {
    leaf: *const trace.Leaf,
    origin: Vec3,
    angles: Vec3,
    contents: i32,
    entity: i32,
};

/// Active brush models.  `traceFn` traces the world plus each of these and
/// keeps the nearest hit (mirrors how the engine combines world + entity
/// traces for func_static / platforms).
var bmodels: [16]BModel = undefined;
var num_bmodels: usize = 0;

pub fn registerBModel(bm: BModel) void {
    if (num_bmodels < bmodels.len) {
        bmodels[num_bmodels] = bm;
        num_bmodels += 1;
    }
}

pub fn clearBModels() void {
    num_bmodels = 0;
}

/// `pmove.TraceFn` implementation backed by the loaded clip map plus any
/// registered brush models.  The nearest hit across the world and all bmodels
/// wins.
pub fn traceFn(
    results: *pmove.TraceResult,
    start: Vec3,
    mins: Vec3,
    maxs: Vec3,
    end: Vec3,
    pass_entity: i32,
    content_mask: i32,
) void {
    _ = pass_entity;

    // world trace
    var best = trace.boxTrace(&world, start, end, mins, maxs, content_mask);
    var best_entity: i32 = if (best.fraction < 1.0) 0 else 1023;

    // bmodel traces — keep the nearest
    var i: usize = 0;
    while (i < num_bmodels) : (i += 1) {
        const bm = bmodels[i];
        if (bm.contents & content_mask == 0) continue;
        const sw = trace.transformedBoxTrace(&world, start, end, mins, maxs, bm.leaf, bm.origin, bm.angles, bm.contents);
        if (sw.fraction < best.fraction) {
            best = sw;
            best_entity = bm.entity;
        }
    }

    results.* = .{};
    results.fraction = best.fraction;
    results.plane_normal = best.plane.normal;
    results.surface_flags = best.surface_flags;
    results.allsolid = best.allsolid;
    results.start_solid = best.startsolid;
    if (best.fraction < 1.0) {
        results.endpos = .{
            start[0] + best.fraction * (end[0] - start[0]),
            start[1] + best.fraction * (end[1] - start[1]),
            start[2] + best.fraction * (end[2] - start[2]),
        };
        results.entity = best_entity;
    } else {
        results.endpos = end;
        results.entity = 1023; // ENTITYNUM_NONE
    }
}

/// `pmove.PointContentsFn` implementation: point-vs-world contents via the
/// native position-test path (`CM_PointContents`).  Returns the contents
/// bitmask (CONTENTS_SOLID / CONTENTS_WATER / ...) at `point`.
pub fn pointContentsFn(point: Vec3, pass_entity: i32) i32 {
    _ = pass_entity;
    return cm.pointcontents.pointContents(&world, point, -1);
}

// ---------------------------------------------------------------------------
// Tests — pmove colliding against a synthetic world (wall brush + patch).
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Build a synthetic world: a wall brush at x∈[50,60] in leaf 0, plus a flat
/// patch wall at x=150 in leaf 1.  Returns the ClipMap.
fn synthWorld(brushes: *[1]trace.Brush, leaf_arr: *const [2]trace.Leaf, leafbrushes: *const [1]c_int, nodes: *const [1]trace.Node, surfaces: *const [1]?*anyopaque, leafsurfaces: *const [1]c_int) trace.ClipMap {
    return .{
        .numNodes = 1,
        .nodes = nodes,
        .numLeafs = 2,
        .leafs = leaf_arr,
        .numLeafBrushes = 1,
        .leafbrushes = leafbrushes,
        .numBrushes = 1,
        .brushes = brushes,
        .numSurfaces = 1,
        .surfaces = surfaces,
        .numLeafSurfaces = 1,
        .leafsurfaces = leafsurfaces,
    };
}

test "traceFn stops a box at a world brush" {
    var sides: [6]trace.BrushSide = undefined;
    var planes: [6]trace.Plane = undefined;
    const wall = trace.makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]trace.Brush{wall};
    const leaf_arr = [2]trace.Leaf{
        .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
        .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 0, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
    };
    const leafbrushes = [1]c_int{0};
    const node_plane = trace.Plane{ .normal = .{ 1, 0, 0 }, .dist = 25, .type = 0, .signbits = 0, .pad = .{ 0, 0 } };
    const nodes = [1]trace.Node{.{ .plane = &node_plane, .children = .{ -1, -2 } }};
    const surfaces = [1]?*anyopaque{null};
    const leafsurfaces = [1]c_int{0};

    setWorld(synthWorld(&brushes, &leaf_arr, &leafbrushes, &nodes, &surfaces, &leafsurfaces));

    var res = pmove.TraceResult{};
    traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 70, 0, 0 }, 0, -1);
    try testing.expect(res.fraction < 1.0);
    try testing.expectEqual(@as(i32, 0), res.entity);
    try testing.expectApproxEqAbs(@as(f32, 34.0 - trace.SURFACE_CLIP_EPSILON) / 70.0, res.fraction, 1e-3);
}

test "pmove slides along a world wall" {
    // A player moving diagonally into a wall should slide along it, not stop.
    var sides: [6]trace.BrushSide = undefined;
    var planes: [6]trace.Plane = undefined;
    const wall = trace.makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]trace.Brush{wall};
    const leaf_arr = [2]trace.Leaf{
        .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
        .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 0, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
    };
    const leafbrushes = [1]c_int{0};
    const node_plane = trace.Plane{ .normal = .{ 1, 0, 0 }, .dist = 25, .type = 0, .signbits = 0, .pad = .{ 0, 0 } };
    const nodes = [1]trace.Node{.{ .plane = &node_plane, .children = .{ -1, -2 } }};
    const surfaces = [1]?*anyopaque{null};
    const leafsurfaces = [1]c_int{0};
    setWorld(synthWorld(&brushes, &leaf_arr, &leafbrushes, &nodes, &surfaces, &leafsurfaces));

    var state = pmove.State{};
    state.origin = .{ 30, 0, 0 }; // box front at x=46, reaches the wall this frame
    // move toward +x and +y; the x component should be clipped by the wall,
    // the y component preserved (slide).
    state.velocity = .{ 200, 200, 0 };

    // one frame of step-slide movement into the wall
    var impact: f32 = 0;
    pmove.stepSlideMoveFull(&state, traceFn, 1.0 / 15.0, false, false, .{ 0, 0, 1 }, &impact);

    // x velocity should be reduced (blocked by wall), y preserved
    try testing.expect(state.velocity[0] < 200);
    try testing.expectApproxEqAbs(@as(f32, 200), state.velocity[1], 1.0);
}

test "traceFn hits a registered bmodel (func_static)" {
    // Empty world (no nodes) so only the bmodel can be hit.
    setWorld(.{});
    clearBModels();

    var sides: [6]trace.BrushSide = undefined;
    var planes: [6]trace.Plane = undefined;
    const wall = trace.makeBoxBrush(.{ 50, -100, -100 }, .{ 60, 100, 100 }, &sides, &planes);
    var brushes = [1]trace.Brush{wall};
    const leafbrushes = [1]c_int{0};
    const leaf = trace.Leaf{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 };

    // bmodel placed at origin (100,0,0): wall at world x in [150,160]
    registerBModel(.{
        .leaf = &leaf,
        .origin = .{ 100, 0, 0 },
        .angles = .{ 0, 0, 0 },
        .contents = 1,
        .entity = 7,
    });
    // point the world's brush arrays at the bmodel's leaf brushes so the
    // transformed trace can resolve them.
    world.brushes = &brushes;
    world.numBrushes = 1;
    world.leafbrushes = &leafbrushes;
    world.numLeafBrushes = 1;

    var res = pmove.TraceResult{};
    traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 200, 0, 0 }, 0, -1);
    try testing.expect(res.fraction < 1.0);
    try testing.expectEqual(@as(i32, 7), res.entity); // the bmodel, not the world
    try testing.expectApproxEqAbs(@as(f32, (134.0 - trace.SURFACE_CLIP_EPSILON) / 200.0), res.fraction, 1e-3);
}
