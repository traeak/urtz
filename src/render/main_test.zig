//! The views of a frame (main.zig) vs. the C they replaced
//! (code/renderer/tr_main.c, through test/r_main_ref.c): the same numbers to
//! the last bit, the same lists of surfaces in the same order, the same
//! mirrors and portals, and the same calls to the rest of the renderer.
//!
//! R_MAIN_FUZZ=n draws n random views (20000).  R_MAIN_BENCH=1 times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const main = @import("main.zig");

const testing = std.testing;
const tr = &main.tr;
const Vec3 = [3]f32;
const Matrix = [16]f32;
const MAX = c.MAX_DRAWSURFS;

const Add = extern struct { surface: *c.surfaceType_t, shader: *c.shader_t, fog: c_int, dlight: c_int };

extern fn u_init() void;
extern fn u_cvar(i: c_int, value: f32) void;
extern fn u_run(ref: c_int, f: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) c_int;
extern fn u_log(len: *usize) [*]const u8;
extern fn u_sizes(out: *[8]usize) void;
extern var u_ref: c_int;
extern var u_adds: [70000]Add;
extern var u_num_world: c_int;
extern var u_num_polys: c_int;
extern var u_num_model: c_int;
extern var u_bounds: [2]Vec3;
extern var u_shaders: [64]c.shader_t;
extern var u_models: [8]c.model_t;
extern var u_fill_verts: c_int;
extern var u_fill_indexes: c_int;
extern var u_debug_points: c_int;
extern var u_debug: [300]Vec3;

extern fn ref_R_CullLocalBox(bounds: *const [2]Vec3) c_int;
extern fn ref_R_CullLocalPointAndRadius(pt: *const Vec3, radius: f32) c_int;
extern fn ref_R_CullPointAndRadius(pt: *const Vec3, radius: f32) c_int;
extern fn ref_R_LocalNormalToWorld(local: *const Vec3, world: *Vec3) void;
extern fn ref_R_LocalPointToWorld(local: *const Vec3, world: *Vec3) void;
extern fn ref_R_TransformModelToClip(src: *const Vec3, model: *const Matrix, projection: *const Matrix, eye: *[4]f32, dst: *[4]f32) void;
extern fn ref_R_TransformClipToWindow(clip: *const [4]f32, view: *const c.viewParms_t, normalized: *[4]f32, window: *[4]f32) void;
extern fn ref_myGlMultMatrix(a: *const Matrix, b: *const Matrix, out: *Matrix) void;
extern fn ref_R_RotateForEntity(ent: *const c.trRefEntity_t, view: *const c.viewParms_t, to: *c.orientationr_t) void;
extern fn ref_R_RotateForViewer() void;
extern fn ref_R_SetupProjection() void;
extern fn ref_R_SetupFrustum() void;
extern fn ref_R_PlaneForSurface(surface: ?*c.surfaceType_t, plane: *c.cplane_t) void;
extern fn ref_R_SpriteFogNum(ent: *c.trRefEntity_t) c_int;
extern fn ref_R_DecomposeSort(sort: c_uint, entity_num: *c_int, shader: *[*c]c.shader_t, fog_num: *c_int, dlight_map: *c_int) void;
extern fn ref_R_SortDrawSurfs(surfs: [*]c.drawSurf_t, num: c_int) void;
extern fn ref_R_AddEntitySurfaces() void;
extern fn ref_R_RenderView(parms: *c.viewParms_t) void;

const Cvar = enum(c_int) { nocull, znear, noportals, fastsky, portal_only, drawentities, debug_surface };

fn set(which: Cvar, value: f32) void {
    u_cvar(@backingInt(which), value);
}

// ---- the same --------------------------------------------------------------

fn logged() []const u8 {
    var len: usize = 0;
    const p = u_log(&len);
    return p[0..len];
}

fn isNan(x: u32) bool {
    return 0x7f800000 < x & 0x7fffffff;
}

fn sameWords(name: []const u8, a: []const u8, b: []const u8) !void {
    const x = std.mem.bytesAsSlice(u32, a);
    const y = std.mem.bytesAsSlice(u32, b);
    for (x, y, 0..) |p, q, i| if (p != q and !(isNan(p) and isNan(q))) {
        std.debug.print("{s}, byte {d}: C {x} ({d}), Zig {x} ({d})\n", .{ name, i * 4, p, @as(f32, @bitCast(p)), q, @as(f32, @bitCast(q)) });
        return error.Different;
    };
}

fn same(name: []const u8, a: anytype, b: anytype) !void {
    comptime std.debug.assert(@sizeOf(@TypeOf(a.*)) == @sizeOf(@TypeOf(b.*)));
    try sameWords(name, std.mem.asBytes(a), std.mem.asBytes(b));
}

/// What of tr may change: all but the tables at its end
const head = @offsetOf(c.trGlobals_t, "models");
var tr_before: [head]u8 align(16) = undefined;
var tr_ref: [head]u8 align(16) = undefined;

const guard = 64;
var surfs: [MAX + guard]c.drawSurf_t = undefined;
var surfs_before: [MAX + guard]c.drawSurf_t = undefined;
var surfs_ref: [MAX + guard]c.drawSurf_t = undefined;
const max_entities = 40;
var entities: [c.ENTITYNUM_WORLD]c.trRefEntity_t = undefined;
var entities_before: [max_entities]c.trRefEntity_t = undefined;
var entities_ref: [max_entities]c.trRefEntity_t = undefined;
var last: std.ArrayList(u8) = .empty;

fn trHead() *align(8) [head]u8 {
    return @ptrCast(tr);
}

const Step = union(enum) {
    view: *c.viewParms_t,
    sort: c_int,
    entities,
    viewer,
    projection,
    frustum,

    fn run(arg: ?*anyopaque) callconv(.c) void {
        const step: *const Step = @ptrCast(@alignCast(arg));
        if (u_ref != 0) switch (step.*) {
            .view => |v| ref_R_RenderView(v),
            .sort => |n| ref_R_SortDrawSurfs(&surfs, n),
            .entities => ref_R_AddEntitySurfaces(),
            .viewer => ref_R_RotateForViewer(),
            .projection => ref_R_SetupProjection(),
            .frustum => ref_R_SetupFrustum(),
        } else switch (step.*) {
            .view => |v| main.R_RenderView(v),
            .sort => |n| main.sortDrawSurfs(&surfs, n),
            .entities => main.addEntitySurfaces(),
            .viewer => main.rotateForViewer(),
            .projection => main.setupProjection(),
            .frustum => main.setupFrustum(),
        }
    }
};

/// Both from the same state; what was logged.  `used`: how much of the list
/// there can be
fn both(step: Step, used: usize) ![]const u8 {
    var s = step;
    const n = @min(used, surfs.len);
    tr_before = trHead().*;
    entities_before = entities[0..max_entities].*;
    @memcpy(surfs_before[0..n], surfs[0..n]);
    const failed = u_run(1, &Step.run, &s);
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, logged());
    tr_ref = trHead().*;
    entities_ref = entities[0..max_entities].*;
    @memcpy(surfs_ref[0..n], surfs[0..n]);

    trHead().* = tr_before;
    entities[0..max_entities].* = entities_before;
    @memcpy(surfs[0..n], surfs_before[0..n]);
    const port_failed = u_run(0, &Step.run, &s);
    try testing.expectEqualStrings(last.items, logged());
    try testing.expectEqual(failed, port_failed);
    try sameWords("tr", &tr_ref, trHead());
    try same("entities", &entities_ref, entities[0..max_entities]);
    for (surfs_ref[0..n], surfs[0..n], 0..) |x, y, i| {
        // each side has an entity surface of its own
        if (x.sort != y.sort or (x.surface != y.surface and !(x.surface.* == c.SF_ENTITY and y.surface.* == c.SF_ENTITY))) {
            std.debug.print("surface {d}: C {x}, Zig {x}\n", .{ i, x.sort, y.sort });
            return error.Different;
        }
    }
    return logged();
}

fn has(log: []const u8, what: []const u8) !void {
    if (std.mem.find(u8, log, what) == null) {
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ what, log[0..@min(log.len, 2000)] });
        return error.Missing;
    }
}

// ---- random numbers --------------------------------------------------------

fn pick(r: std.Random, n: usize) usize {
    return r.uintLessThan(usize, n);
}

fn chance(r: std.Random, n: usize) bool {
    return pick(r, n) == 0;
}

fn num(r: std.Random, size: f32) f32 {
    return switch (pick(r, 14)) {
        0 => 0,
        1 => 1,
        2 => @round((r.float(f32) * 2 - 1) * size),
        3 => -0.0,
        else => (r.float(f32) * 2 - 1) * size,
    };
}

/// At times what no map has
fn wild(r: std.Random, size: f32) f32 {
    return if (chance(r, 60)) ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, 1e-40 })[pick(r, 6)] else num(r, size);
}

fn vec(r: std.Random, size: f32) Vec3 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

fn wildVec(r: std.Random, size: f32) Vec3 {
    return .{ wild(r, size), wild(r, size), wild(r, size) };
}

fn wildMatrix(r: std.Random) Matrix {
    var m: Matrix = undefined;
    for (&m) |*x| x.* = wild(r, 10);
    return m;
}

fn normalized(v: Vec3) Vec3 {
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) + 1e-9;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

/// Often along an axis, with zeros of either sign
fn direction(r: std.Random) Vec3 {
    if (chance(r, 3)) {
        var v: Vec3 = .{ 0, -0.0, 0 };
        v[pick(r, 3)] = if (r.boolean()) 1 else -1;
        return v;
    }
    return normalized(.{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) });
}

fn crossed(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn axes(r: std.Random) [3]Vec3 {
    const a = direction(r);
    var b = direction(r);
    while (@abs(a[0] * b[0] + a[1] * b[1] + a[2] * b[2]) > 0.9) b = direction(r);
    const n = normalized(crossed(a, b));
    return .{ a, n, crossed(a, n) };
}

fn toward(v: Vec3, s: f32, dir: Vec3) Vec3 {
    return .{ v[0] + dir[0] * s, v[1] + dir[1] * s, v[2] + dir[2] * s };
}

// ---- a random scene --------------------------------------------------------

var white: c.image_t = undefined;
var world: c.world_t = undefined;
var fogs: [5]c.fog_t = undefined;
var faces: [4]c.srfSurfaceFace_t = undefined;
var tris: c.srfTriangles_t = undefined;
var tri_verts: [8]c.drawVert_t = undefined;
var tri_indexes: [6]c_int = undefined;
var poly: c.srfPoly_t = undefined;
var poly_verts: [4]c.polyVert_t = undefined;
var grid: c.surfaceType_t = c.SF_GRID;
var parms: c.viewParms_t = undefined;

const portal_shaders = 4;

fn setup(r: std.Random) void {
    const static = struct {
        var ready = false;
    };
    if (!static.ready) u_init();
    static.ready = true;

    trHead().* = @splat(0);
    set(.nocull, if (chance(r, 20)) 1 else 0);
    set(.znear, ([_]f32{ 4, 4, 1, 0.5 })[pick(r, 4)]);
    set(.noportals, if (chance(r, 30)) 1 else 0);
    set(.fastsky, cast(f32, if (chance(r, 20)) 1 + pick(r, 2) else 0));
    set(.portal_only, if (chance(r, 15)) 1 else 0);
    set(.drawentities, if (chance(r, 30)) 0 else 1);
    set(.debug_surface, if (chance(r, 15)) 1 else 0);
    c.glConfig.smpActive = @intFromBool(chance(r, 40));

    for (&u_shaders, 0..) |*s, i| {
        s.* = std.mem.zeroes(c.shader_t);
        s.index = cast(c_int, i);
        s.sortedIndex = cast(c_int, i);
        s.sort = if (i < portal_shaders) c.SS_PORTAL else cast(f32, 2 + i / 6);
        s.portalRange = ([_]f32{ 0, 256, 1000, 100000 })[pick(r, 4)];
        _ = std.fmt.bufPrint(&s.name, "shader{d}", .{i}) catch unreachable;
        tr.sortedShaders[i] = s;
    }
    for (u_shaders[40..]) |*s| s.sortedIndex = cast(c_int, c.MAX_SHADERS - 64 + s.index);
    for (u_shaders[40..]) |*s| tr.sortedShaders[cast(usize, s.sortedIndex)] = s;
    if (chance(r, 60)) u_shaders[0].sort = c.SS_BAD;
    tr.defaultShader = &u_shaders[9];
    tr.whiteImage = &white;
    for (&u_models, 0..) |*m, i| {
        m.* = std.mem.zeroes(c.model_t);
        m.type = ([_]c_uint{ c.MOD_MESH, c.MOD_MESH, c.MOD_BRUSH, c.MOD_BAD, c.MOD_MESH, c.MOD_BRUSH, c.MOD_MESH, c.MOD_MESH })[i];
    }
    if (chance(r, 60)) u_models[7].type = c.MOD_MD4;

    world = std.mem.zeroes(c.world_t);
    world.fogs = &fogs;
    world.numfogs = cast(c_int, 1 + pick(r, fogs.len));
    for (&fogs) |*f| {
        const a = vec(r, 2000);
        const b = vec(r, 2000);
        for (&f.bounds[0], &f.bounds[1], a, b) |*lo, *hi, x, y| {
            lo.* = @min(x, y);
            hi.* = @max(x, y);
        }
    }
    tr.world = &world;
    tr.viewCount = cast(c_int, pick(r, 1000));
    tr.frameCount = cast(c_int, pick(r, 1000));
    tr.frameSceneNum = cast(c_int, pick(r, 5));

    const size: f32 = if (r.boolean()) 500 else 3000;
    parms = std.mem.zeroes(c.viewParms_t);
    parms.@"or".origin = vec(r, size);
    parms.@"or".axis = axes(r);
    parms.pvsOrigin = parms.@"or".origin;
    parms.fovX = 10 + r.float(f32) * 130;
    parms.fovY = 10 + r.float(f32) * 110;
    parms.viewportWidth = cast(c_int, if (chance(r, 60)) 0 else 1 + pick(r, 1920));
    parms.viewportHeight = cast(c_int, if (chance(r, 60)) 0 else 1 + pick(r, 1080));
    parms.isPortal = @intFromBool(chance(r, 25));
    tr.viewParms = parms;
    tr.@"or" = parms.@"or";

    const ref = &tr.refdef;
    ref.fov_x = parms.fovX;
    ref.fov_y = parms.fovY;
    ref.rdflags = if (chance(r, 12)) c.RDF_NOWORLDMODEL else 0;
    ref.time = cast(c_int, pick(r, 10000000));
    ref.entities = &entities;
    ref.num_entities = cast(c_int, pick(r, max_entities));
    ref.drawSurfs = &surfs;
    ref.numDrawSurfs = cast(c_int, if (r.boolean()) 0 else pick(r, 200));
    for (entities[0..max_entities]) |*e| newEntity(r, e, size);
    u_bounds = .{ vec(r, 4000), vec(r, 4000) };

    newSurfaces(r, size);
}

const entity_kinds = [_]c_uint{ c.RT_SPRITE, c.RT_BEAM, c.RT_RAIL_CORE, c.RT_RAIL_RINGS, c.RT_LIGHTNING, c.RT_PORTALSURFACE };

fn newEntity(r: std.Random, ent: *c.trRefEntity_t, size: f32) void {
    ent.* = std.mem.zeroes(c.trRefEntity_t);
    const e = &ent.e;
    e.reType = if (r.boolean()) c.RT_MODEL else entity_kinds[pick(r, entity_kinds.len)];
    if (chance(r, 3000)) e.reType = ([_]c_uint{ c.RT_POLY, 99 })[pick(r, 2)];
    e.renderfx = cast(c_int, ([_]usize{ 0, 0, 0, c.RF_FIRST_PERSON, c.RF_THIRD_PERSON, c.RF_FIRST_PERSON | c.RF_THIRD_PERSON })[pick(r, 6)]);
    e.hModel = cast(c_int, pick(r, 12)) - 1;
    e.customShader = cast(c_int, pick(r, 64));
    e.origin = vec(r, size);
    e.oldorigin = vec(r, size);
    e.axis = axes(r);
    e.radius = num(r, 200);
    if (chance(r, 5)) {
        e.nonNormalizedAxes = c.qtrue;
        const s = ([_]f32{ 0, 2, 0.3 })[pick(r, 3)];
        for (&e.axis) |*a| for (a) |*x| {
            x.* *= s;
        };
    }
    ent.needDlights = @intFromBool(r.boolean());
}

/// A surface for each thing that can be a portal, in front of the viewer more
/// often than not, some with an entity for it, and what the views add
fn newSurfaces(r: std.Random, size: f32) void {
    const view = parms.@"or";
    const n = if (chance(r, 4)) direction(r) else Vec3{ -view.axis[0][0], -view.axis[0][1], -view.axis[0][2] };
    const ahead = 5 + r.float(f32) * 600;
    const middle = toward(view.origin, if (chance(r, 10)) -ahead else ahead, view.axis[0]);
    const dist = n[0] * middle[0] + n[1] * middle[1] + n[2] * middle[2];
    for (&faces) |*f| {
        f.* = std.mem.zeroes(c.srfSurfaceFace_t);
        f.surfaceType = c.SF_FACE;
        f.plane.normal = n;
        f.plane.dist = dist;
        f.plane.type = 3;
    }
    const spread = r.float(f32) * 300;
    for (&tri_verts) |*v| {
        v.* = std.mem.zeroes(c.drawVert_t);
        v.xyz = if (chance(r, 12)) middle else toward(toward(middle, num(r, spread), view.axis[1]), num(r, spread), view.axis[2]);
    }
    for (&tri_indexes) |*i| i.* = cast(c_int, pick(r, tri_verts.len));
    tris = std.mem.zeroes(c.srfTriangles_t);
    tris.surfaceType = c.SF_TRIANGLES;
    tris.numVerts = tri_verts.len;
    tris.verts = &tri_verts;
    tris.numIndexes = tri_indexes.len;
    tris.indexes = &tri_indexes;
    for (&poly_verts, tri_verts[0..4]) |*to, from| to.* = .{ .xyz = from.xyz, .st = .{ 0, 0 }, .modulate = .{ 1, 2, 3, 4 } };
    poly = .{ .surfaceType = c.SF_POLY, .hShader = 0, .fogIndex = 0, .numVerts = 4, .verts = &poly_verts };

    // an entity for it: a mirror, or a camera somewhere else
    if (!chance(r, 5)) for (0..1 + pick(r, 2)) |_| {
        const e = &entities[pick(r, max_entities)].e;
        e.reType = c.RT_PORTALSURFACE;
        e.origin = toward(middle, num(r, 70), n);
        e.oldorigin = if (r.boolean()) e.origin else vec(r, size);
        e.frame = if (r.boolean()) 0 else cast(c_int, pick(r, 100));
        e.oldframe = @intFromBool(r.boolean());
        e.skinNum = if (r.boolean()) 0 else cast(c_int, pick(r, 360));
    };

    const tess = &c.tess;
    u_fill_verts = cast(c_int, if (chance(r, 30)) pick(r, 400) else 3 + pick(r, 20));
    u_fill_indexes = if (u_fill_verts == 0) 0 else cast(c_int, 3 * (1 + pick(r, 20)));
    const wide = if (chance(r, 3)) 3000 else spread;
    for (tess.xyz[0..cast(usize, u_fill_verts)], tess.normal[0..cast(usize, u_fill_verts)]) |*v, *to| {
        v.* = toward(toward(middle, num(r, wide), view.axis[1]), num(r, wide), view.axis[2]) ++ [1]f32{0};
        to.* = (if (chance(r, 10)) direction(r) else n) ++ [1]f32{0};
    }
    for (tess.indexes[0..cast(usize, u_fill_indexes)]) |*i| i.* = cast(c_uint, pick(r, cast(usize, u_fill_verts)));

    u_num_world = cast(c_int, pick(r, 60));
    u_num_polys = cast(c_int, pick(r, 10));
    u_num_model = cast(c_int, pick(r, 4));
    const portals = ([_]usize{ 0, 12, 40 })[pick(r, 3)];
    for (u_adds[0..cast(usize, u_num_world + u_num_polys + u_num_model)]) |*a| {
        const portal = portals != 0 and chance(r, portals);
        a.* = .{
            .surface = switch (pick(r, 8)) {
                0 => &tris.surfaceType,
                1 => &poly.surfaceType,
                2 => &grid,
                else => &faces[pick(r, faces.len)].surfaceType,
            },
            .shader = &u_shaders[if (portal) pick(r, portal_shaders) else portal_shaders + pick(r, 64 - portal_shaders)],
            .fog = cast(c_int, pick(r, 32)),
            .dlight = cast(c_int, pick(r, 4)),
        };
    }
}

// ---- tests -----------------------------------------------------------------

test "the C structs are the renderer's" {
    var got: [8]usize = undefined;
    u_sizes(&got);
    const want = [8]usize{
        @sizeOf(c.trGlobals_t), @sizeOf(c.viewParms_t), @sizeOf(c.trRefEntity_t), @offsetOf(c.trGlobals_t, "models"),
        @sizeOf(c.drawSurf_t),  @sizeOf(c.refimport_t), @sizeOf(c.shader_t),      c.SF_NUM_SURFACE_TYPES,
    };
    try testing.expectEqual(want, got);
}

test "culling" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    var seen: [3][3]usize = @splat(@splat(0));
    for (0..200000) |n| {
        if (n % 20 == 0) {
            setup(r);
            main.setupFrustum();
            if (chance(r, 10)) tr.viewParms.frustum[pick(r, 4)].dist = wild(r, 100);
        }
        const size: f32 = ([_]f32{ 20, 300, 5000 })[pick(r, 3)];
        const box = [2]Vec3{ wildVec(r, size), wildVec(r, size) };
        const at = wildVec(r, size);
        const radius = wild(r, size);
        const a = ref_R_CullLocalBox(&box);
        const b = ref_R_CullLocalPointAndRadius(&at, radius);
        const d = ref_R_CullPointAndRadius(&at, radius);
        try testing.expectEqual(a, main.R_CullLocalBox(&box));
        try testing.expectEqual(b, main.R_CullLocalPointAndRadius(&at, radius));
        try testing.expectEqual(d, main.R_CullPointAndRadius(&at, radius));
        for ([_]c_int{ a, b, d }, &seen) |x, *s| s[cast(usize, x)] += 1;
    }
    for (seen) |s| for (s) |n| try testing.expect(500 < n);
}

test "spaces" {
    var prng = std.Random.DefaultPrng.init(2);
    const r = prng.random();
    for (0..100000) |n| {
        if (n % 20 == 0) setup(r);
        const v = wildVec(r, 4000);
        var x: [2]Vec3 = undefined;
        ref_R_LocalNormalToWorld(&v, &x[0]);
        main.R_LocalNormalToWorld(&v, &x[1]);
        try same("normal", &x[0], &x[1]);
        ref_R_LocalPointToWorld(&v, &x[0]);
        main.R_LocalPointToWorld(&v, &x[1]);
        try same("point", &x[0], &x[1]);

        const a = wildMatrix(r);
        const b = wildMatrix(r);
        var m: [2]Matrix = undefined;
        ref_myGlMultMatrix(&a, &b, &m[0]);
        main.myGlMultMatrix(&a, &b, &m[1]);
        try same("matrix", &m[0], &m[1]);

        var eye: [2][4]f32 = undefined;
        var clip: [2][4]f32 = undefined;
        ref_R_TransformModelToClip(&v, &a, &b, &eye[0], &clip[0]);
        main.R_TransformModelToClip(&v, &a, &b, &eye[1], &clip[1]);
        try same("eye", &eye[0], &eye[1]);
        try same("clip", &clip[0], &clip[1]);
        const from: [4]f32 = if (r.boolean()) clip[0] else .{ num(r, 2), num(r, 2), num(r, 2), wild(r, 2) };
        var norm: [2][4]f32 = @splat(@splat(0));
        var window: [2][4]f32 = @splat(@splat(0));
        ref_R_TransformClipToWindow(&from, &parms, &norm[0], &window[0]);
        main.R_TransformClipToWindow(&from, &parms, &norm[1], &window[1]);
        try same("normalized", &norm[0], &norm[1]);
        try same("window", &window[0], &window[1]);

        const ent = &entities[n % max_entities];
        if (chance(r, 5)) ent.e.origin = wildVec(r, 4000);
        var o: [2]c.orientationr_t = @splat(std.mem.zeroes(c.orientationr_t));
        ref_R_RotateForEntity(ent, &tr.viewParms, &o[0]);
        main.R_RotateForEntity(ent, &tr.viewParms, &o[1]);
        try same("entity", &o[0], &o[1]);
    }
}

test "the viewer, the projection and the frustum" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..20000) |_| {
        setup(r);
        tr.viewParms.visBounds = .{ wildVec(r, 4000), wildVec(r, 4000) };
        if (chance(r, 8)) tr.refdef.fov_x = wild(r, 200);
        if (chance(r, 8)) tr.viewParms.fovY = wild(r, 200);
        if (chance(r, 20)) tr.viewParms.@"or".origin = wildVec(r, 4000);
        _ = try both(.viewer, 0);
        _ = try both(.projection, 0);
        _ = try both(.frustum, 0);
    }
}

test "planes, fogs and sort values" {
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    var flat: usize = 0;
    for (0..20000) |n| {
        setup(r);
        for ([_]?*c.surfaceType_t{ null, &faces[0].surfaceType, &tris.surfaceType, &poly.surfaceType, &grid }) |s| {
            var plane = std.mem.zeroes(c.cplane_t);
            ref_R_PlaneForSurface(s, &plane);
            const got = main.planeForSurface(s);
            try same("normal", &plane.normal, &got.normal);
            try same("dist", &plane.dist, &got.dist);
            if (s == &tris.surfaceType and std.mem.eql(f32, &got.normal, &.{ 0, 0, 0 })) {
                flat += 1;
                try testing.expectEqual(0, got.dist);
            }
        }
        const ent = &entities[n % max_entities];
        if (chance(r, 10)) ent.e.origin = wildVec(r, 4000);
        try testing.expectEqual(ref_R_SpriteFogNum(ent), main.spriteFogNum(&ent.e));
        const sort = r.int(c_uint);
        var x: [2][3]c_int = undefined;
        var shader: [2][*c]c.shader_t = undefined;
        ref_R_DecomposeSort(sort, &x[0][0], &shader[0], &x[0][1], &x[0][2]);
        main.R_DecomposeSort(sort, &x[1][0], &shader[1], &x[1][1], &x[1][2]);
        try testing.expectEqual(x[0], x[1]);
        try testing.expectEqual(shader[0], shader[1]);
    }
    try testing.expect(100 < flat);
}

test "the order of a list" {
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    for ([_]usize{ 0, 1, 2, 3, 10, 255, 256, 1000, 5000, MAX - 1, MAX }) |n| for (0..24) |kind| {
        setup(r);
        set(.noportals, 1);
        // of few values, or alike in some bytes
        const mask: u32 = switch (kind % 8) {
            0 => 0xffffffff,
            1 => 0xff,
            2 => 0xff00,
            3 => 0xff0000,
            4 => 0xff000000,
            5 => 0,
            6 => 0x00ff00ff,
            else => 0x01010101,
        };
        for (surfs[0..n], 0..) |*s, i| {
            // the place it had, to see that what is equal keeps its order
            s.* = .{ .sort = r.int(u32) & mask, .surface = &faces[i % faces.len].surfaceType };
        }
        for (0..c.MAX_SHADERS) |i| tr.sortedShaders[i] = &u_shaders[10];
        _ = try both(.{ .sort = cast(c_int, n) }, n);
        for (1..@max(n, 1)) |i| try testing.expect(surfs[i - 1].sort <= surfs[i].sort);
    };
    for (&tr.sortedShaders) |*s| s.* = null;
}

test "a list that is full" {
    var prng = std.Random.DefaultPrng.init(6);
    const r = prng.random();
    const end: c.drawSurf_t = .{ .sort = 0x12345678, .surface = &faces[0].surfaceType };
    for (0..60) |n| {
        setup(r);
        u_shaders[0].sort = c.SS_PORTAL;
        @memset(&surfs, end);
        // at the end of the frame's list, the world alone, and the one in a
        // mirror after the first
        tr.refdef.numDrawSurfs = cast(c_int, ([_]usize{ MAX, MAX - 1, MAX - 30, MAX - 100, 0, 40000 })[n % 6]);
        for (u_adds[60..], 0..) |*a, i| a.* = u_adds[i % 60];
        u_num_world = if (n % 6 < 4) 60 else 66000 - 40000 * @as(c_int, @intFromBool(n % 6 == 5));
        const first: usize = cast(usize, tr.refdef.numDrawSurfs);
        _ = try both(.{ .view = &parms }, surfs.len);
        try testing.expect(tr.refdef.numDrawSurfs <= MAX);
        for (surfs[MAX..]) |s| try testing.expectEqual(end, s);
        for (surfs[0..first]) |s| try testing.expectEqual(end, s);
    }
}

test "entities" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..20000) |_| {
        setup(r);
        _ = try both(.entities, 400);
    }
    setup(r);
    set(.drawentities, 1);
    tr.refdef.num_entities = 1;
    entities[0].e.renderfx = 0;
    for ([_]c_uint{ c.RT_POLY, 99 }) |kind| {
        entities[0].e.reType = kind;
        try has(try both(.entities, 400), "Bad reType");
    }
    entities[0].e.reType = c.RT_MODEL;
    entities[0].e.hModel = 7;
    u_models[7].type = c.MOD_MD4;
    try has(try both(.entities, 400), "Bad modeltype");
}

test "r_debugSurface" {
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    var outlines: usize = 0;
    for (0..300) |n| {
        setup(r);
        parms.viewportWidth = 100;
        parms.viewportHeight = 100;
        set(.debug_surface, 1);
        u_shaders[0].sort = c.SS_PORTAL;
        tr.refdef.num_entities = 0;
        u_debug_points = cast(c_int, n);
        for (&u_debug) |*p| p.* = vec(r, 300);
        c.backEnd.viewParms.@"or".origin = vec(r, 300);
        const log = try both(.{ .view = &parms }, 600);
        try has(log, "debug surface");
        if (3 <= n) try has(log, "indexes");
        if (std.mem.find(u8, log, "lines") != null) outlines += 1;
    }
    try testing.expect(50 < outlines and outlines < 250);
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

test "random views" {
    const times = try std.fmt.parseInt(usize, env("R_MAIN_FUZZ") orelse "20000", 10);
    const Seen = struct { mirrors: usize = 0, portals: usize = 0, offscreen: usize = 0, recursive: usize = 0, bad: usize = 0 };
    var seen: Seen = .{};
    for (0..times) |seed| {
        var prng = std.Random.DefaultPrng.init(seed +% 1000);
        setup(prng.random());
        const log = both(.{ .view = &parms }, 1200) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
        const inner = std.mem.find(u8, log, "portal 1 mirror");
        if (parms.isPortal == 0) {
            if (inner) |i| {
                if (std.mem.startsWith(u8, log[i..], "portal 1 mirror 1")) seen.mirrors += 1 else seen.portals += 1;
            } else if (std.mem.find(u8, log, "surface ") != null) seen.offscreen += 1;
        }
        if (std.mem.find(u8, log, "recursive") != null) seen.recursive += 1;
        if (std.mem.find(u8, log, "SS_BAD") != null) seen.bad += 1;
    }
    if (env("R_MAIN_FUZZ") != null) std.debug.print("{d} views: {any}\n", .{ times, seen });
    // all of it came up
    for ([_]usize{ seen.mirrors, seen.portals, seen.offscreen, seen.recursive, seen.bad }) |n| try testing.expect(times / 2000 < n);
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}

test "speed" {
    if (env("R_MAIN_BENCH") == null) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    setup(r);
    for ([_]Cvar{ .nocull, .fastsky, .debug_surface, .portal_only }) |v| set(v, 0);
    set(.noportals, 1);
    main.setupFrustum();
    var boxes: [256][2]Vec3 = undefined;
    for (&boxes) |*b| b.* = .{ vec(r, 600), vec(r, 600) };
    for (0..c.MAX_SHADERS) |i| tr.sortedShaders[i] = &u_shaders[10];
    const static = struct {
        var list: [20000]c.drawSurf_t = undefined;
        var sum: c_int = 0;
    };
    // as a map's: shaders, entities, few fogs and lights
    for (&static.list) |*s| s.* = .{
        .sort = cast(c_uint, pick(r, 500) << 17 | (if (chance(r, 4)) pick(r, 60) else c.ENTITYNUM_WORLD) << 7 | @as(usize, @intFromBool(chance(r, 10)))),
        .surface = &faces[0].surfaceType,
    };
    const Kind = enum { box, sphere, entity, matrix, sort_500, sort_3000, sort_20000 };
    for (std.enums.values(Kind)) |kind| {
        const times: usize = switch (kind) {
            .sort_500 => 4000,
            .sort_3000 => 1000,
            .sort_20000 => 100,
            else => 100000,
        };
        var best: [2]u64 = @splat(std.math.maxInt(u64));
        for (0..14) |round| for (0..2) |k| {
            const ref = (round + k) & 1 == 1;
            var spent: u64 = 0;
            const from = now();
            for (0..times) |i| switch (kind) {
                .box => static.sum +%= if (ref) ref_R_CullLocalBox(&boxes[i & 255]) else main.R_CullLocalBox(&boxes[i & 255]),
                .sphere => static.sum +%= if (ref) ref_R_CullLocalPointAndRadius(&boxes[i & 255][0], 50) else main.R_CullLocalPointAndRadius(&boxes[i & 255][0], 50),
                .entity => {
                    const e = &entities[i % max_entities];
                    e.e.reType = c.RT_MODEL;
                    if (ref) ref_R_RotateForEntity(e, &tr.viewParms, &tr.@"or") else main.R_RotateForEntity(e, &tr.viewParms, &tr.@"or");
                },
                .matrix => {
                    const m = &tr.viewParms.world.modelMatrix;
                    if (ref) ref_myGlMultMatrix(m, &tr.viewParms.projectionMatrix, &tr.@"or".modelMatrix) else main.myGlMultMatrix(m, &tr.viewParms.projectionMatrix, &tr.@"or".modelMatrix);
                },
                .sort_500, .sort_3000, .sort_20000 => {
                    const n: usize = switch (kind) {
                        .sort_500 => 500,
                        .sort_3000 => 3000,
                        else => 20000,
                    };
                    @memcpy(surfs[0..n], static.list[0..n]);
                    var arg: Step = .{ .sort = cast(c_int, n) };
                    const before = now();
                    _ = u_run(@intFromBool(ref), &Step.run, &arg);
                    spent += now() - before;
                },
            };
            const took = if (spent != 0) spent else now() - from;
            best[@intFromBool(ref)] = @min(best[@intFromBool(ref)], took);
        };
        std.debug.print("{s:<12} C {d:>9.1} ns   Zig {d:>9.1} ns   {d:.2}\n", .{
            @tagName(kind),
            cast(f64, best[1]) / cast(f64, times),
            cast(f64, best[0]) / cast(f64, times),
            cast(f64, best[0]) / cast(f64, best[1]),
        });
    }
    std.mem.doNotOptimizeAway(static.sum);
}
