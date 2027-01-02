//! Drawing with shaders (shade.zig, shade_calc.zig) vs. the C it replaced
//! (code/renderer/tr_shade.c and tr_shade_calc.c, through
//! test/r_shade_ref.c): the same batch gives the same draws with the same
//! vertexes to the last bit, the same messages and counters, and leaves the
//! same batch behind.
//!
//! R_SHADE_FUZZ=n draws n random batches (20000).  R_SHADE_BENCH=1 times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const shade = @import("shade.zig");
const prepare = @import("prepare.zig");
const states = @import("states.zig");

const testing = std.testing;
const tess = &shade.tess;
const V = c.SHADER_MAX_VERTEXES;

extern fn s_init() void;
extern fn s_cvar(i: c_int, value: c_int) void;
extern fn s_brightness(value: f32) void;
extern fn s_more(i: c_int, value: f32) void;
extern fn s_soft(value: f32) void;
extern fn s_run(ref: c_int, shader: *c.shader_t, fog: c_int, iterator: c_int, verts: c_int, indexes: c_int, dlights: c_int) void;
extern fn s_bench(ref: c_int, shader: *c.shader_t, fog: c_int, iterator: c_int, verts: c_int, indexes: c_int, dlights: c_int, times: c_int) void;
extern fn s_log(len: *usize) [*]const u8;
extern fn s_flare(ref: c_int, fog: c_int, color: c_uint) c_uint;
extern fn s_sizes(out: *[6]usize) void;

const Cvar = enum(c_int) { lightmap, vertex_light, ui_full_screen, dlight_backs, show_tris, show_normals, debug_sort, dlight_mode };

var images: [40]c.image_t = undefined;
var fogs: [4]c.fog_t = undefined;
var world: c.world_t = undefined;
var dlights: [32]c.dlight_t = undefined;
var entity: c.trRefEntity_t = undefined;
var stages: [c.MAX_SHADER_STAGES]c.shaderStage_t = undefined;
var mods: [c.MAX_SHADER_STAGES][2][c.TR_MAX_TEXMODS]c.texModInfo_t = undefined;
var shader: c.shader_t = undefined;

const Batch = struct { fog: c_int = 0, iterator: c_int = 0, verts: c_int, indexes: c_int, dlights: c_int = 0 };

fn one(ref: c_int, b: Batch) []const u8 {
    s_run(ref, &shader, b.fog, b.iterator, b.verts, b.indexes, b.dlights);
    var len: usize = 0;
    const p = s_log(&len);
    return p[0..len];
}

var tess_before: c.shaderCommands_t = undefined;
var tess_ref: c.shaderCommands_t = undefined;
var last: std.ArrayList(u8) = .empty;

/// Draws with both sides from the same state, and compares
fn both(b: Batch) ![]const u8 {
    const backend_before = c.backEnd;
    tess_before = tess.*;
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, one(1, b));
    tess_ref = tess.*;
    tess.* = tess_before;
    c.backEnd = backend_before;
    const got = one(0, b);
    if (!std.mem.eql(u8, last.items, got)) {
        const at = std.mem.findDiff(u8, last.items, got).?;
        const from = at -| 500;
        std.debug.print("{any}\n--- C:\n{s}\n--- Zig:\n{s}\n", .{ b, last.items[from..@min(last.items.len, at + 200)], got[from..@min(got.len, at + 200)] });
        differ("xyz", @ptrCast(&tess_ref.xyz), @ptrCast(&tess.xyz));
        differ("normal", @ptrCast(&tess_ref.normal), @ptrCast(&tess.normal));
        differ("st", @ptrCast(&tess_ref.svars.texcoords), @ptrCast(&tess.svars.texcoords));
        for (tess_ref.svars.colors, tess.svars.colors, 0..) |x, y, i| if (!std.meta.eql(x, y)) {
            std.debug.print("colors[{d}]: C {any}, Zig {any}\n", .{ i, x, y });
            break;
        };
        for (stages[0..1]) |s| std.debug.print("rgbGen {d} alphaGen {d} tcGen {d} {d}\n", .{ s.rgbGen, s.alphaGen, s.bundle[0].tcGen, s.bundle[1].tcGen });
        return error.Different;
    }
    return got;
}

fn differ(name: []const u8, a: *const [V * 4]f32, b: *const [V * 4]f32) void {
    for (a, b, 0..) |x, y, i| {
        if (@as(u32, @bitCast(x)) != @as(u32, @bitCast(y)) and !(x != x and y != y)) {
            std.debug.print("{s}[{d}]: C {d}, Zig {d}\n", .{ name, i, x, y });
            return;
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

/// Numbers as they come up: small, large, whole, and 0
fn num(r: std.Random, size: f32) f32 {
    return switch (r.uintLessThan(u32, 12)) {
        0 => 0,
        1 => 1,
        2 => @round((r.float(f32) * 2 - 1) * size),
        else => (r.float(f32) * 2 - 1) * size,
    };
}

fn vec(r: std.Random, size: f32) [3]f32 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

fn direction(r: std.Random) [3]f32 {
    const v: [3]f32 = .{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) };
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) + 1e-9;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn pick(r: std.Random, n: u32) c_uint {
    return r.uintLessThan(u32, n);
}

fn chance(r: std.Random, n: u32) c_uint {
    return @intFromBool(r.uintLessThan(u32, n) == 0);
}

fn wave(r: std.Random) c.waveForm_t {
    return .{
        // GF_NONE and GF_NOISE are errors nearly everywhere
        .func = cast(c_uint, if (r.uintLessThan(u32, 60) == 0) pick(r, 9) else 1 + pick(r, 5)),
        .base = num(r, 2),
        .amplitude = num(r, 3),
        .phase = num(r, 1),
        .frequency = num(r, 5),
    };
}

fn orientation(r: std.Random) c.orientationr_t {
    var o: c.orientationr_t = .{ .origin = vec(r, 3000), .axis = .{ direction(r), direction(r), direction(r) }, .viewOrigin = vec(r, 3000) };
    for (&o.modelMatrix) |*m| m.* = num(r, 1);
    return o;
}

fn setup(r: std.Random) void {
    const static = struct {
        var ready = false;
    };
    if (!static.ready) {
        s_init();
        static.ready = true;
    }
    for (&images, 0..) |*im, i| {
        im.* = .{ .texnum = cast(c_uint, i) };
    }
    for (&c.tr.scratchImage, 0..) |*im, i| im.* = &images[i];
    c.tr.whiteImage = &images[37];
    c.tr.dlightImage = &images[38];
    c.tr.fogImage = &images[39];
    c.tr.identityLight = ([_]f32{ 1, 1, 0.5, 0.25 })[pick(r, 4)];
    c.tr.identityLightByte = cast(c_int, 255 * c.tr.identityLight);
    world = std.mem.zeroes(c.world_t);
    world.fogs = &fogs;
    world.numfogs = fogs.len;
    c.tr.world = &world;
    c.tr.shadowShader = null;
    c.glConfig.hardwareType = cast(c_uint, if (chance(r, 20) != 0) c.GLHW_PERMEDIA2 else c.GLHW_GENERIC);
    for (0..7) |i| s_cvar(cast(c_int, i), cast(c_int, chance(r, 8)));
    s_cvar(@backingInt(Cvar.debug_sort), if (chance(r, 20) != 0) cast(c_int, pick(r, 17)) else 0);

    for (&fogs) |*f| f.* = .{
        .colorInt = r.int(c_uint),
        .tcScale = num(r, 0.01),
        .hasSurface = cast(c_uint, chance(r, 2)),
        .surface = direction(r) ++ [1]f32{num(r, 2000)},
    };
    for (&dlights) |*d| d.* = .{
        .color = .{ r.float(f32) * 1.5, r.float(f32), r.float(f32) },
        .radius = 10 + r.float(f32) * 800,
        .transformed = vec(r, 600),
        .additive = cast(c_int, chance(r, 3)),
    };

    const b = &c.backEnd;
    b.* = std.mem.zeroes(c.backEndState_t);
    b.refdef.floatTime = ([_]f32{ 0, 1, 60, 5000 })[pick(r, 4)] * r.float(f32);
    b.refdef.time = toTime(b.refdef.floatTime);
    b.refdef.num_dlights = cast(c_int, pick(r, 33));
    b.refdef.dlights = &dlights;
    for (&b.refdef.text) |*t| {
        const n = r.uintLessThan(usize, t.len);
        for (t[0..n]) |*ch| ch.* = if (chance(r, 4) != 0) ' ' else r.intRangeAtMost(u8, 1, 255);
    }
    b.viewParms.@"or" = orientation(r);
    b.viewParms.isMirror = cast(c_uint, chance(r, 4));
    b.@"or" = orientation(r);
    b.projection2D = cast(c_uint, chance(r, 10));

    entity = std.mem.zeroes(c.trRefEntity_t);
    r.bytes(&entity.e.shaderRGBA);
    entity.e.renderfx = @bitCast(r.int(c_uint));
    entity.e.nonNormalizedAxes = cast(c_uint, chance(r, 2));
    entity.e.axis = .{ if (chance(r, 10) != 0) @splat(0) else vec(r, 3), direction(r), direction(r) };
    entity.e.shaderTexCoord = .{ num(r, 5), num(r, 5) };
    entity.lightDir = direction(r);
    entity.ambientLight = .{ r.float(f32) * 255, r.float(f32) * 255, r.float(f32) * 255 };
    entity.directedLight = .{ r.float(f32) * 300, r.float(f32) * 300, r.float(f32) * 300 };
    entity.ambientLightInt = r.int(c_int);
    entity.e.reType = cast(c_uint, pick(r, 4));
    entity.e.radius = num(r, 200);
    entity.e.hModel = cast(c_int, pick(r, 4));
    s_soft(([_]f32{ 0, 1, 0.5, -1, std.math.nan(f32) })[pick(r, 5)]);
    c.tr.worldEntity = entity;
    b.currentEntity = if (chance(r, 2) != 0) &c.tr.worldEntity else &entity;
}

fn toTime(t: f32) c_int {
    return cast(c_int, t * 1000);
}

fn bundleOf(r: std.Random, at: usize, unit: usize, tc_gen: ?c_uint) c.textureBundle_t {
    var b = std.mem.zeroes(c.textureBundle_t);
    for (&b.image) |*im| im.* = &images[pick(r, images.len)];
    const no_image = unit == 1 and chance(r, 2) != 0;
    b.numImageAnimations = cast(c_int, if (chance(r, 3) != 0) pick(r, 9) else 1);
    b.imageAnimationSpeed = num(r, 10);
    b.tcGen = cast(c_uint, tc_gen orelse if (unit == 1 and chance(r, 3) != 0) 0 else 1 + pick(r, 6));
    // (what has an image always has coordinates: shader.zig)
    if (no_image or b.tcGen == c.TCGEN_BAD) b.image[0] = null;
    b.tcGenVectors = .{ vec(r, 0.1), vec(r, 0.1) };
    b.isVideoMap = cast(c_uint, chance(r, 30));
    b.videoMapHandle = cast(c_int, pick(r, 32));
    b.isLightmap = cast(c_uint, chance(r, 4));
    b.vertexLightmap = cast(c_uint, chance(r, 4));
    b.numTexMods = if (chance(r, 2) != 0) 0 else cast(c_int, pick(r, c.TR_MAX_TEXMODS + 1));
    b.texMods = &mods[at][unit];
    for (&mods[at][unit]) |*m| m.* = .{
        .type = cast(c_uint, if (chance(r, 40) != 0) pick(r, 10) else 1 + pick(r, 7)),
        .wave = wave(r),
        .matrix = .{ .{ num(r, 2), num(r, 2) }, .{ num(r, 2), num(r, 2) } },
        .translate = .{ num(r, 2), num(r, 2) },
        .scale = .{ num(r, 4), num(r, 4) },
        .scroll = .{ num(r, 4), num(r, 4) },
        .rotateSpeed = num(r, 360),
    };
    return b;
}

fn stageOf(r: std.Random, at: usize) c.shaderStage_t {
    var s = std.mem.zeroes(c.shaderStage_t);
    s.active = 1;
    s.bundle = .{ bundleOf(r, at, 0, null), bundleOf(r, at, 1, null) };
    s.rgbGen = cast(c_uint, pick(r, 13)); // one past the last
    s.alphaGen = cast(c_uint, pick(r, 11));
    s.rgbWave = wave(r);
    if (chance(r, 5) != 0) s.rgbWave.func = c.GF_NOISE;
    s.alphaWave = wave(r);
    r.bytes(&s.constantColor);
    s.stateBits = r.int(c_uint);
    s.adjustColorsForFog = cast(c_uint, pick(r, 5));
    return s;
}

fn newShader(r: std.Random, num_stages: usize, num_deforms: usize) void {
    shader = std.mem.zeroes(c.shader_t);
    @memcpy(shader.name[0..9], "test/one\x00");
    shader.sort = cast(f32, 1 + pick(r, 6));
    shader.surfaceFlags = ([_]c_int{ 0, 0, 0, c.SURF_NODLIGHT, c.SURF_SKY, 0x10 })[pick(r, 6)];
    shader.portalRange = if (chance(r, 20) != 0) 0 else 1 + r.float(f32) * 2000;
    shader.multitextureEnv = if (r.boolean()) c.GL_MODULATE else c.GL_ADD;
    shader.cullType = cast(c_uint, pick(r, 3));
    if (chance(r, 3) != 0) shader.shine = .{ r.float(f32), r.float(f32) };
    shader.polygonOffset = cast(c_uint, chance(r, 2));
    shader.fogPass = cast(c_uint, pick(r, 3));
    shader.numUnfoggedPasses = cast(c_int, num_stages);
    shader.timeOffset = if (chance(r, 4) != 0) num(r, 100) else 0;
    shader.clampTime = if (chance(r, 4) != 0) num(r, 10) else 0;
    for (0..num_stages) |i| {
        stages[i] = stageOf(r, i);
        shader.stages[i] = &stages[i];
    }
    shader.numDeforms = cast(c_int, num_deforms);
    for (&shader.deforms) |*d| d.* = .{
        .deformation = cast(c_uint, pick(r, 17)),
        .moveVector = vec(r, 10),
        .deformationWave = wave(r),
        .deformationSpread = num(r, 0.1),
        .bulgeWidth = num(r, 10),
        .bulgeHeight = num(r, 10),
        .bulgeSpeed = num(r, 10),
    };
}

/// Fills the whole batch, also what is past the vertexes; returns its size
fn fill(r: std.Random, quads: bool) Batch {
    const size = ([_]f32{ 10, 500, 4000 })[pick(r, 3)];
    const at = vec(r, size);
    for (&tess.xyz, &tess.normal, &tess.texCoords, &tess.vertexColors) |*v, *n, *st, *color| {
        const d = vec(r, size / 4);
        v.* = .{ at[0] + d[0], at[1] + d[1], at[2] + d[2], num(r, 1) };
        n.* = direction(r) ++ [1]f32{num(r, 1)};
        st.* = .{ .{ num(r, 4), num(r, 4) }, .{ r.float(f32), r.float(f32) } };
        r.bytes(color);
    }
    r.bytes(@ptrCast(&tess.svars.colors));
    for (&tess.svars.texcoords) |*unit| for (unit) |*st| {
        st.* = .{ num(r, 1), num(r, 1) };
    };
    tess.constantColor255 = @splat(@splat(255));
    tess.xyz[V - 1][0] = 0;

    const verts: u32 = switch (pick(r, 4)) {
        0 => 1 + pick(r, 8),
        1 => 1 + pick(r, V - 1),
        else => 1 + pick(r, 100),
    };
    if (!quads) {
        const indexes = 3 * (1 + pick(r, if (chance(r, 10) != 0) 1999 else 150));
        for (tess.indexes[0..indexes]) |*i| i.* = pick(r, verts);
        @memset(tess.indexes[indexes..], 0);
        return .{ .verts = cast(c_int, verts), .indexes = cast(c_int, @min(indexes, c.SHADER_MAX_INDEXES - 3)) };
    }
    // quads, whose corners may go round either way
    const n: u32 = @min(verts / 4 + 1, 249);
    @memset(&tess.indexes, 0);
    for (0..n) |q| {
        const round = if (r.boolean()) [6]u8{ 0, 1, 3, 3, 1, 2 } else [6]u8{ 2, 1, 0, 0, 3, 2 };
        for (round, 0..) |k, i| tess.indexes[q * 6 + i] = cast(c_uint, q * 4 + k);
        const a = vec(r, size);
        const u = vec(r, 60);
        const w = vec(r, 20);
        for (0..3) |k| {
            tess.xyz[q * 4][k] = a[k];
            tess.xyz[q * 4 + 1][k] = a[k] + u[k];
            tess.xyz[q * 4 + 2][k] = a[k] + u[k] + w[k];
            tess.xyz[q * 4 + 3][k] = a[k] + w[k];
        }
    }
    const odd = chance(r, 8) != 0;
    return .{
        .verts = cast(c_int, n * 4 + if (odd) pick(r, 4) else 0),
        .indexes = cast(c_int, n * 6 + if (odd) 3 * pick(r, 2) else 0),
    };
}

// ---- tests -----------------------------------------------------------------

test "sizes" {
    var got: [6]usize = undefined;
    s_sizes(&got);
    try testing.expectEqual([6]usize{
        @sizeOf(c.shaderCommands_t), @sizeOf(c.backEndState_t), @sizeOf(c.shader_t), @sizeOf(c.rhiDraw_t), @offsetOf(c.shaderCommands_t, "xstages"), @sizeOf(c.trGlobals_t),
    }, got);
    try testing.expectEqual(0, @intFromPtr(tess) % 16);
}

test "every way to make colours" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..13) |rgb| for (0..11) |alpha| for (0..5) |fog| for (0..6) |_| {
        setup(r);
        newShader(r, 2, 0);
        var b = fill(r, false);
        stages[1].rgbGen = cast(c_uint, rgb);
        stages[1].alphaGen = cast(c_uint, alpha);
        stages[1].adjustColorsForFog = cast(c_uint, fog);
        s_cvar(@backingInt(Cvar.lightmap), 0);
        b.fog = cast(c_int, fog % 4);
        _ = try both(b);
    };
}

test "every way to make texture coordinates" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    // (without one, the C has what was left there: the next test)
    for (1..8) |gen| for (0..10) |mod| for (0..2) |unit| for (0..20) |_| {
        setup(r);
        newShader(r, 1, 0);
        var b = fill(r, false);
        stages[0].bundle[unit].tcGen = cast(c_uint, gen);
        stages[0].bundle[unit].numTexMods = 1;
        mods[0][unit][0].type = cast(c_uint, mod);
        b.fog = cast(c_int, pick(r, 4));
        _ = try both(b);
    };
}

test "a stage without a way to make them has the texture's or the lightmap's" {
    const Seen = struct {
        var st: [*]const [2]f32 = undefined;
        var stride: c_int = 0;
        fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
            if (d.*.source != c.RHI_SRC_STAGE and d.*.source != c.RHI_SRC_MULTITEX) return;
            st = @ptrCast(d.*.st[0]);
            stride = d.*.stStride[0];
        }
    };
    var prng: std.Random.DefaultPrng = .init(12);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    for (0..2) |lightmap| {
        setup(r);
        newShader(r, 2, 0);
        for ([_]Cvar{ .lightmap, .show_tris, .show_normals, .debug_sort }) |cv| s_cvar(@backingInt(cv), 0);
        for (stages[0..2]) |*s| {
            s.rgbGen = c.CGEN_IDENTITY;
            s.alphaGen = c.AGEN_IDENTITY;
            for (&s.bundle) |*bundle| bundle.numTexMods = 0;
        }
        stages[1].bundle[0].tcGen = c.TCGEN_BAD;
        stages[1].bundle[0].isLightmap = cast(c_uint, lightmap);
        c.rhi.Draw = &Seen.draw;
        _ = one(0, fill(r, false));
        try testing.expectEqual(@as([*]const [2]f32, @ptrCast(&tess.texCoords[0][lightmap])), Seen.st);
        try testing.expectEqual(16, Seen.stride);
    }
}

test "every deformation" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..17) |deformation| for ([_]bool{ true, false }) |quads| for (0..200) |_| {
        setup(r);
        newShader(r, 1, 1);
        shader.deforms[0].deformation = cast(c_uint, deformation);
        _ = try both(fill(r, quads));
    };
    // a batch of 250 sprites is drawn in two parts
    for ([_]c_int{ 996, 997, 999 }) |verts| {
        setup(r);
        newShader(r, 2, 1);
        s_cvar(@backingInt(Cvar.debug_sort), 0);
        shader.deforms[0].deformation = c.DEFORM_AUTOSPRITE;
        _ = fill(r, true);
        const log = try both(.{ .verts = verts, .indexes = 1494 });
        if (996 < verts) try has(log, "overflow");
    }
}

test "lights" {
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    var drawn: usize = 0;
    for (0..3) |iterator| for (0..1500) |i| {
        setup(r);
        newShader(r, 1, 0);
        var b = fill(r, false);
        shader.sort = if (i % 10 == 0) 4 else 3;
        s_cvar(@backingInt(Cvar.dlight_backs), cast(c_int, i & 1));
        const center = tess.xyz[0];
        for (&dlights) |*d| {
            const off = vec(r, 300);
            for (0..3) |k| d.transformed[k] = center[k] + off[k];
        }
        // some with their plane through a vertex, and as high as their radius
        dlights[1].transformed = .{ center[0], center[1], center[2] + dlights[1].radius };
        b.iterator = cast(c_int, iterator);
        b.dlights = @bitCast(r.int(c_uint) & r.int(c_uint));
        b.fog = cast(c_int, pick(r, 4));
        if (std.mem.find(u8, try both(b), "draw 5 ") != null) drawn += 1;
    };
    try testing.expect(1000 < drawn);
}

// ---- draws with the same indexes, which the C doesn't tell ------------------

const Same = struct {
    var number: c_uint = 0;
    var count: usize = 0;
    var indexes: [c.SHADER_MAX_INDEXES]c.glIndex_t = undefined;
    /// all numbers so far are at most this
    var most: c_uint = 0;
    var repeated: usize = 0;
    var wrong: usize = 0;

    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        const list = d.*.indexes[0..cast(usize, d.*.numIndexes)];
        const same = std.mem.eql(c.glIndex_t, list, indexes[0..count]);
        if (d.*.sameIndexes == 0) {
            wrong += 1;
        } else if (d.*.sameIndexes == number) {
            if (same) repeated += 1 else wrong += 1;
        } else if (d.*.sameIndexes <= most and d.*.source != c.RHI_SRC_FOG) wrong += 1; // (the fog's are the stages' again)
        number = d.*.sameIndexes;
        most = @max(most, number);
        count = list.len;
        @memcpy(indexes[0..count], list);
    }
};

test "draws that say they have the same indexes do" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer s_cvar(@backingInt(Cvar.dlight_mode), 0);
    for (0..4000) |i| {
        setup(r);
        newShader(r, 1 + pick(r, 4), pick(r, 2));
        var b = fill(r, false);
        const center = tess.xyz[0];
        for (&dlights) |*d| {
            const off = vec(r, 300);
            for (0..3) |k| d.transformed[k] = center[k] + off[k];
        }
        b.iterator = cast(c_int, i % 3);
        b.dlights = @bitCast(r.int(c_uint) & r.int(c_uint));
        b.fog = cast(c_int, pick(r, 4));
        s_cvar(@backingInt(Cvar.dlight_mode), cast(c_int, i / 3 % 2));
        s_brightness(2);
        c.rhi.Draw = &Same.draw;
        _ = one(0, b);
    }
    try testing.expectEqual(0, Same.wrong);
    try testing.expect(2000 < Same.repeated);

    // every stage but the first says so
    setup(r);
    newShader(r, 4, 0);
    for (stages[0..4]) |*s| {
        s.rgbGen = c.CGEN_IDENTITY;
        s.alphaGen = c.AGEN_IDENTITY;
        for (&s.bundle) |*bundle| bundle.numTexMods = 0;
    }
    for ([_]Cvar{ .lightmap, .show_tris, .show_normals, .debug_sort }) |cv| s_cvar(@backingInt(cv), 0);
    Same.repeated = 0;
    _ = one(0, fill(r, false));
    try testing.expectEqual(3, Same.repeated);
}

// ---- what is made while a map loads (prepare.zig) ---------------------------

const Prepared = struct {
    const State = struct { bits: c_ulong, cull: c_int, offset: bool, fades: bool, general: bool, rises: bool, cut: bool = false };
    var cut = false;
    var drawn: [300]State = undefined;
    var drawn_count: usize = 0;
    var made: [300]State = undefined;
    var made_count: usize = 0;
    var clears: [4]c_int = undefined;
    var clear_count: usize = 0;
    var effects: c_int = 0;

    fn stateOf(d: *const c.rhiDraw_t) State {
        return .{ .bits = d.stateBits, .cull = d.cullType, .offset = d.polygonOffset != 0, .fades = 0 < d.soft, .general = general(d), .rises = d.relief[3] != 0 };
    }
    /// Not with gpu.zig's shader for only textures, multiplied
    fn general(d: *const c.rhiDraw_t) bool {
        if (d.relief[3] != 0) return d.light[3] != 0; // (one shader for the rest)
        return d.light[3] != 0 or d.detail != 0 or (d.image[1] != null and d.texEnv1 != c.GL_MODULATE);
    }
    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        drawn[drawn_count] = stateOf(d);
        drawn_count += 1;
    }
    fn prepareDraw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        made[made_count] = stateOf(d);
        made[made_count].cut = cut;
        made_count += 1;
    }
    fn setClipPlane(plane: [*c]const f64) callconv(.c) void {
        cut = plane != null;
    }
    fn prepareClear(bits: c_int) callconv(.c) void {
        clears[clear_count] = bits;
        clear_count += 1;
    }
    fn prepareEffects(which: c_int) callconv(.c) void {
        effects = which;
    }
    fn run() void {
        runWith(&prepareDraw);
    }
    fn runWith(draw_one: *const fn ([*c]const c.rhiDraw_t) callconv(.c) void) void {
        c.rhi.Prepare = draw_one;
        c.rhi.PrepareClear = &prepareClear;
        c.rhi.PrepareEffects = &prepareEffects;
        const old_plane = c.rhi.SetClipPlane;
        defer c.rhi.SetClipPlane = old_plane;
        c.rhi.SetClipPlane = &setClipPlane;
        cut = true; // as a view left it
        made_count = 0;
        clear_count = 0;
        effects = 0;
        c.R_PrepareDraws();
    }
    /// Takes out what is made on every map, after the map's own shaders and again
    /// after those behind a mirror: it mustn't hide that one of them is missing
    fn withoutOutfits() !void {
        const ways = 8;
        const behind = for (made[0..made_count], 0..) |m, i| {
            if (m.cut) break i;
        } else made_count;
        if (behind < made_count) {
            made_count -= 2 * ways;
            for (made[made_count..][0 .. 2 * ways]) |m| try testing.expect(m.cut and m.bits & ~@as(c_ulong, c.GLS_ATEST_GE_80) == c.GLS_DEPTHMASK_TRUE);
        }
        for (made[behind - ways .. behind]) |m| try testing.expect(m.bits & ~@as(c_ulong, c.GLS_ATEST_GE_80) == c.GLS_DEPTHMASK_TRUE);
        std.mem.copyForwards(State, made[behind - ways ..], made[behind..made_count]);
        made_count -= ways;
    }
    fn has(s: State) bool {
        for (made[0..made_count]) |m| if (std.meta.eql(m, s)) return true;
        return false;
    }
};

test "what players who join may wear was prepared" {
    _ = prepare;
    const count = c.tr.numShaders;
    defer c.tr.numShaders = count;
    c.tr.numShaders = 0; // the map has nothing like it
    Prepared.run();
    for ([_]c_int{ c.CT_FRONT_SIDED, c.CT_TWO_SIDED }) |cull| for ([_]bool{ false, true }) |offset| for ([_]c_ulong{ 0, c.GLS_ATEST_GE_80 }) |cut_out| {
        try testing.expect(Prepared.has(.{ .bits = c.GLS_DEPTHMASK_TRUE | cut_out, .cull = cull, .offset = offset, .fades = false, .general = false, .rises = false }));
    };
}

test "how a shader is drawn was prepared" {
    _ = prepare;
    var prng: std.Random.DefaultPrng = .init(13);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer s_cvar(@backingInt(Cvar.dlight_mode), 0);
    defer c.tr.numShaders = 0;
    var lit: usize = 0;
    var fogged: usize = 0;
    var faded: usize = 0;
    var flat: usize = 0;
    var mirrored: usize = 0;
    var detailed: usize = 0;
    var added: usize = 0;
    var risen: [2]usize = .{ 0, 0 };
    defer c.r_textureDetail.*.value = 0;
    defer c.r_relief.*.value = 0;
    defer for (&images) |*im| {
        im.relief = null;
    };
    for (0..8000) |i| {
        setup(r);
        newShader(r, 1 + pick(r, 4), 0);
        if (pick(r, 4) == 0) shader.sort = c.SS_PORTAL;
        for (0..7) |k| s_cvar(cast(c_int, k), 0); // nothing for debugging
        s_cvar(@backingInt(Cvar.dlight_mode), cast(c_int, i / 3 % 2));
        const grainy = i % 5 == 0;
        c.r_textureDetail.*.value = if (grainy) 1 else 0;
        const deep = i % 7 < 3;
        c.r_relief.*.value = if (deep) 1 else 0;
        for (&images) |*im| im.relief = if (deep) &images[5] else null;
        s_brightness(1);
        for (&dlights) |*d| {
            d.additive = 0; // the game's are few
            d.transformed = tess.xyz[0][0..3].*;
        }
        // without what stops it in the middle
        for (stages[0..4]) |*s| {
            s.rgbGen = c.CGEN_IDENTITY;
            s.alphaGen = c.AGEN_IDENTITY;
            for (&s.bundle) |*bundle| bundle.numTexMods = 0;
        }
        // a wall as most are: a texture and its lightmap, multiplied
        if (deep and r.boolean()) {
            const s = &stages[0];
            s.stateBits = c.GLS_DEPTHMASK_TRUE;
            shader.multitextureEnv = c.GL_MODULATE;
            for (&s.bundle, images[0..2], 0..) |*bundle, *image, k| {
                bundle.image[0] = image;
                bundle.numImageAnimations = 1;
                bundle.isVideoMap = 0;
                bundle.isLightmap = @intCast(k);
                bundle.tcGen = if (k == 0) c.TCGEN_TEXTURE else c.TCGEN_LIGHTMAP;
            }
        }
        entity.e.renderfx = 0; // no RF_SWAPCULL
        c.tr.worldEntity.e.renderfx = 0;
        const own = r.boolean();
        shader.lightmapIndex = if (own) c.LIGHTMAP_2D else cast(c_int, pick(r, 4)) - 3;
        const on_screen = own and r.boolean();
        for (&images) |*im| im.mipmap = @intFromBool(!on_screen);
        c.backEnd.projection2D = @intFromBool(on_screen);
        // smoke, now and then
        const smoke = own and !on_screen and shader.cullType == c.CT_TWO_SIDED and shader.polygonOffset == 0;
        s_soft(if (smoke) 1 else 0);
        if (smoke) {
            c.backEnd.currentEntity = &entity;
            entity.e.reType = c.RT_SPRITE;
            entity.e.radius = 100;
        }
        var b = fill(r, false);
        b.iterator = cast(c_int, i % 3);
        b.fog = if (on_screen) 0 else cast(c_int, pick(r, 4));
        b.dlights = if (on_screen) 0 else -1;
        c.rhi.Draw = &Prepared.draw;
        Prepared.drawn_count = 0;
        _ = one(0, b);
        c.tr.shaders[0] = &shader;
        c.tr.numShaders = 1;
        const mirror = shader.sort == c.SS_PORTAL;
        Prepared.run();
        try Prepared.withoutOutfits();
        try testing.expect(!Prepared.cut);
        if (!mirror) for (Prepared.made[0..Prepared.made_count]) |m| try testing.expect(!m.cut);
        for (Prepared.drawn[0..Prepared.drawn_count]) |drawn| {
            var s = drawn;
            if (s.bits == states.light(false)) s.fades = false; // gpu.zig's softMode
            if (!Prepared.has(s)) {
                std.debug.print("{any}\nisn't among {any}\n", .{ s, Prepared.made[0..Prepared.made_count] });
                return error.NotPrepared;
            }
            // and as it is seen through a portal, and in a mirror
            if (mirror and !on_screen) {
                var behind = s;
                behind.cut = true;
                try testing.expect(Prepared.has(behind));
                behind.cull = switch (s.cull) {
                    c.CT_FRONT_SIDED => c.CT_BACK_SIDED,
                    c.CT_BACK_SIDED => c.CT_FRONT_SIDED,
                    else => s.cull,
                };
                try testing.expect(Prepared.has(behind));
                mirrored += 1;
            }
            if (s.rises) risen[@intFromBool(s.general)] += 1;
            if (s.fades) faded += 1;
            if (s.general and s.bits != states.light(false)) (if (grainy) detailed else added) += 1;
            if (s.bits & c.GLS_DEPTHFUNC_EQUAL != 0 and s.bits & c.GLS_DSTBLEND_BITS == c.GLS_DSTBLEND_ONE) lit += 1;
        }
        if (b.fog != 0) fogged += 1;
        if (on_screen) flat += 1;
        // and not much more: each stage and the fog twice, and a light
        const most: usize = (if (grainy) @as(usize, 5 * 4 + 1) else 5 * 2 + 1) + if (deep) @as(usize, 5) else 0;
        try testing.expect(Prepared.made_count <= if (mirror) 3 * most else most);
    }
    for ([_]usize{ lit, fogged, faded, flat, mirrored }) |n| try testing.expect(500 < n);
    std.debug.print("shaders prepared: {d} draws with relief, {d} lights on it\n", .{ risen[0], risen[1] });
    for ([_]usize{ detailed, added, risen[0], risen[1] }) |n| try testing.expect(100 < n);
}

test "what is prepared for the views: the effects that are on, and what is cleared" {
    var prng: std.Random.DefaultPrng = .init(14);
    const r = prng.random();
    setup(r);
    newShader(r, 1, 0);
    c.tr.shaders[0] = &shader;
    c.tr.numShaders = 1;
    defer c.tr.numShaders = 0;
    s_soft(0);
    c.tr.sunSeen = .{ 0, 0, 1 };
    shader.shine = .{ 0.5, 0 };
    const more = enum(c_int) { edge_aa, sharpen, bloom, sun_shafts, ssao, ssao_radius, player_shadows, shine, shadows, fastsky };
    defer for (0..10) |i| s_more(cast(c_int, i), 0);
    Prepared.run();
    try testing.expectEqual(0, Prepared.effects);
    try testing.expectEqualSlices(c_int, &.{ c.GL_DEPTH_BUFFER_BIT, c.GL_DEPTH_BUFFER_BIT }, Prepared.clears[0..Prepared.clear_count]);

    s_more(@backingInt(more.ssao_radius), 48);
    for ([_]struct { more, f32, c_int }{
        .{ .edge_aa, 1, c.GPU_EFFECT_FXAA },           .{ .edge_aa, 2, c.GPU_EFFECT_SMAA },
        .{ .sharpen, 0.5, c.GPU_EFFECT_SHARPEN },      .{ .bloom, 1, c.GPU_EFFECT_BLOOM },
        .{ .sun_shafts, 1, c.GPU_EFFECT_SHAFTS },      .{ .ssao, 1, c.GPU_EFFECT_OCCLUSION },
        .{ .player_shadows, 1, c.GPU_EFFECT_SHADOWS }, .{ .shine, 1, c.GPU_EFFECT_SHINE },
    }) |x| {
        s_more(@backingInt(x[0]), x[1]);
        Prepared.run();
        try testing.expectEqual(x[2], Prepared.effects);
        s_more(@backingInt(x[0]), 0);
    }
    s_soft(1);
    Prepared.run();
    try testing.expectEqual(c.GPU_EFFECT_SOFT, Prepared.effects);
    s_soft(0);

    // no sun, and nothing shiny
    c.tr.sunSeen = @splat(0);
    shader.shine = @splat(0);
    s_more(@backingInt(more.sun_shafts), 1);
    s_more(@backingInt(more.shine), 1);
    s_more(@backingInt(more.shadows), 2);
    s_more(@backingInt(more.fastsky), 1);
    Prepared.run();
    try testing.expectEqual(0, Prepared.effects);
    const both_clear = c.GL_DEPTH_BUFFER_BIT | c.GL_STENCIL_BUFFER_BIT;
    try testing.expectEqualSlices(c_int, &.{ both_clear | c.GL_COLOR_BUFFER_BIT, both_clear }, Prepared.clears[0..Prepared.clear_count]);

    // and without a map, as in the menu
    c.tr.world = null;
    defer c.tr.world = &world;
    Prepared.run();
    try testing.expectEqual(0, Prepared.clear_count + Prepared.made_count);
}

const Of = struct {
    var stages_of: c_int = 0;
    var indexes_of: c_int = 0;
    var others: usize = 0; // lights and fog that say they are of an entity
    var lights: usize = 0;
    var fogs_drawn: usize = 0;
    var count: usize = 0;
    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        if (d.*.source == c.RHI_SRC_DLIGHT or d.*.source == c.RHI_SRC_FOG) {
            others += @intFromBool(d.*.entity != 0);
            if (d.*.source == c.RHI_SRC_FOG) fogs_drawn += 1 else lights += 1;
        } else {
            stages_of = d.*.entity;
            indexes_of = d.*.entityIndexes;
            count += 1;
        }
    }
};

test "what is drawn of a player says of which, for their shadow" {
    const What = enum { player, second, off, negative, nan, thing, sprite, map, merged, outside, menu };
    const player_shadows = 6; // in `more` of r_shade_ref.c
    var prng: std.Random.DefaultPrng = .init(23);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer s_more(player_shadows, 0);
    const refdef = &c.backEnd.refdef;
    defer refdef.num_entities = 0;
    var all: [3]c.trRefEntity_t = undefined;
    for (0..200) |_| for (std.enums.values(What)) |what| for ([_]c_int{ 0, 1, 2 }) |iterator| {
        setup(r);
        newShader(r, 1, 0);
        stages[0] = std.mem.zeroes(c.shaderStage_t);
        stages[0].active = 1;
        stages[0].rgbGen = c.CGEN_IDENTITY;
        stages[0].alphaGen = c.AGEN_IDENTITY;
        for (&stages[0].bundle, images[0..2]) |*bundle, *image| {
            bundle.image[0] = image;
            bundle.numImageAnimations = 1;
            bundle.tcGen = c.TCGEN_TEXTURE;
        }
        for (0..8) |k| s_cvar(cast(c_int, k), 0);
        s_more(player_shadows, switch (what) {
            .off => 0,
            .negative => -1,
            .nan => std.math.nan(f32),
            else => 1,
        });
        for (&all) |*e| {
            e.* = entity;
            e.e.reType = if (what == .sprite) c.RT_SPRITE else c.RT_MODEL;
            e.e.renderfx = if (what == .thing) 0 else c.RF_LIGHTING_ORIGIN;
        }
        refdef.entities = &all;
        refdef.num_entities = if (what == .outside) 1 else all.len;
        const number: usize = if (what == .second) 1 else 2;
        c.backEnd.currentEntity = if (what == .map) &c.tr.worldEntity else &all[number];
        shader.entityMergable = @intFromBool(what == .merged);
        c.backEnd.projection2D = @intFromBool(what == .menu);
        var b = fill(r, false);
        b.iterator = iterator;
        // some with lights and fog on them
        shader.sort = c.SS_OPAQUE;
        shader.surfaceFlags = 0;
        shader.fogPass = c.FP_LE;
        b.fog = cast(c_int, pick(r, 4));
        b.dlights = -1;
        s_cvar(@backingInt(Cvar.dlight_mode), cast(c_int, pick(r, 2)));
        c.rhi.Draw = &Of.draw;
        Of.count = 0;
        _ = one(0, b);
        try testing.expect(0 < Of.count);
        const want: usize = if (what == .player or what == .second) number + 1 else 0;
        testing.expectEqual(cast(c_int, want), Of.stages_of) catch |e| {
            std.debug.print("{t}, iterator {d}\n", .{ what, iterator });
            return e;
        };
        try testing.expectEqual(0, Of.others);
    };
    try testing.expect(1000 < Of.lights and 1000 < Of.fogs_drawn);
    s_cvar(@backingInt(Cvar.dlight_mode), 0);
}

var details: [80]f32 = undefined; // (there can be many lights)
var details_count: usize = 0;
fn drawDetail(d: [*c]const c.rhiDraw_t) callconv(.c) void {
    details[details_count] = d.*.detail;
    if (d.*.detail != 0) {
        const image = d.*.image[if (0 < d.*.detail) 0 else 1];
        if (d.*.detailSize[0] != image.*.uploadWidth or d.*.detailSize[1] != image.*.uploadHeight) details[details_count] = 1000;
    }
    details_count += 1;
}

test "the grain's random numbers: each place has the next layer's too, and none stands out" {
    const grain = @import("grain.zig");
    const table = try testing.allocator.create([grain.size * grain.size][4]u8);
    defer testing.allocator.destroy(table);
    grain.fill(table);
    var count: [256]u32 = @splat(0);
    var sum: u64 = 0;
    for (table, 0..) |p, i| {
        const x = i % grain.size;
        const y = i / grain.size;
        try testing.expectEqual(table[(y + grain.next[1]) % grain.size * grain.size + (x + grain.next[0]) % grain.size][0], p[1]);
        count[p[0]] += 1;
        sum += p[0];
    }
    // as bright as without on the whole, to a hundredth of what the grain does
    try testing.expectApproxEqAbs(127.5, cast(f64, sum) / cast(f64, table.len), 1.28);
    for (count) |n| try testing.expect(170 < n and n < 350);
    // the numbers that q3.slang has of it
    const source = @embedFile("shaders/q3.slang");
    try testing.expect(std.mem.find(u8, source, std.fmt.comptimePrint("float2({d}.0, {d}.0) * cell.z", .{ grain.next[0], grain.next[1] })) != null);
    try testing.expect(std.mem.find(u8, source, std.fmt.comptimePrint("+ 1.0) / {d}.0)", .{grain.size})) != null);
}

test "grain up close: on the map's own textures, and on nothing else" {
    const What = enum { wall, second, on_lightmap, off, negative, model, door, holes, glass, glow, picture, lightmap, video, reflects, moves, menu, nothing };
    var prng: std.Random.DefaultPrng = .init(21);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer c.r_textureDetail.*.value = 0;
    for (0..300) |_| for (std.enums.values(What)) |what| for ([_]c_int{ 0, 2 }) |iterator| {
        setup(r);
        newShader(r, 1, 0);
        for (0..8) |k| s_cvar(cast(c_int, k), 0);
        shader.shine = .{ 0, 0 };
        const s = &stages[0];
        s.* = std.mem.zeroes(c.shaderStage_t);
        s.active = 1;
        s.rgbGen = c.CGEN_IDENTITY;
        s.alphaGen = c.AGEN_IDENTITY;
        for (&s.bundle, images[0..2]) |*bundle, *image| {
            bundle.image[0] = image;
            bundle.numImageAnimations = 1;
            bundle.tcGen = c.TCGEN_TEXTURE;
            image.mipmap = 1;
            image.uploadWidth = cast(c_int, 1 + pick(r, 999));
            image.uploadHeight = cast(c_int, 1 + pick(r, 999));
        }
        s.bundle[1].tcGen = c.TCGEN_LIGHTMAP;
        s.bundle[1].isLightmap = 1;
        s.stateBits = c.GLS_DEPTHMASK_TRUE;
        c.backEnd.currentEntity = &c.tr.worldEntity;
        c.r_textureDetail.*.value = 1;
        c.backEnd.projection2D = @intFromBool(what == .menu);
        var want: f32 = 0;
        switch (what) {
            .wall => want = 1,
            .second => {
                std.mem.swap(c.textureBundle_t, &s.bundle[0], &s.bundle[1]);
                want = -1;
            },
            .on_lightmap => {
                s.stateBits = if (r.boolean()) c.GLS_SRCBLEND_DST_COLOR | c.GLS_DSTBLEND_ZERO else c.GLS_SRCBLEND_ZERO | c.GLS_DSTBLEND_SRC_COLOR;
                want = 1;
            },
            .off => c.r_textureDetail.*.value = 0,
            .negative => c.r_textureDetail.*.value = -1,
            .model, .door => {
                c.backEnd.currentEntity = &entity;
                entity.e.reType = c.RT_MODEL;
                entity.e.hModel = if (what == .door) 1 else 0; // R_GetModelByHandle, in r_shade_ref.c
                if (what == .door) want = 1;
            },
            .holes => s.stateBits |= c.GLS_ATEST_GE_80,
            .glass => s.stateBits = c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA,
            .glow => s.stateBits = c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE,
            .picture => images[0].mipmap = 0,
            .lightmap => s.bundle[0].isLightmap = 1,
            .video => s.bundle[0].isVideoMap = 1,
            .reflects => s.bundle[0].tcGen = c.TCGEN_ENVIRONMENT_MAPPED,
            .moves => {
                s.bundle[0].numTexMods = 1;
                mods[0][0][0].type = c.TMOD_SCROLL;
                s.bundle[0].texMods = &mods[0][0];
            },
            .menu => {},
            .nothing => s.bundle[1].image[0] = null,
        }
        if (what == .nothing) want = 1;
        // now and then with a second picture, of another size
        images[2].mipmap = 1;
        images[2].uploadWidth = 1000 + images[0].uploadWidth;
        images[2].uploadHeight = 2;
        const own = &s.bundle[if (what == .second) 1 else 0];
        if (what != .picture and r.boolean()) {
            own.image[1] = &images[2];
            own.numImageAnimations = 2;
            own.imageAnimationSpeed = 10;
        }
        // (the short way is only for two pictures as they are, and draws all of it solid)
        if (iterator == 2) switch (what) {
            .nothing, .video, .reflects, .moves, .holes, .glass, .glow => continue,
            else => {},
        };
        var b = fill(r, false);
        b.iterator = iterator;
        b.dlights = -1;
        c.rhi.Draw = &drawDetail;
        details_count = 0;
        _ = one(0, b);
        try testing.expect(0 < details_count);
        testing.expectApproxEqAbs(want * 0.12, details[0], 0.0001) catch |e| {
            std.debug.print("{t}, iterator {d}\n", .{ what, iterator });
            return e;
        };
        for (details[1..details_count]) |d| try testing.expectEqual(0, d);
    };
}

// ---- walls with depth (r_relief) --------------------------------------------

const Relief = struct {
    const Drawn = struct { amount: f32, eye: [3]f32, own: ?*c.image_t, from: ?*c.image_t, st: [*c]const [2]f32, dlight: bool };
    var drawn: [80]Drawn = undefined;
    var count: usize = 0;
    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        drawn[count] = .{ .amount = d.*.relief[3], .eye = d.*.relief[0..3].*, .own = d.*.reliefImage[0], .from = d.*.reliefImage[1], .st = @ptrCast(d.*.st[0]), .dlight = d.*.light[3] != 0 };
        count += 1;
    }
};

test "relief: only where the map has the picture of it and where the light comes from" {
    const What = enum { wall, second, off, negative, much, no_picture, no_directions, portal, model, holes, glass, glow, lightmap_alone, moves, animated };
    var prng: std.Random.DefaultPrng = .init(33);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer c.r_relief.*.value = 0;
    defer s_cvar(@backingInt(Cvar.dlight_mode), 0);
    var lit: usize = 0;
    for (0..300) |_| for (std.enums.values(What)) |what| for ([_]c_int{ 0, 2 }) |iterator| {
        setup(r);
        newShader(r, 1, 0);
        for (0..8) |k| s_cvar(cast(c_int, k), 0);
        s_cvar(@backingInt(Cvar.dlight_mode), 1);
        shader.sort = c.SS_OPAQUE;
        shader.lightmapIndex = 0;
        const s = &stages[0];
        s.* = std.mem.zeroes(c.shaderStage_t);
        s.active = 1;
        s.rgbGen = c.CGEN_IDENTITY;
        s.alphaGen = c.AGEN_IDENTITY;
        for (&s.bundle, images[0..2]) |*bundle, *image| {
            bundle.image[0] = image;
            bundle.numImageAnimations = 1;
            bundle.tcGen = c.TCGEN_TEXTURE;
            image.mipmap = 1;
        }
        images[1].mipmap = 0;
        s.bundle[1].tcGen = c.TCGEN_LIGHTMAP;
        s.bundle[1].isLightmap = 1;
        s.stateBits = c.GLS_DEPTHMASK_TRUE;
        shader.multitextureEnv = c.GL_MODULATE;
        images[0].relief = &images[5];
        images[1].relief = &images[6];
        c.backEnd.currentEntity = &c.tr.worldEntity;
        c.backEnd.projection2D = 0;
        c.backEnd.viewParms.isPortal = 0;
        for (&c.backEnd.@"or".viewOrigin) |*v| v.* = @floatFromInt(pick(r, 5000));
        c.r_relief.*.value = 1.5;
        var want: f32 = 1.5;
        switch (what) {
            .wall => {},
            .second => {
                std.mem.swap(c.textureBundle_t, &s.bundle[0], &s.bundle[1]);
                want = -1.5;
            },
            .much => {
                c.r_relief.*.value = 50;
                want = 2;
            },
            else => {
                want = 0;
                switch (what) {
                    .off => c.r_relief.*.value = 0,
                    .negative => c.r_relief.*.value = -1,
                    .no_picture => images[0].relief = null,
                    .no_directions => images[1].relief = null,
                    .portal => c.backEnd.viewParms.isPortal = 1,
                    .model => {
                        c.backEnd.currentEntity = &entity;
                        entity.e.reType = c.RT_MODEL;
                        entity.e.hModel = 0;
                    },
                    .holes => s.stateBits |= c.GLS_ATEST_GE_80,
                    .glass => s.stateBits = c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA,
                    .glow => s.stateBits = c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE,
                    .lightmap_alone => s.bundle[1].image[0] = null,
                    .moves => {
                        s.bundle[0].numTexMods = 1;
                        mods[0][0][0].type = c.TMOD_SCROLL;
                        s.bundle[0].texMods = &mods[0][0];
                    },
                    .animated => {
                        s.bundle[0].image[1] = &images[2];
                        s.bundle[0].numImageAnimations = 2;
                        s.bundle[0].imageAnimationSpeed = 10;
                    },
                    else => unreachable,
                }
            },
        }
        // (the short way is only for two pictures as they are)
        if (iterator == 2) switch (what) {
            .holes, .glass, .glow, .lightmap_alone, .moves, .animated => continue,
            else => {},
        };
        for (&dlights) |*d| {
            d.additive = 0;
            d.transformed = tess.xyz[0][0..3].*;
        }
        var b = fill(r, false);
        b.iterator = iterator;
        b.fog = 0;
        b.dlights = -1;
        c.rhi.Draw = &Relief.draw;
        Relief.count = 0;
        _ = one(0, b);
        try testing.expect(0 < Relief.count);
        errdefer std.debug.print("{t}, iterator {d}\n", .{ what, iterator });
        const first = Relief.drawn[0];
        try testing.expectEqual(want, first.amount);
        if (want != 0) {
            try testing.expectEqual(c.backEnd.@"or".viewOrigin, first.eye);
            try testing.expectEqual(@as(?*c.image_t, &images[5]), first.own);
            try testing.expectEqual(@as(?*c.image_t, &images[6]), first.from);
        }
        for (Relief.drawn[1..Relief.count]) |d| {
            if (!d.dlight) continue;
            // a light needs no directions, but the picture
            const rises = switch (what) {
                .off, .negative, .no_picture, .portal, .model, .moves, .animated => false,
                else => true,
            };
            try testing.expectEqual(if (rises) @abs(if (what == .much) @as(f32, 2) else 1.5) else 0, d.amount);
            if (!rises) continue;
            lit += 1;
            try testing.expectEqual(@as(?*c.image_t, &images[5]), d.own);
            try testing.expectEqual(null, d.from);
            try testing.expectEqual(@as([*c]const [2]f32, @ptrCast(&tess.texCoords[0][0])), d.st);
        }
    };
    try testing.expect(1000 < lit);
}

// ---- the light on models, by the GPU (r_modelLight) ------------------------

const ModelLight = struct {
    const Drawn = struct {
        colors: [V][4]u8,
        has_colors: bool,
        normals: [*c]const f32,
        light: c.gpuModelLight_t,
        second: bool,
        st: [*c]const f32,
        bits: c_ulong,
    };
    var drawn: [2][40]Drawn = undefined;
    var count: [2]usize = .{ 0, 0 };
    var on: usize = 0;

    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        const to = &drawn[on][count[on]];
        count[on] += 1;
        const n = cast(usize, d.*.numVertexes);
        to.has_colors = d.*.colors != null;
        if (to.has_colors) @memcpy(std.mem.sliceAsBytes(to.colors[0..n]), d.*.colors[0 .. n * 4]);
        to.normals = d.*.normals;
        if (d.*.normals != null) to.light = d.*.modelLight.*;
        to.second = d.*.image[1] != null;
        to.st = d.*.st[0];
        to.bits = d.*.stateBits;
    }

    /// As q3.slang's modelLight
    fn color(light: *const c.gpuModelLight_t, n: [4]f32) [4]u8 {
        const incoming = n[0] * light.dir[0] + n[1] * light.dir[1] + n[2] * light.dir[2];
        var out: [4]u8 = .{ 0, 0, 0, 255 };
        for (out[0..3], 0..) |*to, k| {
            to.* = if (incoming <= 0) cast(u8, light.dark[k]) else cast(u8, @floor(std.math.clamp(light.ambient[k] + incoming * light.directed[k], 0, 255)));
        }
        return out;
    }
};

test "the GPU gets what the light on a model is made of, and only where nothing else is in it" {
    const M = ModelLight;
    const switch_at = 10; // r_modelLight, in r_shade_ref.c
    var prng: std.Random.DefaultPrng = .init(17);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer s_cvar(switch_at, 0);
    var by_gpu: usize = 0;
    var by_cpu: usize = 0; // though it is the light on a model
    var after: usize = 0; // what keeps the alpha of the stage before
    for (0..8000) |i| {
        setup(r);
        const num_stages = 1 + pick(r, 4);
        newShader(r, num_stages, 0);
        for (0..8) |k| s_cvar(cast(c_int, k), 0);
        for (stages[0..num_stages]) |*s| {
            if (r.boolean()) s.rgbGen = c.CGEN_LIGHTING_DIFFUSE;
            if (chance(r, 4) == 0) s.rgbGen = c.CGEN_ONE_MINUS_VERTEX;
            if (r.boolean()) s.alphaGen = if (r.boolean()) c.AGEN_SKIP else c.AGEN_IDENTITY;
            for (&s.bundle) |*bundle| {
                bundle.numTexMods = 0;
                if (bundle.tcGen == c.TCGEN_BAD) bundle.tcGen = c.TCGEN_TEXTURE;
            }
        }
        const ent = c.backEnd.currentEntity;
        for (0..3) |k| {
            ent.*.ambientLight[k] = r.float(f32) * 255;
            ent.*.directedLight[k] = r.float(f32) * 400;
        }
        const a = ent.*.ambientLight;
        ent.*.ambientLightInt = @bitCast([4]u8{ @intFromFloat(a[0]), @intFromFloat(a[1]), @intFromFloat(a[2]), 255 });
        ent.*.lightDir = direction(r);
        var b = fill(r, false);
        b.iterator = if (i % 3 == 0) 1 else 0;
        if (b.iterator == 1) {
            stages[0].rgbGen = c.CGEN_LIGHTING_DIFFUSE;
            stages[0].alphaGen = c.AGEN_IDENTITY;
        }
        b.fog = cast(c_int, pick(r, 4));
        const backend_before = c.backEnd;
        tess_before = tess.*;
        c.rhi.Draw = &M.draw;
        for (0..2) |on| {
            tess.* = tess_before;
            c.backEnd = backend_before;
            s_cvar(switch_at, cast(c_int, on));
            M.on = on;
            M.count[on] = 0;
            _ = one(0, b);
        }
        try testing.expectEqual(M.count[0], M.count[1]);
        const n = cast(usize, b.verts);
        for (M.drawn[0][0..M.count[0]], M.drawn[1][0..M.count[1]], 0..) |*cpu, *gpu, k| {
            try testing.expectEqual(null, @as(?*const f32, cpu.normals));
            try testing.expectEqual(cpu.bits, gpu.bits);
            try testing.expectEqual(cpu.st, gpu.st);
            if (gpu.normals == null) {
                try testing.expectEqualSlices([4]u8, cpu.colors[0..n], gpu.colors[0..n]);
                if (k < num_stages and b.iterator == 0) {
                    if (stages[k].rgbGen == c.CGEN_LIGHTING_DIFFUSE) by_cpu += 1;
                    if (0 < k and stages[k].rgbGen == c.CGEN_ONE_MINUS_VERTEX and stages[k].alphaGen == c.AGEN_SKIP and
                        M.drawn[1][k - 1].normals != null) after += 1;
                }
                continue;
            }
            by_gpu += 1;
            try testing.expect(!gpu.has_colors and !gpu.second);
            try testing.expectEqual(@as([*c]const f32, @ptrCast(&tess.normal)), gpu.normals);
            for (cpu.colors[0..n], tess.normal[0..n]) |want, normal| {
                const got = M.color(&gpu.light, normal);
                // (a last bit in the sum is up to the compiler)
                for (want, got) |x, y| if (1 < @max(x, y) - @min(x, y)) {
                    std.debug.print("{any}, not {any}: {any} by {any}\n", .{ got, want, normal, gpu.light });
                    return error.Different;
                };
                try testing.expectEqual(want[3], got[3]);
            }
        }
    }
    try testing.expect(1000 < by_gpu and 500 < by_cpu and 10 < after);
}

// ---- three stages in one draw (r_mergeLayers), which the C doesn't have ----

const Merged = struct {
    const Drawn = struct {
        colors: [V][4]u8,
        st: [2][V][2]f32,
        images: [2]?*c.image_t,
        env: c_int,
        bits: c_ulong,
        cull: c_int,
        source: c_uint,
        on_gpu: bool,
        light: c.gpuModelLight_t,
    };
    var drawn: [2][40]Drawn = undefined;
    var count: [2]usize = .{ 0, 0 };
    var on: usize = 0;

    /// What the vertex shader makes of it, too
    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        const to = &drawn[on][count[on]];
        count[on] += 1;
        const n = cast(usize, d.*.numVertexes);
        to.images = .{ d.*.image[0], d.*.image[1] };
        to.env = if (d.*.image[1] != null) d.*.texEnv1 else 0;
        to.bits = d.*.stateBits;
        to.cull = d.*.cullType;
        to.source = d.*.source;
        to.on_gpu = d.*.normals != null;
        for (0..2) |unit| {
            if (d.*.image[unit] == null or d.*.st[unit] == null) continue;
            const from: [*]const u8 = @ptrCast(d.*.st[unit]);
            for (to.st[unit][0..n], 0..) |*st, i| st.* = @as(*align(1) const [2]f32, @ptrCast(from + i * cast(usize, d.*.stStride[unit]))).*;
        }
        if (!to.on_gpu) {
            @memcpy(std.mem.sliceAsBytes(to.colors[0..n]), d.*.colors[0 .. n * 4]);
            return;
        }
        const light = d.*.modelLight.*;
        to.light = light;
        for (0..n) |i| {
            const normal = d.*.normals[i * 4 ..][0..4].*;
            to.colors[i] = ModelLight.color(&light, normal);
            if (light.eye[3] == 0) continue;
            // as q3.slang's reflection
            const at = @as(*align(1) const [3]f32, @ptrCast(@as([*]const u8, @ptrCast(d.*.xyz)) + i * cast(usize, d.*.xyzStride))).*;
            var v: [3]f32 = .{ light.eye[0] - at[0], light.eye[1] - at[1], light.eye[2] - at[2] };
            const long = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
            for (&v) |*x| x.* /= long;
            const facing = 2 * (normal[0] * v[0] + normal[1] * v[1] + normal[2] * v[2]);
            to.st[1][i] = .{
                0.5 + 0.5 * (normal[1] * facing - v[1]) + light.moved[0],
                0.5 - 0.5 * (normal[2] * facing - v[2]) + light.moved[1],
            };
        }
    }

    /// A weapon's three stages, as Urban Terror's shaders have them
    fn weapon() void {
        const bits = [3]c_uint{ c.GLS_DEPTHMASK_TRUE, c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE, c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA };
        for (stages[0..3], bits, 0..) |*s, b, i| {
            s.stateBits = b;
            s.rgbGen = c.CGEN_LIGHTING_DIFFUSE;
            s.alphaGen = c.AGEN_SKIP;
            s.adjustColorsForFog = c.ACFF_NONE;
            s.bundle[1].image[0] = null;
            const bundle = &s.bundle[0];
            bundle.image[0] = &images[if (i == 1) 7 else 6];
            bundle.numImageAnimations = 1;
            bundle.isVideoMap = 0;
            bundle.isLightmap = 0;
            bundle.vertexLightmap = 0;
            bundle.numTexMods = @intFromBool(i == 1);
            bundle.tcGen = if (i == 1) c.TCGEN_ENVIRONMENT_MAPPED else c.TCGEN_TEXTURE;
        }
        mods[1][0][0].type = c.TMOD_ENTITY_TRANSLATE;
    }
};

test "a weapon's three stages are one draw with the same in it, and nothing else is" {
    const M = Merged;
    const model_light = 10; // in r_shade_ref.c
    const merge = 15;
    var prng: std.Random.DefaultPrng = .init(23);
    const r = prng.random();
    const old = c.rhi.Draw;
    defer c.rhi.Draw = old;
    defer s_cvar(model_light, 0);
    defer s_cvar(merge, 0);
    defer s_cvar(@backingInt(Cvar.lightmap), 0);
    defer c.tr.numShaders = 0;
    var merged = [2]usize{ 0, 0 };
    var left: [19]usize = @splat(0);
    for (0..9000) |i| {
        setup(r);
        const num_stages = 3 + pick(r, 3);
        newShader(r, num_stages, 0);
        for (0..8) |k| s_cvar(cast(c_int, k), 0);
        for (stages[0..num_stages]) |*s| {
            // (without what stops it in the middle)
            if (s.rgbGen == c.CGEN_WAVEFORM) s.rgbGen = c.CGEN_VERTEX;
            if (s.alphaGen == c.AGEN_WAVEFORM) s.alphaGen = c.AGEN_VERTEX;
            for (&s.bundle) |*bundle| {
                bundle.numTexMods = 0;
                if (bundle.tcGen == c.TCGEN_BAD) bundle.tcGen = c.TCGEN_TEXTURE;
            }
        }
        M.weapon();
        const ent = &entity;
        c.backEnd.currentEntity = ent;
        c.backEnd.projection2D = 0;
        ent.e.reType = c.RT_MODEL;
        ent.e.hModel = 0; // not one of the map's
        ent.e.renderfx = 0;
        s_soft(0);
        const a = ent.ambientLight;
        ent.ambientLightInt = @bitCast([4]u8{ @intFromFloat(a[0]), @intFromFloat(a[1]), @intFromFloat(a[2]), 255 });
        var b = fill(r, false);
        b.fog = cast(c_int, pick(r, 4));

        // one thing that is in the way, for most
        const what = i % (2 * left.len);
        const changed = &stages[pick(r, 3)];
        const texture = &stages[2 * pick(r, 2)];
        var fits = left.len <= what;
        if (!fits) {
            left[what] += 1;
            switch (what) {
                0 => stages[0].stateBits |= c.GLS_ATEST_GE_80,
                1 => stages[1].stateBits |= c.GLS_DEPTHMASK_TRUE,
                2 => stages[2].stateBits = c.GLS_SRCBLEND_DST_COLOR | c.GLS_DSTBLEND_ZERO,
                3 => changed.rgbGen = c.CGEN_VERTEX,
                4 => changed.alphaGen = c.AGEN_VERTEX,
                5 => texture.bundle[0].image[0] = &images[8],
                6 => changed.bundle[0].numImageAnimations = 2,
                7 => changed.bundle[0].isVideoMap = 1,
                8 => {
                    texture.bundle[0].numTexMods = 1;
                    for (&mods) |*m| m[0][0].type = c.TMOD_SCROLL;
                },
                9 => texture.bundle[0].tcGen = c.TCGEN_LIGHTMAP,
                10 => stages[1].bundle[0].tcGen = c.TCGEN_TEXTURE,
                11 => {
                    changed.bundle[1].image[0] = &images[9];
                    changed.bundle[1].tcGen = c.TCGEN_TEXTURE;
                },
                12 => {
                    changed.adjustColorsForFog = c.ACFF_MODULATE_RGB;
                    b.fog = 1 + cast(c_int, pick(r, 3));
                },
                13 => ent.e.hModel = 1, // a door
                14 => {
                    s_soft(1);
                    ent.e.reType = c.RT_SPRITE;
                    ent.e.radius = 100;
                    shader.cullType = c.CT_TWO_SIDED;
                    shader.polygonOffset = 0;
                },
                15 => s_cvar(@backingInt(Cvar.lightmap), 1),
                16 => shader.stages[2] = null,
                17 => c.backEnd.currentEntity = &c.tr.worldEntity,
                18 => {
                    // (nothing in the way: a reflection that the processor has to place)
                    fits = true;
                    const m = &mods[1][0][0];
                    m.type = c.TMOD_SCALE;
                    m.scale = .{ 0.5, 2 };
                },
                else => unreachable,
            }
        }
        const gpu = i % 3 != 0;
        s_cvar(model_light, @intFromBool(gpu));
        const backend_before = c.backEnd;
        tess_before = tess.*;
        c.rhi.Draw = &M.draw;
        for (0..2) |on| {
            tess.* = tess_before;
            c.backEnd = backend_before;
            s_cvar(merge, cast(c_int, on));
            M.on = on;
            M.count[on] = 0;
            _ = one(0, b);
        }
        const n = cast(usize, b.verts);
        const three = M.drawn[0][0..M.count[0]];
        var rest = M.drawn[1][0..M.count[1]];
        if (fits) {
            try testing.expectEqual(three.len, rest.len + 2);
            const d = &rest[0];
            try testing.expectEqual(c.RHI_ENV_LAYERS, d.env);
            try testing.expectEqual(c.RHI_SRC_MULTITEX, cast(c_int, d.source));
            try testing.expectEqual(three[0].bits, d.bits);
            try testing.expectEqual(three[0].cull, d.cull);
            try testing.expectEqual([2]?*c.image_t{ three[0].images[0], three[1].images[0] }, d.images);
            try testing.expectEqual(gpu and what != 18, d.on_gpu);
            for (three[0..3]) |*stage| {
                for (stage.colors[0..n], d.colors[0..n]) |want, got| for (want, got) |x, y| try testing.expect(@max(x, y) - @min(x, y) <= 1);
            }
            for ([_]*const [V][2]f32{ &three[0].st[0], &three[2].st[0] }) |want| try testing.expectEqualSlices([2]f32, want[0..n], d.st[0][0..n]);
            for (three[1].st[0][0..n], d.st[1][0..n]) |want, got| for (want, got) |x, y| {
                // (the processor's root is an estimate)
                if (!(@abs(x - y) <= 0.002 * @max(1, @abs(x)))) {
                    std.debug.print("{any}, not {any}: {any}\n", .{ got, want, d.light });
                    return error.Different;
                }
            };
            merged[@intFromBool(d.on_gpu)] += 1;
            // and what comes after them is as it was
            rest = rest[1..];
        }
        const others = if (fits) three[3..] else three;
        try testing.expectEqual(others.len, rest.len);
        for (others, rest) |*want, *got| {
            try testing.expect(got.env != c.RHI_ENV_LAYERS);
            try testing.expectEqual(want.bits, got.bits);
            try testing.expectEqual(want.images, got.images);
            try testing.expectEqual(want.env, got.env);
            try testing.expectEqual(want.on_gpu, got.on_gpu);
            try testing.expectEqualSlices([4]u8, want.colors[0..n], got.colors[0..n]);
            if (want.images[0] != null) try testing.expectEqualSlices([2]f32, want.st[0][0..n], got.st[0][0..n]);
        }

        // and that is what a map's loading prepares
        // (it isn't known then what a shader will be on, or in which fog)
        if (what < 12 or 17 < what or what == 16) {
            s_cvar(merge, 1);
            shader.lightmapIndex = c.LIGHTMAP_NONE;
            shader.optimalStageIteratorFunc = &c.RB_StageIteratorGeneric;
            c.tr.shaders[0] = &shader;
            c.tr.numShaders = 1;
            LayersPrepared.count = .{ 0, 0 };
            Prepared.runWith(&LayersPrepared.draw);
            const mirror = shader.sort == c.SS_PORTAL;
            if (!mirror) try testing.expectEqual(@intFromBool(fits), LayersPrepared.count[1]);
            if (fits) try testing.expect(LayersPrepared.bits == c.GLS_DEPTHMASK_TRUE);
        }
        s_cvar(merge, 0);
    }
    std.debug.print("weapons in one draw: {d}, {d} of them by the processor\n", .{ merged[0] + merged[1], merged[0] });
    try testing.expect(1000 < merged[0] and 1000 < merged[1]);
}

const LayersPrepared = struct {
    /// others, those in one draw
    var count: [2]usize = .{ 0, 0 };
    var bits: c_ulong = 0;
    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        const is = d.*.image[1] != null and d.*.texEnv1 == c.RHI_ENV_LAYERS;
        count[@intFromBool(is)] += 1;
        if (is) bits = d.*.stateBits;
    }
};

// ---- lights for each pixel (r_dlightMode 1), which the C doesn't have -------

const Lit = struct {
    var draws: [128]c.rhiDraw_t = undefined;
    var indexes: [128][c.SHADER_MAX_INDEXES]c.glIndex_t = undefined;
    var normals: [V][4]u8 = undefined;
    var count: usize = 0;

    /// Keeps the draws of lights
    fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
        if (d.*.source != c.RHI_SRC_DLIGHT) return;
        const n = cast(usize, d.*.numIndexes);
        draws[count] = d.*;
        @memcpy(indexes[count][0..n], d.*.indexes[0..n]);
        const verts = cast(usize, d.*.numVertexes);
        @memcpy(@as([*]u8, @ptrCast(&normals))[0 .. verts * 4], d.*.colors[0 .. verts * 4]);
        count += 1;
    }

    fn run(b: Batch) []const c.rhiDraw_t {
        const old = c.rhi.Draw;
        defer c.rhi.Draw = old;
        c.rhi.Draw = &draw;
        count = 0;
        s_cvar(@backingInt(Cvar.dlight_mode), 1);
        defer s_cvar(@backingInt(Cvar.dlight_mode), 0);
        _ = one(0, b);
        return draws[0..count];
    }
};

const add_light: c_ulong = c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE | c.GLS_DEPTHFUNC_EQUAL;
const brighten: c_ulong = c.GLS_SRCBLEND_DST_COLOR | c.GLS_DSTBLEND_ONE | c.GLS_DEPTHFUNC_EQUAL;

test "lights for each pixel: what each draw has" {
    var prng: std.Random.DefaultPrng = .init(9);
    const r = prng.random();
    var drawn: usize = 0;
    var left_out: usize = 0;
    for (0..3000) |i| {
        setup(r);
        newShader(r, 1, 0);
        shader.sort = 3;
        shader.surfaceFlags = 0;
        stages[0].rgbGen = c.CGEN_IDENTITY;
        stages[0].alphaGen = c.AGEN_IDENTITY;
        // nothing that ends the batch early
        for (&stages[0].bundle) |*bundle| bundle.numTexMods = 0;
        s_cvar(@backingInt(Cvar.debug_sort), 0);
        var b = fill(r, false);
        const center = tess.xyz[0];
        for (&dlights) |*d| {
            const off = vec(r, 300);
            for (0..3) |k| d.transformed[k] = center[k] + off[k];
        }
        b.iterator = cast(c_int, i % 3);
        b.dlights = @bitCast(r.int(c_uint));
        const set = ([_]f32{ 0, 0.5, 1, 2, 7, 20, -1 })[pick(r, 7)];
        s_brightness(set);
        const brightness = @min(@max(set, 0), 7);
        const draws = Lit.run(b);
        if (brightness == 0) {
            try testing.expectEqual(0, draws.len);
            continue;
        }

        // each light of the batch, in turn, if it has a triangle
        var counted: c_int = 0;
        var at: usize = 0;
        for (dlights[0..cast(usize, c.backEnd.refdef.num_dlights)], 0..) |dl, l| {
            if (@as(c_uint, @bitCast(b.dlights)) >> @intCast(l) & 1 == 0) continue;
            const reach = dl.radius;
            const place = dl.transformed;
            const is_drawn = at < draws.len and std.meta.eql(draws[at].light[0..3].*, place);
            const list: []const c.glIndex_t = if (is_drawn) Lit.indexes[at][0..cast(usize, draws[at].numIndexes)] else &.{};
            if (is_drawn) {
                const d = &draws[at];
                try testing.expect(list.len != 0);
                try testing.expectEqual(1 / reach, d.light[3]);
                // as often as it takes, when each can at most double what is there
                var most: f32 = 0;
                for (dl.color, d.color[0..3]) |x, got| {
                    try testing.expectEqual(x * brightness, got);
                    most = @max(most, got);
                }
                const times: usize = if (dl.additive != 0 or most <= 1) 1 else if (most <= 3) 2 else 3;
                try testing.expectEqual(1 / cast(f32, times), d.color[3]);
                for (draws[at..][0..times], Lit.indexes[at..][0..times]) |again, *same| {
                    try testing.expectEqual(d.light, again.light);
                    try testing.expectEqual(d.color, again.color);
                    try testing.expectEqual(d.stateBits, again.stateBits);
                    try testing.expectEqualSlices(c.glIndex_t, list, same[0..cast(usize, again.numIndexes)]);
                }
                counted += @intCast(times * list.len);
                try testing.expectEqual(b.verts, d.numVertexes);
                try testing.expect(d.xyz == @as([*c]const f32, &tess.xyz[0]));
                try testing.expect(d.image[0] == c.tr.whiteImage and d.image[1] == null and d.st[0] != null);
                try testing.expectEqual(if (dl.additive != 0) add_light else brighten, d.stateBits);
                try testing.expectEqual(if (b.iterator == 0) shader.polygonOffset else 0, d.polygonOffset);
                at += times;
                drawn += 1;
            }
            // no triangle that the light reaches is left out
            var next: usize = 0;
            var t: usize = 0;
            while (t < b.indexes) : (t += 3) {
                const tri = tess.indexes[t..][0..3];
                if (next < list.len and std.mem.eql(c.glIndex_t, tri, list[next..][0..3])) {
                    next += 3;
                    continue;
                }
                left_out += 1;
                for (0..12) |k| {
                    var w: [3]f32 = .{ r.float(f32), r.float(f32), r.float(f32) };
                    if (k < 3) w = .{ if (k == 0) 1 else 0, if (k == 1) 1 else 0, if (k == 2) 1 else 0 };
                    const sum = w[0] + w[1] + w[2] + 1e-9;
                    var d2: f32 = 0;
                    for (0..3) |axis| {
                        var x: f32 = 0;
                        for (tri, w) |v, part| x += tess.xyz[v][axis] * part / sum;
                        d2 += (x - place[axis]) * (x - place[axis]);
                    }
                    try testing.expect(reach * 0.999 <= @sqrt(d2));
                }
            }
            try testing.expectEqual(list.len, next); // and none is made up
        }
        try testing.expectEqual(draws.len, at);
        try testing.expectEqual(counted, c.backEnd.pc.c_dlightIndexes);
        if (draws.len != 0) for (tess.normal[0..cast(usize, b.verts)], Lit.normals[0..cast(usize, b.verts)]) |n, bytes| {
            for (n[0..3], bytes[0..3]) |x, byte| try testing.expectApproxEqAbs(x, cast(f32, byte) / 127.5 - 1, 0.0081);
        };
    }
    try testing.expect(3000 < drawn and 10000 < left_out);
}

test "a flare's colour in fog" {
    var prng: std.Random.DefaultPrng = .init(8);
    const r = prng.random();
    var changed: usize = 0;
    for (0..5000) |_| {
        setup(r);
        _ = fill(r, false);
        const color = r.int(c_uint);
        const fog: c_int = cast(c_int, pick(r, 4));
        const want = s_flare(1, fog, color);
        try testing.expectEqual(want, s_flare(0, fog, color));
        if (want != color) changed += 1;
    }
    try testing.expect(500 < changed);
}

test "what ends a batch early" {
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    setup(r);
    newShader(r, 1, 0);
    for (0..7) |i| s_cvar(cast(c_int, i), 0);
    const b = fill(r, false);
    try has(try both(.{ .verts = 4, .indexes = 0 }), "counters 0 ");
    tess.indexes[c.SHADER_MAX_INDEXES - 1] = 1;
    try has(try both(b), "SHADER_MAX_INDEXES hit");
    tess.indexes[c.SHADER_MAX_INDEXES - 1] = 0;
    tess.xyz[V - 1][0] = 1;
    try has(try both(b), "SHADER_MAX_VERTEXES hit");
    tess.xyz[V - 1][0] = 0;
    c.tr.shadowShader = &shader;
    try has(try both(b), "shadow");
    c.tr.shadowShader = null;
    shader.sort = 3;
    s_cvar(@backingInt(Cvar.debug_sort), 2);
    try has(try both(b), "counters 0 ");
    s_cvar(@backingInt(Cvar.debug_sort), 3);
    try has(try both(b), "counters 1 ");

    // another shader's stages, with r_remapShader
    var other = shader;
    var other_stage = stages[0];
    other.stages[0] = &other_stage;
    shader.remappedShader = &other;
    _ = try both(b);
}

test "four at a time as one at a time" {
    const calc = @import("shade_calc.zig");
    var prng: std.Random.DefaultPrng = .init(9);
    const r = prng.random();
    const extremes = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, 3e9, -3e9, 2147483648, 1e-40, 0 };
    for (0..5000) |i| {
        setup(r);
        newShader(r, 1, 1);
        _ = fill(r, true);
        const n = 4 + pick(r, 9);
        // (whatever the numbers: the C compiler has no say here)
        if (i & 1 != 0) for (0..3) |_| {
            const x = extremes[pick(r, extremes.len)];
            const k = pick(r, 3);
            switch (pick(r, 5)) {
                0 => entity.directedLight[k] = x,
                1 => entity.ambientLight[k] = x,
                2 => entity.lightDir[k] = x,
                3 => tess.normal[pick(r, n)][k] = x,
                else => tess.xyz[pick(r, n)][k] = x,
            }
        };
        c.backEnd.currentEntity = &entity;
        tess.numVertexes = cast(c_int, n);
        var st: [16][2]f32 = undefined;
        calc.diffuseColor();
        calc.environmentTexCoords(st[0..n]);
        const all = tess.svars.colors[0..16].*;
        tess.numVertexes = 1;
        for (0..n) |k| {
            tess.normal[0] = tess.normal[k];
            tess.xyz[0] = tess.xyz[k];
            var one_st: [1][2]f32 = undefined;
            calc.diffuseColor();
            calc.environmentTexCoords(&one_st);
            try std.testing.expectEqual(tess.svars.colors[0], all[k]);
            for (one_st[0], st[k]) |a, b| try std.testing.expect(a == b or (std.math.isNan(a) and std.math.isNan(b)));
        }
    }
}

test "numbers that don't fit" {
    var prng: std.Random.DefaultPrng = .init(6);
    const r = prng.random();
    const inf = std.math.inf(f32);
    const extremes = [_]f32{ std.math.nan(f32), inf, -inf, 1e30, -1e30, 3e9, -3e9, 2147483648, 1e-40 };
    // the port alone: what C does with them is up to the compiler
    for (0..20000) |i| {
        setup(r);
        newShader(r, 3, 3);
        var b = fill(r, i & 1 == 0);
        const x = extremes[pick(r, extremes.len)];
        switch (pick(r, 9)) {
            0 => c.backEnd.refdef.floatTime = x,
            1 => for (&stages) |*s| {
                s.rgbWave.amplitude = x;
                s.alphaWave.base = x;
            },
            2 => for (tess.xyz[0..8]) |*v| {
                v[pick(r, 3)] = x;
            },
            3 => for (&fogs) |*f| {
                f.tcScale = x;
            },
            4 => for (&dlights) |*d| {
                d.radius = x;
            },
            5 => entity.directedLight = @splat(x),
            6 => for (&mods) |*s| for (s) |*u| for (u) |*m| {
                m.rotateSpeed = x;
                m.wave.frequency = x;
            },
            7 => tess.normal[pick(r, 8)] = @splat(x),
            else => for (&shader.deforms) |*d| {
                d.bulgeSpeed = x;
                d.deformationSpread = x;
            },
        }
        b.fog = cast(c_int, pick(r, 4));
        b.iterator = cast(c_int, pick(r, 2));
        b.dlights = @bitCast(r.int(c_uint));
        _ = one(0, b);
    }

    // a text as long as there is room for, without an end
    setup(r);
    newShader(r, 1, 1);
    for (0..7) |i| s_cvar(cast(c_int, i), 0);
    shader.deforms[0].deformation = c.DEFORM_TEXT0;
    c.backEnd.refdef.text = @splat(@splat('x'));
    _ = fill(r, true);
    try has(one(0, .{ .verts = 4, .indexes = 6 }), "verts 128 ");
}

test "random batches" {
    const runs = if (std.c.getenv("R_SHADE_FUZZ")) |s| try std.fmt.parseInt(u64, std.mem.span(s), 10) else 20000;
    for (0..runs) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed +% 1000);
        const r = prng.random();
        setup(r);
        newShader(r, 1 + pick(r, c.MAX_SHADER_STAGES), if (chance(r, 2) != 0) pick(r, 4) else 0);
        var b = fill(r, chance(r, 3) != 0);
        b.fog = if (chance(r, 2) != 0) cast(c_int, pick(r, 4)) else 0;
        b.iterator = cast(c_int, if (chance(r, 3) != 0) pick(r, 3) else 0);
        b.dlights = if (chance(r, 2) != 0) r.int(c_int) else 0;
        _ = try both(b);
    }
}

test "speed (R_SHADE_BENCH=1)" {
    if (std.c.getenv("R_SHADE_BENCH") == null) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const Case = struct { []const u8, c_int, c_int, c_int, c_int, c_int, c_int, c_int };
    // name, rgbGen, alphaGen, tcGen, texmod, deformation, dynamic lights, fog
    const cases = [_]Case{
        .{ "world: lightmapped", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, 0, 0, 0, 0 },
        .{ "vertex colours", c.CGEN_VERTEX, c.AGEN_VERTEX, c.TCGEN_TEXTURE, 0, 0, 0, 0 },
        .{ "model: diffuse light", c.CGEN_LIGHTING_DIFFUSE, c.AGEN_SKIP, c.TCGEN_TEXTURE, 0, 0, 0, 0 },
        .{ "specular", c.CGEN_LIGHTING_DIFFUSE, c.AGEN_LIGHTING_SPECULAR, c.TCGEN_TEXTURE, 0, 0, 0, 0 },
        .{ "environment map", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_ENVIRONMENT_MAPPED, 0, 0, 0, 0 },
        .{ "scroll", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, c.TMOD_SCROLL, 0, 0, 0 },
        .{ "rotate", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, c.TMOD_ROTATE, 0, 0, 0 },
        .{ "turbulent", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, c.TMOD_TURBULENT, 0, 0, 0 },
        .{ "wave deformation", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, 0, c.DEFORM_WAVE, 0, 0 },
        .{ "one light", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, 0, 0, 1, 0 },
        .{ "fog", c.CGEN_IDENTITY, c.AGEN_SKIP, c.TCGEN_TEXTURE, 0, 0, 0, 1 },
        .{ "portal alpha", c.CGEN_IDENTITY, c.AGEN_PORTAL, c.TCGEN_TEXTURE, 0, 0, 0, 0 },
    };
    for (cases) |x| {
        setup(r);
        for (0..7) |i| s_cvar(cast(c_int, i), 0);
        c.tr.identityLight = 0.5;
        newShader(r, 1, if (x[5] != 0) 1 else 0);
        _ = fill(r, false);
        stages[0].rgbGen = cast(c_uint, x[1]);
        stages[0].alphaGen = cast(c_uint, x[2]);
        stages[0].adjustColorsForFog = 0;
        stages[0].bundle[0].tcGen = cast(c_uint, x[3]);
        stages[0].bundle[0].isVideoMap = 0;
        stages[0].bundle[0].numTexMods = @intFromBool(x[4] != 0);
        stages[0].bundle[1] = std.mem.zeroes(c.textureBundle_t);
        mods[0][0][0].type = cast(c_uint, x[4]);
        mods[0][0][0].wave.func = c.GF_SIN;
        shader.deforms[0].deformation = cast(c_uint, x[5]);
        shader.deforms[0].deformationWave = .{ .func = c.GF_SIN, .amplitude = 1e-6, .frequency = 1 };
        shader.sort = 3;
        shader.surfaceFlags = 0;
        shader.fogPass = c.FP_EQUAL;
        shader.timeOffset = 0;
        c.backEnd.refdef.num_dlights = 1;
        dlights[0].transformed = .{ tess.xyz[0][0], tess.xyz[0][1], tess.xyz[0][2] };
        var best: [2]u64 = .{ std.math.maxInt(u64), std.math.maxInt(u64) };
        const times = 20000;
        for (0..14) |round| for (0..2) |k| {
            const ref = (round + k) & 1;
            const from = now();
            s_bench(cast(c_int, ref), &shader, x[7], 0, 200, 600, x[6], times);
            best[ref] = @min(best[ref], now() - from);
        };
        std.debug.print("{s:<22} C {d:>6} ns   Zig {d:>6} ns   {d:.2}\n", .{
            x[0], best[1] / times, best[0] / times, cast(f64, best[0]) / cast(f64, best[1]),
        });
    }
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}
