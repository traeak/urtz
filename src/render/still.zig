//! The parts of the map that never change, kept on the graphics card: such a
//! surface is drawn by its indexes alone, and its vertexes aren't copied again
//! for every frame (r_mapOnCard).
//!
//! When a map is loaded, each of its surfaces whose shader draws all vertexes
//! the same way at any time gets a place in one buffer.  The vertexes are there
//! as the shader's stages see them, colour and all, so nothing below the seam
//! need know of it: a shader's surfaces are one run, and if its stages see them
//! in different ways the run is there once for each.
//!
//! A batch is either all from there or all from `tess` (surface.zig asks for
//! each surface).  What is in fog, is lit by a dynamic light or sways is drawn
//! from `tess` as ever, because the processor works on its vertexes.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const calc = @import("shade_calc.zig");
const sway = @import("sway.zig");
const kept = @import("models_kept.zig");

const tess = &c.tess;
const Vertex = @import("vertex.zig").Vertex;
const allocator = std.heap.c_allocator;

// ---- drawing ---------------------------------------------------------------

/// Whether the batch is drawn from the card's vertexes: `tess` has indexes
/// into those, and no vertexes
pub var on = false;
/// Whether it may be
var allowed = false;
/// Whether those are a model's (models_kept.zig); and whether they may be, once
/// that was asked for
pub var models = false;
var models_allowed: ?bool = null;
/// the vertexes there were in such batches, for r_speeds
var in_batch: c_int = 0;

/// How many indexes the models in the batch have, of their own: smooth.zig
/// makes more (surface.zig counts)
pub var model_indexes: c_int = 0;

/// For RB_BeginSurface, once the shader and fog are in `tess`
pub fn begin() void {
    on = false;
    models = false;
    models_allowed = null;
    in_batch = 0;
    model_indexes = 0;
    const shader = tess.shader;
    allowed = shader.*.stillVerts != 0 and tess.fogNum == 0 and !sway.on() and
        c.r_showtris.*.integer == 0 and c.r_shownormals.*.integer == 0 and c.r_lightmap.*.integer == 0;
}

/// The batch's vertexes are looked at by who began it
pub fn never() void {
    allowed = false;
    models_allowed = false;
}

/// Whether a surface of the map, with so many vertexes and indexes, is drawn
/// from the card.  Then there is room for its indexes, which count from
/// `first(still)`
pub fn takes(still: c_int, lights: c_int, verts: c_int, indexes: c_int) bool {
    // (a shader can stand in for another: only its own surfaces are in its run)
    const can = allowed and lights == 0 and still != 0 and indexes < c.SHADER_MAX_INDEXES and
        tess.shader.*.stillFirst <= still - 1 and still - 1 < tess.shader.*.stillFirst + tess.shader.*.stillVerts;
    if (can != on and tess.numIndexes != 0) {
        c.RB_EndSurface();
        c.RB_BeginSurface(tess.shader, tess.fogNum);
    }
    if (!can) {
        on = false;
        return false;
    }
    c.RB_CheckOverflow(0, indexes); // (what it ends is still `on`)
    on = true;
    in_batch +%= verts;
    return true;
}

/// The same for a model's surface, whose vertexes are at `place` if they are on
/// the card
pub fn takesModel(place: ?u32, verts: c_int, indexes: c_int) bool {
    const can = place != null and indexes < c.SHADER_MAX_INDEXES and modelsAllowed();
    if (can != on and tess.numIndexes != 0) {
        c.RB_EndSurface();
        c.RB_BeginSurface(tess.shader, tess.fogNum);
    }
    if (!can) {
        on = false;
        models = false;
        return false;
    }
    c.RB_CheckOverflow(0, indexes); // (what it ends is still `on`)
    on = true;
    models = true;
    in_batch +%= verts;
    return true;
}

fn modelsAllowed() bool {
    if (models_allowed == null) models_allowed = kept.allowed();
    return models_allowed.?;
}

pub inline fn first(still: c_int) c_uint {
    return cast(c_uint, still - 1);
}

/// The batch's vertexes, wherever they are
pub fn count() c_int {
    return if (on) in_batch else tess.numVertexes;
}

/// For a draw of the batch, of the shader's stage number `stage`
pub fn from(d: *c.rhiDraw_t, stage: usize) void {
    d.stored = c.RHI_STORED_MAP;
    d.storedFirst = tess.shader.*.stillCopy[stage] * tess.shader.*.stillVerts;
}

// ---- how a stage sees a vertex ---------------------------------------------

const Look = struct {
    /// where the vertex's own doesn't count
    color: calc.Color = @splat(255),
    own_rgb: bool = false,
    own_alpha: bool = false,
    /// how bright the vertex's own is
    light: f32 = 1,
    /// 0: the texture's coordinates, 1: the lightmap's
    st: [2]u1 = .{ 0, 1 },

    fn see(look: Look, v: *const c.drawVert_t) Vertex {
        var color = look.color;
        const own = if (look.light == 1) v.color else calc.dimmed(v.color, look.light);
        if (look.own_rgb) color[0..3].* = own[0..3].*;
        if (look.own_alpha) color[3] = v.color[3];
        const st = [2][2]f32{ v.st, v.lightmap };
        return .{ .pos = v.xyz, .color = color, .st0 = st[look.st[0]], .st1 = st[look.st[1]] };
    }
};

/// As shade.zig's computeColors and computeTexCoords; null if it changes with
/// time, the view or the entity
fn lookOf(stage: *const c.shaderStage_t) ?Look {
    const light = c.tr.identityLight;
    var look: Look = .{};
    switch (stage.rgbGen) {
        c.CGEN_IDENTITY => {},
        c.CGEN_IDENTITY_LIGHTING => look.color = @splat(@truncate(@as(c_uint, @bitCast(c.tr.identityLightByte)))),
        c.CGEN_CONST => look.color = stage.constantColor,
        c.CGEN_EXACT_VERTEX => {
            look.own_rgb = true;
            look.own_alpha = true;
        },
        c.CGEN_VERTEX => {
            look.own_rgb = true;
            look.own_alpha = true;
            look.light = light;
        },
        else => return null,
    }
    switch (stage.alphaGen) {
        c.AGEN_SKIP => {},
        c.AGEN_IDENTITY => if (stage.rgbGen != c.CGEN_VERTEX or light != 1) {
            look.own_alpha = false;
            look.color[3] = 255;
        },
        c.AGEN_CONST => {
            look.own_alpha = false;
            look.color[3] = stage.constantColor[3];
        },
        c.AGEN_VERTEX => look.own_alpha = true,
        else => return null,
    }
    for (&stage.bundle, &look.st) |*bundle, *st| {
        if (bundle.image[0] == null and bundle != &stage.bundle[0]) continue;
        if (0 < bundle.numTexMods) return null;
        st.* = switch (bundle.tcGen) {
            c.TCGEN_TEXTURE => 0,
            c.TCGEN_LIGHTMAP => 1,
            else => return null,
        };
    }
    // (what isn't used, so that more are the same)
    if (look.own_rgb) look.color[0..3].* = @splat(0) else look.light = 1;
    if (look.own_alpha) look.color[3] = 0;
    return look;
}

/// How the stages of a shader see its vertexes
const Looks = struct {
    different: [c.MAX_SHADER_STAGES]Look = undefined,
    len: usize = 0,
    /// which of them each stage has
    of: [c.MAX_SHADER_STAGES]u8 = @splat(0),

    fn add(looks: *Looks, stage: usize, look: Look) void {
        const at = for (looks.different[0..looks.len], 0..) |other, i| {
            if (std.meta.eql(other, look)) break i;
        } else new: {
            looks.different[looks.len] = look;
            looks.len += 1;
            break :new looks.len - 1;
        };
        looks.of[stage] = cast(u8, at);
    }
};

/// Null for a shader that doesn't draw its vertexes the same way each time
fn looksOf(shader: *const c.shader_t) ?Looks {
    var looks: Looks = .{};
    if (shader.optimalStageIteratorFunc == &c.RB_StageIteratorLightmappedMultitexture) {
        looks.add(0, .{});
        return looks;
    }
    if (shader.optimalStageIteratorFunc != &c.RB_StageIteratorGeneric or shader.numDeforms != 0) return null;
    for (shader.stages, 0..) |stage, i| {
        if (stage == null) break;
        looks.add(i, lookOf(stage) orelse return null);
    }
    return if (looks.len == 0) null else looks;
}

// ---- when a map is loaded --------------------------------------------------

/// A surface's vertexes, whatever its kind
const Points = union(enum) {
    face: []const [c.VERTEXSIZE]f32,
    other: []const c.drawVert_t,

    fn of(data: *c.surfaceType_t) ?Points {
        switch (data.*) {
            c.SF_FACE => {
                const face: *const c.srfSurfaceFace_t = @ptrCast(@alignCast(data));
                const points: [*]const [c.VERTEXSIZE]f32 = @ptrCast(&face.points);
                return .{ .face = points[0..cast(usize, @max(face.numPoints, 0))] };
            },
            // (all of a curve: which of its rows and columns are drawn changes
            // with the distance)
            c.SF_GRID => {
                const grid: *const c.srfGridMesh_t = @ptrCast(@alignCast(data));
                const verts: [*]const c.drawVert_t = @ptrCast(&grid.verts);
                return .{ .other = verts[0..cast(usize, grid.width * grid.height)] };
            },
            c.SF_TRIANGLES => {
                const triangles: *const c.srfTriangles_t = @ptrCast(@alignCast(data));
                return .{ .other = triangles.verts[0..cast(usize, @max(triangles.numVerts, 0))] };
            },
            else => return null,
        }
    }

    fn len(points: Points) usize {
        return switch (points) {
            inline else => |list| list.len,
        };
    }

    fn at(points: Points, i: usize) c.drawVert_t {
        switch (points) {
            .other => |list| return list[i],
            .face => |list| {
                const v = list[i];
                var to = std.mem.zeroes(c.drawVert_t);
                to.xyz = v[0..3].*;
                to.st = v[3..5].*;
                to.lightmap = v[5..7].*;
                to.color = @bitCast(v[7]);
                return to;
            },
        }
    }
};

fn setPlace(data: *c.surfaceType_t, still: c_int) void {
    switch (data.*) {
        c.SF_FACE => @as(*c.srfSurfaceFace_t, @ptrCast(@alignCast(data))).still = still,
        c.SF_GRID => @as(*c.srfGridMesh_t, @ptrCast(@alignCast(data))).still = still,
        c.SF_TRIANGLES => @as(*c.srfTriangles_t, @ptrCast(@alignCast(data))).still = still,
        else => {},
    }
}

/// so many at most (256 MB)
const most = 1 << 23;

/// Puts what never changes of these surfaces on the card, in place of what is
/// there.  Without memory for it all is drawn as before
pub fn store(surfaces: []const c.msurface_t) void {
    const give = c.rhi.StoreMap orelse return;
    forget(surfaces);
    _ = give(0, null);
    if (c.r_mapOnCard.*.integer == 0) return;
    const made = make(surfaces) catch null;
    if (made) |verts| {
        defer allocator.free(verts);
        if (verts.len == 0) return;
        if (give(cast(c_int, verts.len), verts.ptr) != 0) {
            const size: f64 = @floatFromInt(verts.len * @sizeOf(Vertex));
            c.ri.Printf.?(c.PRINT_ALL, "%d vertexes of the map are on the graphics card (%.1f MB)\n", cast(c_int, verts.len), size / (1 << 20));
            return;
        }
    }
    forget(surfaces);
}

fn forget(surfaces: []const c.msurface_t) void {
    for (surfaces) |s| {
        if (s.data != null) setPlace(s.data, 0);
        if (s.shader != null) s.shader.*.stillVerts = 0;
    }
}

/// The vertexes, with the places of the shaders and surfaces set; null if there
/// are too many
fn make(surfaces: []const c.msurface_t) !?[]Vertex {
    const Run = struct { looks: Looks, verts: usize = 0, first: usize = 0, used: usize = 0 };
    var runs: std.AutoArrayHashMapUnmanaged(*c.shader_t, ?Run) = .empty;
    defer runs.deinit(allocator);

    for (surfaces) |s| {
        if (s.shader == null or s.data == null) continue;
        const points = Points.of(s.data) orelse continue;
        const got = try runs.getOrPut(allocator, s.shader);
        if (!got.found_existing) got.value_ptr.* = if (looksOf(s.shader)) |looks| .{ .looks = looks } else null;
        if (got.value_ptr.*) |*run| run.verts += points.len();
    }
    var total: usize = 0;
    for (runs.values()) |*entry| if (entry.*) |*run| {
        run.first = total;
        total += run.verts * run.looks.len;
    };
    if (most < total) return null;

    const verts = try allocator.alloc(Vertex, total);
    for (runs.keys(), runs.values()) |shader, *entry| if (entry.*) |*run| {
        shader.stillFirst = cast(c_int, run.first);
        shader.stillVerts = cast(c_int, run.verts);
        shader.stillCopy = run.looks.of;
    };
    for (surfaces) |s| {
        if (s.shader == null or s.data == null) continue;
        const points = Points.of(s.data) orelse continue;
        const entry = runs.getPtr(s.shader).?;
        if (entry.* == null) continue;
        const run = &entry.*.?;
        const place = run.first + run.used;
        for (0..points.len()) |i| {
            const v = points.at(i);
            for (run.looks.different[0..run.looks.len], 0..) |look, copy| verts[place + copy * run.verts + i] = look.see(&v);
        }
        setPlace(s.data, cast(c_int, place + 1));
        run.used += points.len();
    }
    return verts;
}
