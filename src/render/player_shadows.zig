//! r_playerShadows: the shadows of players on the map.  The light shines from
//! one direction everywhere, the map's sun's.  Each player near enough gets a
//! picture of their own of how the light sees them, and one of the first of
//! the map behind them: a shadow falls on that and on nothing further on, so
//! that nobody can be seen through a wall or a floor.  The back end calls this
//! once a view's opaque surfaces are drawn; gpu.zig puts the shadows on them.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const smooth = @import("smooth.zig");

const Vec3 = [3]f32;
const backEnd = &c.backEnd;
const tr = &c.tr;
const tess = &c.tess;
const Entity = c.trRefEntity_t;

/// How far behind a player there can be a shadow, and from where on it fades
const reach = 192;
const full = 64;
/// Players further away have none
const far = 2048;
/// More than a player lying down with a rifle
const max_extent = 160;

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

/// a + b * s
fn along(a: Vec3, s: f32, b: Vec3) Vec3 {
    return .{ a[0] + b[0] * s, a[1] + b[1] * s, a[2] + b[2] * s };
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn normalized(v: Vec3) Vec3 {
    const length = @sqrt(dot(v, v));
    return if (0 < length) .{ v[0] / length, v[1] / length, v[2] / length } else .{ 0, 0, 1 };
}

const Box = struct {
    mins: Vec3 = @splat(std.math.inf(f32)),
    maxs: Vec3 = @splat(-std.math.inf(f32)),

    fn add(b: *Box, p: Vec3) void {
        for (&b.mins, &b.maxs, p) |*lo, *hi, x| {
            lo.* = @min(lo.*, x);
            hi.* = @max(hi.*, x);
        }
    }

    fn meets(b: *const Box, o: *const Box) bool {
        for (b.mins, b.maxs, o.mins, o.maxs) |lo, hi, other_lo, other_hi| {
            if (hi < other_lo or other_hi < lo) return false;
        }
        return true;
    }

    fn corner(b: *const Box, i: usize) Vec3 {
        var p: Vec3 = undefined;
        for (&p, 0..) |*x, k| x.* = if (i >> @intCast(k) & 1 == 0) b.mins[k] else b.maxs[k];
        return p;
    }
};

// ---- the light -------------------------------------------------------------

const Light = struct {
    /// across the light, and away from it
    across: Vec3,
    down: Vec3,
    away: Vec3,

    /// Not flatter than half way to the ground, as shadows would get long
    fn of(sun: Vec3) Light {
        var to = normalized(sun);
        const flat = @sqrt(to[0] * to[0] + to[1] * to[1]);
        if (to[2] < flat) to = normalized(.{ to[0], to[1], if (0 < flat) flat else 1 });
        const away: Vec3 = .{ -to[0], -to[1], -to[2] };
        const across = normalized(cross(away, if (0.9 < @abs(away[2])) .{ 0, 1, 0 } else .{ 0, 0, 1 }));
        return .{ .across = across, .down = cross(away, across), .away = away };
    }

    fn see(l: *const Light, p: Vec3) Vec3 {
        return .{ dot(l.across, p), dot(l.down, p), dot(l.away, p) };
    }
};

// ---- players ---------------------------------------------------------------

/// What is lit as one: a player's body, clothes and weapon
const Player = struct {
    at: Vec3,
    distance: f32,
    /// in the map, and as the light sees it
    box: Box = .{},
    seen: Box = .{},
};

fn md3Of(e: *const c.refEntity_t) ?*align(1) const c.md3Header_t {
    const model = c.R_GetModelByHandle(e.hModel);
    if (model.*.type != c.MOD_MESH) return null;
    const header: *align(1) const c.md3Header_t = @ptrCast(model.*.md3[0] orelse return null);
    for ([_]c_int{ e.frame, e.oldframe }) |frame| if (frame < 0 or header.numFrames <= frame) return null;
    return header;
}

/// Parts of players are what has a place of its own to be lit from.  (The
/// player's own body, too, though only mirrors show it.)
fn isPart(e: *const c.refEntity_t) bool {
    return e.reType == c.RT_MODEL and e.renderfx & c.RF_LIGHTING_ORIGIN != 0 and
        e.renderfx & (c.RF_FIRST_PERSON | c.RF_DEPTHHACK | c.RF_NOSHADOW) == 0;
}

fn addPart(p: *Player, light: *const Light, e: *const c.refEntity_t, header: *align(1) const c.md3Header_t) void {
    const bytes: [*]const u8 = @ptrCast(header);
    const frames: [*]align(1) const c.md3Frame_t = @ptrCast(bytes + cast(usize, header.ofsFrames));
    for ([_]c_int{ e.frame, e.oldframe }) |frame| {
        const b: Box = .{ .mins = frames[cast(usize, frame)].bounds[0], .maxs = frames[cast(usize, frame)].bounds[1] };
        for (0..8) |i| {
            const local = b.corner(i);
            var world = e.origin;
            for (local, e.axis) |x, axis| world = along(world, x, axis);
            p.box.add(world);
            p.seen.add(light.see(world));
        }
    }
}

fn nearer(_: void, a: Player, b: Player) bool {
    return a.distance < b.distance;
}

/// The players near enough, the nearest first
fn findPlayers(light: *const Light, found: []Player) []Player {
    const refdef = &backEnd.refdef;
    const eye = backEnd.viewParms.@"or".origin;
    var n: usize = 0;
    if (refdef.num_entities <= 0) return found[0..0];
    for (refdef.entities[0..cast(usize, refdef.num_entities)]) |*ent| {
        const e = &ent.e;
        if (!isPart(e)) continue;
        const header = md3Of(e) orelse continue;
        const p = for (found[0..n]) |*p| {
            if (std.meta.eql(p.at, e.lightingOrigin)) break p;
        } else new: {
            const to = sub(e.lightingOrigin, eye);
            const distance = @sqrt(dot(to, to));
            if (!(distance < far) or n == found.len) continue;
            found[n] = .{ .at = e.lightingOrigin, .distance = distance };
            n += 1;
            break :new &found[n - 1];
        };
        addPart(p, light, e, header);
    }
    std.mem.sort(Player, found[0..n], {}, nearer);
    return found[0..n];
}

// ---- where a shadow is -----------------------------------------------------

/// The light's directions, for places in the eye's space: the same distance
/// from `middle` along `dir`
fn fromEye(dir: Vec3, middle: f32) [4]f32 {
    const m = &backEnd.viewParms.world.modelMatrix;
    var row: [4]f32 = undefined;
    var shift: f32 = 0;
    for (0..3) |i| {
        row[i] = m[i] * dir[0] + m[4 + i] * dir[1] + m[8 + i] * dir[2];
        shift += row[i] * m[12 + i];
    }
    row[3] = -shift - middle;
    return row;
}

/// Has the range from `lo` to `hi`, of a view from -1 to 1, reach this place too
fn see(lo: *[2]f32, hi: *[2]f32, p: *const [16]f32, eye: Vec3) void {
    const at = [2]f32{ (p[0] * eye[0] + p[8] * eye[2]) / -eye[2], (p[5] * eye[1] + p[9] * eye[2]) / -eye[2] };
    for (lo, hi, at) |*a, *b, x| {
        a.* = @min(a.*, x);
        b.* = @max(b.*, x);
    }
}

/// The part of the window in which the shadow can be; false if none
fn place(s: *c.gpuShadow_t, light: *const Light, middle: Vec3) bool {
    const view = &backEnd.viewParms;
    const m = &view.world.modelMatrix;
    const p = &view.projectionMatrix;
    var lo: [2]f32 = @splat(1);
    var hi: [2]f32 = @splat(-1);
    var eyes: [8]Vec3 = undefined;
    for (&eyes, 0..) |*eye, i| {
        var world: Vec3 = @splat(0);
        world = along(world, middle[0] + (if (i & 1 == 0) -s.extent else s.extent), light.across);
        world = along(world, middle[1] + (if (i & 2 == 0) -s.extent else s.extent), light.down);
        world = along(world, middle[2] + (if (i & 4 == 0) 0 else s.depth), light.away);
        for (eye, 0..) |*x, k| x.* = m[k] * world[0] + m[4 + k] * world[1] + m[8 + k] * world[2] + m[12 + k];
    }
    // the corners in front of the eye, and where the edges to those behind it
    // come through
    const ahead = 4;
    for (&eyes, 0..) |*eye, i| {
        if (-eye[2] < ahead) continue;
        see(&lo, &hi, p, eye.*);
        for ([_]usize{ 1, 2, 4 }) |bit| {
            const other = &eyes[i ^ bit];
            if (ahead <= -other[2]) continue;
            const part = (ahead + eye[2]) / (eye[2] - other[2]);
            see(&lo, &hi, p, .{ eye[0] + (other[0] - eye[0]) * part, eye[1] + (other[1] - eye[1]) * part, -ahead });
        }
    }
    const size = [2]f32{ cast(f32, view.viewportWidth), cast(f32, view.viewportHeight) };
    var from: [2]c_int = undefined;
    var to: [2]c_int = undefined;
    for (0..2) |k| {
        const a = std.math.clamp(lo[k], -1, 1);
        const b = std.math.clamp(hi[k], -1, 1);
        if (b <= a) return false;
        from[k] = cast(c_int, @floor((a + 1) / 2 * size[k]));
        to[k] = cast(c_int, @ceil((b + 1) / 2 * size[k]));
    }
    s.x = view.viewportX + from[0];
    s.y = view.viewportY + from[1];
    s.w = to[0] - from[0];
    s.h = to[1] - from[1];
    return true;
}

/// How large the light's picture of a player is: at least a pixel for each that
/// it would have on the screen, as large as it is to be sharp up close
fn pixelsFor(extent: f32, distance: f32) c_int {
    const view = &backEnd.viewParms;
    const seen = extent * view.projectionMatrix[5] * cast(f32, view.viewportHeight) / @max(distance, 1);
    var pixels: c_int = c.GPU_SHADOW_PIXELS;
    while (128 < pixels and seen <= cast(f32, pixels) / 2) pixels = @divExact(pixels, 2);
    return pixels;
}

/// How dark: as much as the light there comes from one side.  Where the map
/// has its own shadow there is little of that
fn strengthAt(p: *const Player) f32 {
    var part: f32 = 0.6;
    var ambient: Vec3 = undefined;
    var directed: Vec3 = undefined;
    var dir: Vec3 = undefined;
    var at = p.at;
    if (c.R_LightForPoint(&at, &ambient, &directed, &dir) != 0) {
        const a = @max(ambient[0], ambient[1], ambient[2]);
        const d = @max(directed[0], directed[1], directed[2]);
        part = if (0 < a + d) d / (a + d) else 0;
    }
    const near = std.math.clamp((far - p.distance) / (far / 4), 0, 1);
    return std.math.clamp(c.r_playerShadows.*.value, 0, 1) * std.math.clamp(part, 0, 1) * near;
}

// ---- drawing ---------------------------------------------------------------

/// rhiDraw_t.shadow, for what is in the batch
var target: c_int = 0;

fn drawBatch() callconv(.c) void {
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = c.RHI_SRC_SHADOW;
    d.stateBits = c.GLS_DEPTHMASK_TRUE;
    d.cullType = c.CT_TWO_SIDED;
    d.numVertexes = tess.numVertexes;
    d.numIndexes = tess.numIndexes;
    d.indexes = &tess.indexes;
    d.xyz = &tess.xyz[0];
    d.xyzStride = @sizeOf([4]f32);
    d.color = @splat(1);
    d.image[0] = tr.whiteImage;
    d.shadow = target;
    c.rhi.Draw.?(&d);
}

/// Its batches are drawn by drawBatch
var shader: c.shader_t = undefined;

fn begin(what: c_int) void {
    target = what;
    shader = std.mem.zeroes(c.shader_t);
    shader.optimalStageIteratorFunc = &drawBatch;
    shader.sort = 1;
    c.RB_BeginSurface(&shader, 0);
}

fn surface(p: anytype) void {
    const kind: *align(1) const c.surfaceType_t = @ptrCast(p);
    c.rb_surfaceTable[cast(usize, kind.*)].?(@ptrCast(@alignCast(@constCast(p))));
}

fn enter(ent: *Entity) void {
    backEnd.currentEntity = ent;
    c.R_RotateForEntity(ent, &backEnd.viewParms, &backEnd.@"or");
    c.rhi.SetModelView.?(&backEnd.@"or".modelMatrix);
}

/// How many indexes each of a model's levels of detail has
fn sizesOf(model: *const c.model_t) [c.MD3_MAX_LODS]c_int {
    var sizes: [c.MD3_MAX_LODS]c_int = @splat(0);
    for (&sizes, model.md3) |*size, level| {
        const header: *align(1) const c.md3Header_t = @ptrCast(level orelse break);
        const bytes: [*]const u8 = @ptrCast(header);
        var off = cast(usize, header.ofsSurfaces);
        for (0..cast(usize, header.numSurfaces)) |_| {
            const surf: *align(1) const c.md3Surface_t = @ptrCast(bytes + off);
            size.* += 3 * surf.numTriangles;
            off += cast(usize, surf.ofsEnd);
        }
    }
    return sizes;
}

fn drawPlayer(p: *const Player, number: c_int) void {
    const refdef = &backEnd.refdef;
    for (refdef.entities[0..cast(usize, refdef.num_entities)], 1..) |*ent, entity| {
        if (!isPart(&ent.e) or !std.meta.eql(ent.e.lightingOrigin, p.at)) continue;
        const header = md3Of(&ent.e) orelse continue;
        // as it was drawn, if it was
        const sizes = sizesOf(c.R_GetModelByHandle(ent.e.hModel));
        if (c.rhi.ShadowOf.?(cast(c_int, entity), 1 + 2 * number, &sizes, sizes.len) != 0) continue;
        smooth.not_now = true;
        defer smooth.not_now = false;
        enter(ent);
        begin(1 + 2 * number);
        const bytes: [*]const u8 = @ptrCast(header);
        var off = cast(usize, header.ofsSurfaces);
        for (0..cast(usize, header.numSurfaces)) |_| {
            const surf: *align(1) const c.md3Surface_t = @ptrCast(bytes + off);
            surface(surf);
            off += cast(usize, surf.ofsEnd);
        }
        c.RB_EndSurface();
    }
}

// ---- the map near a player -------------------------------------------------

/// When a surface was last looked at, as it is in more than one leaf
var looked: std.ArrayListUnmanaged(u32) = .empty;
var look: u32 = 0;

const Near = struct {
    box: Box,
    plane_box: [2]Vec3,

    fn of(p: *const Player, light: *const Light) Near {
        var b = p.box;
        for (0..8) |i| b.add(along(p.box.corner(i), reach, light.away));
        for (&b.mins, &b.maxs) |*lo, *hi| {
            lo.* -= 8;
            hi.* += 8;
        }
        return .{ .box = b, .plane_box = .{ b.mins, b.maxs } };
    }
};

/// Whether light stops there: not at water, glass or the sky
fn stops(surf: *const c.msurface_t) bool {
    const s = surf.shader;
    if (s == null or s.*.isSky != 0 or cast(f32, c.SS_SEE_THROUGH) < s.*.sort) return false;
    return switch (surf.data.*) {
        c.SF_FACE, c.SF_GRID, c.SF_TRIANGLES => true,
        else => false,
    };
}

fn isNear(surf: *const c.msurface_t, near: *Near) bool {
    switch (surf.data.*) {
        c.SF_FACE => {
            const f: *c.srfSurfaceFace_t = @ptrCast(@alignCast(surf.data));
            return c.BoxOnPlaneSide(&near.plane_box[0], &near.plane_box[1], &f.plane) == 3;
        },
        c.SF_GRID => {
            const g: *const c.srfGridMesh_t = @ptrCast(@alignCast(surf.data));
            return near.box.meets(&.{ .mins = g.meshBounds[0], .maxs = g.meshBounds[1] });
        },
        else => {
            const t: *const c.srfTriangles_t = @ptrCast(@alignCast(surf.data));
            return near.box.meets(&.{ .mins = t.bounds[0], .maxs = t.bounds[1] });
        },
    }
}

fn drawNode(start: *c.mnode_t, near: *Near) void {
    var node = start;
    while (node.contents == c.CONTENTS_NODE) {
        switch (c.BoxOnPlaneSide(&near.plane_box[0], &near.plane_box[1], node.plane)) {
            1 => node = node.children[0],
            2 => node = node.children[1],
            else => {
                drawNode(node.children[0], near);
                node = node.children[1];
            },
        }
    }
    if (node.nummarksurfaces <= 0) return;
    const all = tr.world.*.surfaces;
    for (node.firstmarksurface[0..cast(usize, node.nummarksurfaces)]) |surf| {
        const i = (@intFromPtr(surf) - @intFromPtr(all)) / @sizeOf(c.msurface_t);
        if (looked.items[i] == look) continue;
        looked.items[i] = look;
        if (stops(surf) and isNear(surf, near)) surface(surf.*.data);
    }
}

fn drawMap(p: *const Player, light: *const Light, number: c_int) void {
    var near: Near = .of(p, light);
    look +%= 1;
    backEnd.currentEntity = &tr.worldEntity;
    backEnd.@"or" = backEnd.viewParms.world;
    c.rhi.SetModelView.?(&backEnd.@"or".modelMatrix);
    begin(2 + 2 * number);
    drawNode(@ptrCast(tr.world.*.nodes), &near);
    c.RB_EndSurface();

    // doors and the like
    const refdef = &backEnd.refdef;
    for (refdef.entities[0..cast(usize, refdef.num_entities)]) |*ent| {
        if (ent.e.reType != c.RT_MODEL) continue;
        const model = c.R_GetModelByHandle(ent.e.hModel);
        if (model.*.type != c.MOD_BRUSH) continue;
        const b = model.*.bmodel;
        const local: Box = .{ .mins = b.*.bounds[0], .maxs = b.*.bounds[1] };
        var world: Box = .{};
        for (0..8) |i| {
            var at = ent.e.origin;
            for (local.corner(i), ent.e.axis) |x, axis| at = along(at, x, axis);
            world.add(at);
        }
        if (b.*.numSurfaces <= 0 or !near.box.meets(&world)) continue;
        enter(ent);
        begin(2 + 2 * number);
        for (b.*.firstSurface[0..cast(usize, b.*.numSurfaces)]) |*surf| {
            if (stops(surf)) surface(surf.data);
        }
        c.RB_EndSurface();
    }
}

// ---- all of them -----------------------------------------------------------

/// The entity and its place in the view are as before afterwards
pub export fn RB_PlayerShadows() void {
    if (tr.world == null) return;
    const old_entity = backEnd.currentEntity;
    const old_or = backEnd.@"or";
    const old_time = tess.shaderTime;
    defer {
        backEnd.currentEntity = old_entity;
        backEnd.@"or" = old_or;
        tess.shaderTime = old_time;
        c.rhi.SetModelView.?(&backEnd.@"or".modelMatrix);
    }
    const surfaces = cast(usize, @max(tr.world.*.numsurfaces, 0));
    if (looked.items.len < surfaces) {
        looked.appendNTimes(std.heap.c_allocator, look, surfaces - looked.items.len) catch return;
    }

    const light: Light = .of(tr.sunDirection);
    var found: [64]Player = undefined;
    var shadows: [c.GPU_SHADOWS_MAX]c.gpuShadow_t = undefined;
    var n: usize = 0;
    for (findPlayers(&light, &found)) |*p| {
        if (n == shadows.len) break;
        const s = &shadows[n];
        s.* = std.mem.zeroes(c.gpuShadow_t);
        s.strength = strengthAt(p);
        if (!(0 < s.strength)) continue;
        const seen = &p.seen;
        const width = @max(seen.maxs[0] - seen.mins[0], seen.maxs[1] - seen.mins[1]);
        s.extent = @min(@ceil((width / 2 + 6) / 16) * 16, max_extent);
        // whole pixels of the picture, or the edges would swim
        s.pixels = pixelsFor(s.extent, p.distance);
        const pixel = 2 * s.extent / cast(f32, s.pixels);
        const middle: Vec3 = .{
            @round((seen.mins[0] + seen.maxs[0]) / 2 / pixel) * pixel,
            @round((seen.mins[1] + seen.maxs[1]) / 2 / pixel) * pixel,
            seen.mins[2] - 1,
        };
        const deep = seen.maxs[2] - seen.mins[2];
        s.depth = deep + reach;
        s.fade = deep + full;
        s.across = fromEye(light.across, middle[0]);
        s.down = fromEye(light.down, middle[1]);
        s.away = fromEye(light.away, middle[2]);
        if (!place(s, &light, middle)) continue;
        drawPlayer(p, cast(c_int, n));
        drawMap(p, &light, cast(c_int, n));
        n += 1;
    }
    if (n != 0) c.rhi.Shadows.?(cast(c_int, n), &shadows);
}
