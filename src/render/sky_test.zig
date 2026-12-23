//! The sky, flares and shadows (sky.zig, flares.zig, shadows.zig) vs. the C they
//! replaced (code/renderer/tr_sky.c, tr_flares.c, tr_shadows.c, through
//! test/r_sky_ref.c): random games, the same for both.  Each side runs the
//! whole of one, as it remembers things from frame to frame.
//!
//! R_SKY_FUZZ=n: n random games (2000).  R_SKY_BENCH=1 times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
comptime {
    _ = @import("sky.zig");
    _ = @import("sun.zig");
    _ = @import("flares.zig");
    _ = @import("shadows.zig");
}

const testing = std.testing;

/// image.zig's, for sun.zig
export fn R_ImageBrightness(_: [*:0]const u8, _: c_int, _: [*]f32, _: [*]f32) bool {
    return false;
}
const tr = &c.tr;
const tess = &c.tess;
const backEnd = &c.backEnd;
const Vec3 = [3]f32;

extern fn u_start(ref: c_int, seed: c_uint) void;
extern fn u_cvar(i: c_int, value: f32) void;
extern fn u_run(f: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) c_int;
extern fn u_log(len: *usize) [*]const u8;
extern fn u_quiet(on: c_int) void;
extern fn u_junk() void;
extern fn u_state() void;

/// Either side, with the same names
fn Side(comptime prefix: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) *const T {
            return @extern(*const T, .{ .name = prefix ++ name });
        }
    };
    const V = fn () callconv(.c) void;
    return struct {
        const initClouds = F.f("R_InitSkyTexCoords", fn (f32) callconv(.c) void);
        const sky = F.f("RB_StageIteratorSky", V);
        const sun = F.f("RB_DrawSun", V);
        const clearFlares = F.f("R_ClearFlares", V);
        const addFlare = F.f("RB_AddFlare", fn (?*anyopaque, c_int, [*c]const f32, [*c]const f32, [*c]const f32) callconv(.c) void);
        const renderFlares = F.f("RB_RenderFlares", V);
        const volumes = F.f("RB_ShadowTessEnd", V);
        const darken = F.f("RB_ShadowFinish", V);
        const flatten = F.f("RB_ProjectionShadowDeform", V);
    };
}
const C = Side("ref_");
const Z = Side("");

const Cvar = enum(c_int) { flares, flare_size, flare_fade, flare_coeff, fastsky, showsky, draw_sun, shadows };

fn set(which: Cvar, value: f32) void {
    u_cvar(@backingInt(which), value);
}

// ---- random games ----------------------------------------------------------

fn pick(r: std.Random, n: usize) usize {
    return r.uintLessThan(usize, n);
}

fn chance(r: std.Random, n: usize) bool {
    return pick(r, n) == 0;
}

fn num(r: std.Random, size: f32) f32 {
    return switch (pick(r, 20)) {
        0 => 0,
        1 => -0.0,
        2 => if (chance(r, 30)) std.math.nan(f32) else size,
        else => (r.float(f32) * 2 - 1) * size,
    };
}

fn vec(r: std.Random, size: f32) Vec3 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

fn matrix(r: std.Random) [16]f32 {
    var m: [16]f32 = undefined;
    for (&m) |*x| x.* = num(r, 3);
    return m;
}

const identity: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

const Light = struct { point: Vec3, color: Vec3, normal: Vec3, fog: c_int };
var lights: [170]Light = undefined;
var images: [10]c.image_t = undefined;
var shaders: [3]c.shader_t = undefined;
var stages: [c.MAX_SHADER_STAGES]c.shaderStage_t = undefined;
var stage_list: [c.MAX_SHADER_STAGES][*c]c.shaderStage_t = undefined;
var world: c.world_t = undefined;
var entity: c.trRefEntity_t = undefined;

/// One view
fn newView(r: std.Random, scene: c_int, portal: bool) void {
    const v = &backEnd.viewParms;
    v.frameSceneNum = scene;
    v.isPortal = @intFromBool(portal);
    v.viewportX = cast(c_int, pick(r, 50));
    v.viewportY = cast(c_int, pick(r, 50));
    v.viewportWidth = cast(c_int, 100 + pick(r, 1900));
    v.viewportHeight = cast(c_int, 100 + pick(r, 1000));
    v.zFar = 500 + r.float(f32) * 9000;
    v.@"or".origin = vec(r, 900);
    v.world.modelMatrix = identity;
    if (chance(r, 3)) v.world.modelMatrix[12..15].* = vec(r, 40);
    if (chance(r, 9)) v.world.modelMatrix = matrix(r);
    v.projectionMatrix = .{
        1, 0,   0,                              0,
        0, 1.3, 0,                              0,
        0, 0,   -(v.zFar + 4) / (v.zFar - 4),   -1,
        0, 0,   -2 * v.zFar * 4 / (v.zFar - 4), 0,
    };
    if (chance(r, 12)) v.projectionMatrix = matrix(r);
    backEnd.@"or" = v.world;
    backEnd.skyRenderedThisView = c.qfalse;
}

/// Triangles around the viewer, or a closed body, in the batch
fn newBatch(r: std.Random, triangles: usize, size: f32) void {
    u_junk();
    const around = backEnd.viewParms.@"or".origin;
    // (shadows need room for twice as many)
    const half = c.SHADER_MAX_VERTEXES / 2;
    const verts = if (300 < triangles and chance(r, 4)) half - 1 + pick(r, 2) else 3 + pick(r, @min(triangles * 2 + 1, 900));
    for (tess.xyz[0..verts]) |*v| {
        const p = vec(r, if (chance(r, 400)) 1e12 else size);
        v[0..3].* = .{ p[0] + around[0], p[1] + around[1], p[2] + around[2] };
    }
    // neighbours share edges, the other way around
    for (0..triangles) |i| {
        const t = tess.indexes[i * 3 ..][0..3];
        for (t) |*index| index.* = cast(c_uint, pick(r, verts));
        if (i != 0 and !chance(r, 4)) {
            const before = tess.indexes[(i - 1) * 3 ..][0..3];
            t[0] = before[1];
            t[1] = before[0];
        }
    }
    tess.numVertexes = cast(c_int, verts);
    tess.numIndexes = cast(c_int, triangles * 3);
}

const Game = struct {
    seed: u64,

    fn run(comptime S: type, g: *const Game) void {
        var prng = std.Random.DefaultPrng.init(g.seed);
        const r = prng.random();
        u_start(@intFromBool(S == C), @truncate(g.seed));
        set(.flares, if (chance(r, 9)) 0 else 1);
        set(.flare_size, if (chance(r, 4)) num(r, 200) else 40);
        set(.flare_fade, if (chance(r, 4)) num(r, 9) else 7);
        set(.flare_coeff, if (chance(r, 4)) num(r, 300) else if (chance(r, 3)) 0 else 150);
        set(.fastsky, if (chance(r, 20)) 1 else 0);
        set(.showsky, if (chance(r, 6)) 1 else 0);
        set(.draw_sun, if (chance(r, 6)) 0 else 1);
        set(.shadows, if (chance(r, 6)) 1 else 2);
        c.glConfig.stencilBits = if (chance(r, 12)) 0 else 8;

        for (&images, 0..) |*image, i| {
            image.* = std.mem.zeroes(c.image_t);
            image.texnum = cast(c_uint, i + 1);
        }
        for (&shaders) |*s| s.* = std.mem.zeroes(c.shader_t);
        tr.defaultImage = &images[0];
        tr.whiteImage = &images[1];
        tr.sunShader = &shaders[0];
        tr.flareShader = &shaders[1];
        tr.identityLight = ([_]f32{ 1, 0.5 })[pick(r, 2)];
        tr.sunDirection = vec(r, 1);
        world = std.mem.zeroes(c.world_t);
        world.numfogs = cast(c_int, 1 + pick(r, 4));
        if (!chance(r, 5)) tr.world = &world;
        const sky = &shaders[2];
        sky.isSky = c.qtrue;
        if (!chance(r, 6)) {
            for (&sky.sky.outerbox, 0..) |*box, i| box.* = &images[if (chance(r, 9)) 0 else 2 + i];
        }
        sky.sky.cloudHeight = if (chance(r, 4)) 0 else if (chance(r, 5)) num(r, 9000) else 512;
        S.initClouds(sky.sky.cloudHeight);
        S.clearFlares();
        for (&lights) |*l| l.* = .{
            .point = .{ num(r, 300), num(r, 300), -1 - r.float(f32) * 900 },
            .color = .{ r.float(f32), r.float(f32), if (chance(r, 6)) num(r, 900) else r.float(f32) },
            .normal = if (chance(r, 3)) @splat(0) else vec(r, 1),
            .fog = cast(c_int, pick(r, 5)),
        };
        // some have more than fit
        const light_count = if (chance(r, 6)) lights.len else pick(r, 20);

        backEnd.refdef.time = cast(c_int, pick(r, 100000));
        backEnd.viewParms.frameCount = cast(c_int, pick(r, 100));
        for (0..1 + pick(r, 12)) |_| {
            backEnd.refdef.time += cast(c_int, pick(r, 150));
            backEnd.viewParms.frameCount += if (chance(r, 15)) 3 else 1;
            for (0..1 + pick(r, 3)) |scene| {
                newView(r, cast(c_int, scene), chance(r, 4));
                const views_lights = pick(r, light_count + 1);
                for (lights[0..if (chance(r, 4)) views_lights else light_count]) |*l|
                    S.addFlare(l, l.fog, &l.point, &l.color, if (chance(r, 9)) null else &l.normal);
                for (0..pick(r, 3)) |_| switch (pick(r, 4)) {
                    0, 1 => {
                        newBatch(r, if (chance(r, 4)) pick(r, 60) else pick(r, 5), ([_]f32{ 30, 3000, 3000, 3000, 0.05 })[pick(r, 5)]);
                        tess.shader = sky;
                        stage_list = @splat(null);
                        tess.xstages = &stage_list;
                        for (stage_list[0..pick(r, c.MAX_SHADER_STAGES + 1)], 0..) |*to, i| to.* = &stages[i];
                        S.sky();
                    },
                    2 => {
                        backEnd.currentEntity = &entity;
                        entity.lightDir = vec(r, 1);
                        newBatch(r, if (chance(r, 3)) pick(r, 600) else pick(r, 40), 60);
                        S.volumes();
                    },
                    else => {
                        backEnd.currentEntity = &entity;
                        entity.lightDir = vec(r, 1);
                        entity.e.shadowPlane = num(r, 50);
                        backEnd.@"or".origin = vec(r, 50);
                        backEnd.@"or".axis = .{ vec(r, 1), vec(r, 1), vec(r, 1) };
                        newBatch(r, pick(r, 40), 60);
                        S.flatten();
                        u_state();
                        backEnd.@"or" = backEnd.viewParms.world;
                    },
                };
                tess.numVertexes = 0;
                if (chance(r, 3)) S.sun();
                S.darken();
                S.renderFlares();
                tess.numVertexes = 0;
                u_state();
            }
            if (chance(r, 40)) S.clearFlares();
            if (chance(r, 30)) set(.flare_coeff, num(r, 300));
        }
    }

    fn zig(arg: ?*anyopaque) callconv(.c) void {
        run(Z, @ptrCast(@alignCast(arg)));
    }
    fn ref(arg: ?*anyopaque) callconv(.c) void {
        run(C, @ptrCast(@alignCast(arg)));
    }
};

fn logged() []const u8 {
    var len: usize = 0;
    const p = u_log(&len);
    return p[0..len];
}

var last: std.ArrayList(u8) = .empty;

fn both(seed: u64) !void {
    var g: Game = .{ .seed = seed };
    const ref_failed = u_run(&Game.ref, &g);
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, logged());
    const failed = u_run(&Game.zig, &g);
    const mine = logged();
    if (ref_failed == failed and std.mem.eql(u8, last.items, mine)) return;
    var i: usize = 0;
    while (i < last.items.len and i < mine.len and last.items[i] == mine[i]) i += 1;
    const from = if (std.mem.findScalarLast(u8, mine[0..i], '\n')) |x| x + 1 else 0;
    std.debug.print("seed {d}, after:\n{s}\nC:\n{s}\nZig:\n{s}\n", .{ seed, mine[from -| 500..from], last.items[from..@min(from + 300, last.items.len)], mine[from..@min(from + 300, mine.len)] });
    return error.Different;
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

test "random games" {
    const times = try std.fmt.parseInt(usize, env("R_SKY_FUZZ") orelse "2000", 10);
    const what = [_][]const u8{
        "clouds: 0 verts", "clouds: 405 verts", "depth range 0 0", "depth range 1 1", "sun fog",   "flare fog 2", "fog 2 of 1",
        "test 1",          "clip none",         "stencil 1",       "stencil 2",       "stencil 3", "sky 1",       "color 255",
        "image 8",         " 81 verts",         "entity 1",
    };
    var seen: [what.len]usize = @splat(0);
    for (0..times) |seed| {
        try both(seed);
        for (&seen, what) |*n, s| n.* += std.mem.count(u8, logged(), s);
    }
    for (seen, what) |n, s| {
        if (env("R_SKY_FUZZ") != null) std.debug.print("{s}: {d}\n", .{ s, n });
        if (n == 0) {
            std.debug.print("never: {s}\n", .{s});
            return error.Missing;
        }
    }
}

/// A sky all around the viewer, with all eight stages
fn allAround() void {
    const corners = [8]Vec3{ .{ -9, -9, -9 }, .{ 9, -9, -9 }, .{ -9, 9, -9 }, .{ 9, 9, -9 }, .{ -9, -9, 9 }, .{ 9, -9, 9 }, .{ -9, 9, 9 }, .{ 9, 9, 9 } };
    const quads = [6][4]u8{ .{ 0, 1, 3, 2 }, .{ 4, 5, 7, 6 }, .{ 0, 1, 5, 4 }, .{ 2, 3, 7, 6 }, .{ 0, 2, 6, 4 }, .{ 1, 3, 7, 5 } };
    for (tess.xyz[0..8], corners) |*to, p| to.* = .{ p[0] * 100, p[1] * 100, p[2] * 100, 0 };
    for (quads, 0..) |q, i| tess.indexes[i * 6 ..][0..6].* = .{ q[0], q[1], q[2], q[0], q[2], q[3] };
    tess.numVertexes = 8;
    tess.numIndexes = 36;
    shaders[2] = std.mem.zeroes(c.shader_t);
    shaders[2].sky.cloudHeight = 512;
    tess.shader = &shaders[2];
    stage_list = @splat(&stages[0]);
    tess.xstages = &stage_list;
    backEnd.viewParms.zFar = 4000;
}

fn logHas(text: []const u8) !void {
    if (std.mem.find(u8, logged(), text) == null) {
        std.debug.print("no {s} in:\n{s}\n", .{ text, logged() });
        return error.Missing;
    }
}

fn skyOf(comptime S: type) *const fn (?*anyopaque) callconv(.c) void {
    return &struct {
        fn f(_: ?*anyopaque) callconv(.c) void {
            S.initClouds(512);
            allAround();
            S.sky();
        }
    }.f;
}

test "clouds of many stages fit in the batch" {
    inline for (.{ C, Z }) |S| {
        for (std.enums.values(Cvar)) |v| set(v, 0);
        u_start(@intFromBool(S == C), 1);
        try testing.expectEqual(0, u_run(skyOf(S), null));
        try logHas("clouds: 405 verts");
    }
}

test "a sky very far away has all its sides" {
    inline for (.{ C, Z }) |S| {
        for (std.enums.values(Cvar)) |v| set(v, 0);
        u_start(@intFromBool(S == C), 1);
        S.initClouds(512);
        allAround();
        // above, up to the horizon: nearly 2^31 of the size of the box
        const far = 3e9;
        tess.xyz[0..4].* = .{ .{ -far, -far, 0.3, 0 }, .{ far, -far, 0.3, 0 }, .{ far, far, 0.3, 0 }, .{ -far, far, 0.3, 0 } };
        tess.indexes[0..6].* = .{ 0, 1, 2, 0, 2, 3 };
        tess.numIndexes = 6;
        S.sky();
        try logHas(" verts");
        try testing.expect(std.mem.find(u8, logged(), "clouds: 0 verts") == null);
    }
}

test "a flare that is too bright isn't dark" {
    inline for (.{ C, Z }) |S| {
        for (std.enums.values(Cvar)) |v| set(v, 0);
        u_start(@intFromBool(S == C), 1);
        set(.flares, 1);
        set(.flare_size, 40);
        set(.flare_fade, 1000);
        shaders[1] = std.mem.zeroes(c.shader_t);
        tr.flareShader = &shaders[1];
        var prng = std.Random.DefaultPrng.init(5);
        S.clearFlares();
        newView(prng.random(), 0, false);
        backEnd.viewParms.world.modelMatrix = identity;
        backEnd.@"or".modelMatrix = identity;
        backEnd.refdef.time = 5000;
        backEnd.viewParms.frameCount = 8;
        // 24 units away nothing hides it
        S.addFlare(&lights[0], 0, &Vec3{ 0, 0, -20 }, &Vec3{ 4, 4, 4 }, null);
        S.renderFlares();
        try logHas("color 255 255 255 255");
    }
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}

test "speed" {
    if (env("R_SKY_BENCH") == null) return error.SkipZigTest;
    u_quiet(1);
    defer u_quiet(0);
    const Kind = enum { sky, volumes, flatten, flares };
    for (std.enums.values(Kind)) |kind| {
        var best: [2]u64 = @splat(std.math.maxInt(u64));
        for (0..400) |_| inline for (.{ C, Z }, 0..) |S, k| {
            var prng = std.Random.DefaultPrng.init(1);
            const r = prng.random();
            for (std.enums.values(Cvar)) |v| set(v, 0);
            u_start(@intFromBool(S == C), 1);
            set(.flares, 1);
            set(.flare_size, 40);
            set(.flare_fade, 7);
            c.glConfig.stencilBits = 8;
            tr.flareShader = &shaders[1];
            S.initClouds(512);
            S.clearFlares();
            newView(r, 0, false);
            entity.lightDir = .{ 0.3, 0.2, 0.9 };
            backEnd.currentEntity = &entity;
            switch (kind) {
                .sky => {
                    allAround();
                    shaders[2].sky.outerbox = @splat(&images[2]);
                },
                .volumes, .flatten => newBatch(r, 500, 60),
                .flares => for (lights[0..50]) |*l| {
                    l.* = .{ .point = .{ num(r, 99), num(r, 99), -200 }, .color = @splat(1), .normal = @splat(0), .fog = 0 };
                },
            }
            const from = now();
            switch (kind) {
                .sky => S.sky(),
                .volumes => S.volumes(),
                .flatten => S.flatten(),
                .flares => {
                    for (lights[0..50]) |*l| S.addFlare(l, 0, &l.point, &l.color, &l.normal);
                    S.renderFlares();
                },
            }
            best[k] = @min(best[k], now() - from);
        };
        std.debug.print("{s:<10} C {d:>8} ns   Zig {d:>8} ns   {d:.2}\n", .{
            @tagName(kind), best[0], best[1], cast(f64, best[1]) / cast(f64, best[0]),
        });
    }
}
