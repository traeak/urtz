//! Differential test: the Zig collision map loader (load.zig), queries
//! (query.zig), traces (boxtrace.zig) and curved surfaces (patchcollide.zig)
//! against code/qcommon/cm_load.c, cm_test.c, cm_trace.c, cm_patch.c and
//! cm_polylib.c (test/cm_ref.c).
//!
//! Generated maps (axial and slanted brushes, a random BSP tree over them,
//! areas, clusters with and without visibility data, patches, inline
//! models) load both ways: the structures must match (pointers as indexes)
//! and so must thousands of random traces, point and leaf queries, PVS
//! rows, area bits and brushes in a box, before and after area portals
//! open, and with cm_noAreas set.  Maps cm_load.c
//! refused must be refused with its message.  Damaged maps (which
//! cm_load.c read out of bounds) go through the Zig loader alone: each one
//! it accepts must pass an invariant check of every index the collision
//! code follows, and survive the queries.
//!
//! BSP_CORPUS=dir also loads every .bsp in dir/*.pk3 both ways.
const std = @import("std");
const cast = @import("cast").cast;
const bsp = @import("bsp");
const load = @import("load.zig");
const query = @import("query.zig");
const boxtrace = @import("boxtrace.zig");
const near = @import("near.zig");
const patchcollide = @import("patchcollide.zig");

comptime {
    _ = patchcollide;
}
const pk3 = @import("pk3");

const testing = std.testing;
const gpa = testing.allocator;

extern fn cm_reset() void;
extern fn cm_try_load(ref: c_int, name: [*:0]const u8, data: [*]const u8, len: c_int, clientload: c_int, checksum: *c_int) c_int;
extern fn cm_error() [*:0]const u8;
extern fn cm_compare() ?[*:0]const u8;
extern fn cm_compare_queries(seed: c_uint, n: c_int, both: c_int) ?[*:0]const u8;
extern fn cm_adjust_portal(a1: c_int, a2: c_int, open: c_int) ?[*:0]const u8;
extern fn cm_check_patches() ?[*:0]const u8;
extern fn cm_set_no_areas(on: c_int) void;
extern fn cm_set_no_curves(on: c_int) void;
extern const cm_trace_layout: [11]c_int;
extern fn ref_CM_TraceThroughBrush(tw: *boxtrace.TraceWork, brush: *const load.Brush) void;
extern fn ref_CM_TestBoxInBrush(tw: *boxtrace.TraceWork, brush: *const load.Brush) void;
extern fn ref_CM_TraceThroughSphere(tw: *boxtrace.TraceWork, origin: *const [3]f32, radius: f32, start: *const [3]f32, end: *const [3]f32) void;
extern fn ref_CM_TraceThroughVerticalCylinder(tw: *boxtrace.TraceWork, origin: *const [3]f32, radius: f32, halfheight: f32, start: *const [3]f32, end: *const [3]f32) void;
extern fn ref_CM_DistanceFromLineSquared(p: *const [3]f32, lp1: *const [3]f32, lp2: *const [3]f32, dir: *const [3]f32) f32;
extern fn ref_SquareRootFloat(number: f32) f32;
extern fn VectorNormalize(v: *[3]f32) f32;
extern const cm_layout: [25]c_int;
extern const cm_query_layout: [7]c_int;
extern fn ref_CM_BoundsIntersect(mins: *const [3]f32, maxs: *const [3]f32, mins2: *const [3]f32, maxs2: *const [3]f32) c_int;
extern fn ref_CM_BoundsIntersectPoint(mins: *const [3]f32, maxs: *const [3]f32, point: *const [3]f32) c_int;
extern var ref_cm: load.ClipMap;

const cm = &load.cm;

test "layout of cm_local.h" {
    const C = load.ClipMap;
    const want = [_]usize{
        @sizeOf(C),                          @offsetOf(C, "numShaders"),  @offsetOf(C, "shaders"),     @offsetOf(C, "planes"),
        @offsetOf(C, "cmodels"),             @offsetOf(C, "numClusters"), @offsetOf(C, "visibility"),  @offsetOf(C, "vised"),
        @offsetOf(C, "entityString"),        @offsetOf(C, "areaPortals"), @offsetOf(C, "surfaces"),    @offsetOf(C, "floodvalid"),
        @offsetOf(C, "checkcount"),          @sizeOf(load.Plane),         @sizeOf(load.Node),          @sizeOf(load.Leaf),
        @sizeOf(load.Model),                 @sizeOf(load.BrushSide),     @sizeOf(load.Brush),         @offsetOf(load.Brush, "sides"),
        @offsetOf(load.Brush, "checkcount"), @sizeOf(load.Patch),         @offsetOf(load.Patch, "pc"), @sizeOf(load.Area),
        @sizeOf(bsp.Shader),
    };
    for (want, cm_layout, 0..) |w, c, i| {
        errdefer std.debug.print("layout entry {d}\n", .{i});
        try testing.expectEqual(w, cast(usize, c));
    }
}

comptime {
    _ = query;
    _ = boxtrace;
}

test "layout of traceWork_t, trace_t and sphere_t" {
    const W = boxtrace.TraceWork;
    const T = boxtrace.Trace;
    const want = [_]usize{
        @sizeOf(W),              @offsetOf(W, "offsets"),   @offsetOf(W, "maxOffset"), @offsetOf(W, "modelOrigin"),
        @offsetOf(W, "isPoint"), @offsetOf(W, "trace"),     @offsetOf(W, "sphere"),    @sizeOf(T),
        @offsetOf(T, "plane"),   @offsetOf(T, "entityNum"), @sizeOf(boxtrace.Sphere),
    };
    for (want, cm_trace_layout, 0..) |w, c, i| {
        errdefer std.debug.print("layout entry {d}\n", .{i});
        try testing.expectEqual(w, cast(usize, c));
    }
}

test "layout of leafList_t and cvar_t" {
    const L = query.LeafList;
    const want = [_]usize{
        @sizeOf(L),                 @offsetOf(L, "list"), @offsetOf(L, "bounds"),           @offsetOf(L, "lastLeaf"),
        @offsetOf(L, "storeLeafs"), @sizeOf(query.Cvar),  @offsetOf(query.Cvar, "integer"),
    };
    for (want, cm_query_layout, 0..) |w, c, i| {
        errdefer std.debug.print("layout entry {d}\n", .{i});
        try testing.expectEqual(w, cast(usize, c));
    }
}

/// A float of any size the maps have, nudged by a few ulps.
fn edgeFloat(r: std.Random) f32 {
    var v = std.math.ldexp(r.float(f32) * 2 - 1, r.intRangeAtMost(i32, -3, 24));
    for (0..r.uintLessThan(u8, 4)) |_| v = std.math.nextAfter(f32, v, if (r.boolean()) std.math.inf(f32) else -std.math.inf(f32));
    return v;
}

/// `v` moved by 0.125 (in f32) and a few ulps.
fn nearEdge(r: std.Random, v: f32, by: f32) f32 {
    var x = v + by;
    for (0..r.uintLessThan(u8, 4)) |_| x = std.math.nextAfter(f32, x, if (r.boolean()) std.math.inf(f32) else -std.math.inf(f32));
    return x;
}

test "bounds tests round as cm_test.c's, in double" {
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var differ: [2]usize = .{ 0, 0 };
    for (0..200_000) |_| {
        var mins: [3]f32 = undefined;
        var maxs: [3]f32 = undefined;
        var p: [3]f32 = undefined;
        var mins2: [3]f32 = undefined;
        var maxs2: [3]f32 = undefined;
        for (0..3) |i| {
            mins[i] = edgeFloat(r);
            maxs[i] = mins[i] + @abs(edgeFloat(r));
            // Each axis near one side or the other, or well inside.
            switch (r.uintLessThan(u8, 3)) {
                0 => {
                    p[i] = nearEdge(r, maxs[i], 0.125);
                    mins2[i] = p[i];
                    maxs2[i] = p[i] + 1;
                },
                1 => {
                    p[i] = nearEdge(r, mins[i], -0.125);
                    maxs2[i] = p[i];
                    mins2[i] = p[i] - 1;
                },
                else => {
                    p[i] = mins[i];
                    mins2[i] = mins[i];
                    maxs2[i] = maxs[i];
                },
            }
        }
        const a = query.CM_BoundsIntersectPoint(&mins, &maxs, &p);
        try testing.expectEqual(ref_CM_BoundsIntersectPoint(&mins, &maxs, &p), a);
        const b = query.CM_BoundsIntersect(&mins, &maxs, &mins2, &maxs2);
        try testing.expectEqual(ref_CM_BoundsIntersect(&mins, &maxs, &mins2, &maxs2), b);
        // near.zig's, which does without doubles.
        const at: near.Entry = .{ .mins = mins, .maxs = maxs, .contents = -1, .brush = 0 };
        try testing.expectEqual(a == 0, near.Limits.of(p, p).apart(&at));
        const other: near.Entry = .{ .mins = mins2, .maxs = maxs2, .contents = -1, .brush = 0 };
        try testing.expectEqual(b == 0, near.Limits.of(mins, maxs).apart(&other));
        // How often f32 arithmetic would have answered otherwise.
        for (0..3) |i| {
            const f = maxs[i] < p[i] - 0.125 or p[i] + 0.125 < mins[i];
            const d = @as(f64, maxs[i]) < @as(f64, p[i]) - 0.125 or @as(f64, p[i]) + 0.125 < @as(f64, mins[i]);
            differ[@intFromBool(f != d)] += 1;
        }
    }
    // The cases are near enough the edges that f32 would differ.
    try testing.expect(1000 < differ[1]);
}

/// `v`, or `v` nudged by a little: under the epsilons, or by a few ulps.
fn nudge(r: std.Random, v: f32) f32 {
    return switch (r.uintLessThan(u8, 5)) {
        0 => v,
        1 => v + (r.float(f32) - 0.5) * 0.5,
        2 => v + (r.float(f32) - 0.5) * 1e-3,
        3 => v + (r.float(f32) - 0.5) * 4,
        else => blk: {
            var x = v;
            for (0..1 + r.uintLessThan(u8, 3)) |_| x = std.math.nextAfter(f32, x, if (r.boolean()) std.math.inf(f32) else -std.math.inf(f32));
            break :blk x;
        },
    };
}

fn randomDir(r: std.Random) [3]f32 {
    var d: [3]f32 = .{ r.float(f32) * 2 - 1, r.float(f32) * 2 - 1, r.float(f32) * 2 - 1 };
    if (VectorNormalize(&d) == 0) d = .{ 0, 0, 1 };
    return d;
}

/// A trace's work as CM_Trace sets it up, for a box (or capsule) of
/// random size at `start` moving to `end` (set later).
fn randomWork(r: std.Random) boxtrace.TraceWork {
    var tw = std.mem.zeroes(boxtrace.TraceWork);
    for (0..3) |i| {
        const s: f32 = if (r.uintLessThan(u8, 4) == 0) 0 else @round(r.float(f32) * 48) * if (r.boolean()) @as(f32, 1) else r.float(f32);
        tw.size[0][i] = -s;
        tw.size[1][i] = s;
    }
    for (0..8) |k| {
        for (0..3) |j| tw.offsets[k][j] = tw.size[(k >> @intCast(j)) & 1][j];
    }
    tw.isPoint = @intFromBool(tw.size[1][0] == 0 and tw.size[1][1] == 0 and tw.size[1][2] == 0);
    tw.sphere.use = @intFromBool(r.uintLessThan(u8, 3) == 0);
    tw.sphere.radius = @min(tw.size[1][0], tw.size[1][2]);
    tw.sphere.halfheight = tw.size[1][2];
    const t = tw.sphere.halfheight - tw.sphere.radius;
    // Upright, or turned (as a rotated model's).
    tw.sphere.offset = if (r.boolean()) .{ 0, 0, t } else boxtraceScale(randomDir(r), t);
    tw.contents = -1;
    tw.trace.fraction = if (r.boolean()) 1 else r.float(f32);
    tw.modelOrigin = .{ r.float(f32) * 64, r.float(f32) * 64, r.float(f32) * 64 };
    return tw;
}

fn boxtraceScale(v: [3]f32, s: f32) [3]f32 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// The bounds of start..end, as CM_Trace computes them.
fn setBounds(tw: *boxtrace.TraceWork) void {
    for (0..3) |i| {
        const lo = @min(tw.start[i], tw.end[i]);
        const hi = @max(tw.start[i], tw.end[i]);
        if (tw.sphere.use != 0) {
            const off: f64 = @abs(tw.sphere.offset[i]);
            tw.bounds[0][i] = cast(f32, @as(f64, lo) - off - @as(f64, tw.sphere.radius));
            tw.bounds[1][i] = cast(f32, @as(f64, hi) + off + @as(f64, tw.sphere.radius));
        } else {
            tw.bounds[0][i] = lo + tw.size[0][i];
            tw.bounds[1][i] = hi + tw.size[1][i];
        }
    }
}

fn expectSameWork(a: *const boxtrace.TraceWork, b: *const boxtrace.TraceWork, what: []const u8) !void {
    if (!std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b))) {
        std.debug.print("{s}: fraction {d} vs {d}, startsolid {d} vs {d}, allsolid {d} vs {d}\n", .{ what, a.trace.fraction, b.trace.fraction, a.trace.startsolid, b.trace.startsolid, a.trace.allsolid, b.trace.allsolid });
        return error.TraceWorkDiffers;
    }
}

test "brush, sphere and cylinder tests match cm_trace.c at their edges" {
    var prng: std.Random.DefaultPrng = .init(6);
    const r = prng.random();
    var planes: [9]load.Plane = undefined;
    var sides: [9]load.BrushSide = undefined;
    for (0..fuzzCount(3000) * 40) |iter| {
        errdefer std.debug.print("case {d}\n", .{iter});
        // A box brush with up to three slanted sides; its faces have
        // fractional coordinates now and then.
        var lo: [3]f32 = undefined;
        var hi: [3]f32 = undefined;
        for (0..3) |j| {
            lo[j] = nudge(r, @round((r.float(f32) * 2 - 1) * 512));
            hi[j] = lo[j] + nudge(r, 1 + @round(r.float(f32) * 256));
        }
        var n: usize = 0;
        for (0..3) |axis| {
            for ([_]f32{ -1, 1 }) |sign| {
                var normal: [3]f32 = .{ 0, 0, 0 };
                normal[axis] = sign;
                planes[n] = .{ .normal = normal, .dist = if (sign < 0) -lo[axis] else hi[axis], .type = if (sign < 0) 3 + cast(u8, axis) else cast(u8, axis), .signbits = if (sign < 0) @as(u8, 1) << @intCast(axis) else 0, .pad = .{ 0, 0 } };
                n += 1;
            }
        }
        for (0..r.uintLessThan(usize, 4)) |_| {
            const normal = randomDir(r);
            var corner: [3]f32 = undefined;
            var bits: u8 = 0;
            for (0..3) |j| {
                corner[j] = if (0 < normal[j]) hi[j] else lo[j];
                if (normal[j] < 0) bits |= @as(u8, 1) << @intCast(j);
            }
            const dist = nudge(r, normal[0] * corner[0] + normal[1] * corner[1] + normal[2] * corner[2] - r.float(f32) * 16);
            planes[n] = .{ .normal = normal, .dist = dist, .type = 3, .signbits = bits, .pad = .{ 0, 0 } };
            n += 1;
        }
        for (0..n) |k| sides[k] = .{ .plane = &planes[k], .surfaceFlags = cast(c_int, k), .shaderNum = 0 };
        const brush: load.Brush = .{ .shaderNum = 0, .contents = 1, .bounds = .{ lo, hi }, .numsides = cast(c_int, n), .sides = &sides, .checkcount = 0 };

        // A box touching one of its faces (or near it), moving a little,
        // across, or not at all.
        var tw = randomWork(r);
        for (0..3) |j| tw.start[j] = lo[j] - 8 + r.float(f32) * (hi[j] - lo[j] + 16);
        const axis = r.uintLessThan(usize, 3);
        tw.start[axis] = nudge(r, if (r.boolean()) hi[axis] - tw.size[0][axis] else lo[axis] - tw.size[1][axis]);
        switch (r.uintLessThan(u8, 4)) {
            0 => tw.end = tw.start,
            // Along the face, which is neither nearer nor farther at the end.
            3 => for (0..3) |j| {
                tw.end[j] = if (j == axis) tw.start[j] else lo[j] - 64 + r.float(f32) * (hi[j] - lo[j] + 128);
            },
            1 => for (0..3) |j| {
                tw.end[j] = tw.start[j] + nudge(r, (r.float(f32) * 2 - 1) * 4);
            },
            else => for (0..3) |j| {
                tw.end[j] = lo[j] - 64 + r.float(f32) * (hi[j] - lo[j] + 128);
            },
        }
        setBounds(&tw);
        var a = tw;
        var b = tw;
        boxtrace.traceThroughBrush(&a, &brush);
        ref_CM_TraceThroughBrush(&b, &brush);
        try expectSameWork(&a, &b, "brush trace");
        if (tw.sphere.use == 0) {
            var fours: [3]near.Four = undefined;
            const some = fours[0 .. (n + 3) / 4];
            near.pack(some, sides[0..n]);
            a = tw;
            boxtrace.traceThroughFours(&a, &brush, some);
            try expectSameWork(&a, &b, "brush trace, four planes at a time");
        }
        a = tw;
        b = tw;
        boxtrace.testBoxInBrush(&a, &brush);
        ref_CM_TestBoxInBrush(&b, &brush);
        try expectSameWork(&a, &b, "box in brush");

        // A sphere or cylinder grazed: start and end at about its radius.
        const origin: [3]f32 = .{ (r.float(f32) * 2 - 1) * 512, (r.float(f32) * 2 - 1) * 512, (r.float(f32) * 2 - 1) * 512 };
        const radius = nudge(r, 1 + @round(r.float(f32) * 48));
        const halfheight = nudge(r, @round(r.float(f32) * 40));
        var start: [3]f32 = undefined;
        var end: [3]f32 = undefined;
        const d1 = randomDir(r);
        const d2 = randomDir(r);
        const k1 = nudge(r, radius + ([_]f32{ 0, 0.125, 1, 8 })[r.uintLessThan(usize, 4)]);
        const k2 = nudge(r, radius * ([_]f32{ 0, 0.5, 1, 3 })[r.uintLessThan(usize, 4)]);
        for (0..3) |j| {
            start[j] = origin[j] + d1[j] * k1;
            end[j] = origin[j] + d2[j] * k2;
        }
        if (r.uintLessThan(u8, 4) == 0) end = .{ nudge(r, start[0]), nudge(r, start[1]), start[2] };
        a = tw;
        b = tw;
        boxtrace.traceThroughSphere(&a, origin, radius, start, end);
        ref_CM_TraceThroughSphere(&b, &origin, radius, &start, &end);
        try expectSameWork(&a, &b, "sphere");
        a = tw;
        b = tw;
        boxtrace.traceThroughVerticalCylinder(&a, origin, radius, halfheight, start, end);
        ref_CM_TraceThroughVerticalCylinder(&b, &origin, radius, halfheight, &start, &end);
        try expectSameWork(&a, &b, "cylinder");

        // The helpers.
        var dir: [3]f32 = .{ end[0] - start[0], end[1] - start[1], end[2] - start[2] };
        _ = VectorNormalize(&dir);
        const dz = boxtrace.distanceFromLineSquared(origin, start, end, dir);
        const dr = ref_CM_DistanceFromLineSquared(&origin, &start, &end, &dir);
        try testing.expectEqual(@as(u32, @bitCast(dr)), @as(u32, @bitCast(dz)));
        const x = std.math.ldexp(r.float(f32), r.intRangeAtMost(i32, -40, 40));
        try testing.expectEqual(@as(u32, @bitCast(ref_SquareRootFloat(x))), @as(u32, @bitCast(boxtrace.squareRootFloat(x))));
    }
}

// ---- a map generator ----------------------------------------------------------

const Gen = struct {
    r: std.Random,
    shaders: std.ArrayList(bsp.Shader) = .empty,
    planes: std.ArrayList(bsp.Plane) = .empty,
    nodes: std.ArrayList(bsp.Node) = .empty,
    leafs: std.ArrayList(bsp.Leaf) = .empty,
    leaf_surfaces: std.ArrayList(i32) = .empty,
    leaf_brushes: std.ArrayList(i32) = .empty,
    models: std.ArrayList(bsp.Model) = .empty,
    brushes: std.ArrayList(bsp.Brush) = .empty,
    sides: std.ArrayList(bsp.BrushSide) = .empty,
    verts: std.ArrayList(bsp.DrawVert) = .empty,
    surfaces: std.ArrayList(bsp.Surface) = .empty,
    vis: std.ArrayList(u8) = .empty,
    entities: []const u8 = "{\n\"classname\" \"worldspawn\"\n}\n\x00",
    /// Boxes of the world's brushes, for the leaves.
    boxes: std.ArrayList([2][3]f32) = .empty,
    areas: i32 = 1,

    fn deinit(g: *Gen) void {
        inline for (.{ "shaders", "planes", "nodes", "leafs", "leaf_surfaces", "leaf_brushes", "models", "brushes", "sides", "verts", "surfaces", "vis", "boxes" }) |f| @field(g, f).deinit(gpa);
    }

    fn plane(g: *Gen, normal: [3]f32, dist: f32) !i32 {
        try g.planes.append(gpa, .{ .normal = normal, .dist = dist });
        return cast(i32, g.planes.items.len - 1);
    }

    fn shader(g: *Gen) i32 {
        return g.r.intRangeLessThan(i32, 0, cast(i32, g.shaders.items.len));
    }

    /// An axial box brush, sometimes with a slanted extra side that cuts
    /// a corner off.
    fn brush(g: *Gen, lo: [3]f32, hi: [3]f32) !void {
        const first: i32 = cast(i32, g.sides.items.len);
        for (0..3) |axis| {
            var n: [3]f32 = .{ 0, 0, 0 };
            n[axis] = -1;
            try g.sides.append(gpa, .{ .plane_num = try g.plane(n, -lo[axis]), .shader_num = g.shader() });
            n[axis] = 1;
            try g.sides.append(gpa, .{ .plane_num = try g.plane(n, hi[axis]), .shader_num = g.shader() });
        }
        if (g.r.uintLessThan(u8, 3) == 0) {
            const n = [3]f32{ 0.70710677, 0.70710677, 0 };
            const d = (hi[0] + hi[1]) * 0.70710677 - g.r.float(f32) * 8;
            try g.sides.append(gpa, .{ .plane_num = try g.plane(n, d), .shader_num = g.shader() });
        }
        try g.brushes.append(gpa, .{ .first_side = first, .num_sides = cast(i32, g.sides.items.len) - first, .shader_num = g.shader() });
    }

    fn randomBox(g: *Gen, size: f32) [2][3]f32 {
        var b: [2][3]f32 = undefined;
        for (0..3) |j| {
            const c = (g.r.float(f32) * 2 - 1) * 900;
            const e = 8 + g.r.float(f32) * size;
            b[0][j] = @round(c - e);
            b[1][j] = @round(c + e);
        }
        return b;
    }

    /// A curved patch (3 or 5 by 3 or 5 points) around a random point.
    fn patch(g: *Gen) !void {
        const w: i32 = if (g.r.boolean()) 3 else 5;
        const h: i32 = if (g.r.boolean()) 3 else 5;
        const first: i32 = cast(i32, g.verts.items.len);
        const c = g.randomBox(0)[0];
        for (0..cast(usize, h)) |y| for (0..cast(usize, w)) |x| {
            var v = std.mem.zeroes(bsp.DrawVert);
            const fx: f32 = cast(f32, x);
            const fy: f32 = cast(f32, y);
            v.xyz = .{ c[0] + fx * 32, c[1] + fy * 32, c[2] + g.r.float(f32) * 48 };
            try g.verts.append(gpa, v);
        };
        var s = std.mem.zeroes(bsp.Surface);
        s.shader_num = g.shader();
        s.surface_type = .patch;
        s.first_vert = first;
        s.num_verts = w * h;
        s.patch_width = w;
        s.patch_height = h;
        try g.surfaces.append(gpa, s);
    }

    fn overlaps(a: [2][3]f32, b: [2][3]f32) bool {
        for (0..3) |j| {
            if (b[1][j] < a[0][j] or a[1][j] < b[0][j]) return false;
        }
        return true;
    }

    /// The BSP tree over `region`: node or -1 - leaf.
    fn tree(g: *Gen, region: [2][3]f32, depth: u32) !i32 {
        if (depth == 0 or g.r.uintLessThan(u8, 5) == 0) {
            var leaf = std.mem.zeroes(bsp.Leaf);
            leaf.cluster = if (g.r.uintLessThan(u8, 8) == 0) -1 else cast(i32, g.leafs.items.len);
            leaf.area = if (leaf.cluster == -1) -1 else g.r.intRangeLessThan(i32, 0, g.areas);
            leaf.first_leaf_brush = cast(i32, g.leaf_brushes.items.len);
            for (g.boxes.items, 0..) |b, i| if (overlaps(region, b)) try g.leaf_brushes.append(gpa, cast(i32, i));
            leaf.num_leaf_brushes = cast(i32, g.leaf_brushes.items.len) - leaf.first_leaf_brush;
            leaf.first_leaf_surface = cast(i32, g.leaf_surfaces.items.len);
            for (g.surfaces.items, 0..) |_, i| if (g.r.boolean()) try g.leaf_surfaces.append(gpa, cast(i32, i));
            leaf.num_leaf_surfaces = cast(i32, g.leaf_surfaces.items.len) - leaf.first_leaf_surface;
            try g.leafs.append(gpa, leaf);
            return -cast(i32, g.leafs.items.len);
        }
        const axis = g.r.uintLessThan(usize, 3);
        const lo = region[0][axis];
        const hi = region[1][axis];
        const cut = @round(lo + (hi - lo) * (0.25 + g.r.float(f32) * 0.5));
        var n: [3]f32 = .{ 0, 0, 0 };
        n[axis] = 1;
        // Some planes slanted (the leaves' brush lists still follow the
        // axial cut: any tree serves for comparing the two sides).
        if (g.r.uintLessThan(u8, 4) == 0) {
            n[axis] = 0.8;
            n[(axis + 1) % 3] = 0.6;
        }
        const index = g.nodes.items.len;
        try g.nodes.append(gpa, std.mem.zeroes(bsp.Node));
        g.nodes.items[index].plane_num = try g.plane(n, cut);
        var front = region;
        front[0][axis] = cut;
        var back = region;
        back[1][axis] = cut;
        const c0 = try g.tree(front, depth - 1);
        const c1 = try g.tree(back, depth - 1);
        g.nodes.items[index].children = .{ c0, c1 };
        return cast(i32, index);
    }

    fn generate(g: *Gen) !void {
        const r = g.r;
        for (0..r.intRangeAtMost(usize, 1, 6)) |i| {
            var s = std.mem.zeroes(bsp.Shader);
            _ = try std.fmt.bufPrint(&s.shader, "textures/test/{d}", .{i});
            s.content_flags = ([_]i32{ 1, 1, 1, 0x10000, 0x20000000, 0x8 })[r.uintLessThan(usize, 6)];
            s.surface_flags = r.int(i32) & 0x3ff;
            try g.shaders.append(gpa, s);
        }
        g.areas = r.intRangeAtMost(i32, 1, 6);
        const world_brushes = r.intRangeAtMost(usize, 1, 40);
        for (0..world_brushes) |_| {
            const b = g.randomBox(200);
            try g.boxes.append(gpa, b);
            try g.brush(b[0], b[1]);
        }
        for (0..r.uintLessThan(usize, 4)) |_| try g.patch();
        const world = [2][3]f32{ .{ -1024, -1024, -1024 }, .{ 1024, 1024, 1024 } };
        _ = try g.tree(world, r.intRangeAtMost(u32, 0, 7));
        if (g.nodes.items.len == 0) {
            // A map needs a node: one with both sides the only leaf.
            try g.nodes.append(gpa, .{ .plane_num = try g.plane(.{ 1, 0, 0 }, 0), .children = .{ -1, -1 }, .mins = @splat(0), .maxs = @splat(0) });
        }
        // The world model and some inline models (doors), each with brushes
        // and surfaces of its own.
        try g.models.append(gpa, .{ .mins = world[0], .maxs = world[1], .first_surface = 0, .num_surfaces = cast(i32, g.surfaces.items.len), .first_brush = 0, .num_brushes = cast(i32, world_brushes) });
        for (0..r.uintLessThan(usize, 4)) |_| {
            const first_brush: i32 = cast(i32, g.brushes.items.len);
            const first_surface: i32 = cast(i32, g.surfaces.items.len);
            const b = g.randomBox(64);
            for (0..r.intRangeAtMost(usize, 1, 3)) |_| try g.brush(b[0], b[1]);
            if (r.boolean()) try g.patch();
            try g.models.append(gpa, .{
                .mins = b[0],
                .maxs = b[1],
                .first_surface = first_surface,
                .num_surfaces = cast(i32, g.surfaces.items.len) - first_surface,
                .first_brush = first_brush,
                .num_brushes = cast(i32, g.brushes.items.len) - first_brush,
            });
        }
        // Now and then over 254 models, so that model 254 is a real one:
        // the capsule model handle traces against its bounds.
        // (At most MAX_SUBMODELS, 256, in all.)
        if (r.uintLessThan(u8, 6) == 0) {
            for (g.models.items.len..255 + r.uintLessThan(usize, 2)) |_| {
                const first_brush: i32 = cast(i32, g.brushes.items.len);
                var b = g.randomBox(32);
                // Model 254 about the origin: a box traced against the
                // capsule handle keeps the bounds of its unshifted move, so
                // it only meets the temporary box (at the origin) there.
                if (g.models.items.len == 254) {
                    for (0..3) |j| {
                        const c = @round((b[0][j] + b[1][j]) / 2) - @round(g.r.float(f32) * 16);
                        b[0][j] -= c;
                        b[1][j] -= c;
                    }
                }
                try g.brush(b[0], b[1]);
                try g.models.append(gpa, .{
                    .mins = b[0],
                    .maxs = b[1],
                    .first_surface = cast(i32, g.surfaces.items.len),
                    .num_surfaces = 0,
                    .first_brush = first_brush,
                    .num_brushes = 1,
                });
            }
        }
        // A planar face too, which the collision map leaves out.
        var face = std.mem.zeroes(bsp.Surface);
        face.surface_type = .planar;
        try g.surfaces.append(gpa, face);
        // Visibility: none, or a row per cluster.
        if (r.boolean()) {
            const clusters: i32 = cast(i32, g.leafs.items.len);
            const row: i32 = @divFloor(clusters + 7, 8) + r.intRangeAtMost(i32, 0, 3);
            var head: [8]u8 = undefined;
            std.mem.writeInt(i32, head[0..4], clusters, .little);
            std.mem.writeInt(i32, head[4..8], row, .little);
            try g.vis.appendSlice(gpa, &head);
            for (0..cast(usize, clusters * row)) |_| try g.vis.append(gpa, r.int(u8));
        }
    }

    fn bytes(g: *Gen) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var header = std.mem.zeroes(bsp.Header);
        header.ident = std.mem.readInt(i32, "IBSP", .little);
        header.version = bsp.version;
        try out.appendSlice(gpa, std.mem.asBytes(&header));
        const lumps = .{
            .{ bsp.Lump.entities, g.entities },
            .{ bsp.Lump.shaders, std.mem.sliceAsBytes(g.shaders.items) },
            .{ bsp.Lump.planes, std.mem.sliceAsBytes(g.planes.items) },
            .{ bsp.Lump.nodes, std.mem.sliceAsBytes(g.nodes.items) },
            .{ bsp.Lump.leafs, std.mem.sliceAsBytes(g.leafs.items) },
            .{ bsp.Lump.leaf_surfaces, std.mem.sliceAsBytes(g.leaf_surfaces.items) },
            .{ bsp.Lump.leaf_brushes, std.mem.sliceAsBytes(g.leaf_brushes.items) },
            .{ bsp.Lump.models, std.mem.sliceAsBytes(g.models.items) },
            .{ bsp.Lump.brushes, std.mem.sliceAsBytes(g.brushes.items) },
            .{ bsp.Lump.brush_sides, std.mem.sliceAsBytes(g.sides.items) },
            .{ bsp.Lump.draw_verts, std.mem.sliceAsBytes(g.verts.items) },
            .{ bsp.Lump.surfaces, std.mem.sliceAsBytes(g.surfaces.items) },
            .{ bsp.Lump.visibility, g.vis.items },
        };
        inline for (lumps) |l| {
            while (out.items.len % 4 != 0) try out.append(gpa, 0);
            header.lumps[@backingInt(l[0])] = .{ .fileofs = cast(i32, out.items.len), .filelen = cast(i32, l[1].len) };
            try out.appendSlice(gpa, l[1]);
        }
        for (&header.lumps) |*d| if (d.fileofs == 0) {
            d.fileofs = cast(i32, out.items.len);
        };
        @memcpy(out.items[0..@sizeOf(bsp.Header)], std.mem.asBytes(&header));
        return out.toOwnedSlice(gpa);
    }
};

fn makeMap(seed: u64) ![]u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    var g: Gen = .{ .r = prng.random() };
    defer g.deinit();
    try g.generate();
    return g.bytes();
}

// ---- loading both ways --------------------------------------------------------

const Outcome = enum { loaded, refused };

/// Loads `data` both ways: same structures, or the same refusal.
fn compareLoad(data: []const u8, name: [*:0]const u8) !Outcome {
    cm_reset();
    var cz: c_int = 0;
    var cr: c_int = 0;
    const rz = cm_try_load(0, name, data.ptr, cast(c_int, data.len), 0, &cz);
    var ez: [1024]u8 = undefined;
    const msg_z = try std.fmt.bufPrint(&ez, "{s}", .{std.mem.span(cm_error())});
    const rr = cm_try_load(1, name, data.ptr, cast(c_int, data.len), 0, &cr);
    errdefer std.debug.print("Zig {d} '{s}', C {d} '{s}'\n", .{ rz, msg_z, rr, cm_error() });
    try testing.expectEqual(rr, rz);
    if (rz != 0) {
        try testing.expectEqualStrings(std.mem.span(cm_error()), msg_z);
        return .refused;
    }
    try testing.expectEqual(cr, cz);
    if (cm_compare()) |d| {
        std.debug.print("structures differ: {s}\n", .{d});
        return error.StructuresDiffer;
    }
    return .loaded;
}

fn queries(seed: u64, n: c_int) !void {
    if (cm_compare_queries(@truncate(seed), n, 1)) |d| {
        std.debug.print("{s}\n", .{d});
        return error.QueriesDiffer;
    }
}

test "generated maps load as cm_load.c loads them, and answer the same" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..300) |i| {
        const map = try makeMap(i);
        defer gpa.free(map);
        errdefer std.debug.print("map {d}\n", .{i});
        try testing.expectEqual(Outcome.loaded, try compareLoad(map, "maps/test.bsp"));
        try testing.expect(near.get() != null);
        try queries(i, 400);
        // And without near.zig's copy of the map.
        near.clear();
        try queries(i + 1000, 400);
        near.make();
        // Area portals opening and closing, then the queries again.
        const areas = cm.numAreas;
        if (1 < areas) {
            for (0..4) |_| {
                const a1 = r.intRangeLessThan(c_int, 0, areas);
                const a2 = r.intRangeLessThan(c_int, 0, areas);
                if (cm_adjust_portal(a1, a2, 1)) |d| {
                    std.debug.print("{s}\n", .{d});
                    return error.PortalsDiffer;
                }
            }
            try queries(i + 1000, 100);
        }
        // Every area connected to every other.
        if (i % 10 == 0) {
            cm_set_no_areas(1);
            defer cm_set_no_areas(0);
            try queries(i + 2000, 100);
        }
        // Patches left out of traces.
        if (i % 10 == 5) {
            cm_set_no_curves(1);
            defer cm_set_no_curves(0);
            try queries(i + 3000, 100);
        }
    }
}

test "a map loaded again by the client keeps its checksum" {
    const map = try makeMap(7);
    defer gpa.free(map);
    cm_reset();
    var a: c_int = 0;
    var b: c_int = 0;
    try testing.expectEqual(@as(c_int, 0), cm_try_load(0, "maps/x.bsp", map.ptr, cast(c_int, map.len), 0, &a));
    try testing.expectEqualStrings("maps/x.bsp", std.mem.sliceTo(&cm.name, 0));
    try testing.expectEqual(@as(c_int, 0), cm_try_load(0, "maps/x.bsp", map.ptr, 0, 1, &b));
    try testing.expectEqual(a, b);
}

/// Edits the generated map's records.
const Edit = struct {
    map: []u8,

    fn header(e: Edit) *align(1) bsp.Header {
        return std.mem.bytesAsValue(bsp.Header, e.map[0..@sizeOf(bsp.Header)]);
    }

    fn record(e: Edit, comptime T: type, l: bsp.Lump, i: usize) *align(1) T {
        const d = e.header().lumps[@backingInt(l)];
        return std.mem.bytesAsValue(T, e.map[cast(usize, d.fileofs) + i * @sizeOf(T) ..][0..@sizeOf(T)]);
    }

    fn count(e: Edit, comptime T: type, l: bsp.Lump) usize {
        return cast(usize, e.header().lumps[@backingInt(l)].filelen) / @sizeOf(T);
    }
};

test "refusals, with cm_load.c's messages" {
    const cases = [_]struct { []const u8, *const fn (Edit) void }{
        .{ "CM_LoadMap: maps/test.bsp has wrong version number (45 should be 46)", struct {
            fn f(e: Edit) void {
                e.header().version = 45;
            }
        }.f },
        .{ "CMod_LoadShaders: funny lump size", struct {
            fn f(e: Edit) void {
                e.header().lumps[@backingInt(bsp.Lump.shaders)].filelen -= 1;
            }
        }.f },
        .{ "Map with no shaders", struct {
            fn f(e: Edit) void {
                e.header().lumps[@backingInt(bsp.Lump.shaders)].filelen = 0;
            }
        }.f },
        .{ "Map with no leafs", struct {
            fn f(e: Edit) void {
                e.header().lumps[@backingInt(bsp.Lump.leafs)].filelen = 0;
            }
        }.f },
        .{ "MOD_LoadBmodel: funny lump size", struct {
            fn f(e: Edit) void {
                e.header().lumps[@backingInt(bsp.Lump.planes)].filelen -= 4;
            }
        }.f },
        .{ "CMod_LoadBrushSides: bad shaderNum: 99", struct {
            fn f(e: Edit) void {
                e.record(bsp.BrushSide, .brush_sides, 0).shader_num = 99;
            }
        }.f },
        .{ "CMod_LoadBrushes: bad shaderNum: -3", struct {
            fn f(e: Edit) void {
                e.record(bsp.Brush, .brushes, 0).shader_num = -3;
            }
        }.f },
        .{ "CMod_LoadSubmodels: funny lump size", struct {
            fn f(e: Edit) void {
                e.header().lumps[@backingInt(bsp.Lump.models)].filelen += 4;
            }
        }.f },
        .{ "Map has no nodes", struct {
            fn f(e: Edit) void {
                e.header().lumps[@backingInt(bsp.Lump.nodes)].filelen = 0;
            }
        }.f },
        .{ "ParseMesh: MAX_PATCH_VERTS", struct {
            fn f(e: Edit) void {
                const s = e.record(bsp.Surface, .surfaces, 0);
                s.patch_width = 65;
                s.patch_height = 33;
            }
        }.f },
        .{ "CM_GeneratePatchFacets: even sizes are invalid for quadratic meshes", struct {
            fn f(e: Edit) void {
                const s = e.record(bsp.Surface, .surfaces, 0);
                s.first_vert = 0;
                s.patch_width = 4;
                s.patch_height = 3;
            }
        }.f },
    };
    // A map with patches.
    var seed: u64 = 0;
    const map = while (true) : (seed += 1) {
        const m = try makeMap(seed);
        if (1 < Edit.count(.{ .map = m }, bsp.Surface, .surfaces) and 25 <= Edit.count(.{ .map = m }, bsp.DrawVert, .draw_verts) and
            Edit.record(.{ .map = m }, bsp.Surface, .surfaces, 0).surface_type == .patch) break m;
        gpa.free(m);
    };
    defer gpa.free(map);
    for (cases) |c| {
        const m = try gpa.dupe(u8, map);
        defer gpa.free(m);
        c[1](.{ .map = m });
        errdefer std.debug.print("case '{s}'\n", .{c[0]});
        try testing.expectEqual(Outcome.refused, try compareLoad(m, "maps/test.bsp"));
        try testing.expectEqualStrings(c[0], std.mem.span(cm_error()));
    }
}

// ---- damaged maps: the Zig loader alone ----------------------------------------

/// Every index the collision code follows is in range, the tree reaches
/// only leaves without loops, the PVS rows and area bits fit.
fn checkInvariants() !void {
    const c = cm;
    const np = c.numPlanes;
    const planes = c.planes.?;
    for (c.nodes.?[0..cast(usize, c.numNodes)]) |n| {
        const pi = @divExact(@intFromPtr(n.plane.?) - @intFromPtr(planes), @sizeOf(load.Plane));
        try testing.expect(pi < np);
        for (n.children) |ch| try testing.expect(if (0 <= ch) ch < c.numNodes else -1 - ch < c.numLeafs);
    }
    try testing.expect(c.numAreas <= 256);
    const lb_len = c.numLeafBrushes + 1;
    for (c.leafs.?[0..cast(usize, c.numLeafs)]) |l| {
        try testing.expect(-1 <= l.cluster and l.cluster < c.numClusters);
        try testing.expect(-1 <= l.area and l.area < c.numAreas);
        try checkList(c.leafbrushes.?, lb_len, l.firstLeafBrush, l.numLeafBrushes, c.numBrushes);
        try checkList(c.leafsurfaces.?, c.numLeafSurfaces, l.firstLeafSurface, l.numLeafSurfaces, c.numSurfaces);
    }
    for (c.cmodels.?[1..cast(usize, c.numSubModels)]) |m| {
        try testing.expect(0 <= m.leaf.numLeafBrushes and 0 <= m.leaf.numLeafSurfaces);
        for (0..cast(usize, m.leaf.numLeafBrushes)) |k| {
            const b = c.leafbrushes.?[cast(usize, m.leaf.firstLeafBrush) + k];
            try testing.expect(0 <= b and b < c.numBrushes);
        }
        for (0..cast(usize, m.leaf.numLeafSurfaces)) |k| {
            const s = c.leafsurfaces.?[cast(usize, m.leaf.firstLeafSurface) + k];
            try testing.expect(0 <= s and s < c.numSurfaces);
        }
    }
    const sides = c.brushsides.?;
    for (c.brushes.?[0..cast(usize, c.numBrushes)]) |b| {
        const first = @divExact(@intFromPtr(b.sides.?) - @intFromPtr(sides), @sizeOf(load.BrushSide));
        try testing.expect(first + cast(usize, @max(b.numsides, 0)) <= cast(usize, c.numBrushSides));
        try testing.expect(0 <= b.shaderNum and b.shaderNum < c.numShaders);
    }
    for (sides[0..cast(usize, c.numBrushSides)]) |s| {
        const pi = @divExact(@intFromPtr(s.plane.?) - @intFromPtr(planes), @sizeOf(load.Plane));
        try testing.expect(pi < np);
    }
    if (c.vised != 0) try testing.expect(@divFloor(c.numClusters + 7, 8) <= c.clusterBytes);
    try testing.expect(c.entityString.?[cast(usize, c.numEntityChars)] == 0);
    if (cm_check_patches()) |d| {
        std.debug.print("{s}\n", .{d});
        return error.BadPatch;
    }
}

/// Loads a damaged map with the Zig loader: refused, or it passes the
/// invariant check and the queries.  Returns the refusal, if any.
fn loadDamaged(m: []const u8, seed: u64) !?[]const u8 {
    cm_reset();
    var sum: c_int = 0;
    if (cm_try_load(0, "maps/test.bsp", m.ptr, cast(c_int, m.len), 0, &sum) != 0) return std.mem.span(cm_error());
    try checkInvariants();
    if (cm_compare_queries(@truncate(seed), 20, 0)) |d| {
        std.debug.print("{s}\n", .{d});
        return error.QueryFailed;
    }
    return null;
}

fn fuzzCount(default: usize) usize {
    const v = std.c.getenv("CM_FUZZ") orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn checkList(list: [*]const c_int, len: c_int, first: c_int, n: c_int, limit: c_int) !void {
    if (n <= 0) return;
    try testing.expect(0 <= first and first + n <= len);
    for (list[cast(usize, first)..][0..cast(usize, n)]) |v| try testing.expect(0 <= v and v < limit);
}

test "damaged maps: refused, or safe to use" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    var loaded: usize = 0;
    var refused: usize = 0;
    var messages: std.StringHashMapUnmanaged(usize) = .empty;
    defer {
        var it = messages.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        messages.deinit(gpa);
    }
    for (0..fuzzCount(3000)) |i| {
        const map = try makeMap(r.int(u64));
        defer gpa.free(map);
        var m = map;
        const e: Edit = .{ .map = map };
        switch (r.uintLessThan(u8, 5)) {
            // A lump header: offsets and lengths, near and far.
            0 => {
                const d = &e.header().lumps[r.uintLessThan(usize, 17)];
                const v = ([_]i32{ -1, -8, 0, 4, 1 << 30, std.math.maxInt(i32), cast(i32, map.len), r.int(i32) })[r.uintLessThan(usize, 8)];
                if (r.boolean()) d.fileofs = v else d.filelen = v;
            },
            // Cut short.
            1 => m = map[0..r.uintLessThan(usize, map.len)],
            // Numbers in the lumps: an index or count off by a little or a lot.
            else => for (0..1 + r.uintLessThan(usize, 3)) |_| {
                const at = @sizeOf(bsp.Header) + 4 * r.uintLessThan(usize, (map.len - @sizeOf(bsp.Header)) / 4);
                const old = std.mem.readInt(i32, map[at..][0..4], .little);
                const v = switch (r.uintLessThan(u8, 6)) {
                    0 => old +% 1,
                    1 => old -% 1,
                    2 => 0 -% old -% 2,
                    3 => old +% r.intRangeAtMost(i32, -64, 64),
                    4 => r.int(i32),
                    else => ([_]i32{ 0, -1, std.math.maxInt(i32), std.math.minInt(i32), 1 << 20 })[r.uintLessThan(usize, 5)],
                };
                std.mem.writeInt(i32, map[at..][0..4], v, .little);
            },
        }
        errdefer std.debug.print("damaged map {d}\n", .{i});
        if (try loadDamaged(m, i)) |msg| {
            refused += 1;
            // The message without its numbers, to count kinds.
            const kind = msg[0 .. std.mem.indexOfAny(u8, msg, "0123456789(") orelse msg.len];
            const got = try messages.getOrPut(gpa, kind);
            if (got.found_existing) got.value_ptr.* += 1 else {
                got.key_ptr.* = try gpa.dupe(u8, kind);
                got.value_ptr.* = 1;
            }
        } else loaded += 1;
    }
    std.debug.print("damaged maps: {d} loaded, {d} refused\n", .{ loaded, refused });
    var it = messages.iterator();
    while (it.next()) |kv| std.debug.print("  {d:>5} {s}\n", .{ kv.value_ptr.*, kv.key_ptr.* });
    try testing.expect(0 < loaded and 0 < refused);
}

test "a node tree that loops, or a lump outside the file, is refused" {
    const map = try makeMap(3);
    defer gpa.free(map);
    const e: Edit = .{ .map = map };
    var sum: c_int = 0;
    // Node 0's child is node 0.
    const node = e.record(bsp.Node, .nodes, 0);
    const saved = node.children;
    node.children[0] = 0;
    cm_reset();
    try testing.expect(cm_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len), 0, &sum) != 0);
    try testing.expectEqualStrings("CMod_LoadNodes: the node tree loops", std.mem.span(cm_error()));
    // Node 0's children are both node 1: walks would take node 1's subtree
    // twice, and a chain of such nodes 2^n times.
    if (2 <= Edit.count(.{ .map = map }, bsp.Node, .nodes)) {
        node.children = .{ 1, 1 };
        cm_reset();
        try testing.expect(cm_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len), 0, &sum) != 0);
        try testing.expectEqualStrings("CMod_LoadNodes: a node has two parents", std.mem.span(cm_error()));
    }
    node.children = saved;
    // An empty lump may point anywhere.
    e.header().lumps[@backingInt(bsp.Lump.fogs)].fileofs = -77;
    cm_reset();
    try testing.expectEqual(@as(c_int, 0), cm_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len), 0, &sum));
    e.header().lumps[@backingInt(bsp.Lump.brushes)].fileofs = cast(i32, map.len);
    e.header().lumps[@backingInt(bsp.Lump.brushes)].filelen = 12;
    cm_reset();
    try testing.expect(cm_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len), 0, &sum) != 0);
    try testing.expectEqualStrings("CM_LoadMap: maps/test.bsp has a lump outside the file (8)", std.mem.span(cm_error()));
}

// ---- the game's maps -------------------------------------------------------------

test "corpus (BSP_CORPUS=dir of pk3s)" {
    const dir_path = std.c.getenv("BSP_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var path: [4096]u8 = undefined;
    var maps: usize = 0;
    var patches: usize = 0;
    var deepest: usize = 0;
    var most_areas: c_int = 0;
    while (try it.next(io)) |ent| {
        if (!std.ascii.endsWithIgnoreCase(ent.name, ".pk3")) continue;
        const p = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, ent.name }, 0);
        const arc = pk3.open(p) orelse return error.BadPk3;
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            if (!std.ascii.endsWithIgnoreCase(entry.name, ".bsp")) continue;
            const data = try gpa.alloc(u8, entry.uncompressed);
            defer gpa.free(data);
            const file = try pk3.openFile(arc, i);
            defer pk3.closeFile(file);
            var got: usize = 0;
            while (got < data.len) {
                const n = try file.read(data[got..]);
                if (n == 0) break;
                got += n;
            }
            if (got != data.len) return error.ShortRead;
            const name = try std.fmt.bufPrintSentinel(path[2048..], "{s}", .{entry.name}, 0);
            errdefer std.debug.print("{s}: {s}\n", .{ ent.name, entry.name });
            try testing.expectEqual(Outcome.loaded, try compareLoad(data, name));
            try queries(maps, 3000);
            try checkInvariants();
            maps += 1;
            for (cm.surfaces.?[0..cast(usize, cm.numSurfaces)]) |s| patches += @intFromBool(s != null);
            deepest = @max(deepest, treeDepth(0));
            most_areas = @max(most_areas, cm.numAreas);
        }
    }
    std.debug.print("corpus: {d} maps, {d} patches; deepest tree {d}, most areas {d}\n", .{ maps, patches, deepest, most_areas });
}

fn treeDepth(node: c_int) usize {
    if (node < 0) return 0;
    const n = cm.nodes.?[cast(usize, node)];
    return 1 + @max(treeDepth(n.children[0]), treeDepth(n.children[1]));
}

test "damaged maps: every word of a map set to each boundary value" {
    // A small map with patches, inline models and visibility.
    var seed: u64 = 0;
    const map = while (true) : (seed += 1) {
        const m = try makeMap(seed);
        const e: Edit = .{ .map = m };
        if (m.len < 12000 and 0 < e.count(bsp.Surface, .surfaces) and e.record(bsp.Surface, .surfaces, 0).surface_type == .patch and
            2 < e.count(bsp.Model, .models) and 0 < e.header().lumps[@backingInt(bsp.Lump.visibility)].filelen) break m;
        gpa.free(m);
    };
    defer gpa.free(map);
    const e: Edit = .{ .map = map };
    // Every count in the map, and its neighbours.
    var values: std.ArrayList(i32) = .empty;
    defer values.deinit(gpa);
    try values.appendSlice(gpa, &.{ std.math.minInt(i32), -65536, -2, -1, 0, 1, 2, 1 << 20, std.math.maxInt(i32) });
    inline for (.{ .{ bsp.Shader, .shaders }, .{ bsp.Plane, .planes }, .{ bsp.Node, .nodes }, .{ bsp.Leaf, .leafs }, .{ i32, .leaf_surfaces }, .{ i32, .leaf_brushes }, .{ bsp.Model, .models }, .{ bsp.Brush, .brushes }, .{ bsp.BrushSide, .brush_sides }, .{ bsp.DrawVert, .draw_verts }, .{ bsp.Surface, .surfaces } }) |t| {
        const n: i32 = cast(i32, e.count(t[0], t[1]));
        try values.appendSlice(gpa, &.{ n - 1, n, n + 1, -n - 1 });
    }
    var loaded: usize = 0;
    var refused: usize = 0;
    const words = (map.len - @sizeOf(bsp.Header)) / 4;
    for (0..words) |w| {
        const at = @sizeOf(bsp.Header) + 4 * w;
        const old = std.mem.readInt(i32, map[at..][0..4], .little);
        for (values.items) |v| {
            std.mem.writeInt(i32, map[at..][0..4], v, .little);
            errdefer std.debug.print("word {d} (byte {d}) = {d}\n", .{ w, at, v });
            if (try loadDamaged(map, w)) |_| refused += 1 else loaded += 1;
        }
        std.mem.writeInt(i32, map[at..][0..4], old, .little);
    }
    std.debug.print("boundary sweep: {d} words, {d} loaded, {d} refused\n", .{ words, loaded, refused });
}

test "patches with wild control points load the same both ways" {
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    var refused: usize = 0;
    var tested: usize = 0;
    for (0..fuzzCount(3000) / 10) |i| {
        const map = try makeMap(r.int(u64));
        defer gpa.free(map);
        const e: Edit = .{ .map = map };
        const nv = e.count(bsp.DrawVert, .draw_verts);
        if (nv == 0) continue;
        tested += 1;
        // Some points far off, not numbers, or wound into spirals; or a
        // whole patch's points equal (degenerate) or its edges equal (wrap).
        switch (r.uintLessThan(u8, 4)) {
            0 => for (0..1 + r.uintLessThan(usize, 4)) |_| {
                const v = e.record(bsp.DrawVert, .draw_verts, r.uintLessThan(usize, nv));
                const wild = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, 1e-30, 65536, std.math.floatMax(f32) };
                v.xyz[r.uintLessThan(usize, 3)] = wild[r.uintLessThan(usize, wild.len)];
            },
            1 => for (0..nv) |k| {
                const a: f32 = cast(f32, k) * 2.4;
                const rad: f32 = 1 + cast(f32, k % 7) * 300;
                e.record(bsp.DrawVert, .draw_verts, k).xyz = .{ @cos(a) * rad, @sin(a) * rad, cast(f32, k) * (r.float(f32) * 2000 - 1000) };
            },
            2 => {
                const p = e.record(bsp.DrawVert, .draw_verts, 0).xyz;
                for (0..nv) |k| e.record(bsp.DrawVert, .draw_verts, k).xyz = p;
            },
            else => for (0..nv) |k| {
                const v = e.record(bsp.DrawVert, .draw_verts, k);
                v.xyz = .{ @round(v.xyz[0] / 64) * 64, @round(v.xyz[1] / 64) * 64, r.float(f32) * 1e6 };
            },
        }
        errdefer std.debug.print("wild patch map {d}\n", .{i});
        if (try compareLoad(map, "maps/test.bsp") == .refused) {
            refused += 1;
            continue;
        }
        try checkInvariants();
        try queries(i, 100);
    }
    std.debug.print("wild patches: {d} maps, {d} refused\n", .{ tested, refused });
}

// ---- curved surfaces ----------------------------------------------------------

extern fn cm_try_patch(ref: c_int, width: c_int, height: c_int, points: [*][3]f32, out: *?*patchcollide.PatchCollide) c_int;
extern fn cm_compare_patch_collide(p: *const patchcollide.PatchCollide, q: *const patchcollide.PatchCollide) ?[*:0]const u8;
extern fn cm_set_curve_clip(on: c_int) void;
extern fn cm_set_debug_surface(value: c_int) void;
extern fn cm_clear_level_patches() void;
extern fn ref_CM_TraceThroughPatchCollide(tw: *boxtrace.TraceWork, pc: *const patchcollide.PatchCollide) void;
extern fn ref_CM_PositionTestInPatchCollide(tw: *boxtrace.TraceWork, pc: *const patchcollide.PatchCollide) c_int;
extern fn ref_CM_DrawDebugSurface(drawPoly: *const fn (c_int, c_int, [*]f32) callconv(.c) void) void;

/// What CM_DrawDebugSurface drew: a running hash of every polygon but the
/// "debug block" (color 2), the first grid square each side found with
/// mixed border sides since it started, which the damaged maps loaded on
/// the Zig side alone make differ.
var drawn: struct { polys: usize = 0, hash: std.hash.Wyhash = .init(0) } = .{};

fn drawPoly(color: c_int, numPoints: c_int, points: [*]f32) callconv(.c) void {
    drawn.polys += 1;
    if (color == 2) return;
    drawn.hash.update(std.mem.asBytes(&color));
    drawn.hash.update(std.mem.sliceAsBytes(points[0..cast(usize, numPoints * 3)]));
}

fn drawDebug(ref: bool) struct { usize, u64 } {
    drawn = .{};
    if (ref) ref_CM_DrawDebugSurface(&drawPoly) else patchcollide.CM_DrawDebugSurface(&drawPoly);
    return .{ drawn.polys, drawn.hash.final() };
}

/// A value near an epsilon of cm_patch.c: on it as a float, an ulp or
/// two either side, or a little off.
fn nearEpsilon(r: std.Random, eps: f32) f32 {
    const e = if (r.boolean()) eps else -eps;
    return switch (r.uintLessThan(u8, 4)) {
        0 => e,
        1 => std.math.nextAfter(f32, e, std.math.inf(f32)),
        2 => std.math.nextAfter(f32, e, -std.math.inf(f32)),
        else => e * (1 + (r.float(f32) - 0.5) * 0.01),
    };
}

/// width by height control points, packed as rows, of a random patch
/// shaped to reach cm_patch.c's edge cases: flat and axial, curved, at
/// the subdivision threshold, wrapped (first and last columns or rows
/// within 0.1), with repeated columns or rows, or with points on a line.
fn randomPatch(r: std.Random, pts: *[33 * 33][3]f32) [2]c_int {
    const sizes = [_]c_int{ 3, 3, 3, 5, 5, 7, 9, 17, 33 };
    const w = sizes[r.uintLessThan(usize, sizes.len)];
    const h = sizes[r.uintLessThan(usize, sizes.len - 2)];
    const W: usize = cast(usize, w);
    const H: usize = cast(usize, h);

    // Steps along the rows and columns, and the way bumps go: axial
    // (with the patch on a whole-numbered plane) or slanted.
    const axial = r.boolean();
    var su: [3]f32 = .{ 0, 0, 0 };
    var sv: [3]f32 = .{ 0, 0, 0 };
    var n: [3]f32 = .{ 0, 0, 0 };
    if (axial) {
        const a = r.uintLessThan(usize, 3);
        su[(a + 1) % 3] = @round(4 + r.float(f32) * 60);
        sv[(a + 2) % 3] = @round(4 + r.float(f32) * 60);
        n[a] = if (r.boolean()) 1 else -1;
    } else {
        su = boxtraceScale(randomDir(r), 4 + r.float(f32) * 60);
        sv = boxtraceScale(randomDir(r), 4 + r.float(f32) * 60);
        n = randomDir(r);
    }
    var origin: [3]f32 = undefined;
    for (0..3) |k| origin[k] = if (axial) @round((r.float(f32) * 2 - 1) * 1024) else (r.float(f32) * 2 - 1) * 1024;
    if (axial and r.boolean()) origin = .{ 0, 0, 0 };

    const kind = r.uintLessThan(u8, 6);
    const amp: f32 = switch (kind) {
        0 => 0, // flat
        1 => @round(r.float(f32) * 96), // curved
        // at the threshold: a bump of 32 puts the curve 16 off its chord
        2 => nudge(r, 32),
        else => r.float(f32) * 48,
    };
    for (0..H) |j| {
        for (0..W) |i| {
            // control points between the interpolating ones bulge
            const odd = (i & 1) == 1 or (j & 1) == 1;
            const bump: f32 = switch (kind) {
                0 => 0,
                1, 2 => if (odd) amp else 0,
                else => if (r.uintLessThan(u8, 3) == 0) amp * (r.float(f32) * 2 - 1) else 0,
            };
            const fi: f32 = cast(f32, i);
            const fj: f32 = cast(f32, j);
            for (0..3) |k| pts[j * W + i][k] = origin[k] + su[k] * fi + sv[k] * fj + n[k] * bump;
        }
    }

    // Wrapped: the last column (or row) on the first, or within an
    // epsilon of it on one axis.
    if (r.uintLessThan(u8, 3) == 0) {
        const cols = r.boolean();
        const k = r.uintLessThan(usize, 3);
        const d = if (r.boolean()) 0 else nearEpsilon(r, 0.1);
        for (0..(if (cols) H else W)) |m| {
            const first = if (cols) m * W else m;
            const last = if (cols) m * W + W - 1 else (H - 1) * W + m;
            pts[last] = pts[first];
            pts[last][k] += d;
        }
    }
    // Repeated columns or rows (one to three), or within an epsilon.
    if (r.uintLessThan(u8, 3) == 0) {
        const cols = r.boolean();
        const at = r.uintLessThan(usize, (if (cols) W else H) - 1);
        const reps = 1 + r.uintLessThan(usize, 3);
        const k = r.uintLessThan(usize, 3);
        for (1..reps + 1) |rep| {
            const to = at + rep;
            if ((if (cols) W else H) <= to) break;
            for (0..(if (cols) H else W)) |m| {
                const src = if (cols) m * W + at else at * W + m;
                const dst = if (cols) m * W + to else to * W + m;
                pts[dst] = pts[src];
                if (r.boolean()) pts[dst][k] += nearEpsilon(r, 0.1);
            }
        }
    }
    // Points on a line: a row, a column, or the whole patch.
    if (r.uintLessThan(u8, 5) == 0) {
        const all = r.uintLessThan(u8, 3) == 0;
        const row = r.uintLessThan(usize, H);
        for (0..H) |j| {
            if (!all and j != row) continue;
            for (0..W) |i| {
                const t: f32 = cast(f32, i + j);
                for (0..3) |k| pts[j * W + i][k] = origin[k] + su[k] * t;
            }
        }
    }
    // Now and then a point moved by an ulp or more.
    if (r.boolean()) {
        for (0..r.uintLessThan(usize, 4)) |_| {
            const p = r.uintLessThan(usize, W * H);
            const k = r.uintLessThan(usize, 3);
            pts[p][k] = nudge(r, pts[p][k]);
        }
    }
    return .{ w, h };
}

test "curved surfaces: facets, traces and the debug surface match cm_patch.c" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    var pts: [33 * 33][3]f32 = undefined;
    var made: usize = 0;
    var refused: usize = 0;
    var hits: usize = 0;
    var solid: usize = 0;
    var point_hits: usize = 0;
    cm_reset();
    defer cm_reset();
    for (0..fuzzCount(3000) * 2) |iter| {
        errdefer std.debug.print("patch {d}\n", .{iter});
        if (iter % 64 == 0) {
            cm_clear_level_patches();
            cm_reset();
        }
        const size = randomPatch(r, &pts);
        var zpc: ?*patchcollide.PatchCollide = null;
        var rpc: ?*patchcollide.PatchCollide = null;
        const zr = cm_try_patch(0, size[0], size[1], &pts, &zpc);
        var zerr: [256]u8 = undefined;
        const zmsg = try std.fmt.bufPrint(&zerr, "{s}", .{std.mem.span(cm_error())});
        const rr = cm_try_patch(1, size[0], size[1], &pts, &rpc);
        try std.testing.expectEqual(rr, zr);
        if (rr != 0) {
            try std.testing.expectEqualStrings(std.mem.span(cm_error()), zmsg);
            refused += 1;
            continue;
        }
        made += 1;
        if (cm_compare_patch_collide(zpc.?, rpc.?)) |d| {
            std.debug.print("{d}x{d}: {s}\n", .{ size[0], size[1], d });
            return error.PatchesDiffer;
        }

        // Traces and position tests in and around the patch: boxes,
        // points and capsules, from near a control point along its
        // normal-ish, or anywhere in its bounds.
        cm_set_curve_clip(@intFromBool(iter % 7 != 3));
        const pc = zpc.?;
        const W: usize = cast(usize, size[0]);
        const H: usize = cast(usize, size[1]);
        for (0..24) |_| {
            var tw = randomWork(r);
            if (r.uintLessThan(u8, 4) == 0) {
                tw.size = @splat(@splat(0));
                tw.offsets = @splat(@splat(0));
                tw.isPoint = 1;
                tw.sphere.use = 0;
            }
            const p = pts[r.uintLessThan(usize, W * H)];
            switch (r.uintLessThan(u8, 4)) {
                // near a control point
                0 => {
                    const d = randomDir(r);
                    for (0..3) |k| tw.start[k] = nudge(r, p[k] + d[k] * r.float(f32) * 48);
                },
                // on one (a point exactly on the patch's planes), or a
                // box flush with them on an axis, or a little off
                1 => {
                    tw.start = p;
                    const a = r.uintLessThan(usize, 3);
                    const off = tw.size[r.uintLessThan(usize, 2)][a];
                    tw.start[a] = p[a] - off + switch (r.uintLessThan(u8, 3)) {
                        0 => 0,
                        1 => nearEpsilon(r, 0.125),
                        else => (r.float(f32) * 2 - 1) * 0.125,
                    };
                },
                // anywhere about it
                else => for (0..3) |k| {
                    tw.start[k] = pc.bounds[0][k] - 16 + r.float(f32) * (pc.bounds[1][k] - pc.bounds[0][k] + 32);
                },
            }
            switch (r.uintLessThan(u8, 5)) {
                0 => tw.end = tw.start,
                1 => for (0..3) |k| {
                    tw.end[k] = tw.start[k] + nudge(r, (r.float(f32) * 2 - 1) * 4);
                },
                // along one axis: parallel to the axial planes of the others
                2 => {
                    tw.end = tw.start;
                    const a = r.uintLessThan(usize, 3);
                    tw.end[a] += (r.float(f32) * 2 - 1) * 128;
                },
                else => {
                    const d = randomDir(r);
                    for (0..3) |k| tw.end[k] = tw.start[k] + d[k] * r.float(f32) * 256;
                },
            }
            setBounds(&tw);
            var a = tw;
            var b = tw;
            if (std.mem.eql(f32, &tw.start, &tw.end)) {
                const za = patchcollide.CM_PositionTestInPatchCollide(&a, pc);
                const rb = ref_CM_PositionTestInPatchCollide(&b, rpc.?);
                try std.testing.expectEqual(rb, za);
                solid += cast(usize, za);
            }
            patchcollide.CM_TraceThroughPatchCollide(&a, pc);
            ref_CM_TraceThroughPatchCollide(&b, rpc.?);
            try expectSameWork(&a, &b, "patch trace");
            hits += @intFromBool(a.trace.fraction < tw.trace.fraction);
            point_hits += @intFromBool(a.trace.fraction < tw.trace.fraction and tw.isPoint != 0);
        }

        // The debug surface of the patch last hit, both ways.
        cm_set_debug_surface(if (iter % 5 == 0) 2 else 1);
        try std.testing.expectEqual(drawDebug(true), drawDebug(false));
    }
    cm_set_debug_surface(0);
    std.debug.print("patches: {d} made, {d} refused; {d} traces hit ({d} points), {d} started inside\n", .{ made, refused, hits, point_hits, solid });
}
