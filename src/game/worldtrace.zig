//! Bridge between the collision model (src/cm: the world is load.cm, as
//! CM_LoadMap leaves it; boxtrace.zig and patchcollide.zig trace it) and
//! pmove's TraceFn and PointContentsFn callbacks.  Brush models
//! (func_static, platforms) are inline models registered with where they
//! stand; a trace keeps the nearest hit of the world and all of them, as
//! the engine combines world and entity traces.

const std = @import("std");
const cm = @import("cm");
const load = cm.load;
const boxtrace = cm.boxtrace;
const query = cm.query;
const pmove = @import("pmove");

pub const Vec3 = [3]f32;

const ENTITYNUM_NONE = 1023;
const ENTITYNUM_WORLD = 1022;

/// The world: the loaded map.
pub fn getWorld() *load.ClipMap {
    return &load.cm;
}

/// Forgets the world and the brush models, as before any map is loaded.
pub fn clearWorld() void {
    load.cm = std.mem.zeroes(load.ClipMap);
    clearBModels();
}

/// Loads a real BSP into the world clip map so `trap_Trace` sees actual
/// collision geometry.  `CM_LoadMap` pulls the file through `FS_ReadFile`,
/// which falls back to `$MAPDIR` (default `extracted/pk3`) when the host
/// installs no reader of its own.
///
/// The oracle recorder used to install an empty world instead, which made
/// every `trap_Trace` come back `fraction = 1.0`.  That is fine for
/// comparing what the QVM *asked* for, but it means the oracle records
/// no real collision result at all, so a native module tracing against
/// the actual BSP can never agree with it.
pub fn loadWorld(qpath: [*:0]const u8) bool {
    var checksum: c_int = 0;
    load.CM_LoadMap(qpath, 0, &checksum);
    return load.cm.numNodes != 0;
}

/// A brush model registered for tracing: an inline model (its clip
/// handle), moved to origin and turned by angles.
pub const BModel = struct {
    model: c_int,
    origin: Vec3,
    angles: Vec3,
    contents: i32,
    entity: i32,
};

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

/// pmove.TraceFn: the world, then each registered brush model; the
/// nearest hit wins.  With no map loaded, nothing is hit.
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
    results.* = .{ .endpos = end };
    if (load.cm.numNodes == 0) return;

    var best: boxtrace.Trace = undefined;
    boxtrace.CM_BoxTrace(&best, &start, &end, &mins, &maxs, 0, content_mask, 0);
    var best_entity: i32 = if (best.fraction < 1.0) ENTITYNUM_WORLD else ENTITYNUM_NONE;

    for (bmodels[0..num_bmodels]) |bm| {
        if (bm.contents & content_mask == 0) continue;
        var t: boxtrace.Trace = undefined;
        boxtrace.CM_TransformedBoxTrace(&t, &start, &end, &mins, &maxs, bm.model, content_mask, &bm.origin, &bm.angles, 0);
        if (t.fraction < best.fraction) {
            best = t;
            best_entity = bm.entity;
        }
    }

    results.* = .{
        .fraction = best.fraction,
        .endpos = best.endpos,
        // A trace that hits nothing reports the shared no-hit plane, normal
        // +z, the way `trace_t trace_nohit` does in the engine.  The box
        // tracer leaves `best.plane` untouched on that path, which came
        // out as (0,0,0) and mismatched every oracle no-hit annotation.
        .plane_normal = if (best.fraction < 1.0) best.plane.normal else .{ 0, 0, 1 },
        .surface_flags = best.surfaceFlags,
        .entity = best_entity,
        .allsolid = best.allsolid != 0,
        .start_solid = best.startsolid != 0,
    };
}

/// pmove.PointContentsFn: the contents of the world at a point
/// (CONTENTS_SOLID, CONTENTS_WATER, ...).
pub fn pointContentsFn(point: Vec3, pass_entity: i32) i32 {
    _ = pass_entity;
    if (load.cm.numNodes == 0) return 0;
    return query.CM_PointContents(&point, 0);
}

// ---------------------------------------------------------------------------
// Tests: pmove against small hand-built worlds.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A world in load.cm: one node splitting the world at x = 25 into a leaf
/// holding a box brush (x in [50, 60], or none) and an empty leaf, and an
/// inline model 1 holding a second box brush, which a test places.
const TestWorld = struct {
    planes: [13]load.Plane = undefined,
    sides: [12]load.BrushSide = undefined,
    brushes: [2]load.Brush = undefined,
    leafs: [2]load.Leaf = undefined,
    leafbrushes: [2]c_int = .{ 0, 1 },
    nodes: [1]load.Node = undefined,
    models: [2]load.Model = undefined,

    fn box(w: *TestWorld, b: usize, mins: Vec3, maxs: Vec3) load.Brush {
        for (0..3) |axis| {
            for (0..2) |s| {
                const k = b * 6 + axis * 2 + s;
                var n: Vec3 = .{ 0, 0, 0 };
                n[axis] = if (s == 0) -1 else 1;
                w.planes[k] = .{
                    .normal = n,
                    .dist = if (s == 0) -mins[axis] else maxs[axis],
                    .type = if (s == 0) 3 else @intCast(axis),
                    .signbits = if (s == 0) @as(u8, 1) << @intCast(axis) else 0,
                    .pad = .{ 0, 0 },
                };
                w.sides[k] = .{ .plane = &w.planes[k], .surfaceFlags = 0, .shaderNum = 0 };
            }
        }
        return .{ .shaderNum = 0, .contents = 1, .bounds = .{ mins, maxs }, .numsides = 6, .sides = w.sides[b * 6 ..].ptr, .checkcount = 0 };
    }

    /// Installs the world as load.cm; wall: whether the world leaf has
    /// its brush.
    fn install(w: *TestWorld, wall: bool) void {
        w.brushes[0] = w.box(0, .{ 50, -100, -100 }, .{ 60, 100, 100 });
        // inline model 1's brush, about its own origin
        w.brushes[1] = w.box(1, .{ 50, -100, -100 }, .{ 60, 100, 100 });
        const empty: load.Leaf = .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 0, .firstLeafSurface = 0, .numLeafSurfaces = 0 };
        w.leafs = .{ empty, empty };
        w.leafs[0].numLeafBrushes = @intFromBool(wall);
        w.planes[12] = .{ .normal = .{ 1, 0, 0 }, .dist = 25, .type = 0, .signbits = 0, .pad = .{ 0, 0 } };
        // front (x > 25): leaf 0, back: leaf 1
        w.nodes[0] = .{ .plane = &w.planes[12], .children = .{ -1, -2 } };
        w.models[0] = .{ .mins = .{ -4096, -4096, -4096 }, .maxs = .{ 4096, 4096, 4096 }, .leaf = empty };
        w.models[1] = .{ .mins = .{ 50, -100, -100 }, .maxs = .{ 60, 100, 100 }, .leaf = empty };
        w.models[1].leaf.firstLeafBrush = 1;
        w.models[1].leaf.numLeafBrushes = 1;

        load.cm = std.mem.zeroes(load.ClipMap);
        load.cm.numPlanes = w.planes.len;
        load.cm.planes = &w.planes;
        load.cm.numNodes = 1;
        load.cm.nodes = &w.nodes;
        load.cm.numLeafs = 2;
        load.cm.leafs = &w.leafs;
        load.cm.numLeafBrushes = 2;
        load.cm.leafbrushes = &w.leafbrushes;
        load.cm.numBrushes = 2;
        load.cm.brushes = &w.brushes;
        load.cm.numSubModels = 2;
        load.cm.cmodels = &w.models;
        clearBModels();
    }
};

test "traceFn stops a box at a world brush" {
    var w: TestWorld = .{};
    w.install(true);
    var res = pmove.TraceResult{};
    traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 70, 0, 0 }, 0, -1);
    try testing.expectEqual(@as(i32, ENTITYNUM_WORLD), res.entity);
    try testing.expectEqual(@as(f32, (34.0 - 0.125) / 70.0), res.fraction);
    try testing.expectEqual(Vec3{ -1, 0, 0 }, res.plane_normal);
}

test "pmove slides along a world wall" {
    // A player moving diagonally into a wall should slide along it, not stop.
    var w: TestWorld = .{};
    w.install(true);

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
    // No wall in the world, so only the brush model can be hit.
    var w: TestWorld = .{};
    w.install(false);
    // model 1 at (100,0,0): its brush at world x in [150,160]
    registerBModel(.{ .model = 1, .origin = .{ 100, 0, 0 }, .angles = .{ 0, 0, 0 }, .contents = 1, .entity = 7 });

    var res = pmove.TraceResult{};
    traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 200, 0, 0 }, 0, -1);
    try testing.expectEqual(@as(i32, 7), res.entity); // the bmodel, not the world
    try testing.expectApproxEqAbs(@as(f32, (134.0 - 0.125) / 200.0), res.fraction, 1e-6);
    // and nothing where it was not put
    clearBModels();
    traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 200, 0, 0 }, 0, -1);
    try testing.expectEqual(@as(f32, 1), res.fraction);
}

test "nothing is hit before a map is loaded" {
    load.cm = std.mem.zeroes(load.ClipMap);
    var res = pmove.TraceResult{};
    traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 200, 0, 0 }, 0, -1);
    try testing.expectEqual(@as(f32, 1), res.fraction);
    try testing.expectEqual(@as(i32, 0), pointContentsFn(.{ 0, 0, 0 }, 0));
}
