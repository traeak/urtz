//! Marks on the map (marks.zig) and the shaders' noise (noise.zig) vs. the C
//! they replaced (code/renderer/tr_marks.c, tr_noise.c, through
//! test/r_marks_ref.c): from the same state, on random maps, both give the
//! same fragments to the last bit, leave the same state and write nothing
//! past what there is room for.
//!
//! R_MARKS_FUZZ=n: n random maps (20000).  R_MARKS_BENCH=1 times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const marks = @import("marks.zig");
const noise = @import("noise.zig");

const testing = std.testing;
const tr = &c.tr;
var sway: c.cvar_t = std.mem.zeroes(c.cvar_t);
export var r_plantSway: [*c]c.cvar_t = &sway;
const Vec3 = [3]f32;

extern fn ref_R_MarkFragments(num_points: c_int, points: [*c]const Vec3, projection: *const Vec3, max_points: c_int, point_buffer: [*c]f32, max_fragments: c_int, fragment_buffer: [*c]c.markFragment_t) c_int;
extern fn ref_chop(n: c_int, in: [*]const Vec3, out: [*]Vec3, normal: *const Vec3, dist: f32) c_int;
extern fn ref_R_NoiseInit() void;
extern fn ref_R_NoiseGet4f(x: f32, y: f32, z: f32, t: f32) f32;

// ---- the map ---------------------------------------------------------------

const max_nodes = 63;
const max_surfs = 100;
const max_list = 400;
const grid_side = 5;

const Face = extern struct {
    head: c.srfSurfaceFace_t,
    /// points[0] is in head
    points: [11][c.VERTEXSIZE]f32,
    /// and after them ones that no point has
    indexes: [40]c_int,
};
const Grid = extern struct {
    head: c.srfGridMesh_t,
    verts: [grid_side * grid_side]c.drawVert_t,
};

const Model = extern struct {
    head: c.srfTriangles_t,
    verts: [8]c.drawVert_t,
    /// and after them ones that no vertex has
    indexes: [32]c_int,
};

var world: c.world_t = undefined;
var nodes: [max_nodes]c.mnode_t = undefined;
var planes: [max_nodes]c.cplane_t = undefined;
var surfs: [max_surfs]c.msurface_t = undefined;
var faces: [max_surfs]Face = undefined;
var grids: [max_surfs]Grid = undefined;
var models: [max_surfs]Model = undefined;
var flare: c.surfaceType_t = c.SF_FLARE;
var list: [max_list][*c]c.msurface_t = undefined;
var shaders: [8]c.shader_t = undefined;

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

fn wild(r: std.Random) f32 {
    return ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, 1e9 })[pick(r, 6)];
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn unit(v: Vec3) Vec3 {
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) + 1e-9;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn direction(r: std.Random) Vec3 {
    if (chance(r, 3)) {
        var v: Vec3 = @splat(0);
        v[pick(r, 3)] = if (r.boolean()) 1 else -1;
        return v;
    }
    return unit(.{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) });
}

/// Two directions across this one
fn across(n: Vec3) [2]Vec3 {
    const a = unit(cross(n, if (@abs(n[0]) < 0.7) .{ 1, 0, 0 } else .{ 0, 1, 0 }));
    return .{ a, cross(n, a) };
}

fn on(at: Vec3, axes: [2]Vec3, x: f32, y: f32) Vec3 {
    var v: Vec3 = undefined;
    for (&v, at, axes[0], axes[1]) |*o, p, a, b| o.* = p + a * x + b * y;
    return v;
}

fn newPlane(normal: Vec3, dist: f32) c.cplane_t {
    var p = std.mem.zeroes(c.cplane_t);
    p.normal = normal;
    p.dist = dist;
    p.type = 3;
    for (normal, 0..) |x, i| if (x == 1) {
        p.type = cast(u8, i);
    };
    c.SetPlaneSignbits(&p);
    return p;
}

/// Where most of the map is, so that there is something to hit
var centre: Vec3 = undefined;
var facing: Vec3 = undefined;

fn makeFace(r: std.Random, f: *Face) void {
    f.* = std.mem.zeroes(Face);
    const h = &f.head;
    const normal = if (chance(r, 3)) direction(r) else facing;
    const axes = across(normal);
    const at = on(centre, axes, num(r, 100), num(r, 100));
    h.surfaceType = c.SF_FACE;
    h.plane = newPlane(normal, at[0] * normal[0] + at[1] * normal[1] + at[2] * normal[2]);
    const n = 3 + pick(r, 6);
    h.numPoints = cast(c_int, n);
    const points: [*][c.VERTEXSIZE]f32 = @ptrCast(&h.points);
    const size = ([_]f32{ 10, 60, 400, 4000 })[pick(r, 4)];
    const sizes = [2]f32{ size, size * (0.2 + r.float(f32)) };
    for (points[0..n], 0..) |*p, i| {
        const a = std.math.tau * cast(f32, i) / cast(f32, n);
        p[0..3].* = on(at, axes, @cos(a) * sizes[0], @sin(a) * sizes[1]);
        if (chance(r, 2000)) p[pick(r, 3)] = wild(r);
    }
    for (points[n..12]) |*p| @memset(p, 7e6);
    // a fan, sometimes with an index or two more
    h.ofsIndices = cast(c_int, @intFromPtr(&f.indexes) - @intFromPtr(f));
    @memset(&f.indexes, 11);
    for (0..n - 2) |i| f.indexes[i * 3 ..][0..3].* = .{ 0, cast(c_int, i + 1), cast(c_int, i + 2) };
    h.numIndices = cast(c_int, (n - 2) * 3);
    if (chance(r, 10)) h.numIndices -= cast(c_int, pick(r, 3));
}

fn makeGrid(r: std.Random, g: *Grid) void {
    g.* = std.mem.zeroes(Grid);
    const h = &g.head;
    h.surfaceType = c.SF_GRID;
    h.width = cast(c_int, 1 + pick(r, grid_side));
    h.height = cast(c_int, 1 + pick(r, grid_side));
    const axes = across(facing);
    const at = on(centre, axes, num(r, 100), num(r, 100));
    const size = ([_]f32{ 10, 60, 400 })[pick(r, 3)];
    const verts: [*]c.drawVert_t = @ptrCast(&h.verts);
    for (0..cast(usize, h.width * h.height)) |i| {
        const x = cast(f32, i % cast(usize, h.width));
        const y = cast(f32, i / cast(usize, h.width));
        const v = &verts[i];
        v.xyz = on(at, axes, (x - 2) * size, (y - 2) * size);
        const up = num(r, size);
        for (&v.xyz, facing) |*o, n| o.* += n * up;
        v.normal = direction(r);
        if (chance(r, 3000)) v.normal[pick(r, 3)] = wild(r);
        if (chance(r, 3000)) v.xyz[pick(r, 3)] = wild(r);
    }
    h.meshBounds = boundsOf(verts[0..cast(usize, h.width * h.height)]);
}

fn boundsOf(verts: []const c.drawVert_t) [2]Vec3 {
    var b: [2]Vec3 = undefined;
    c.ClearBounds(&b[0], &b[1]);
    for (verts) |*v| c.AddPointToBounds(&v.xyz, &b[0], &b[1]);
    return b;
}

fn makeModel(r: std.Random, m: *Model) void {
    m.* = std.mem.zeroes(Model);
    const axes = across(if (chance(r, 3)) direction(r) else facing);
    const at = on(centre, axes, num(r, 100), num(r, 100));
    const size = ([_]f32{ 4, 30, 200 })[pick(r, 3)];
    const n = 3 + pick(r, 6);
    for (m.verts[0..n]) |*v| {
        v.xyz = on(at, axes, num(r, size), num(r, size));
        for (&v.xyz, facing) |*o, f| o.* += f * num(r, size / 4);
        v.normal = direction(r);
        if (chance(r, 3000)) v.xyz[pick(r, 3)] = wild(r);
    }
    for (m.verts[n..]) |*v| v.xyz = @splat(7e6);
    @memset(&m.indexes, 7);
    for (m.indexes[0..30]) |*i| i.* = cast(c_int, pick(r, n));
    m.head = .{ .surfaceType = c.SF_TRIANGLES, .bounds = boundsOf(m.verts[0..n]), .numIndexes = cast(c_int, pick(r, 31)), .indexes = &m.indexes, .numVerts = cast(c_int, n), .verts = &m.verts };
}

fn setup(r: std.Random) void {
    centre = vec(r, 1000);
    facing = direction(r);
    world = std.mem.zeroes(c.world_t);
    world.nodes = &nodes;
    tr.world = &world;
    tr.viewCount = 7;
    for (&shaders) |*s| s.* = std.mem.zeroes(c.shader_t);
    shaders[1].surfaceFlags = c.SURF_NOIMPACT;
    shaders[2].surfaceFlags = c.SURF_NOMARKS;
    shaders[3].contentFlags = c.CONTENTS_FOG;
    shaders[4].surfaceFlags = c.SURF_SLICK;
    for (&shaders) |*s| s.sort = c.SS_OPAQUE;
    shaders[5].sort = c.SS_SEE_THROUGH;
    shaders[6].numDeforms = 1;
    shaders[7].sort = c.SS_BLEND0;
    const used = 1 + pick(r, max_surfs);
    for (surfs[0..used], faces[0..used], grids[0..used], models[0..used]) |*s, *f, *g, *m| {
        s.* = .{ .viewCount = cast(c_int, pick(r, 9)), .shader = &shaders[if (chance(r, 4)) pick(r, 8) else 0], .fogIndex = 0, .data = undefined };
        switch (pick(r, 9)) {
            0 => s.data = &flare,
            8 => {
                makeModel(r, m);
                s.data = &m.head.surfaceType;
            },
            1, 2 => {
                makeGrid(r, g);
                s.data = &g.head.surfaceType;
            },
            else => {
                makeFace(r, f);
                s.data = &f.head.surfaceType;
            },
        }
    }
    for (&list) |*l| l.* = &surfs[pick(r, used)];
    const inner = pick(r, 12);
    for (nodes[0 .. inner * 2 + 1], 0..) |*n, i| {
        n.* = std.mem.zeroes(c.mnode_t);
        if (i < inner) {
            const normal = direction(r);
            const at = on(centre, across(normal), 0, 0);
            planes[i] = newPlane(normal, at[0] * normal[0] + at[1] * normal[1] + at[2] * normal[2] + num(r, 60));
            n.contents = c.CONTENTS_NODE;
            n.plane = &planes[i];
            n.children = .{ &nodes[i * 2 + 1], &nodes[i * 2 + 2] };
        } else {
            const first = pick(r, max_list - 130);
            n.firstmarksurface = &list[first];
            n.nummarksurfaces = cast(c_int, pick(r, if (chance(r, 3)) 130 else 20));
        }
    }
}

// ---- both sides ------------------------------------------------------------

const Mark = struct {
    points: [80]Vec3,
    num_points: c_int,
    projection: Vec3,
    max_points: c_int,
    max_fragments: c_int,
};

const guard = 0x5a;
const Out = extern struct {
    points: [600]Vec3,
    fragments: [200]c.markFragment_t,
    seen: [max_surfs]c_int,
    view_count: c_int,
    fragments_made: c_int,
};
var outs: [2]Out = undefined;
var counts: [max_surfs]c_int = undefined;

fn run(ref: bool, m: *const Mark, out: *Out) void {
    @memset(std.mem.asBytes(out), guard);
    const f = if (ref) &ref_R_MarkFragments else &marks.R_MarkFragments;
    out.fragments_made = f(m.num_points, &m.points, &m.projection, m.max_points, @ptrCast(&out.points), m.max_fragments, &out.fragments);
    for (&out.seen, surfs) |*o, s| o.* = s.viewCount;
    out.view_count = tr.viewCount;
}

fn isNan(x: u32) bool {
    return 0x7f800000 < x & 0x7fffffff;
}

/// How many fragments
fn both(m: *const Mark) !usize {
    const was = tr.viewCount;
    for (&counts, surfs) |*n, s| n.* = s.viewCount;
    run(true, m, &outs[1]);
    tr.viewCount = was;
    for (counts, &surfs) |n, *s| s.viewCount = n;
    run(false, m, &outs[0]);
    const x: *const [@sizeOf(Out) / 4]u32 = @ptrCast(&outs[1]);
    const y: *const [@sizeOf(Out) / 4]u32 = @ptrCast(&outs[0]);
    for (x, y, 0..) |p, q, i| if (p != q and !(isNan(p) and isNan(q))) {
        std.debug.print("word {d}: C {x} ({d}), Zig {x} ({d}); fragments {d} and {d}\n", .{ i, p, @as(f32, @bitCast(p)), q, @as(f32, @bitCast(q)), outs[1].fragments_made, outs[0].fragments_made });
        return error.Different;
    };
    // nothing past the room there was
    const out = &outs[0];
    for (std.mem.sliceAsBytes(out.points[cast(usize, @max(m.max_points, 0))..])) |b| try testing.expectEqual(guard, b);
    for (std.mem.sliceAsBytes(out.fragments[cast(usize, @max(m.max_fragments, 0))..])) |b| try testing.expectEqual(guard, b);
    const n = cast(usize, out.fragments_made);
    var next: c_int = 0;
    for (out.fragments[0..n]) |f| {
        try testing.expectEqual(next, f.firstPoint);
        try testing.expect(3 <= f.numPoints);
        next += f.numPoints;
    }
    return n;
}

fn randomMark(r: std.Random) Mark {
    var m: Mark = undefined;
    const dir = if (chance(r, 4)) direction(r) else facing;
    const axes = across(dir);
    const at = on(centre, axes, num(r, 100), num(r, 100));
    const many = chance(r, 12);
    const n: usize = if (many) 40 + pick(r, 41) else switch (pick(r, 6)) {
        0 => 1 + pick(r, 8),
        else => 4,
    };
    const size = if (many) 300 + 3000 * r.float(f32) else ([_]f32{ 2, 16, 64, 300 })[pick(r, 4)];
    const turn = r.float(f32) * std.math.tau;
    // the way around that the game's go; nothing is inside the other way
    const way: f32 = if (chance(r, 20)) std.math.tau else -std.math.tau;
    for (&m.points, 0..) |*p, i| {
        const a = turn + way * cast(f32, i) / cast(f32, @min(n, 64));
        p.* = on(at, axes, @cos(a) * size, @sin(a) * size);
        if (chance(r, 4000)) p[pick(r, 3)] = wild(r);
        if (chance(r, 1000)) p.* = vec(r, 2000);
    }
    m.num_points = cast(c_int, n);
    if (chance(r, 40)) m.num_points = -cast(c_int, pick(r, 5));
    const depth: f32 = if (chance(r, 3)) num(r, 60) else 20;
    for (&m.projection, dir) |*o, d| o.* = d * -depth;
    m.max_points = cast(c_int, if (chance(r, 3)) pick(r, 60) else 384);
    m.max_fragments = cast(c_int, if (chance(r, 3)) pick(r, 6) else 128);
    if (chance(r, 60)) m.max_points = -3;
    if (chance(r, 60)) m.max_fragments = -3;
    return m;
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

// ---- tests -----------------------------------------------------------------

test "random maps" {
    const times = try std.fmt.parseInt(usize, env("R_MARKS_FUZZ") orelse "20000", 10);
    var fragments: usize = 0;
    var hits: usize = 0;
    var full: usize = 0;
    var most: usize = 0;
    var seed: usize = 0;
    while (seed < times) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        errdefer std.debug.print("seed {d}\n", .{seed});
        setup(r);
        for (0..6) |_| {
            const m = randomMark(r);
            const n = try both(&m);
            fragments += n;
            hits += @intFromBool(0 < n);
            full += @intFromBool(0 < n and cast(c_int, n) == m.max_fragments);
            for (outs[0].fragments[0..n]) |f| most = @max(most, cast(usize, f.numPoints));
        }
    }
    if (env("R_MARKS_FUZZ") != null) std.debug.print("{d} maps: {d} marks of {d} hit, {d} fragments, {d} times no more room, most corners {d}\n", .{ times, hits, times * 6, fragments, full, most });
    try testing.expect(times < hits);
    try testing.expect(times / 20 < full);
    try testing.expect(20 < most);
}

/// One wall of one triangle, and a mark in its middle
fn plain() Mark {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    setup(r);
    facing = .{ 0, 0, 1 };
    centre = .{ 0, 0, 0 };
    makeFace(r, &faces[0]);
    const h = &faces[0].head;
    h.plane = newPlane(facing, 0);
    h.numPoints = 3;
    h.numIndices = 3;
    const points: [*][c.VERTEXSIZE]f32 = @ptrCast(&h.points);
    points[0][0..3].* = .{ -100, -100, 0 };
    points[1][0..3].* = .{ 0, 100, 0 };
    points[2][0..3].* = .{ 100, -100, 0 };
    faces[0].indexes[0..3].* = .{ 0, 1, 2 };
    surfs[0] = .{ .viewCount = 0, .shader = &shaders[0], .fogIndex = 0, .data = &h.surfaceType };
    list[0] = &surfs[0];
    nodes[0] = std.mem.zeroes(c.mnode_t);
    nodes[0].firstmarksurface = &list[0];
    nodes[0].nummarksurfaces = 1;
    var m: Mark = undefined;
    m.points[0..4].* = .{ .{ -8, -8, 0 }, .{ -8, 8, 0 }, .{ 8, 8, 0 }, .{ 8, -8, 0 } };
    m.num_points = 4;
    m.projection = .{ 0, 0, -20 };
    m.max_points = 384;
    m.max_fragments = 128;
    return m;
}

test "a mark on a wall is the mark" {
    const m = plain();
    try testing.expectEqual(1, try both(&m));
    try testing.expectEqual(4, outs[0].fragments[0].numPoints);
    for (outs[0].points[0..4]) |p| {
        try testing.expectEqual(0, p[2]);
        try testing.expect(@abs(@abs(p[0]) - 8) < 0.01 and @abs(@abs(p[1]) - 8) < 0.01);
    }
}

test "no points, no room or no map: no marks" {
    // The C read a point that isn't there, wrote before its planes, wrote
    // fragments without end, or crashed.
    var m = plain();
    for ([_]c_int{ 0, -1, -64, std.math.minInt(c_int) }) |n| {
        m.num_points = n;
        try testing.expectEqual(0, try both(&m));
    }
    m.num_points = 4;
    for ([_]c_int{ 0, -1, std.math.minInt(c_int) }) |n| {
        m.max_fragments = n;
        try testing.expectEqual(0, try both(&m));
    }
    m.max_fragments = 128;
    for ([_]c_int{ 0, -1, 3 }) |n| {
        m.max_points = n;
        try testing.expectEqual(0, try both(&m));
    }
    m.max_points = 384;
    tr.world = null;
    try testing.expectEqual(0, try both(&m));
}

test "a face's indexes that make no whole triangle are not read" {
    const m = plain();
    // more of them would be a second triangle, in the same place
    faces[0].indexes[3..6].* = .{ 0, 1, 2 };
    for ([_]c_int{ 0, 1, 2, 3, 4, 5, 6 }, [_]usize{ 0, 0, 0, 1, 1, 1, 2 }) |n, want| {
        faces[0].head.numIndices = n;
        try testing.expectEqual(want, try both(&m));
    }
}

test "a curve just at the limits of how it may face" {
    // The limits are doubles, and the nearest floats are on either side
    var m = plain();
    const g = &grids[0];
    g.* = std.mem.zeroes(Grid);
    g.head.surfaceType = c.SF_GRID;
    g.head.width = 2;
    g.head.height = 2;
    const verts: [*]c.drawVert_t = @ptrCast(&g.head.verts);
    for ([_]Vec3{ .{ -100, -100, 0 }, .{ 100, -100, 0 }, .{ -100, 100, 0 }, .{ 100, 100, 0 } }, 0..) |p, i| verts[i].xyz = p;
    surfs[0].data = &g.head.surfaceType;
    var up: Vec3 = .{ 0, 0, 40000 };
    c.VectorNormalizeFast(&up);
    for ([_]f32{ -0.1, -0.05 }) |limit| {
        var at_limit: usize = 0;
        for (0..100000) |i| {
            // a direction near the limit, a little further each time
            const x = 20 + cast(f32, i) * 1e-5;
            const down = limit / up[2];
            m.projection = .{ x, 0, x * down / @sqrt(1 - down * down) };
            var dir: Vec3 = undefined;
            _ = c.VectorNormalize2(&m.projection, &dir);
            if (up[2] * dir[2] != limit) continue;
            at_limit += 1;
            _ = try both(&m);
            if (at_limit == 20) break;
        }
        try testing.expect(0 < at_limit);
    }
}

test "no more surfaces than there is room for" {
    const m = plain();
    for (surfs[1..80], faces[1..80], list[1..80]) |*s, *f, *l| {
        f.* = faces[0];
        s.* = surfs[0];
        s.data = &f.head.surfaceType;
        l.* = s;
    }
    nodes[0].nummarksurfaces = 80;
    // (64 before)
    try testing.expectEqual(80, try both(&m));

    const S = struct {
        var many: [1100]c.msurface_t = undefined;
        var in_leaf: [1100][*c]c.msurface_t = undefined;
        var points: [6000]Vec3 = undefined;
        var fragments: [1200]c.markFragment_t = undefined;
    };
    for (&S.many, &S.in_leaf) |*s, *l| {
        s.* = surfs[0];
        l.* = s;
    }
    nodes[0].firstmarksurface = &S.in_leaf;
    nodes[0].nummarksurfaces = S.in_leaf.len;
    for ([_]*const @TypeOf(ref_R_MarkFragments){ &ref_R_MarkFragments, &marks.R_MarkFragments }) |f| {
        for (&S.many) |*s| s.viewCount = 0;
        tr.viewCount = 7;
        try testing.expectEqual(1024, f(4, &m.points, &m.projection, S.points.len, @ptrCast(&S.points), S.fragments.len, &S.fragments));
    }
}

test "a mark on a model of the map" {
    var m = plain();
    const s = &models[0];
    s.* = std.mem.zeroes(Model);
    for (s.verts[0..3], [_]Vec3{ .{ -100, -100, 0 }, .{ 0, 100, 0 }, .{ 100, -100, 0 } }) |*v, p| v.xyz = p;
    s.indexes[0..6].* = .{ 0, 1, 2, 0, 2, 1 }; // the other is its back
    s.head = .{ .surfaceType = c.SF_TRIANGLES, .bounds = boundsOf(s.verts[0..3]), .numIndexes = 6, .indexes = &s.indexes, .numVerts = 3, .verts = &s.verts };
    surfs[0].data = &s.head.surfaceType;
    try testing.expectEqual(1, try both(&m));
    try testing.expectEqual(4, outs[0].fragments[0].numPoints);
    // not on a leaf or grate, nor on what moves
    for ([_]usize{ 5, 6, 7 }) |i| {
        surfs[0].shader = &shaders[i];
        try testing.expectEqual(0, try both(&m));
    }
    surfs[0].shader = &shaders[0];
    for (m.points[0..4]) |*p| p[0] += 300;
    try testing.expectEqual(0, try both(&m));
}

test "what is left out by its bounds would have had no mark" {
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    var fewer: usize = 0;
    var hits: usize = 0;
    for (0..3000) |_| {
        setup(r);
        for (&surfs) |*s| s.viewCount = 0; // none is seen already
        const m = randomMark(r);
        const n = try both(&m);
        hits += @intFromBool(0 < n);
        const with = outs[0];
        for (&grids) |*g| g.head.meshBounds = .{ @splat(-1e38), @splat(1e38) };
        for (&models) |*s| s.head.bounds = .{ @splat(-1e38), @splat(1e38) };
        try testing.expectEqual(n, try both(&m));
        for (with.seen, outs[0].seen) |a, b| fewer += @intFromBool(a != b);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&with.fragments), std.mem.asBytes(&outs[0].fragments));
        try testing.expectEqualSlices(u8, std.mem.asBytes(&with.points), std.mem.asBytes(&outs[0].points));
    }
    try testing.expect(500 < hits);
}

test "none on plants that sway" {
    var prng = std.Random.DefaultPrng.init(10);
    const r = prng.random();
    defer sway.value = 0;
    var fewer: usize = 0;
    for (0..3000) |_| {
        setup(r);
        const m = randomMark(r);
        const before = surfs;
        shaders[0].isPlant = 1;
        sway.value = 0;
        const still = alone(&m);
        surfs = before;
        sway.value = 1;
        const swaying = alone(&m);
        surfs = before;
        shaders[0].isPlant = 0;
        shaders[0].surfaceFlags = c.SURF_NOMARKS;
        try testing.expectEqual(alone(&m), swaying);
        fewer += @intFromBool(swaying < still);
    }
    try testing.expect(20 < fewer);
}

fn alone(m: *const Mark) c_int {
    const out = &outs[0];
    return marks.R_MarkFragments(m.num_points, &m.points, &m.projection, m.max_points, @ptrCast(&out.points), m.max_fragments, &out.fragments);
}

test "cutting any polygon, convex or not" {
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    var refused: usize = 0;
    var most: usize = 0;
    for (0..200000) |_| {
        const Room = extern struct { points: [64]Vec3, after: [4]Vec3 };
        var room: Room = undefined;
        @memset(std.mem.asBytes(&room), guard);
        var in: marks.Polygon = .{ .n = 1 + pick(r, 64) };
        var out: marks.Polygon = .{};
        const zigzag = chance(r, 3);
        for (in.points[0..in.n], 0..) |*p, i| {
            p.* = vec(r, 10);
            if (zigzag) p[2] = if (i % 2 == 0) 5 else -5;
            if (chance(r, 500)) p[pick(r, 3)] = wild(r);
        }
        const normal: Vec3 = if (zigzag) .{ 0, 0, 1 } else direction(r);
        const dist = if (zigzag) 0 else num(r, 5);
        const n = cast(usize, ref_chop(cast(c_int, in.n), &in.points, &room.points, &normal, dist));
        marks.chop(&in, &out, normal, dist);
        try testing.expectEqual(n, out.n);
        for (std.mem.sliceAsBytes(&room.after)) |b| try testing.expectEqual(guard, b);
        for (room.points[0..n], out.points[0..n]) |a, b| for (a, b) |x, y| {
            const p: u32 = @bitCast(x);
            const q: u32 = @bitCast(y);
            try testing.expect(p == q or (isNan(p) and isNan(q)));
        };
        most = @max(most, n);
        refused += @intFromBool(zigzag and n == 0 and 43 < in.n and in.n < 62);
    }
    try testing.expectEqual(64, most);
    try testing.expect(1000 < refused);
}

test "noise" {
    ref_R_NoiseInit();
    noise.R_NoiseInit();
    var prng = std.Random.DefaultPrng.init(6);
    const r = prng.random();
    var low: f32 = 1;
    var high: f32 = -1;
    for (0..300000) |_| {
        var v: [4]f32 = undefined;
        const size = ([_]f32{ 3, 300, 1e5, 2e9 })[pick(r, 4)];
        for (&v) |*x| x.* = num(r, size);
        const want = ref_R_NoiseGet4f(v[0], v[1], v[2], v[3]);
        const got = noise.R_NoiseGet4f(v[0], v[1], v[2], v[3]);
        try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
        low = @min(low, got);
        high = @max(high, got);
    }
    try testing.expect(low < -0.8 and 0.8 < high);
    // every value there is
    for (0..256) |x| for (0..256) |y| {
        const want = ref_R_NoiseGet4f(cast(f32, x), cast(f32, y), 3, 4);
        try testing.expectEqual(want, noise.R_NoiseGet4f(cast(f32, x), cast(f32, y), 3, 4));
    };
}

test "noise of what doesn't fit an int (not defined in C)" {
    noise.R_NoiseInit();
    for ([_]f32{ 1e30, -1e30, 2147483648, -2147483648, std.math.inf(f32), std.math.nan(f32) }) |x| {
        for (0..4) |i| {
            var v: [4]f32 = @splat(0.5);
            v[i] = x;
            std.mem.doNotOptimizeAway(noise.R_NoiseGet4f(v[0], v[1], v[2], v[3]));
        }
    }
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}

test "speed" {
    if (env("R_MARKS_BENCH") == null) return error.SkipZigTest;
    ref_R_NoiseInit();
    noise.R_NoiseInit();
    var best: [2][2]u64 = @splat(@splat(std.math.maxInt(u64)));
    for (0..14) |round| for (0..2) |k| {
        const ref = (round + k) & 1;
        var spent: u64 = 0;
        for (0..200) |seed| {
            var prng = std.Random.DefaultPrng.init(seed);
            const r = prng.random();
            setup(r);
            var ms: [10]Mark = undefined;
            for (&ms) |*m| m.* = randomMark(r);
            const f = if (ref == 1) &ref_R_MarkFragments else &marks.R_MarkFragments;
            const out = &outs[ref];
            const from = now();
            for (0..5) |_| for (&ms) |*m| {
                _ = f(m.num_points, &m.points, &m.projection, m.max_points, @ptrCast(&out.points), m.max_fragments, &out.fragments);
            };
            spent += now() - from;
        }
        best[0][ref] = @min(best[0][ref], spent / 10000);
        const get = if (ref == 1) &ref_R_NoiseGet4f else &noise.R_NoiseGet4f;
        const from = now();
        var x: f32 = 0;
        for (0..100000) |_| {
            std.mem.doNotOptimizeAway(get(x, 1.5, 2.5, x));
            x += 0.37;
        }
        best[1][ref] = @min(best[1][ref], (now() - from) / 100000);
    };
    for (best, [_][]const u8{ "marks", "noise" }) |b, name| std.debug.print("{s}: C {d} ns, Zig {d} ns\n", .{ name, b[1], b[0] });
}
