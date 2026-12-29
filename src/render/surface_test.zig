//! Surfaces into the batch (surface.zig) vs. the C it replaced
//! (code/renderer/tr_surface.c, through test/r_surface_ref.c): the same
//! surface leaves the same batch, to the last bit, also in what neither sets,
//! and draws a full batch at the same moments, with the same messages.
//!
//! R_SURFACE_FUZZ=n puts in n random surfaces (30000).  R_SURFACE_BENCH=1
//! times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const surface = @import("surface.zig");
const still = @import("still.zig");

const testing = std.testing;
const tess = &c.tess;
const V = c.SHADER_MAX_VERTEXES;
const I = c.SHADER_MAX_INDEXES;
const G = c.MAX_GRID_SIZE;

extern fn u_init() void;
extern fn u_cvar(i: c_int, value: f32, integer: c_int) void;
extern fn u_surface(ref: c_int, kind: c_int, surf: ?*anyopaque) c_int;
extern fn u_quad(ref: c_int, origin: *[3]f32, left: *[3]f32, up: *[3]f32, color: *[4]u8, st: ?*const [4]f32) c_int;
extern fn u_overflow(ref: c_int, verts: c_int, indexes: c_int) c_int;
extern fn u_log(len: *usize) [*]const u8;
extern fn u_bench(ref: c_int, kind: c_int, surf: ?*anyopaque, times: c_int) void;
extern fn u_sizes(out: *[8]usize) void;

comptime {
    _ = surface;
}

const Cvar = enum(c_int) { rail_width, rail_core_width, rail_segment, lod_error, flares, curve_detail, plant_sway, smooth_models };

fn set(which: Cvar, value: f32) void {
    u_cvar(@backingInt(which), value, if (@abs(value) < 1e6) cast(c_int, value) else 0);
}

var white: c.image_t = undefined;
var shader: c.shader_t = undefined;
var entity: c.trRefEntity_t = undefined;

const Call = union(enum) {
    surface: struct { c_int, ?*anyopaque },
    quad: struct { *[3]f32, *[3]f32, *[3]f32, *[4]u8, ?*const [4]f32 },
    overflow: struct { c_int, c_int },
};

fn one(ref: c_int, call: Call) c_int {
    return switch (call) {
        .surface => |x| u_surface(ref, x[0], x[1]),
        .quad => |x| u_quad(ref, x[0], x[1], x[2], x[3], x[4]),
        .overflow => |x| u_overflow(ref, x[0], x[1]),
    };
}

fn logged() []const u8 {
    var len: usize = 0;
    const p = u_log(&len);
    return p[0..len];
}

var tess_before: c.shaderCommands_t = undefined;
var tess_ref: c.shaderCommands_t = undefined;
var last: std.ArrayList(u8) = .empty;

/// Both from the same batch; what was logged
fn both(call: Call) ![]const u8 {
    tess_before = tess.*;
    const flushes = one(1, call);
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, logged());
    tess_ref = tess.*;
    tess.* = tess_before;
    try testing.expectEqual(flushes, one(0, call));
    try testing.expectEqualStrings(last.items, logged());
    inline for (.{ "xyz", "normal", "texCoords" }) |f| try sameFloats(f, @ptrCast(&@field(tess_ref, f)), @ptrCast(&@field(tess.*, f)));
    inline for (.{ "indexes", "vertexColors", "vertexDlightBits", "constantColor255" }) |f| {
        if (!std.mem.eql(u8, std.mem.asBytes(&@field(tess_ref, f)), std.mem.asBytes(&@field(tess.*, f)))) {
            for (@field(tess_ref, f), @field(tess.*, f), 0..) |x, y, i| if (!std.meta.eql(x, y)) {
                std.debug.print("{s}[{d}]: C {any}, Zig {any}\n", .{ f, i, x, y });
                break;
            };
            return error.Different;
        }
    }
    inline for (.{ "numVertexes", "numIndexes", "dlightBits", "fogNum", "shader" }) |f| try testing.expectEqual(@field(tess_ref, f), @field(tess.*, f));
    return logged();
}

fn sameFloats(name: []const u8, a: *const [V * 4]f32, b: *const [V * 4]f32) !void {
    for (a, b, 0..) |x, y, i| {
        if (@as(u32, @bitCast(x)) != @as(u32, @bitCast(y)) and !(x != x and y != y)) {
            std.debug.print("{s}[{d}][{d}]: C {d}, Zig {d}\n", .{ name, i / 4, i % 4, x, y });
            return error.Different;
        }
    }
}

fn has(log: []const u8, what: []const u8) !void {
    if (std.mem.find(u8, log, what) == null) {
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ what, log[0..@min(log.len, 2000)] });
        return error.Missing;
    }
}

// ---- random state ----------------------------------------------------------

fn pick(r: std.Random, n: usize) usize {
    return r.uintLessThan(usize, n);
}

fn chance(r: std.Random, n: usize) bool {
    return pick(r, n) == 0;
}

/// Numbers as they come up: small, large, whole, and 0 of either sign
fn num(r: std.Random, size: f32) f32 {
    return switch (pick(r, 14)) {
        0 => 0,
        1 => 1,
        2 => @round((r.float(f32) * 2 - 1) * size),
        3 => -0.0,
        else => (r.float(f32) * 2 - 1) * size,
    };
}

fn vec(r: std.Random, size: f32) [3]f32 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

/// Often along an axis, with zeros of either sign
fn direction(r: std.Random) [3]f32 {
    if (chance(r, 3)) {
        var v: [3]f32 = .{ 0, -0.0, 0 };
        v[pick(r, 3)] = if (r.boolean()) 1 else -1;
        return v;
    }
    const v: [3]f32 = .{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) };
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) + 1e-9;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn orientation(r: std.Random) c.orientationr_t {
    var o = std.mem.zeroes(c.orientationr_t);
    o.origin = vec(r, 3000);
    o.axis = .{ direction(r), direction(r), direction(r) };
    return o;
}

/// A batch with something in it everywhere, how full is up to `verts`
fn setup(r: std.Random) void {
    const static = struct {
        var ready = false;
    };
    if (!static.ready) u_init();
    static.ready = true;

    c.tr.whiteImage = &white;
    shader = std.mem.zeroes(c.shader_t);
    shader.index = cast(c_int, pick(r, 1000));
    shader.needsNormal = @intFromBool(r.boolean());
    const b = &c.backEnd;
    b.* = std.mem.zeroes(c.backEndState_t);
    b.smpFrame = cast(c_int, pick(r, c.SMP_FRAMES));
    b.viewParms.@"or" = orientation(r);
    b.viewParms.isMirror = @intFromBool(chance(r, 3));
    b.@"or" = orientation(r);
    b.currentEntity = &entity;
    entity = std.mem.zeroes(c.trRefEntity_t);
    r.bytes(&entity.e.shaderRGBA);

    set(.rail_width, ([_]f32{ 16, 0, 7, -3 })[pick(r, 4)]);
    set(.rail_core_width, ([_]f32{ 6, 0, 1, -5 })[pick(r, 4)]);
    set(.rail_segment, ([_]f32{ 32, 32, 5, 0, -8, 1.5, std.math.nan(f32) })[pick(r, 7)]);
    set(.lod_error, ([_]f32{ 800, 800, 250, 0, -1, 5000, 1e30, std.math.nan(f32) })[pick(r, 8)]);
    set(.curve_detail, ([_]f32{ 1, 2, 4, 0, 50 })[r.uintLessThan(usize, 5)]);
    set(.flares, cast(f32, pick(r, 2)));

    for (&tess.xyz, &tess.normal, &tess.texCoords) |*v, *n, *st| {
        v.* = vec(r, 100) ++ [1]f32{num(r, 1)};
        n.* = vec(r, 1) ++ [1]f32{num(r, 1)};
        st.* = .{ .{ num(r, 4), num(r, 4) }, .{ num(r, 4), num(r, 4) } };
    }
    r.bytes(@ptrCast(&tess.vertexColors));
    r.bytes(@ptrCast(&tess.vertexDlightBits));
    for (&tess.indexes) |*i| i.* = cast(c_uint, pick(r, V));
    tess.indexes[I - 1] = 0;
    tess.xyz[V - 1][0] = 0;
    tess.shader = &shader;
    tess.fogNum = cast(c_int, pick(r, 5));
    tess.dlightBits = @bitCast(r.int(u32));
    tess.numVertexes = cast(c_int, switch (pick(r, 5)) {
        0 => 0,
        1 => V - 1 - pick(r, 20),
        2 => pick(r, V),
        else => pick(r, 200),
    });
    tess.numIndexes = cast(c_int, switch (pick(r, 6)) {
        0 => 0,
        1 => I - 3 - 3 * pick(r, 20),
        2 => 3 * pick(r, I / 3),
        else => 3 * pick(r, 400),
    });
}

/// How many of something: mostly few, at times all that fit and one more
fn amount(r: std.Random, max: usize) usize {
    return switch (pick(r, 12)) {
        0 => 0,
        1 => max,
        2 => max - 1,
        3 => max + 1,
        4, 5 => pick(r, max),
        else => pick(r, 60),
    };
}

// ---- random surfaces -------------------------------------------------------

var points: [V + 8]c.drawVert_t = undefined;
var poly_points: [V + 8]c.polyVert_t = undefined;
var indexes_buf: [I + 8]c_int = undefined;
var poly: c.srfPoly_t = undefined;
var tris: c.srfTriangles_t = undefined;
var flare: c.srfFlare_t = undefined;
var kind_only: c_int = 0;

fn drawVert(r: std.Random) c.drawVert_t {
    var v: c.drawVert_t = .{ .xyz = vec(r, 4000), .st = .{ num(r, 8), num(r, 8) }, .lightmap = .{ r.float(f32), r.float(f32) }, .normal = direction(r), .color = undefined };
    r.bytes(&v.color);
    return v;
}

fn lights(r: std.Random) [c.SMP_FRAMES]c_int {
    var bits: [c.SMP_FRAMES]c_int = undefined;
    for (&bits) |*x| x.* = if (r.boolean()) 0 else @bitCast(r.int(u32));
    return bits;
}

fn newPoly(r: std.Random, n: usize) *anyopaque {
    for (poly_points[0..n]) |*p| {
        p.* = .{ .xyz = vec(r, 4000), .st = .{ num(r, 4), num(r, 4) }, .modulate = undefined };
        r.bytes(&p.modulate);
    }
    poly = .{ .surfaceType = c.SF_POLY, .hShader = 0, .fogIndex = 0, .numVerts = cast(c_int, n), .verts = &poly_points };
    return &poly;
}

fn newTriangles(r: std.Random, verts: usize, indexes: usize) *anyopaque {
    for (points[0..verts]) |*p| p.* = drawVert(r);
    for (indexes_buf[0..indexes]) |*i| i.* = cast(c_int, pick(r, @max(verts, 1)));
    tris = std.mem.zeroes(c.srfTriangles_t);
    tris.surfaceType = c.SF_TRIANGLES;
    tris.dlightBits = lights(r);
    tris.numVerts = cast(c_int, verts);
    tris.verts = &points;
    tris.numIndexes = cast(c_int, indexes);
    tris.indexes = &indexes_buf;
    return &tris;
}

var face_buf: [@sizeOf(c.srfSurfaceFace_t) + (V + 8) * 32 + (I + 8) * 4]u8 align(16) = undefined;

fn newFace(r: std.Random, n: usize, indexes: usize) *anyopaque {
    const f: *c.srfSurfaceFace_t = @ptrCast(&face_buf);
    const ofs = @offsetOf(c.srfSurfaceFace_t, "points") + n * 32;
    f.surfaceType = c.SF_FACE;
    f.plane.normal = direction(r);
    f.dlightBits = lights(r);
    f.numPoints = cast(c_int, n);
    f.numIndices = cast(c_int, indexes);
    f.ofsIndices = cast(c_int, ofs);
    const p: [*][8]f32 = @ptrCast(&f.points);
    for (p[0..n]) |*v| {
        v.* = vec(r, 4000) ++ [5]f32{ num(r, 8), num(r, 8), r.float(f32), r.float(f32), 0 };
        v[7] = @bitCast(r.int(u32)); // the colour, at times a NaN that signals
    }
    const to: [*]c_int = @ptrCast(@alignCast(&face_buf[ofs]));
    for (to[0..indexes]) |*i| i.* = cast(c_int, pick(r, @max(n, 1)));
    return f;
}

const max_frames = 3;
var mesh_buf: [@sizeOf(c.md3Surface_t) + 8 + (V + 8) * (8 + 8 * max_frames) + (I + 8) * 4]u8 align(16) = undefined;

/// An MD3's surface, at times not aligned
fn newMesh(r: std.Random, n: usize, num_tris: usize) *anyopaque {
    const from = if (chance(r, 3)) pick(r, 8) else 0;
    const s: *align(1) c.md3Surface_t = @ptrCast(&mesh_buf[from]);
    s.* = std.mem.zeroes(c.md3Surface_t);
    s.ident = c.SF_MD3;
    s.numFrames = max_frames;
    s.numVerts = cast(c_int, n);
    s.numTriangles = cast(c_int, num_tris);
    s.ofsXyzNormals = @sizeOf(c.md3Surface_t);
    s.ofsSt = s.ofsXyzNormals + cast(c_int, n * 8 * max_frames);
    s.ofsTriangles = s.ofsSt + cast(c_int, n * 8);
    const base = mesh_buf[from..];
    r.bytes(base[cast(usize, s.ofsXyzNormals)..cast(usize, s.ofsSt)]);
    const st: [*]align(1) f32 = @ptrCast(&base[cast(usize, s.ofsSt)]);
    for (st[0 .. n * 2]) |*x| x.* = num(r, 4);
    const to: [*]align(1) c_int = @ptrCast(&base[cast(usize, s.ofsTriangles)]);
    for (to[0 .. num_tris * 3]) |*i| i.* = cast(c_int, pick(r, @max(n, 1)));
    entity.e.frame = cast(c_int, pick(r, max_frames));
    entity.e.oldframe = cast(c_int, pick(r, max_frames));
    entity.e.backlerp = switch (pick(r, 8)) {
        0 => 0,
        1 => 1,
        2 => 0.5,
        3 => -0.25,
        4 => 1.5,
        else => r.float(f32),
    };
    return s;
}

var grid_buf: [@sizeOf(c.srfGridMesh_t) + G * G * @sizeOf(c.drawVert_t)]u8 align(16) = undefined;
var grid_errors: [2][G]f32 = undefined;

fn newGrid(r: std.Random, w: usize, h: usize) *anyopaque {
    const g: *c.srfGridMesh_t = @ptrCast(&grid_buf);
    g.* = std.mem.zeroes(c.srfGridMesh_t);
    g.surfaceType = c.SF_GRID;
    g.dlightBits = lights(r);
    g.lodOrigin = vec(r, 4000);
    g.lodRadius = r.float(f32) * 500;
    g.width = cast(c_int, w);
    g.height = cast(c_int, h);
    const scale = ([_]f32{ 0, 1, 10, 100 })[pick(r, 4)];
    for (&grid_errors) |*t| for (t) |*x| {
        x.* = r.float(f32) * scale;
    };
    g.widthLodError = &grid_errors[0];
    g.heightLodError = &grid_errors[1];
    const v: [*]c.drawVert_t = @ptrCast(&g.verts);
    for (v[0 .. w * h]) |*p| p.* = drawVert(r);
    return g;
}

fn newEntity(r: std.Random, kind: c_uint) void {
    const e = &entity.e;
    e.reType = cast(c_uint, kind);
    const size = ([_]f32{ 10, 500, 8000 })[pick(r, 3)];
    e.origin = vec(r, size);
    e.oldorigin = if (chance(r, 12)) e.origin else vec(r, size);
    if (chance(r, 40)) e.origin[pick(r, 3)] = ([_]f32{ 1e30, std.math.nan(f32), std.math.inf(f32) })[pick(r, 3)];
    if (chance(r, 20)) e.origin = c.backEnd.viewParms.@"or".origin;
    e.radius = num(r, 200);
    e.rotation = num(r, 720);
    // where the number of rings isn't a number of rings, the C goes on for
    // a billion of them when the length of one is below 0
    if (!(@abs(e.origin[0]) < 1e6 and @abs(e.origin[1]) < 1e6 and @abs(e.origin[2]) < 1e6)) set(.rail_segment, 32);
}

const entity_kinds = [_]c_uint{ c.RT_SPRITE, c.RT_BEAM, c.RT_RAIL_CORE, c.RT_RAIL_RINGS, c.RT_LIGHTNING, c.RT_MODEL, c.RT_PORTALSURFACE, 77 };

fn random(r: std.Random) !void {
    setup(r);
    switch (pick(r, 10)) {
        0 => _ = try both(.{ .surface = .{ c.SF_POLY, newPoly(r, amount(r, V)) } }),
        1 => {
            const n = amount(r, V);
            _ = try both(.{ .surface = .{ c.SF_TRIANGLES, newTriangles(r, n, if (n == 0) 0 else 3 * amount(r, I / 3)) } });
        },
        2 => {
            const n = amount(r, V);
            _ = try both(.{ .surface = .{ c.SF_FACE, newFace(r, n, if (n == 0) 0 else amount(r, I)) } });
        },
        3 => {
            const n = amount(r, V);
            _ = try both(.{ .surface = .{ c.SF_MD3, newMesh(r, n, if (n == 0) 0 else amount(r, I / 3)) } });
        },
        4, 5 => {
            const small = r.boolean();
            const w = 2 + pick(r, if (small) 8 else G - 1);
            const h = 2 + pick(r, if (small) 8 else G - 1);
            const log = try both(.{ .surface = .{ c.SF_GRID, newGrid(r, w, h) } });
            try testing.expect(std.mem.find(u8, log, "hit") == null);
        },
        6, 7 => {
            newEntity(r, entity_kinds[pick(r, entity_kinds.len)]);
            _ = try both(.{ .surface = .{ c.SF_ENTITY, &kind_only } });
        },
        8 => {
            var v: [3][3]f32 = .{ vec(r, 4000), vec(r, 300), vec(r, 300) };
            const st: [4]f32 = .{ num(r, 1), num(r, 1), num(r, 1), num(r, 1) };
            // at times a colour of the batch, as autosprites give
            const color = if (r.boolean()) &entity.e.shaderRGBA else &tess.vertexColors[pick(r, V)];
            _ = try both(.{ .quad = .{ &v[0], &v[1], &v[2], color, if (r.boolean()) &st else null } });
        },
        else => {
            flare = .{ .surfaceType = c.SF_FLARE, .origin = vec(r, 9), .normal = vec(r, 1), .color = vec(r, 1) };
            const kinds = [_]c_int{ c.SF_BAD, c.SF_SKIP, c.SF_MD4, c.SF_FLARE, c.SF_NUM_SURFACE_TYPES - 1 };
            _ = try both(.{ .surface = .{ kinds[pick(r, kinds.len)], &flare } });
            const room = [_]c_int{ 0, 1, 4, 999, 1000, 1001 };
            _ = try both(.{ .overflow = .{ room[pick(r, room.len)], 6 * room[pick(r, room.len)] } });
        },
    }
}

// ---- tests -----------------------------------------------------------------

test "the structures are C's" {
    var got: [8]usize = undefined;
    u_sizes(&got);
    const want = [8]usize{
        @sizeOf(c.shaderCommands_t), @sizeOf(c.backEndState_t), @sizeOf(c.srfGridMesh_t), @sizeOf(c.srfSurfaceFace_t),
        @sizeOf(c.md3Surface_t),     @sizeOf(c.drawVert_t),     @sizeOf(c.refEntity_t),   c.SF_NUM_SURFACE_TYPES,
    };
    try testing.expectEqual(want, got);
}

test "every direction a model's normal can have, still and between frames" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    const n = 512;
    for (0..65536 / n) |part| {
        for ([_]f32{ 0, 0.3 }) |lerp| {
            setup(r);
            tess.numVertexes = 0;
            tess.numIndexes = 0;
            const s: *align(1) c.md3Surface_t = @ptrCast(newMesh(r, n, 10));
            const bytes: [*]u8 = @ptrCast(s);
            const v: [*]align(1) [4]u16 = @ptrCast(bytes + cast(usize, s.ofsXyzNormals));
            for (0..n) |i| v[i][3] = cast(u16, part * n + i);
            entity.e.frame = 0;
            entity.e.oldframe = 1;
            entity.e.backlerp = lerp;
            _ = try both(.{ .surface = .{ c.SF_MD3, s } });
            try testing.expectEqual(n, tess.numVertexes);
        }
    }
}

/// A pipe with `sides` sides, as an MD3's surface in two frames, around 20 units
fn newPipe(sides: usize) *align(1) c.md3Surface_t {
    var prng = std.Random.DefaultPrng.init(9);
    const n = sides * 2;
    const s: *align(1) c.md3Surface_t = @ptrCast(newMesh(prng.random(), n, sides * 2));
    const bytes: [*]u8 = @ptrCast(s);
    const v: [*]align(1) [4]i16 = @ptrCast(bytes + cast(usize, s.ofsXyzNormals));
    for (0..max_frames) |f| for (0..n) |i| {
        const turn = (i / 2) * 256 / sides;
        const at = std.math.tau * @as(f32, @floatFromInt(turn)) / 256;
        v[f * n + i] = .{ @trunc(@cos(at) * 1280), @trunc(@sin(at) * 1280), if (i & 1 != 0) 600 else 0, @bitCast(cast(u16, turn << 8 | 64)) };
    };
    const t: [*]align(1) [3]c_int = @ptrCast(bytes + cast(usize, s.ofsTriangles));
    for (0..sides) |i| {
        const a = cast(c_int, i * 2);
        const b = cast(c_int, (i + 1) % sides * 2);
        t[i * 2] = .{ a, b, b + 1 };
        t[i * 2 + 1] = .{ a, b + 1, a + 1 };
    }
    return s;
}

test "near models are rounder if that is on (r_smoothModels), and in several batches" {
    var prng = std.Random.DefaultPrng.init(10);
    const smooth = @import("smooth.zig");
    defer set(.smooth_models, 0);
    for ([_]usize{ 8, 16, 256 }) |sides| for ([_]f32{ 0, 1 }) |on| for ([_]f32{ 100, 5000 }) |distance| {
        setup(prng.random());
        smooth.forget();
        defer smooth.forget();
        set(.smooth_models, on);
        const s = newPipe(sides);
        entity.e.frame = 1;
        entity.e.oldframe = 0;
        entity.e.backlerp = 0.25;
        c.backEnd.@"or".viewOrigin = .{ distance, 0, 0 };
        c.backEnd.viewParms.projectionMatrix[0] = 1;
        c.tr.shadowShader = null;
        // after what is there
        const before = 7;
        tess.numVertexes = before;
        tess.numIndexes = 3;
        still.model_indexes = 5;
        _ = u_surface(0, c.SF_MD3, s);
        // as many as the model has, however many are drawn
        try testing.expectEqual(cast(c_int, 5 + 6 * sides), still.model_indexes);
        const rounder = on != 0 and distance < 400 and sides < 256; // of so many sides none bends to be seen
        const n = cast(usize, tess.numVertexes) - before;
        try testing.expectEqual(sides * if (rounder) @as(usize, 3) else 2, n);
        try testing.expectEqual(sides * if (rounder) @as(usize, 12) else 6, cast(usize, tess.numIndexes) - 3);
        for (tess.indexes[3..cast(usize, tess.numIndexes)]) |i| try testing.expect(before <= i and i < before + n);
        var widest: f32 = 0;
        const flat = 20 * @cos(std.math.pi / @as(f32, @floatFromInt(sides)));
        for (tess.xyz[before..][0..n], tess.normal[before..][0..n]) |p, normal| {
            const radius = @sqrt(p[0] * p[0] + p[1] * p[1]);
            widest = @max(widest, radius);
            // the new ones are further out than the middle of a side
            try testing.expect(flat + (if (rounder) (20 - flat) * 0.3 else -0.1) < radius);
            try testing.expectApproxEqAbs(1, normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2], 0.01);
            try testing.expect(0.99 * radius < p[0] * normal[0] + p[1] * normal[1]);
        }
        try testing.expect(widest < 20.1);
    };
}

test "every size of grid, in an empty batch and one nearly full" {
    var prng = std.Random.DefaultPrng.init(2);
    const r = prng.random();
    setup(r);
    _ = newGrid(r, G, G);
    const g: *c.srfGridMesh_t = @ptrCast(&grid_buf);
    @memset(&grid_errors[0], 0);
    @memset(&grid_errors[1], 0);
    set(.lod_error, 800);
    for (2..G + 1) |w| for (2..G + 1) |h| for ([_]c_int{ 0, 500, 990 }) |verts| {
        g.width = cast(c_int, w);
        g.height = cast(c_int, h);
        tess.numVertexes = verts;
        tess.numIndexes = 3;
        tess.indexes[I - 1] = 0;
        tess.xyz[V - 1][0] = 0;
        const log = try both(.{ .surface = .{ c.SF_GRID, g } });
        // none fills the last vertex, which ends the game
        try testing.expect(std.mem.find(u8, log, "hit") == null);
        try testing.expectEqual(0, tess.xyz[V - 1][0]);
    };
}

test "each entity, from every corner of its numbers" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (entity_kinds) |kind| {
        for (0..300) |_| {
            setup(r);
            newEntity(r, kind);
            const log = try both(.{ .surface = .{ c.SF_ENTITY, &kind_only } });
            switch (kind) {
                c.RT_MODEL, c.RT_PORTALSURFACE, 77 => try has(log, "lines 1"),
                c.RT_BEAM => if (entity.e.origin[0] != entity.e.oldorigin[0]) try has(log, "draw "),
                else => {},
            }
        }
    }
}

test "rails and lightning past a full batch draw it, and stay inside" {
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    for ([_]c_uint{ c.RT_RAIL_CORE, c.RT_LIGHTNING }) |kind| {
        setup(r);
        tess.numVertexes = 0;
        tess.numIndexes = 0;
        newEntity(r, kind);
        var flushed = false;
        for (0..600) |_| {
            const log = try both(.{ .surface = .{ c.SF_ENTITY, &kind_only } });
            if (std.mem.find(u8, log, "begin") != null) flushed = true;
            try testing.expect(tess.numVertexes < V and tess.numIndexes < I);
        }
        try testing.expect(flushed);
    }
}

test "a surface's lights are in every batch it is in, and in no other" {
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    for ([_]c_int{ c.SF_FACE, c.SF_TRIANGLES, c.SF_GRID }) |kind| for ([_]bool{ false, true }) |nearly_full| {
        setup(r);
        const surf = switch (kind) {
            c.SF_FACE => newFace(r, 40, 120),
            c.SF_TRIANGLES => newTriangles(r, 40, 120),
            else => newGrid(r, G, G), // several batches
        };
        const bits: *[c.SMP_FRAMES]c_int = switch (kind) {
            c.SF_FACE => &@as(*c.srfSurfaceFace_t, @ptrCast(@alignCast(surf))).dlightBits,
            c.SF_TRIANGLES => &tris.dlightBits,
            else => &@as(*c.srfGridMesh_t, @ptrCast(&grid_buf)).dlightBits,
        };
        bits.* = @splat(6);
        for (&grid_errors) |*t| @memset(t, 0);
        set(.lod_error, 800);
        // what is there before is lit by another light
        tess.numVertexes = if (nearly_full) V - 10 else 0;
        tess.numIndexes = if (nearly_full) 3 else 0;
        tess.dlightBits = if (nearly_full) 1 else 0;
        const log = try both(.{ .surface = .{ kind, surf } });
        var batches: usize = 0;
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "batch ")) {
            try has(line, if (nearly_full and batches == 0) " dlight 1 " else " dlight 6 ");
            batches += 1;
        };
        try testing.expectEqual(nearly_full or kind == c.SF_GRID, batches != 0);
        try testing.expectEqual(6, tess.dlightBits);
    };
}

test "more than a batch holds is refused" {
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    setup(r);
    try has(try both(.{ .surface = .{ c.SF_POLY, newPoly(r, V) } }), "verts > MAX (1000 > 1000)");
    try has(try both(.{ .surface = .{ c.SF_TRIANGLES, newTriangles(r, 3, I) } }), "indices > MAX (6000 > 6000)");
    try has(try both(.{ .surface = .{ c.SF_BAD, null } }), "Bad surface tesselated.");
}

test "triangles whose indexes are not in threes" {
    var prng = std.Random.DefaultPrng.init(6);
    const r = prng.random();
    for (0..6) |n| {
        setup(r);
        tess.numVertexes = 0;
        tess.numIndexes = 0;
        tess.indexes[n] = 12345;
        _ = u_surface(0, c.SF_TRIANGLES, newTriangles(r, 3, n));
        try testing.expectEqual(cast(c_int, n), tess.numIndexes);
        try testing.expectEqual(12345, tess.indexes[n]);
    }
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

test "random surfaces" {
    const times = try std.fmt.parseInt(usize, env("R_SURFACE_FUZZ") orelse "30000", 10);
    for (0..times) |seed| {
        var prng = std.Random.DefaultPrng.init(seed +% 1000);
        random(prng.random()) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }
}

test "speed" {
    if (env("R_SURFACE_BENCH") == null) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const Kind = enum { face, face4, triangles, mesh_still, mesh_lerp, grid, poly, sprite, rings, lightning };
    for (std.enums.values(Kind)) |kind| for ([_]c_int{ 0, 1 }) |normals| {
        setup(r);
        shader.needsNormal = cast(c_uint, normals);
        set(.rail_segment, 32);
        set(.rail_width, 16);
        set(.lod_error, 800);
        const call: struct { c_int, ?*anyopaque } = switch (kind) {
            .face => .{ c.SF_FACE, newFace(r, 40, 120) },
            .face4 => .{ c.SF_FACE, newFace(r, 4, 6) },
            .triangles => .{ c.SF_TRIANGLES, newTriangles(r, 200, 600) },
            .mesh_still, .mesh_lerp => .{ c.SF_MD3, newMesh(r, 200, 300) },
            .grid => .{ c.SF_GRID, newGrid(r, 9, 9) },
            .poly => .{ c.SF_POLY, newPoly(r, 4) },
            else => .{ c.SF_ENTITY, &kind_only },
        };
        @memset(&grid_errors[0], 0);
        @memset(&grid_errors[1], 0);
        entity.e.frame = 0;
        entity.e.oldframe = if (kind == .mesh_still) 0 else 1;
        entity.e.backlerp = 0.4;
        entity.e.reType = switch (kind) {
            .rings => c.RT_RAIL_RINGS,
            .lightning => c.RT_LIGHTNING,
            else => c.RT_SPRITE,
        };
        entity.e.origin = .{ 100, 200, 300 };
        entity.e.oldorigin = .{ 900, 700, 100 };
        entity.e.radius = 30;
        entity.e.rotation = 0;
        var best: [2]u64 = .{ std.math.maxInt(u64), std.math.maxInt(u64) };
        const times = 50000;
        for (0..14) |round| for (0..2) |k| {
            const ref = (round + k) & 1;
            const from = now();
            u_bench(cast(c_int, ref), call[0], call[1], times);
            best[ref] = @min(best[ref], now() - from);
        };
        std.debug.print("{s:<12} normals {d}  C {d:>8.1} ns   Zig {d:>8.1} ns   {d:.2}\n", .{
            @tagName(kind),                          normals,
            cast(f64, best[1]) / times,              cast(f64, best[0]) / times,
            cast(f64, best[0]) / cast(f64, best[1]),
        });
    };
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}
