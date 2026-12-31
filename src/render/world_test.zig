//! The map's surfaces and the lights (world.zig, light.zig) vs. the C they
//! replaced (code/renderer/tr_world.c, tr_light.c, through
//! test/r_world_ref.c): from the same state, on random maps, both leave the
//! same state to the last bit and make the same calls in the same order.
//!
//! R_WORLD_FUZZ=n: n random maps (20000).  R_WORLD_BENCH=1 times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const world_zig = @import("world.zig");
const light = @import("light.zig");
const at_hand = @import("at_hand.zig");

const testing = std.testing;
const tr = &c.tr;
const Vec3 = [3]f32;

extern fn u_init() void;
extern fn u_cvar(i: c_int, value: f32) void;
extern fn u_run(f: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) c_int;
extern fn u_log(len: *usize) [*]const u8;
extern fn u_quiet(on: c_int) void;
extern fn u_sizes(out: *[8]usize) void;
extern var u_model: c.model_t;
extern var u_vis: [*]u8;
extern var u_vis_bytes: c_int;

extern fn ref_R_AddWorldSurfaces() void;
extern fn ref_R_AddBrushModelSurfaces(ent: *c.trRefEntity_t) void;
extern fn ref_R_inPVS(p1: *const Vec3, p2: *const Vec3) c_int;
extern fn ref_R_TransformDlights(count: c_int, dl: [*c]c.dlight_t, space: *const c.orientationr_t) void;
extern fn ref_R_SetupEntityLighting(refdef: *const c.trRefdef_t, ent: *c.trRefEntity_t) void;
extern fn ref_R_LightForPoint(point: *const Vec3, ambient: *Vec3, directed: *Vec3, dir: *Vec3) c_int;

const Cvar = enum(c_int) { nocull, nocurves, face_plane_cull, drawworld, lockpvs, novis, showcluster, ambient_scale, directed_scale, debug_light };

fn set(which: Cvar, value: f32) void {
    u_cvar(@backingInt(which), value);
}

// ---- the map ---------------------------------------------------------------

const max_nodes = 127;
const max_surfs = 48;
const max_marks = 400;
const max_clusters = 40;
const grid_side = 6;
const grid_bytes = grid_side * grid_side * grid_side * 8;

const Map = extern struct {
    world: c.world_t,
    nodes: [max_nodes]c.mnode_t,
    planes: [max_nodes]c.cplane_t,
    surfs: [max_surfs]c.msurface_t,
    faces: [max_surfs]c.srfSurfaceFace_t,
    grids: [max_surfs]c.srfGridMesh_t,
    tris: [max_surfs]c.srfTriangles_t,
    flares: [max_surfs]c.srfFlare_t,
    marks: [max_marks][*c]c.msurface_t,
    bmodel: c.bmodel_t,
    dlights: [c.MAX_DLIGHTS]c.dlight_t,
    entity: c.trRefEntity_t,
    /// A byte before it, as C would read for a point in a wall
    vis: [8 + max_clusters * 8]u8,
    novis: [64]u8,
    light_grid: [grid_bytes + grid_bytes]u8,
    result: [4]Vec3,
    answer: c_int,
    show_modified: c_int,
};
const zero_map = std.mem.zeroes(Map);
var map: Map = zero_map;
var shaders: [3]c.shader_t = undefined;

/// What of tr may change: all but the tables at its end
const head = @offsetOf(c.trGlobals_t, "models");
fn trHead() *align(8) [head]u8 {
    return @ptrCast(tr);
}

const State = struct {
    tr: [head]u8 align(16),
    map: Map,

    fn save(s: *State) void {
        map.show_modified = cast(c_int, c.r_showcluster.*.modified);
        s.tr = trHead().*;
        s.map = map;
    }
    fn restore(s: *const State) void {
        trHead().* = s.tr;
        map = s.map;
        c.r_showcluster.*.modified = cast(c_uint, map.show_modified);
    }
};
var before: State = undefined;
var after_ref: State = undefined;
var after: State = undefined;
var last: std.ArrayList(u8) = .empty;

const Step = union(enum) {
    world,
    brush,
    lighting,
    point: Vec3,
    pvs: [2]Vec3,
    transform,

    var ref: bool = false;
    fn run(arg: ?*anyopaque) callconv(.c) void {
        const step: *const Step = @ptrCast(@alignCast(arg));
        const out = &map.result;
        if (ref) switch (step.*) {
            .world => ref_R_AddWorldSurfaces(),
            .brush => ref_R_AddBrushModelSurfaces(&map.entity),
            .lighting => ref_R_SetupEntityLighting(&tr.refdef, &map.entity),
            .point => |p| map.answer = ref_R_LightForPoint(&p, &out[0], &out[1], &out[2]),
            .pvs => |p| map.answer = ref_R_inPVS(&p[0], &p[1]),
            .transform => ref_R_TransformDlights(tr.refdef.num_dlights, tr.refdef.dlights, &tr.@"or"),
        } else switch (step.*) {
            .world => world_zig.R_AddWorldSurfaces(),
            .brush => world_zig.R_AddBrushModelSurfaces(&map.entity),
            .lighting => light.R_SetupEntityLighting(&tr.refdef, &map.entity),
            .point => |p| map.answer = light.R_LightForPoint(&p, &out[0], &out[1], &out[2]),
            .pvs => |p| map.answer = world_zig.R_inPVS(&p[0], &p[1]),
            .transform => light.R_TransformDlights(tr.refdef.num_dlights, tr.refdef.dlights, &tr.@"or"),
        }
    }
};

fn logged() []const u8 {
    var len: usize = 0;
    const p = u_log(&len);
    return p[0..len];
}

fn isNan(x: u32) bool {
    return 0x7f800000 < x & 0x7fffffff;
}

fn sameBytes(name: []const u8, a: []const u8, b: []const u8) !void {
    if (std.mem.eql(u8, a, b)) return;
    const x = std.mem.bytesAsSlice(u32, a[0 .. a.len & ~@as(usize, 3)]);
    const y = std.mem.bytesAsSlice(u32, b[0 .. b.len & ~@as(usize, 3)]);
    for (x, y, 0..) |p, q, i| if (p != q and !(isNan(p) and isNan(q))) {
        std.debug.print("{s}, byte {d}: C {x} ({d}), Zig {x} ({d})\n", .{ name, i * 4, p, @as(f32, @bitCast(p)), q, @as(f32, @bitCast(q)) });
        return error.Different;
    };
}

/// Both from the same state; what was logged
fn both(step: Step) ![]const u8 {
    var s = step;
    before.save();
    Step.ref = true;
    const failed = u_run(&Step.run, &s);
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, logged());
    after_ref.save();
    before.restore();
    Step.ref = false;
    const port_failed = u_run(&Step.run, &s);
    after.save();
    try testing.expectEqualStrings(last.items, logged());
    try testing.expectEqual(failed, port_failed);
    try sameBytes("tr", &after_ref.tr, &after.tr);
    // the C doesn't know what is kept of the lights: it has to be true
    for (&map.surfs, &after.map.surfs, &after_ref.map.surfs) |*surf, *a, *b| {
        if (surf.face != 0) for (faceOf(surf).dlightBits, 0..) |bits, frame| {
            try testing.expectEqual(bits != 0, surf.lit >> @intCast(frame) & 1 != 0);
        };
        a.lit = 0;
        b.lit = 0;
    }
    inline for (@typeInfo(Map).@"struct".field_names) |f| try sameBytes(f, std.mem.asBytes(&@field(after_ref.map, f)), std.mem.asBytes(&@field(after.map, f)));
    return logged();
}

fn faceOf(s: *const c.msurface_t) *const c.srfSurfaceFace_t {
    return @ptrCast(@alignCast(s.data));
}

fn has(log: []const u8, what: []const u8) !void {
    if (std.mem.find(u8, log, what) == null) {
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ what, log[0..@min(log.len, 2000)] });
        return error.Missing;
    }
}

// ---- random maps -----------------------------------------------------------

fn pick(r: std.Random, n: usize) usize {
    return r.uintLessThan(usize, n);
}

fn chance(r: std.Random, n: usize) bool {
    return pick(r, n) == 0;
}

fn num(r: std.Random, size: f32) f32 {
    return switch (pick(r, 14)) {
        0 => 0,
        1 => @round((r.float(f32) * 2 - 1) * size),
        2 => -0.0,
        else => (r.float(f32) * 2 - 1) * size,
    };
}

fn vec(r: std.Random, size: f32) Vec3 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

fn wildVec(r: std.Random, size: f32) Vec3 {
    var v = vec(r, size);
    if (chance(r, 40)) v[pick(r, 3)] = ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30 })[pick(r, 5)];
    return v;
}

fn direction(r: std.Random) Vec3 {
    if (chance(r, 3)) {
        var v: Vec3 = @splat(0);
        v[pick(r, 3)] = if (r.boolean()) 1 else -1;
        return v;
    }
    const v: Vec3 = .{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) };
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) + 1e-9;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn newPlane(r: std.Random, dist: f32) c.cplane_t {
    var p = std.mem.zeroes(c.cplane_t);
    p.normal = direction(r);
    p.dist = dist;
    p.type = 3;
    for (p.normal, 0..) |x, i| if (x == 1) {
        p.type = cast(u8, i);
    };
    c.SetPlaneSignbits(&p);
    return p;
}

fn box(r: std.Random, size: f32) [2]Vec3 {
    const a = vec(r, size);
    const b = vec(r, size);
    var out: [2]Vec3 = undefined;
    for (&out[0], &out[1], a, b) |*lo, *hi, x, y| {
        lo.* = @min(x, y);
        hi.* = @max(x, y);
    }
    return out;
}

const size_of_map = 2000;

fn setup(r: std.Random) void {
    const static = struct {
        var ready = false;
    };
    if (!static.ready) u_init();
    static.ready = true;
    map = zero_map;
    trHead().* = @splat(0);
    for (std.enums.values(Cvar)) |v| set(v, switch (v) {
        .face_plane_cull, .drawworld => if (chance(r, 30)) 0 else 1,
        .ambient_scale => 0.6,
        .directed_scale => if (chance(r, 5)) num(r, 3) else 1,
        else => if (chance(r, 30)) 1 else 0,
    });
    c.r_showcluster.*.modified = @intFromBool(chance(r, 10));
    for (&shaders, 0..) |*s, i| {
        s.* = std.mem.zeroes(c.shader_t);
        s.cullType = cast(c_uint, i);
    }

    const w = &map.world;
    tr.world = w;
    tr.viewCount = 7;
    tr.visCount = 3;
    tr.smpFrame = cast(c_int, pick(r, c.SMP_FRAMES));
    tr.identityLight = ([_]f32{ 1, 0.5, 0.25 })[pick(r, 3)];
    tr.identityLightByte = cast(c_int, tr.identityLight * 255);
    tr.sunDirection = direction(r);
    tr.currentEntity = &map.entity;
    tr.currentEntityNum = if (r.boolean()) c.ENTITYNUM_WORLD else cast(c_int, pick(r, 100));
    tr.viewCluster = cast(c_int, pick(r, 6)) - 2;

    // a tree, the nodes that decide first
    const inner = pick(r, 64);
    w.numnodes = cast(c_int, inner * 2 + 1);
    w.numDecisionNodes = cast(c_int, inner);
    w.nodes = &map.nodes;
    w.numClusters = cast(c_int, 1 + pick(r, max_clusters));
    w.clusterBytes = @divTrunc(w.numClusters + 7, 8);
    r.bytes(&map.vis);
    @memset(&map.novis, 0xff);
    w.vis = if (chance(r, 8)) null else map.vis[8..];
    w.novis = &map.novis;
    u_vis = map.vis[8..];
    u_vis_bytes = w.clusterBytes;
    for (&map.marks) |*m| m.* = &map.surfs[pick(r, max_surfs)];
    for (map.nodes[0 .. inner * 2 + 1], 0..) |*n, i| {
        const b = box(r, size_of_map * 1.5);
        n.mins = b[0];
        n.maxs = b[1];
        n.visframe = cast(c_int, pick(r, 5));
        n.parent = if (i == 0) null else &map.nodes[(i - 1) / 2];
        if (i < inner) {
            n.contents = c.CONTENTS_NODE;
            map.planes[i] = newPlane(r, num(r, size_of_map));
            n.plane = &map.planes[i];
            n.children = .{ &map.nodes[i * 2 + 1], &map.nodes[i * 2 + 2] };
        } else {
            n.contents = ([_]c_int{ 0, 0, 0, c.CONTENTS_SOLID, 32 })[pick(r, 5)];
            n.cluster = if (chance(r, 6)) -1 else cast(c_int, pick(r, cast(usize, w.numClusters) + @intFromBool(chance(r, 20))));
            n.area = cast(c_int, pick(r, 21)) - 1;
            const first = pick(r, max_marks - 20);
            n.firstmarksurface = &map.marks[first];
            n.nummarksurfaces = cast(c_int, pick(r, 20));
        }
    }
    for (&map.surfs, 0..) |*s, i| {
        s.viewCount = cast(c_int, pick(r, 8));
        s.shader = &shaders[pick(r, shaders.len)];
        s.fogIndex = cast(c_int, pick(r, 4));
        const bits: [c.SMP_FRAMES]c_int = @splat(@bitCast(r.int(u32)));
        map.faces[i].surfaceType = c.SF_FACE;
        map.faces[i].plane = newPlane(r, num(r, size_of_map));
        map.faces[i].dlightBits = bits;
        const g = &map.grids[i];
        g.surfaceType = c.SF_GRID;
        g.meshBounds = box(r, size_of_map);
        g.localOrigin = vec(r, size_of_map);
        g.meshRadius = r.float(f32) * 500;
        g.dlightBits = bits;
        map.tris[i].surfaceType = c.SF_TRIANGLES;
        map.tris[i].bounds = box(r, size_of_map);
        map.tris[i].dlightBits = bits;
        map.flares[i].surfaceType = c.SF_FLARE;
        s.data = switch (pick(r, 7)) {
            0, 1 => &g.surfaceType,
            2 => &map.tris[i].surfaceType,
            3 => &map.flares[i].surfaceType,
            else => &map.faces[i].surfaceType,
        };
    }
    // of most maps what is needed is at hand
    if (!chance(r, 4)) at_hand.keep(&map.surfs);
    const first = pick(r, max_surfs);
    map.bmodel = .{ .bounds = box(r, 600), .firstSurface = &map.surfs[first], .numSurfaces = cast(c_int, pick(r, max_surfs - first + 1)) };
    u_model = std.mem.zeroes(c.model_t);
    u_model.bmodel = &map.bmodel;

    const refdef = &tr.refdef;
    refdef.dlights = &map.dlights;
    refdef.num_dlights = cast(c_int, switch (pick(r, 4)) {
        0 => 0,
        1 => c.MAX_DLIGHTS,
        2 => pick(r, c.MAX_DLIGHTS + 1),
        else => pick(r, 4),
    });
    for (&map.dlights) |*l| l.* = .{
        .origin = vec(r, size_of_map),
        .color = .{ r.float(f32), r.float(f32), r.float(f32) },
        .radius = ([_]f32{ 100, 300, 1500 })[pick(r, 3)] * r.float(f32),
        .transformed = vec(r, size_of_map),
        .additive = 0,
    };
    refdef.rdflags = if (chance(r, 20)) c.RDF_NOWORLDMODEL else 0;
    refdef.areamaskModified = @intFromBool(r.boolean());
    for (refdef.areamask[0..4]) |*a| a.* = if (r.boolean()) 0 else r.int(u8);
    tr.viewParms.pvsOrigin = vec(r, size_of_map);
    tr.viewParms.@"or".origin = vec(r, size_of_map);
    for (&tr.viewParms.frustum) |*p| p.* = newPlane(r, num(r, 1500) - 1500);
    const o = &tr.@"or";
    o.origin = vec(r, size_of_map);
    o.viewOrigin = vec(r, size_of_map);
    o.axis = .{ direction(r), direction(r), direction(r) };

    // the light grid, dark in walls; after it what must not be read
    r.bytes(&map.light_grid);
    const points = map.light_grid[0..grid_bytes];
    for (0..grid_bytes / 8) |i| if (chance(r, 5)) @memset(points[i * 8 ..][0..3], 0);
    w.lightGridData = if (chance(r, 25)) null else &map.light_grid;
    w.lightGridBounds = .{ cast(c_int, 1 + pick(r, grid_side)), cast(c_int, 1 + pick(r, grid_side)), cast(c_int, 1 + pick(r, grid_side)) };
    w.lightGridSize = .{ 64, 64, 128 };
    w.lightGridInverseSize = .{ 1.0 / 64.0, 1.0 / 64.0, 1.0 / 128.0 };
    w.lightGridOrigin = .{ -192, -128, -256 };

    const e = &map.entity;
    e.e.origin = wildVec(r, 400);
    e.e.lightingOrigin = wildVec(r, 400);
    e.e.renderfx = cast(c_int, ([_]usize{ 0, c.RF_LIGHTING_ORIGIN, c.RF_FIRST_PERSON, c.RF_LIGHTING_ORIGIN | c.RF_FIRST_PERSON })[pick(r, 4)]);
    e.e.axis = o.axis;
    e.lightingCalculated = @intFromBool(chance(r, 20));
    if (chance(r, 10)) map.dlights[0].origin = e.e.origin;
}

// ---- tests -----------------------------------------------------------------

test "the C structs are the renderer's" {
    var got: [8]usize = undefined;
    u_sizes(&got);
    const want = [8]usize{
        @sizeOf(c.trGlobals_t), @sizeOf(c.world_t),  @sizeOf(c.trRefEntity_t), @sizeOf(c.mnode_t),
        @sizeOf(c.msurface_t),  @sizeOf(c.dlight_t), @sizeOf(c.bmodel_t),      @sizeOf(c.srfTriangles_t),
    };
    try testing.expectEqual(want, got);
}

/// A map of one leaf that sees itself, and nothing that gets in the way
fn plain(r: std.Random) void {
    setup(r);
    for ([_]Cvar{ .nocull, .nocurves, .face_plane_cull, .lockpvs, .novis, .showcluster, .debug_light }) |v| set(v, 0);
    set(.drawworld, 1);
    const n = &map.nodes[0];
    n.* = std.mem.zeroes(c.mnode_t);
    n.firstmarksurface = &map.marks[0];
    n.nummarksurfaces = 1;
    map.marks[0] = &map.surfs[0];
    map.surfs[0] = .{ .viewCount = 0, .shader = &shaders[0], .fogIndex = 0, .data = &map.faces[0].surfaceType };
    map.faces[0].plane = std.mem.zeroes(c.cplane_t);
    map.faces[0].plane.normal = .{ 0, 0, 1 };
    map.world.numnodes = 1;
    map.world.numClusters = 1;
    map.world.vis = null;
    tr.viewCluster = -2;
    tr.refdef.rdflags = 0;
    @memset(&tr.refdef.areamask, 0);
    for (&tr.viewParms.frustum) |*p| {
        p.* = std.mem.zeroes(c.cplane_t);
        p.normal = .{ 1, 0, 0 };
        p.dist = -1e6;
    }
}

test "every number of lights reaches the map, all 32 too" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    for (0..c.MAX_DLIGHTS + 1) |n| {
        plain(r);
        tr.refdef.num_dlights = cast(c_int, n);
        for (&map.dlights) |*l| {
            l.origin = .{ 0, 0, 10 };
            l.radius = 100;
        }
        const log = try both(.world);
        try has(log, if (n == 0) "light 0" else "light 1");
        if (n != 0) try testing.expectEqual(n, @popCount(@as(u32, @bitCast(map.faces[0].dlightBits[cast(usize, tr.smpFrame)]))));
    }
}

test "a wall in two rooms has the lights of both, and none of the last frame" {
    for ([_]bool{ false, true }) |kept| try twoRooms(kept);
}

fn twoRooms(kept: bool) !void {
    var prng = std.Random.DefaultPrng.init(9);
    plain(prng.random());
    // two leaves, on either side of x = 0, that share a floor
    const nodes = map.nodes[0..3];
    nodes[1] = nodes[0];
    nodes[2] = nodes[0];
    nodes[0].contents = c.CONTENTS_NODE;
    map.planes[0] = std.mem.zeroes(c.cplane_t);
    map.planes[0].normal = .{ 1, 0, 0 };
    nodes[0].plane = &map.planes[0];
    nodes[0].children = .{ &nodes[1], &nodes[2] };
    for (nodes[1..]) |*n| n.parent = &nodes[0];
    map.world.numnodes = 3;
    tr.refdef.num_dlights = 2;
    for (map.dlights[0..2]) |*l| l.radius = 50;
    map.dlights[0].origin = .{ 200, 0, 10 };
    map.dlights[1].origin = .{ -200, 0, 10 };
    const bits = &map.faces[0].dlightBits[cast(usize, tr.smpFrame)];
    bits.* = 0b100;
    if (kept) at_hand.keep(map.surfs[0..1]);
    tr.frameCount += 1;
    tr.viewCount += 1;
    _ = try both(.world);
    try testing.expectEqual(0b11, bits.*);
    // a second view of the frame keeps them, the next frame doesn't
    tr.refdef.num_dlights = 0;
    tr.viewCount += 1;
    _ = try both(.world);
    try testing.expectEqual(0b11, bits.*);
    tr.frameCount += 1;
    tr.viewCount += 1;
    _ = try both(.world);
    try testing.expectEqual(0, bits.*);
}

test "a moving part has every light near it, where it has moved to" {
    var prng = std.Random.DefaultPrng.init(2);
    const r = prng.random();
    var drawn: usize = 0;
    for (0..60) |_| for ([_]c_uint{ c.SF_FACE, c.SF_GRID, c.SF_TRIANGLES }) |kind| {
        plain(r);
        tr.currentEntityNum = 5;
        tr.@"or".origin = .{ 1000, 0, 0 };
        tr.@"or".axis = .{ .{ 0, 1, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 } };
        map.bmodel = .{ .bounds = .{ @splat(-50 - r.float(f32)), @splat(50) }, .firstSurface = &map.surfs[0], .numSurfaces = 1 };
        map.surfs[0].data = switch (kind) {
            c.SF_FACE => &map.faces[0].surfaceType,
            c.SF_GRID => &map.grids[0].surfaceType,
            else => &map.tris[0].surfaceType,
        };
        map.grids[0].meshBounds = .{ @splat(-50 - r.float(f32)), @splat(50) };
        map.tris[0].bounds = .{ @splat(-50 - r.float(f32)), @splat(50) };
        tr.refdef.num_dlights = 5;
        for (map.dlights[0..5], 0..) |*l, i| {
            // 1 and 3 are near it; 0 is near where it was made
            l.origin = if (i == 1 or i == 3) .{ 1010, 5, 20 } else .{ 0, 0, 20 };
            l.radius = 100;
        }
        const log = try both(.brush);
        if (std.mem.find(u8, log, "add ") == null) continue; // culled
        drawn += 1;
        try has(log, "light 1");
        const bits = light.surfaceLights(map.surfs[0].data).?.*;
        try testing.expectEqual(0b01010, bits);
    };
    try testing.expect(40 < drawn);
}

test "nothing past the light grid is read" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var edges: usize = 0;
    for (0..20000) |_| {
        setup(r);
        map.world.lightGridData = &map.light_grid;
        const n = map.world.lightGridBounds;
        const used: usize = cast(usize, n[0] * n[1] * n[2] * 8);
        const at = wildVec(r, 500);
        _ = try both(.{ .point = at });
        const was = map.result;
        for (map.light_grid[used..]) |*b| b.* = ~b.*;
        _ = try both(.{ .point = at });
        try sameBytes("light", std.mem.asBytes(&was), std.mem.asBytes(&map.result));
        if (cast(f32, n[2] - 1) * 128 - 256 < at[2]) edges += 1;
    }
    try testing.expect(2000 < edges);
}

test "a point in a wall is not seen, and no map is an error" {
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    for ([_]u8{ 0, 0xff }) |before_it| {
        plain(r);
        @memset(map.vis[0..8], before_it);
        map.nodes[0].cluster = -1;
        _ = try both(.{ .pvs = .{ vec(r, 9), vec(r, 9) } });
        try testing.expectEqual(0, map.answer);
    }
    tr.world = null;
    try has(try both(.{ .pvs = .{ vec(r, 9), vec(r, 9) } }), "R_PointInLeaf: bad model");
    _ = try both(.{ .point = vec(r, 9) });
    try testing.expectEqual(0, map.answer);
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

test "random maps" {
    const times = try std.fmt.parseInt(usize, env("R_WORLD_FUZZ") orelse "20000", 10);
    var lit: usize = 0;
    var unlit: usize = 0;
    var leaves: usize = 0;
    var brush_lit: usize = 0;
    var seen: usize = 0;
    for (0..times) |seed| {
        var prng = std.Random.DefaultPrng.init(seed +% 1000);
        const r = prng.random();
        setup(r);
        errdefer std.debug.print("seed {d}\n", .{seed});
        const log = try both(.world);
        lit += std.mem.count(u8, log, "light 1");
        unlit += std.mem.count(u8, log, "light 0");
        leaves += cast(usize, tr.pc.c_leafs);
        // again, with what that left
        tr.viewCount += 1;
        tr.refdef.areamaskModified = 0;
        if (chance(r, 3)) tr.viewParms.pvsOrigin = vec(r, size_of_map);
        _ = try both(.world);
        tr.viewCount += 1;
        tr.currentEntityNum = cast(c_int, pick(r, 100));
        brush_lit += std.mem.count(u8, try both(.brush), "light 1");
        _ = try both(.transform);
        _ = try both(.lighting);
        _ = try both(.{ .point = wildVec(r, 400) });
        _ = try both(.{ .pvs = .{ vec(r, size_of_map), vec(r, size_of_map) } });
        seen += cast(usize, map.answer);
    }
    if (env("R_WORLD_FUZZ") != null) std.debug.print("{d} maps: {d} leaves, {d} surfaces lit, {d} not, {d} of moving parts lit, {d} points seen\n", .{ times, leaves, lit, unlit, brush_lit, seen });
    for ([_]usize{ lit, unlit, leaves, brush_lit, seen }) |n| try testing.expect(times / 20 < n);
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}

test "speed" {
    if (env("R_WORLD_BENCH") == null) return error.SkipZigTest;
    u_quiet(1);
    defer u_quiet(0);
    const Kind = enum { world, world_lit, brush, lighting };
    for (std.enums.values(Kind)) |kind| {
        var best: [2]u64 = @splat(std.math.maxInt(u64));
        for (0..14) |round| for (0..2) |k| {
            const ref = (round + k) & 1;
            var spent: u64 = 0;
            for (0..40) |seed| {
                var prng = std.Random.DefaultPrng.init(seed + 5);
                const r = prng.random();
                setup(r);
                for ([_]Cvar{ .nocull, .nocurves, .lockpvs, .showcluster, .debug_light }) |v| set(v, 0);
                set(.novis, 1);
                tr.refdef.rdflags = 0;
                tr.refdef.num_dlights = if (kind == .world) 0 else 6;
                for (&tr.viewParms.frustum) |*p| p.dist -= 2000;
                tr.currentEntityNum = 5;
                Step.ref = ref == 1;
                var step: Step = switch (kind) {
                    .world, .world_lit => .world,
                    .brush => .brush,
                    .lighting => .lighting,
                };
                const from = now();
                for (0..200) |_| {
                    tr.viewCount += 1;
                    map.entity.lightingCalculated = 0;
                    _ = u_run(&Step.run, &step);
                }
                spent += now() - from;
            }
            best[ref] = @min(best[ref], spent);
        };
        std.debug.print("{s:<10} C {d:>8.1} ns   Zig {d:>8.1} ns   {d:.2}\n", .{
            @tagName(kind),            cast(f64, best[1]) / 8000,
            cast(f64, best[0]) / 8000, cast(f64, best[0]) / cast(f64, best[1]),
        });
    }
}
