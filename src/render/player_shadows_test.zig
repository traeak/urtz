//! player_shadows.zig on small made-up scenes: who has a shadow, what is drawn
//! for it, and where it is.  (What reaches the screen is gpu.zig's and the
//! shaders'.)
const std = @import("std");
const c = @import("renderer_c");
const cast = @import("cast").cast;
const testing = std.testing;
const player_shadows = @import("player_shadows.zig");
const smooth = @import("smooth.zig");

// ---- what it needs of the renderer ------------------------------------------

export var tr: c.trGlobals_t = undefined;
export var backEnd: c.backEndState_t = undefined;
export var tess: c.shaderCommands_t = undefined;
export var rhi: c.rhiApi_t = undefined;
export var r_playerShadows: [*c]c.cvar_t = undefined;
export var rb_surfaceTable: [c.SF_NUM_SURFACE_TYPES]?*const fn (?*anyopaque) callconv(.c) void = @splat(&drawn);

var cvar: c.cvar_t = undefined;
var mesh: extern struct { header: c.md3Header_t, frame: c.md3Frame_t, surface: c.md3Surface_t } = undefined;
var models: [3]c.model_t = undefined; // none, a player's, a door
var door: c.bmodel_t = undefined;
var ambient: f32 = 0;
var directed: f32 = 1;

const Draw = struct { shadow: c_int, surfaces: usize, smooth: bool = true };
var draws: [256]Draw = undefined;
var draw_count: usize = 0;
var shadows: [c.GPU_SHADOWS_MAX]c.gpuShadow_t = undefined;
var shadow_count: usize = 0;
var shadow_calls: usize = 0;
var in_batch: usize = 0;

var smooth_drawn = false;
fn drawn(_: ?*anyopaque) callconv(.c) void {
    in_batch += 1;
    smooth_drawn = !smooth.not_now;
}
export fn RB_BeginSurface(shader: [*c]c.shader_t, _: c_int) void {
    tess.shader = shader;
    in_batch = 0;
}
export fn RB_EndSurface() void {
    if (in_batch != 0) tess.shader.*.optimalStageIteratorFunc.?();
}
export fn R_GetModelByHandle(i: c.qhandle_t) *c.model_t {
    return &models[cast(usize, i)];
}
export fn R_RotateForEntity(ent: *const c.trRefEntity_t, _: *const c.viewParms_t, o: *c.orientationr_t) void {
    o.* = backEnd.viewParms.world;
    o.origin = ent.e.origin;
}
export fn R_LightForPoint(_: [*]f32, a: *[3]f32, d: *[3]f32, dir: *[3]f32) c_int {
    a.* = @splat(ambient);
    d.* = @splat(directed);
    dir.* = .{ 0, 0, 1 };
    return 1;
}
fn onDraw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
    draws[draw_count] = .{ .shadow = d.*.shadow, .surfaces = in_batch, .smooth = smooth_drawn };
    draw_count += 1;
}
fn onShadows(n: c_int, list: [*c]const c.gpuShadow_t) callconv(.c) void {
    shadow_calls += 1;
    shadow_count = cast(usize, n);
    @memcpy(shadows[0..shadow_count], list[0..shadow_count]);
}
/// The entity that has been drawn in the view, and what was asked of it
var there: c_int = 0;
var asked: [40]struct { entity: c_int, shadow: c_int, sizes: [c.MD3_MAX_LODS]c_int } = undefined;
var asked_count: usize = 0;
fn onShadowOf(entity: c_int, shadow: c_int, sizes: [*c]const c_int, n: c_int) callconv(.c) c.qboolean {
    asked[asked_count] = .{ .entity = entity, .shadow = shadow, .sizes = @splat(0) };
    @memcpy(asked[asked_count].sizes[0..cast(usize, n)], sizes[0..cast(usize, n)]);
    asked_count += 1;
    return @intFromBool(entity == there);
}
fn onModelView(_: [*c]const f32) callconv(.c) void {}

// ---- a scene ---------------------------------------------------------------

var entities: [40]c.trRefEntity_t = undefined;
var world: c.world_t = undefined;
var leaf: c.mnode_t = undefined;
var shaders: [3]c.shader_t = undefined;
var faces: [4]c.srfTriangles_t = undefined;
var surfaces: [4]c.msurface_t = undefined;
var marks: [5][*c]c.msurface_t = undefined;

/// The eye is at 0 0 0 and looks along x.  Near x 200 there is a floor, a sky and
/// a window; another floor is far away
fn setUp() void {
    tr = std.mem.zeroes(c.trGlobals_t);
    backEnd = std.mem.zeroes(c.backEndState_t);
    tess = std.mem.zeroes(c.shaderCommands_t);
    rhi = std.mem.zeroes(c.rhiApi_t);
    rhi.Draw = &onDraw;
    rhi.Shadows = &onShadows;
    rhi.ShadowOf = &onShadowOf;
    there = 0;
    asked_count = 0;
    rhi.SetModelView = &onModelView;
    cvar = std.mem.zeroes(c.cvar_t);
    cvar.value = 1;
    r_playerShadows = &cvar;
    ambient = 0;
    directed = 1;
    draw_count = 0;
    shadow_count = 0;
    shadow_calls = 0;

    mesh = std.mem.zeroes(@TypeOf(mesh));
    mesh.header.numFrames = 1;
    mesh.header.numSurfaces = 1;
    mesh.header.ofsFrames = @offsetOf(@TypeOf(mesh), "frame");
    mesh.header.ofsSurfaces = @offsetOf(@TypeOf(mesh), "surface");
    mesh.frame.bounds = .{ .{ -16, -16, -24 }, .{ 16, 16, 32 } };
    mesh.surface.ident = c.SF_MD3;
    models = std.mem.zeroes(@TypeOf(models));
    models[1].type = c.MOD_MESH;
    models[1].md3[0] = &mesh.header;
    models[2].type = c.MOD_BRUSH;
    models[2].bmodel = &door;
    door = std.mem.zeroes(c.bmodel_t);
    door.bounds = .{ .{ -8, -8, -8 }, .{ 8, 8, 8 } };
    door.firstSurface = &surfaces[0];
    door.numSurfaces = 1;

    world = std.mem.zeroes(c.world_t);
    leaf = std.mem.zeroes(c.mnode_t);
    shaders = std.mem.zeroes(@TypeOf(shaders));
    for (&shaders) |*s| s.sort = c.SS_OPAQUE;
    shaders[1].isSky = 1;
    shaders[2].sort = c.SS_BLEND0;
    surfaces = std.mem.zeroes(@TypeOf(surfaces));
    faces = std.mem.zeroes(@TypeOf(faces));
    for (&surfaces, &faces, [_]usize{ 0, 1, 2, 0 }, [_]f32{ 200, 200, 200, 1500 }) |*s, *f, shader, x| {
        f.surfaceType = c.SF_TRIANGLES;
        f.bounds = .{ .{ x - 50, -50, -30 }, .{ x + 50, 50, -30 } };
        s.shader = &shaders[shader];
        s.data = @ptrCast(f);
    }
    // the first one twice, as if it were in two leaves
    for (&marks, [_]usize{ 0, 1, 2, 3, 0 }) |*m, i| m.* = &surfaces[i];
    leaf.firstmarksurface = &marks;
    leaf.nummarksurfaces = marks.len;
    world.nodes = &leaf;
    world.surfaces = &surfaces;
    world.numsurfaces = surfaces.len;
    tr.world = &world;
    tr.sunDirection = .{ 0, 0, 1 };

    const v = &backEnd.viewParms;
    v.viewportX = 10;
    v.viewportY = 20;
    v.viewportWidth = 800;
    v.viewportHeight = 600;
    const m = &v.world.modelMatrix;
    m[4] = -1; // eye's x is -y, y is z, z is -x
    m[9] = 1;
    m[2] = -1;
    m[15] = 1;
    v.projectionMatrix[0] = 1;
    v.projectionMatrix[5] = 1;
    v.projectionMatrix[10] = -1;
    v.projectionMatrix[11] = -1;
    v.projectionMatrix[14] = -8;
    backEnd.@"or" = v.world;
    backEnd.@"or".origin = .{ 1, 2, 3 };
    backEnd.currentEntity = &tr.worldEntity;
    entities = std.mem.zeroes(@TypeOf(entities));
    backEnd.refdef.entities = &entities;
}

fn add(at: [3]f32, model: c.qhandle_t, fx: c_int) *c.trRefEntity_t {
    const e = &entities[cast(usize, backEnd.refdef.num_entities)];
    backEnd.refdef.num_entities += 1;
    e.e.reType = c.RT_MODEL;
    e.e.hModel = model;
    e.e.renderfx = fx;
    e.e.origin = at;
    e.e.lightingOrigin = at;
    e.e.axis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    return e;
}
const body = c.RF_MINLIGHT | c.RF_LIGHTING_ORIGIN;

fn drawsFor(shadow: c_int) usize {
    var n: usize = 0;
    for (draws[0..draw_count]) |d| n += @intFromBool(d.shadow == shadow);
    return n;
}

// ---- tests -----------------------------------------------------------------

test "a player's parts are in one shadow, with the map near them once" {
    setUp();
    _ = add(.{ 200, 0, 0 }, 1, body);
    const head = add(.{ 200, 0, 40 }, 1, body);
    head.e.lightingOrigin = .{ 200, 0, 0 };
    player_shadows.RB_PlayerShadows();
    try testing.expectEqual(1, shadow_calls);
    try testing.expectEqual(1, shadow_count);
    try testing.expectEqual(3, draw_count);
    try testing.expectEqual(2, drawsFor(1));
    // the floor: not the sky, the window, the floor far away or the floor again
    try testing.expectEqual(Draw{ .shadow = 2, .surfaces = 1 }, draws[2]);
    // and as it was
    try testing.expectEqual([3]f32{ 1, 2, 3 }, backEnd.@"or".origin);
    try testing.expect(backEnd.currentEntity == &tr.worldEntity);
}

test "a part that the view has isn't sent again" {
    setUp();
    mesh.surface.numTriangles = 7;
    var coarse = mesh;
    coarse.surface.numTriangles = 3;
    models[1].md3[1] = &coarse.header;
    _ = add(.{ 200, 0, 0 }, 2, 0); // (a door, the first entity)
    _ = add(.{ 200, 0, 0 }, 1, body);
    const head = add(.{ 200, 0, 40 }, 1, body);
    head.e.lightingOrigin = .{ 200, 0, 0 };
    there = 3;
    player_shadows.RB_PlayerShadows();
    try testing.expectEqual(2, asked_count);
    for (asked[0..2], [_]c_int{ 2, 3 }) |a, entity| {
        try testing.expectEqual(entity, a.entity);
        try testing.expectEqual(1, a.shadow);
        try testing.expectEqualSlices(c_int, &.{ 21, 9, 0 }, a.sizes[0..3]);
    }
    try testing.expectEqual(1, drawsFor(1)); // the other one is, and as it is: smoother is for the eye
    try testing.expect(!draws[0].smooth and draws[1].smooth);
    try testing.expect(!smooth.not_now);
    try testing.expectEqual(1, shadow_count);
}

/// Where in the window a place in the shadow's own space is; null if not ahead
fn windowOf(s: *const c.gpuShadow_t, at: [3]f32) ?[2]f32 {
    var eye: [3]f32 = @splat(0);
    for ([_]*const [4]f32{ &s.across, &s.down, &s.away }, at) |row, x| {
        for (&eye, row[0..3]) |*e, r| e.* += r * (x - row[3]);
    }
    if (-eye[2] < 4) return null;
    return .{ 10 + 800 * (1 + eye[0] / -eye[2]) / 2, 20 + 600 * (1 + eye[1] / -eye[2]) / 2 };
}

test "all of a shadow is in its part of the window, also with some of it behind the eye" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    var some_behind: usize = 0;
    var smaller: usize = 0;
    for (0..4000) |_| {
        setUp();
        tr.sunDirection = .{ r.float(f32) - 0.5, r.float(f32) - 0.5, r.float(f32) };
        _ = add(.{ r.float(f32) * 500 - 200, r.float(f32) * 600 - 300, r.float(f32) * 600 - 300 }, 1, body);
        player_shadows.RB_PlayerShadows();
        if (shadow_count == 0) continue;
        const s = &shadows[0];
        var behind = false;
        for (0..200) |_| {
            const at = windowOf(s, .{ (r.float(f32) * 2 - 1) * s.extent, (r.float(f32) * 2 - 1) * s.extent, r.float(f32) * s.depth }) orelse {
                behind = true;
                continue;
            };
            if (at[0] < 10 or 810 < at[0] or at[1] < 20 or 620 < at[1]) continue;
            try testing.expect(cast(f32, s.x) - 0.1 <= at[0] and at[0] <= cast(f32, s.x + s.w) + 0.1);
            try testing.expect(cast(f32, s.y) - 0.1 <= at[1] and at[1] <= cast(f32, s.y + s.h) + 0.1);
        }
        if (!behind) continue;
        some_behind += 1;
        if (s.w < 800 or s.h < 600) smaller += 1;
    }
    try testing.expect(200 < some_behind);
    try testing.expect(some_behind / 4 < smaller);
}

test "the light's picture is as large as the player is on the screen" {
    var last: c_int = c.GPU_SHADOW_PIXELS;
    for ([_]struct { x: f32, pixels: c_int }{ .{ .x = 60, .pixels = 512 }, .{ .x = 200, .pixels = 128 }, .{ .x = 1900, .pixels = 128 } }) |t| {
        setUp();
        _ = add(.{ t.x, 0, 0 }, 1, body);
        player_shadows.RB_PlayerShadows();
        try testing.expectEqual(t.pixels, shadows[0].pixels);
        try testing.expect(shadows[0].pixels <= last);
        last = shadows[0].pixels;
    }
}

test "the place of a shadow is that of its player" {
    setUp();
    tr.sunDirection = .{ 0.3, -0.2, 0.9 };
    _ = add(.{ 200, 10, 0 }, 1, body);
    player_shadows.RB_PlayerShadows();
    const s = &shadows[0];
    const eye = [4]f32{ -10, 4, -200, 1 }; // the middle of the player's box
    var at: [3]f32 = @splat(0);
    for (0..4) |i| {
        at[0] += s.across[i] * eye[i];
        at[1] += s.down[i] * eye[i];
        at[2] += s.away[i] * eye[i];
    }
    try testing.expectApproxEqAbs(0, at[0], 1);
    try testing.expectApproxEqAbs(0, at[1], 1);
    // in front of the tile's start and well before its end
    try testing.expect(0 < at[2] and at[2] < s.fade and s.fade < s.depth);
    // the part of the window has the player in it, and is in the view
    const px = [2]f32{ 10 + 800 * (1 - 10.0 / 200.0) / 2, 20 + 600 * (1 + 4.0 / 200.0) / 2 };
    try testing.expect(cast(f32, s.x) < px[0] and px[0] < cast(f32, s.x + s.w));
    try testing.expect(cast(f32, s.y) < px[1] and px[1] < cast(f32, s.y + s.h));
    try testing.expect(10 <= s.x and 20 <= s.y and s.x + s.w <= 810 and s.y + s.h <= 620);
}

test "who has no shadow" {
    for ([_]struct { fx: c_int = body, model: c.qhandle_t = 1, type: c_uint = c.RT_MODEL, x: f32 = 200, frame: c_int = 0 }{
        .{ .fx = c.RF_MINLIGHT }, // a thing that lies there
        .{ .fx = body | c.RF_FIRST_PERSON | c.RF_DEPTHHACK }, // the player's weapon
        .{ .fx = body | c.RF_DEPTHHACK },
        .{ .fx = body | c.RF_NOSHADOW },
        .{ .type = c.RT_SPRITE },
        .{ .model = 0 },
        .{ .model = 2 },
        .{ .x = 2049 },
        .{ .x = -900 }, // behind the eye
        .{ .frame = 1 }, // a frame that the model doesn't have
        .{ .frame = -1 },
    }) |t| {
        setUp();
        const e = add(.{ t.x, 0, 0 }, t.model, t.fx);
        e.e.reType = t.type;
        e.e.frame = t.frame;
        player_shadows.RB_PlayerShadows();
        try testing.expectEqual(0, shadow_calls);
        try testing.expectEqual(0, draw_count);
    }
    setUp();
    _ = add(.{ 200, 0, 0 }, 1, body);
    tr.world = null;
    player_shadows.RB_PlayerShadows();
    try testing.expectEqual(0, shadow_calls);
}

test "as dark as the light there comes from one side, and less far away" {
    for ([_]struct { on: f32 = 1, ambient: f32 = 50, directed: f32 = 150, x: f32 = 200, is: f32 }{
        .{ .is = 0.75 },
        .{ .on = 0.5, .is = 0.375 },
        .{ .on = 7, .is = 0.75 },
        .{ .ambient = 0, .is = 1 },
        .{ .directed = 0, .is = 0 },
        .{ .directed = 0, .ambient = 0, .is = 0 },
        .{ .x = 2048 - 256, .is = 0.375 },
    }) |t| {
        setUp();
        cvar.value = t.on;
        ambient = t.ambient;
        directed = t.directed;
        _ = add(.{ t.x, 0, 0 }, 1, body);
        player_shadows.RB_PlayerShadows();
        try testing.expectEqual(@as(usize, if (t.is == 0) 0 else 1), shadow_count);
        if (t.is != 0) try testing.expectApproxEqAbs(t.is, shadows[0].strength, 1e-4);
    }
}

test "the nearest have shadows if there are too many" {
    setUp();
    for (0..30) |i| _ = add(.{ 1700 - cast(f32, i) * 50, 0, 0 }, 1, body);
    player_shadows.RB_PlayerShadows();
    try testing.expectEqual(c.GPU_SHADOWS_MAX, shadow_count);
    var last: f32 = 0;
    for (shadows[0..shadow_count], 0..) |s, i| {
        try testing.expectEqual(1, drawsFor(cast(c_int, 1 + 2 * i)));
        // the light comes from above: one of its directions across is x
        const x = @max(@abs(s.across[3]), @abs(s.down[3]));
        try testing.expect(last < x);
        try testing.expectApproxEqAbs(250 + 50 * cast(f32, i), x, 1);
        last = x;
    }
    try testing.expectEqual(0, drawsFor(33));
}

test "a door near a player is part of the map" {
    for ([_]struct { x: f32, n: usize }{ .{ .x = 200, .n = 2 }, .{ .x = 600, .n = 1 } }) |t| {
        setUp();
        _ = add(.{ 200, 0, 0 }, 1, body);
        _ = add(.{ t.x, 0, -60 }, 2, 0);
        player_shadows.RB_PlayerShadows();
        try testing.expectEqual(t.n, drawsFor(2));
    }
}

test "the light isn't flatter than half way to the ground" {
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0.9, -0.3, 0.1 }, .{ 0, 0, 0 }, .{ 0, 0, -1 }, .{ 0.2, 0.1, 0.9 }, .{ 0.5, 0.5, -0.7 } }) |sun| {
        setUp();
        tr.sunDirection = sun;
        _ = add(.{ 200, 0, 0 }, 1, body);
        player_shadows.RB_PlayerShadows();
        const s = &shadows[0];
        // up is the eye's y
        try testing.expect(s.away[1] <= -@sqrt(0.5) + 1e-4);
        for ([_][4]f32{ s.across, s.down, s.away }, 0..) |a, i| for ([_][4]f32{ s.across, s.down, s.away }, 0..) |b, k| {
            const dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
            try testing.expectApproxEqAbs(@as(f32, if (i == k) 1 else 0), dot, 1e-4);
        };
    }
}
