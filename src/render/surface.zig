//! Puts surfaces into the batch that shade.zig draws (`tess`): map faces,
//! curves and triangles, models, polygons, and what an entity is drawn as
//! (sprites, beams, rails, lightning).  RB_BeginSurface has been called for
//! the surface's shader, and the modelview matrix set.  Replaces
//! code/renderer/tr_surface.c, which stays in the tree as the reference of
//! surface_test.zig (test/r_surface_ref.c).
//!
//! The same batches as the C, with a fault fixed there too: rails and
//! lightning make sure of their room (251 merged into one batch ran past its
//! end).  Triangles whose indexes are not in threes are copied as they are
//! (the C read on).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const still = @import("still.zig");
const sway = @import("sway.zig");
const smooth = @import("smooth.zig");
const kept = @import("models_kept.zig");
const vertex = @import("vertex.zig");

const tess = &c.tess;
const Vec3 = [3]f32;

extern fn sin(x: f64) f64;
extern fn cos(x: f64) f64;

// ---- numbers ---------------------------------------------------------------

/// C's (int) as x86 does it: what doesn't fit, and NaN, is the lowest int.
fn toInt(x: f32) c_int {
    return if (-2147483648.0 <= x and x < 2147483648.0) cast(c_int, x) else std.math.minInt(c_int);
}

inline fn at(n: c_int) usize {
    return cast(usize, n);
}

/// A count, with nothing for one below 0
inline fn many(n: c_int) usize {
    return cast(usize, @max(n, 0));
}

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn scaled(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// v + s * dir
fn along(v: Vec3, s: f32, dir: Vec3) Vec3 {
    return .{ v[0] + dir[0] * s, v[1] + dir[1] * s, v[2] + dir[2] * s };
}

fn normalized(v: Vec3) Vec3 {
    var to = v;
    _ = c.VectorNormalize(&to);
    return to;
}

/// VectorNormalizeFast: roughly, and the length must not be 0
inline fn normalizedFast(v: Vec3) Vec3 {
    const x = dot(v, v);
    const y: f32 = @bitCast(0x5f3759df -% (@as(i32, @bitCast(x)) >> 1));
    return scaled(v, y * (1.5 - (x * 0.5 * y * y)));
}

// ---- room in the batch -----------------------------------------------------

/// Draws the batch and begins it again if there is no room for so much more
export fn RB_CheckOverflow(verts: c_int, indexes: c_int) void {
    if (still.on and verts != 0) {
        // what comes has vertexes of its own
        c.RB_EndSurface();
        c.RB_BeginSurface(tess.shader, tess.fogNum);
    }
    if (tess.numVertexes +% verts < c.SHADER_MAX_VERTEXES and tess.numIndexes +% indexes < c.SHADER_MAX_INDEXES) return;

    c.RB_EndSurface();
    const fail = c.ri.Error.?;
    if (c.SHADER_MAX_VERTEXES <= verts) {
        fail(c.ERR_DROP, "RB_CheckOverflow: verts > MAX (%d > %d)", verts, @as(c_int, c.SHADER_MAX_VERTEXES));
        unreachable; // Error doesn't return
    }
    if (c.SHADER_MAX_INDEXES <= indexes) {
        fail(c.ERR_DROP, "RB_CheckOverflow: indices > MAX (%d > %d)", indexes, @as(c_int, c.SHADER_MAX_INDEXES));
        unreachable;
    }
    c.RB_BeginSurface(tess.shader, tess.fogNum);
}

/// Two triangles for the four vertexes from `first` on
fn addQuadIndexes(first: c_int, comptime order: [6]u8) void {
    const n: c_uint = cast(c_uint, first);
    for (tess.indexes[at(tess.numIndexes)..][0..6], order) |*to, k| to.* = n + k;
    tess.numIndexes += 6;
}

/// Copies indexes into the batch, for vertexes that will follow those there
inline fn addIndexes(from: anytype) void {
    addIndexesFrom(cast(c_uint, tess.numVertexes), from);
}

/// The same for vertexes that are elsewhere, from `first` on
inline fn addIndexesFrom(first: c_uint, from: anytype) void {
    for (tess.indexes[at(tess.numIndexes)..][0..from.len], from) |*to, index| to.* = first +% if (@TypeOf(index) == u16) @as(c_uint, index) else @as(c_uint, @bitCast(index));
    tess.numIndexes += cast(c_int, from.len);
}

export fn RB_AddQuadStampExt(origin: *const Vec3, left: *const Vec3, up: *const Vec3, color: *const [4]u8, s1: f32, t1: f32, s2: f32, t2: f32) void {
    RB_CheckOverflow(4, 6);
    const ndx = at(tess.numVertexes);
    addQuadIndexes(tess.numVertexes, .{ 0, 1, 3, 3, 1, 2 });

    const o = origin.*;
    tess.xyz[ndx][0..3].* = add(add(o, left.*), up.*);
    tess.xyz[ndx + 1][0..3].* = add(sub(o, left.*), up.*);
    tess.xyz[ndx + 2][0..3].* = sub(sub(o, left.*), up.*);
    tess.xyz[ndx + 3][0..3].* = sub(add(o, left.*), up.*);

    // constant normal all the way around
    const normal = sub(@splat(0), c.backEnd.viewParms.@"or".axis[0]);
    // standard square texture coordinates
    const st = [4][2]f32{ .{ s1, t1 }, .{ s2, t1 }, .{ s2, t2 }, .{ s1, t2 } };
    // it may be a colour of the batch itself (autosprites)
    const rgba = color.*;
    for (tess.normal[ndx..][0..4], tess.texCoords[ndx..][0..4], tess.vertexColors[ndx..][0..4], st) |*n, *to, *to_color, from| {
        n[0..3].* = normal;
        to.* = .{ from, from };
        to_color.* = rgba;
    }
    tess.numVertexes += 4;
}

export fn RB_AddQuadStamp(origin: *const Vec3, left: *const Vec3, up: *const Vec3, color: *const [4]u8) void {
    RB_AddQuadStampExt(origin, left, up, color, 0, 0, 1, 1);
}

// ---- the map, models and polygons ------------------------------------------

/// A polygon the game gave: a fan
fn polychain(p: *const c.srfPoly_t) void {
    RB_CheckOverflow(p.numVerts, 3 *% (p.numVerts -% 2));
    const n = many(p.numVerts);
    const first = at(tess.numVertexes);
    for (tess.xyz[first..][0..n], tess.texCoords[first..][0..n], tess.vertexColors[first..][0..n], p.verts[0..n]) |*xyz, *st, *color, *v| {
        xyz[0..3].* = v.xyz;
        st[0] = v.st;
        color.* = v.modulate;
    }
    for (0..n -| 2) |i| {
        const k: c_uint = cast(c_uint, first + i);
        tess.indexes[at(tess.numIndexes)..][0..3].* = .{ cast(c_uint, first), k + 1, k + 2 };
        tess.numIndexes += 3;
    }
    tess.numVertexes += cast(c_int, n);
}

/// A vertex of a map's triangles or curves, as the batch's number i
inline fn putDrawVert(i: usize, v: *const c.drawVert_t, needs_normal: bool) void {
    tess.xyz[i][0..3].* = v.xyz;
    if (needs_normal) tess.normal[i][0..3].* = v.normal;
    tess.texCoords[i] = .{ v.st, v.lightmap };
    tess.vertexColors[i] = v.color;
}

fn triangles(srf: *const c.srfTriangles_t) void {
    const dlight_bits = srf.dlightBits[at(c.backEnd.smpFrame)];
    if (still.takes(srf.still, dlight_bits, srf.numVerts, srf.numIndexes))
        return addIndexesFrom(still.first(srf.still), srf.indexes[0..many(srf.numIndexes)]);
    RB_CheckOverflow(srf.numVerts, srf.numIndexes);
    tess.dlightBits |= dlight_bits;

    addIndexes(srf.indexes[0..many(srf.numIndexes)]);
    const n = many(srf.numVerts);
    const first = at(tess.numVertexes);
    const needs_normal = tess.shader.*.needsNormal != 0;
    for (srf.verts[0..n], first..) |*v, i| putDrawVert(i, v, needs_normal);
    if (sway.on()) sway.move(first, first + n, srf);
    @memset(tess.vertexDlightBits[first..][0..n], dlight_bits);
    tess.numVertexes += srf.numVerts;
}

fn face(surf: *const c.srfSurfaceFace_t) void {
    const bytes: [*]const u8 = @ptrCast(surf);
    const indexes: [*]const c_uint = @ptrCast(@alignCast(bytes + at(surf.ofsIndices)));
    const dlight_bits = surf.dlightBits[at(c.backEnd.smpFrame)];
    if (still.takes(surf.still, dlight_bits, surf.numPoints, surf.numIndices))
        return addIndexesFrom(still.first(surf.still), indexes[0..many(surf.numIndices)]);
    RB_CheckOverflow(surf.numPoints, surf.numIndices);
    tess.dlightBits |= dlight_bits;

    addIndexes(indexes[0..many(surf.numIndices)]);

    const n = many(surf.numPoints);
    const first = at(tess.numVertexes);
    if (tess.shader.*.needsNormal != 0) {
        const normal = surf.plane.normal;
        for (tess.normal[first..][0..n]) |*to| to[0..3].* = normal;
    }
    const points: [*]const [c.VERTEXSIZE]f32 = @ptrCast(&surf.points);
    for (points[0..n], tess.xyz[first..][0..n], tess.texCoords[first..][0..n], tess.vertexColors[first..][0..n]) |*v, *xyz, *st, *color| {
        xyz[0..3].* = v[0..3].*;
        st.* = .{ v[3..5].*, v[5..7].* };
        color.* = @bitCast(v[7]);
    }
    if (sway.on()) sway.move(first, first + n, surf);
    @memset(tess.vertexDlightBits[first..][0..n], dlight_bits);
    tess.numVertexes += surf.numPoints;
}

/// A position and a normal in a model's frame
const MeshVertex = [4]i16;

/// From a latitude and a longitude of a byte each
inline fn meshNormal(v: MeshVertex) Vec3 {
    const n: u16 = @bitCast(v[3]);
    const table = &c.tr.sinTable;
    const quarter = c.FUNCTABLE_SIZE / 4;
    const step = c.FUNCTABLE_SIZE / 256;
    const lat = @as(usize, n >> 8) * step;
    const lng = @as(usize, n & 0xff) * step;
    return .{
        table[(lat + quarter) & c.FUNCTABLE_MASK] * table[lng],
        table[lat] * table[lng],
        table[(lng + quarter) & c.FUNCTABLE_MASK],
    };
}

/// A vertex's position and its normal's bits at once, scaled (the last of
/// the four means nothing)
inline fn meshXyz(v: MeshVertex, s: f32) @Vector(4, f32) {
    const all: @Vector(4, i16) = v;
    return @as(@Vector(4, f32), @floatFromInt(all)) * @as(@Vector(4, f32), @splat(s));
}

inline fn first3(v: @Vector(4, f32)) Vec3 {
    return .{ v[0], v[1], v[2] };
}

/// An MD3's surface, between two frames.  (Its parts need not be aligned.)
fn mesh(surface: *align(1) const c.md3Surface_t) void {
    // (once it's all there: it can be more than a batch)
    defer still.model_indexes +%= surface.numTriangles *% 3;
    if (smoothMesh(surface)) return;
    const place = kept.placeOf(@intFromPtr(surface));
    if (still.takesModel(place, surface.numVerts, surface.numTriangles *% 3)) return addIndexesFrom(place.?, trianglesOf(surface));
    RB_CheckOverflow(surface.numVerts, surface.numTriangles *% 3);

    const n = many(surface.numVerts);
    const first = at(tess.numVertexes);
    blend(surface, tess.xyz[first..][0..n], tess.normal[first..][0..n]);

    addIndexes(trianglesOf(surface));
    for (tess.texCoords[first..][0..n], coordsOf(surface)) |*to, from| to[0] = from;
    tess.numVertexes += surface.numVerts;
}

fn trianglesOf(surface: *align(1) const c.md3Surface_t) []align(1) const c_int {
    const indexes: [*]align(1) const c_int = @ptrCast(@as([*]const u8, @ptrCast(surface)) + at(surface.ofsTriangles));
    return indexes[0 .. many(surface.numTriangles) * 3];
}

fn coordsOf(surface: *align(1) const c.md3Surface_t) []align(1) const [2]f32 {
    const st: [*]align(1) const [2]f32 = @ptrCast(@as([*]const u8, @ptrCast(surface)) + at(surface.ofsSt));
    return st[0..many(surface.numVerts)];
}

/// The vertexes of an MD3's surface, between two frames of its entity
inline fn blend(surface: *align(1) const c.md3Surface_t, out_xyz: [][4]f32, out_normal: [][4]f32) void {
    const e = &c.backEnd.currentEntity.*.e;
    blendFrames(surface, e.frame, e.oldframe, if (e.oldframe == e.frame) 0 else e.backlerp, out_xyz, out_normal);
}

inline fn blendFrames(surface: *align(1) const c.md3Surface_t, frame: c_int, oldframe: c_int, backlerp: f32, out_xyz: [][4]f32, out_normal: [][4]f32) void {
    const n = out_xyz.len;
    const bytes: [*]const u8 = @ptrCast(surface);
    const frames: [*]align(1) const MeshVertex = @ptrCast(bytes + at(surface.ofsXyzNormals));
    const new = frames[at(frame) * n ..][0..n];

    const unit = 1.0 / 64.0; // MD3_XYZ_SCALE
    const new_normal_scale: f32 = cast(f32, 1.0 - @as(f64, backlerp));
    const new_scale: f32 = cast(f32, unit * (1.0 - @as(f64, backlerp)));
    if (backlerp == 0) {
        for (new, out_xyz, out_normal) |v, *xyz, *normal| {
            xyz[0..3].* = first3(meshXyz(v, new_scale));
            normal[0..3].* = meshNormal(v);
        }
    } else {
        const old = frames[at(oldframe) * n ..][0..n];
        const old_scale = unit * backlerp;
        for (new, old, out_xyz, out_normal) |v, o, *xyz, *normal| {
            xyz[0..3].* = first3(meshXyz(o, old_scale) + meshXyz(v, new_scale));
            normal[0..3].* = normalizedFast(add(scaled(meshNormal(o), backlerp), scaled(meshNormal(v), new_normal_scale)));
        }
    }
}

/// How round the entity's models are drawn (r_smoothModels); 0 for as they are
fn roundness() f32 {
    const wanted = c.r_smoothModels.*.value;
    if (!(0 < wanted)) return 0;
    // the volume of a shadow is made of a whole model in one batch
    if (tess.shader == c.tr.shadowShader or smooth.not_now) return 0;
    const eye = c.backEnd.@"or".viewOrigin;
    const zoom = c.backEnd.viewParms.projectionMatrix[0];
    const distance = @sqrt(dot(eye, eye)) / @max(zoom, 0.01);
    return @min(wanted, 1.5) * smooth.amountAt(distance);
}

/// What there is to round of a surface
fn rounder(surface: *align(1) const c.md3Surface_t) ?*const smooth.Mesh {
    const n = many(surface.numVerts);
    if (n == 0 or c.SHADER_MAX_VERTEXES <= n) return null;
    const bytes: [*]const u8 = @ptrCast(surface);
    const frames: [*]align(1) const MeshVertex = @ptrCast(bytes + at(surface.ofsXyzNormals));
    const threes: [*]align(1) const [3]c_int = @ptrCast(bytes + at(surface.ofsTriangles));
    const st: [*]align(1) const [2]f32 = @ptrCast(bytes + at(surface.ofsSt));
    return smooth.get(@intFromPtr(surface), st[0..n], frames[0 .. n * many(surface.numFrames)], threes[0..many(surface.numTriangles)], c.SHADER_MAX_VERTEXES, c.SHADER_MAX_INDEXES);
}

/// The surfaces of all models that are loaded
const Surfaces = struct {
    model: usize = 0,
    level: usize = 0,
    num: usize = 0,
    /// the next one's offset
    offset: usize = 0,

    fn next(s: *Surfaces) ?*align(1) const c.md3Surface_t {
        while (s.model < many(c.tr.numModels)) {
            const model = c.tr.models[s.model];
            if (model == null or model.*.type != c.MOD_MESH or model.*.md3.len <= s.level) {
                s.* = .{ .model = s.model + 1 };
                continue;
            }
            const md3 = model.*.md3[s.level];
            // (a level that there is no file for is the one before it)
            const again = 0 < s.level and md3 == model.*.md3[s.level - 1];
            if (md3 == null or again or many(md3.*.numSurfaces) <= s.num) {
                s.* = .{ .model = s.model, .level = s.level + 1 };
                continue;
            }
            if (s.num == 0) s.offset = at(md3.*.ofsSurfaces);
            const surface: *align(1) const c.md3Surface_t = @ptrCast(@as([*]const u8, @ptrCast(md3)) + s.offset);
            s.num += 1;
            s.offset += at(surface.ofsEnd);
            return surface;
        }
        return null;
    }
};

/// Those of one pose, for models_kept.zig
const OnePose = struct {
    all: Surfaces = .{},
    last: *align(1) const c.md3Surface_t = undefined,

    pub fn next(s: *OnePose) ?struct { address: usize, verts: usize } {
        while (s.all.next()) |surface| {
            if (surface.numFrames != 1 or c.SHADER_MAX_VERTEXES <= surface.numVerts) continue;
            s.last = surface;
            return .{ .address = @intFromPtr(surface), .verts = many(surface.numVerts) };
        }
        return null;
    }

    pub fn write(s: *OnePose, out: []vertex.Vertex) void {
        const S = struct {
            var xyz: [c.SHADER_MAX_VERTEXES][4]f32 = undefined;
            var normal: [c.SHADER_MAX_VERTEXES][4]f32 = undefined;
        };
        blendFrames(s.last, 0, 0, 0, S.xyz[0..out.len], S.normal[0..out.len]);
        vertex.fill(out, .{
            .xyz = @ptrCast(&S.xyz),
            .xyz_stride = @sizeOf([4]f32),
            .colors = null,
            .color = @splat(255),
            .normals = &S.normal,
            .st = .{ @ptrCast(coordsOf(s.last).ptr), null },
            .st_stride = .{ @sizeOf([2]f32), 0 },
        });
    }
};

/// While a map loads
export fn R_PrepareModels() void {
    var one_pose: OnePose = .{};
    kept.store(&one_pose);
    if (!(0 < c.r_smoothModels.*.value)) return;
    // a player's takes some milliseconds, which would be seen when they first
    // come near
    var all: Surfaces = .{};
    while (all.next()) |surface| _ = rounder(surface);
}

/// The surface with four triangles for one; false if it is to be drawn as it is
fn smoothMesh(surface: *align(1) const c.md3Surface_t) bool {
    const amount = roundness();
    if (amount == 0) return false;
    const m = rounder(surface) orelse return false;
    const n = many(surface.numVerts);

    const S = struct {
        var xyz: [c.SHADER_MAX_VERTEXES][4]f32 = undefined;
        var normal: [c.SHADER_MAX_VERTEXES][4]f32 = undefined;
    };
    blend(surface, S.xyz[0..n], S.normal[0..n]);
    for (m.parts) |part| {
        const len = part.st.len;
        RB_CheckOverflow(cast(c_int, len), cast(c_int, part.indexes.len));
        const first = at(tess.numVertexes);
        const xyz = tess.xyz[first..][0..len];
        const normal = tess.normal[first..][0..len];
        for (tess.texCoords[first..][0..len], part.st) |*to, from| to[0] = from;
        const old = part.old.len;
        for (part.old, xyz[0..old], normal[0..old]) |v, *to, *to_normal| {
            to[0..3].* = S.xyz[v][0..3].*;
            to_normal[0..3].* = S.normal[v][0..3].*;
        }
        for (part.middles, xyz[old..], normal[old..]) |middle, *to, *to_normal| {
            const na = S.normal[middle.a][0..3].*;
            const nb = S.normal[middle.b][0..3].*;
            to[0..3].* = smooth.between(S.xyz[middle.a][0..3].*, na, S.xyz[middle.b][0..3].*, nb, amount * middle.bend, middle.most);
            const sum = add(na, nb);
            to_normal[0..3].* = if (dot(sum, sum) < 0.01) na else normalizedFast(sum);
        }
        addIndexes(part.indexes);
        tess.numVertexes += cast(c_int, len);
    }
    return true;
}

// ---- curves ----------------------------------------------------------------

/// How far a curve there may be from its exact shape
fn lodErrorForVolume(local: Vec3, radius: f32) f32 {
    const curve_error = c.r_lodCurveError.*.value;
    // never let it go negative
    if (curve_error < 0) return 0;
    const detail = c.R_CurveDetail();

    const o = &c.backEnd.@"or";
    var world: Vec3 = undefined;
    for (&world, 0..) |*w, i| w.* = local[0] * o.axis[0][i] + local[1] * o.axis[1][i] + local[2] * o.axis[2][i] + o.origin[i];

    const view = &c.backEnd.viewParms.@"or";
    var d = dot(sub(world, view.origin), view.axis[0]);
    if (d < 0) d = -d;
    d -= radius;
    if (d < 1) d = 1;
    return curve_error * detail / d;
}

/// The rows or columns that are used: the ends, and those that matter
fn usedLines(table: *[c.MAX_GRID_SIZE]u8, size: c_int, errors: [*]const f32, allowed: f32) []const u8 {
    table[0] = 0;
    var n: usize = 1;
    const end = many(size - 1);
    for (1..end) |i| {
        if (errors[i] <= allowed) {
            table[n] = cast(u8, i);
            n += 1;
        }
    }
    table[n] = cast(u8, end);
    return table[0 .. n + 1];
}

/// Just copies the grid of points and triangulates it, in several batches
/// when it is larger than one
fn grid(cv: *const c.srfGridMesh_t) void {
    const dlight_bits = cv.dlightBits[at(c.backEnd.smpFrame)];
    const allowed = lodErrorForVolume(cv.lodOrigin, cv.lodRadius);
    var width_table: [c.MAX_GRID_SIZE]u8 = undefined;
    var height_table: [c.MAX_GRID_SIZE]u8 = undefined;
    const columns = usedLines(&width_table, cv.width, cv.widthLodError, allowed);
    const lines = usedLines(&height_table, cv.height, cv.heightLodError, allowed);
    const verts: [*]const c.drawVert_t = @ptrCast(&cv.verts);
    const w = columns.len;

    if (still.takes(cv.still, dlight_bits, cast(c_int, w * lines.len), cast(c_int, (w - 1) * (lines.len - 1) * 6))) {
        const first = still.first(cv.still);
        const width: c_uint = cast(c_uint, cv.width);
        var to = at(tess.numIndexes);
        for (lines[0 .. lines.len - 1], lines[1..]) |line, next| {
            const upper = first + line * width;
            const lower = first + next * width;
            // (in the same order as below)
            for (columns[0 .. w - 1], columns[1..]) |left, right| {
                tess.indexes[to..][0..6].* = .{ upper + left, lower + left, upper + right, upper + right, lower + left, lower + right };
                to += 6;
            }
        }
        tess.numIndexes = cast(c_int, to);
        return;
    }

    var used: usize = 0;
    while (used < lines.len - 1) {
        // how many rows of both vertexes and indexes fit (one row of vertexes
        // always stays free, so never the last, which RB_EndSurface takes for
        // an overflow)
        const rows = while (true) {
            const vrows = (c.SHADER_MAX_VERTEXES - at(tess.numVertexes)) / w;
            const irows = (c.SHADER_MAX_INDEXES - at(tess.numIndexes)) / (w * 6);
            if (2 <= vrows and 1 <= irows) break @min(irows, vrows - 1, lines.len - used);
            // not enough for at least one strip
            c.RB_EndSurface();
            c.RB_BeginSurface(tess.shader, tess.fogNum);
        };
        tess.dlightBits |= dlight_bits; // of each batch it is in

        const first = at(tess.numVertexes);
        const needs_normal = tess.shader.*.needsNormal != 0;
        var i = first;
        for (lines[used..][0..rows]) |line| {
            const row = verts + @as(usize, line) * at(cv.width);
            for (columns) |column| {
                putDrawVert(i, &row[column], needs_normal);
                i += 1;
            }
        }
        @memset(tess.vertexDlightBits[first..i], dlight_bits);
        if (sway.on()) sway.move(first, i, cv);

        var index = at(tess.numIndexes);
        for (0..rows - 1) |row| {
            for (0..w - 1) |column| {
                // vertex order to be recognized as tristrips
                const v2: c_uint = cast(c_uint, first + row * w + column);
                const v3: c_uint = v2 + cast(c_uint, w);
                tess.indexes[index..][0..6].* = .{ v2, v3, v2 + 1, v2 + 1, v3, v3 + 1 };
                index += 6;
            }
        }
        tess.numIndexes = cast(c_int, index);
        tess.numVertexes = cast(c_int, i);
        used += rows - 1;
    }
}

// ---- entities --------------------------------------------------------------

fn sprite(e: *const c.refEntity_t) void {
    const view = &c.backEnd.viewParms.@"or";
    const radius = e.radius;
    var left = scaled(view.axis[1], radius);
    var up = scaled(view.axis[2], radius);
    if (e.rotation != 0) {
        const angle: f32 = cast(f32, std.math.pi * @as(f64, e.rotation) / 180);
        const s: f32 = cast(f32, sin(angle));
        const co: f32 = cast(f32, cos(angle));
        left = along(scaled(view.axis[1], co * radius), -s * radius, view.axis[2]);
        up = along(scaled(view.axis[2], co * radius), s * radius, view.axis[1]);
    }
    if (c.backEnd.viewParms.isMirror != 0) left = sub(@splat(0), left);
    RB_AddQuadStamp(&e.origin, &left, &up, &e.shaderRGBA);
}

/// A red tube, drawn at once
fn beam(e: *const c.refEntity_t) void {
    const segments = 6;
    const direction = sub(e.oldorigin, e.origin);
    var dir = direction;
    if (c.VectorNormalize(&dir) == 0) return;
    var perpendicular: Vec3 = undefined;
    c.PerpendicularVector(&perpendicular, &dir);
    perpendicular = scaled(perpendicular, 4);

    // the strip around it, the first two points again at its end
    var xyz: [segments * 2 + 2][4]f32 = undefined;
    for (0..segments) |i| {
        var start: Vec3 = undefined;
        c.RotatePointAroundVector(&start, &dir, &perpendicular, (360 / segments) * cast(f32, i));
        xyz[i * 2] = start ++ [1]f32{0};
        xyz[i * 2 + 1] = add(start, direction) ++ [1]f32{0};
    }
    xyz[segments * 2 ..][0..2].* = xyz[0..2].*;

    var indexes: [segments * 2][3]c.glIndex_t = undefined;
    for (&indexes, 0..) |*tri, n| {
        const i: c_uint = cast(c_uint, n);
        tri.* = if (i & 1 != 0) .{ i + 1, i, i + 2 } else .{ i, i + 1, i + 2 };
    }

    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = c.RHI_SRC_MISC;
    d.stateBits = c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE;
    d.cullType = c.CT_TWO_SIDED;
    d.numVertexes = xyz.len;
    d.numIndexes = indexes.len * 3;
    d.indexes = &indexes[0];
    d.xyz = &xyz[0];
    d.xyzStride = @sizeOf([4]f32);
    d.color = .{ 1, 0, 0, 1 };
    d.image[0] = c.tr.whiteImage;
    c.rhi.Draw.?(&d);
}

/// A vertex in the entity's colour (its alpha and its normal are not set)
fn putRailVertex(xyz: Vec3, st: [2]f32, rgb: [3]u8) void {
    const i = at(tess.numVertexes);
    tess.xyz[i][0..3].* = xyz;
    tess.texCoords[i][0] = st;
    tess.vertexColors[i][0..3].* = rgb;
    tess.numVertexes += 1;
}

fn railCore(start: Vec3, end: Vec3, up: Vec3, len: c_int, width: f32) void {
    RB_CheckOverflow(4, 6);
    const e = &c.backEnd.currentEntity.*.e;
    const first = tess.numVertexes;
    const t = cast(f32, len) / 256;
    const rgb = e.shaderRGBA[0..3].*;
    // dark at one corner
    putRailVertex(along(start, width, up), .{ 0, 0 }, .{ rgb[0] >> 2, rgb[1] >> 2, rgb[2] >> 2 });
    putRailVertex(along(start, -width, up), .{ 0, 1 }, rgb);
    putRailVertex(along(end, width, up), .{ t, 0 }, rgb);
    putRailVertex(along(end, -width, up), .{ t, 1 }, rgb);
    addQuadIndexes(first, .{ 0, 1, 2, 2, 1, 3 });
}

/// Across a line and the view
fn sideOf(start: Vec3, end: Vec3) Vec3 {
    const eye = c.backEnd.viewParms.@"or".origin;
    return normalized(cross(normalized(sub(start, eye)), normalized(sub(end, eye))));
}

fn railRings(e: *const c.refEntity_t) void {
    const start = e.oldorigin;
    var dir = sub(e.origin, start);
    const len = toInt(c.VectorNormalize(&dir));
    var right: Vec3 = undefined;
    var up: Vec3 = undefined;
    c.MakeNormalVectors(&dir, &right, &up);

    const segment = c.r_railSegmentLength.*.value;
    var num = @max(toInt(cast(f32, len) / segment), 1);
    if (1 < num) num -= 1;
    const step = scaled(dir, segment);

    const width: f32 = cast(f32, c.r_railWidth.*.integer);
    var corners: [4]Vec3 = undefined;
    for (&corners, 0..) |*corner, i| {
        const angle = (45 + cast(f64, i) * 90) * std.math.pi / 180;
        const co: f32 = cast(f32, cos(angle));
        const s: f32 = cast(f32, sin(angle));
        for (corner, 0..) |*to, k| to.* = start[k] + (right[k] * co + up[k] * s) * 0.25 * width;
        // offset by 1 segment if we're doing a long distance shot
        if (1 < num) corner.* = add(corner.*, step);
    }

    const st = [4][2]f32{ .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 }, .{ 0, 0 } };
    for (0..at(num)) |_| {
        RB_CheckOverflow(4, 6);
        const first = tess.numVertexes;
        for (&corners, st) |*corner, s| {
            putRailVertex(corner.*, s, e.shaderRGBA[0..3].*);
            corner.* = add(corner.*, step);
        }
        addQuadIndexes(first, .{ 0, 1, 3, 3, 1, 2 });
    }
}

fn railCoreEntity(e: *const c.refEntity_t) void {
    var dir = sub(e.origin, e.oldorigin);
    const len = toInt(c.VectorNormalize(&dir));
    railCore(e.oldorigin, e.origin, sideOf(e.oldorigin, e.origin), len, cast(f32, c.r_railCoreWidth.*.integer));
}

/// Four cores across each other
fn lightning(e: *const c.refEntity_t) void {
    var dir = sub(e.oldorigin, e.origin);
    const len = toInt(c.VectorNormalize(&dir));
    var right = sideOf(e.origin, e.oldorigin);
    for (0..4) |_| {
        railCore(e.origin, e.oldorigin, right, len, 8);
        var turned: Vec3 = undefined;
        c.RotatePointAroundVector(&turned, &dir, &right, 45);
        right = turned;
    }
}

/// x, y and z from the origin, for an entity without a model
fn axis() void {
    for (0..3) |i| {
        var line: [2][4]f32 = @splat(@splat(0));
        line[1][i] = 16;
        var color: [4]f32 = .{ 0, 0, 0, 1 };
        color[i] = 1;
        c.RB_DrawDebugLines(1, &line, &color, c.GLS_DEFAULT);
    }
}

fn entity() void {
    const e = &c.backEnd.currentEntity.*.e;
    switch (e.reType) {
        c.RT_SPRITE => sprite(e),
        c.RT_BEAM => beam(e),
        c.RT_RAIL_CORE => railCoreEntity(e),
        c.RT_RAIL_RINGS => railRings(e),
        c.RT_LIGHTNING => lightning(e),
        else => axis(),
    }
}

// ---- by type ---------------------------------------------------------------

const Draw = *const fn (?*anyopaque) callconv(.c) void;

fn bad(_: ?*anyopaque) callconv(.c) void {
    c.ri.Printf.?(c.PRINT_ALL, "Bad surface tesselated.\n");
}

fn skip(_: ?*anyopaque) callconv(.c) void {}

fn flare(p: ?*anyopaque) callconv(.c) void {
    const surf: *c.srfFlare_t = @ptrCast(@alignCast(p));
    if (c.r_flares.*.integer != 0) c.RB_AddFlare(surf, tess.fogNum, &surf.origin, &surf.color, &surf.normal);
}

fn drawEntity(_: ?*anyopaque) callconv(.c) void {
    entity();
}

/// `f` for the table, given its surface
fn of(comptime T: type, comptime f: fn (T) void) Draw {
    return &struct {
        fn draw(p: ?*anyopaque) callconv(.c) void {
            f(@ptrCast(@alignCast(p)));
        }
    }.draw;
}

/// What draws each surfaceType_t
export var rb_surfaceTable: [c.SF_NUM_SURFACE_TYPES]Draw = table: {
    var t: [c.SF_NUM_SURFACE_TYPES]Draw = @splat(&bad); // MD4 models are refused, display lists never made
    t[c.SF_SKIP] = &skip;
    t[c.SF_FACE] = of(*const c.srfSurfaceFace_t, face);
    t[c.SF_GRID] = of(*const c.srfGridMesh_t, grid);
    t[c.SF_TRIANGLES] = of(*const c.srfTriangles_t, triangles);
    t[c.SF_POLY] = of(*const c.srfPoly_t, polychain);
    t[c.SF_MD3] = of(*align(1) const c.md3Surface_t, mesh);
    t[c.SF_FLARE] = &flare;
    t[c.SF_ENTITY] = &drawEntity;
    break :table t;
};
