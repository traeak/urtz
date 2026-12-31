//! What a shader does to a surface's vertexes: the deformations, the waves,
//! and the colours and texture coordinates made from them, from the entity,
//! the lights and the fog.  Replaces code/renderer/tr_shade_calc.c, which
//! stays in the tree as the reference of shade_test.zig (test/r_shade_ref.c).
//! shade.zig calls it; it works on the batch in shade.zig's `tess`.
//!
//! The same arithmetic as the C, in single or double precision as there,
//! except that nothing is fused into a multiply-add (clang did that for CPUs
//! that have one).  Where the C had no defined result this has one:
//!   * a number too large for an int, or a NaN, becomes the lowest int, as it
//!     did on x86, on every CPU (see toInt);
//!   * deformed text ends after the 32 characters there is room for.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const noise = @import("noise.zig");
const tess = &@import("shade.zig").tess;

pub const Color = [4]u8;
const Vec3 = [3]f32;
const Table = [c.FUNCTABLE_SIZE]f32;

extern fn VectorNormalize(v: *Vec3) f32;

// ---- numbers ---------------------------------------------------------------

/// C's (int) as x86 does it: what doesn't fit, and NaN, is the lowest int.
pub inline fn toInt(x: anytype) i32 {
    return if (-2147483648.0 <= x and x < 2147483648.0) cast(i32, x) else std.math.minInt(i32);
}

/// C's conversion to a byte: the low bits, so what is past 255 wraps
pub inline fn toByte(x: f32) u8 {
    return @truncate(@as(u32, @bitCast(toInt(x))));
}

/// toInt for several at once
inline fn toInts(comptime n: usize, comptime T: type, x: @Vector(n, T)) @Vector(n, i32) {
    const low: @Vector(n, T) = @splat(-2147483648.0);
    const end: @Vector(n, T) = @splat(2147483648.0);
    const fits = (low <= x) & (x < end);
    const i: @Vector(n, i32) = @intFromFloat(@select(T, fits, x, @as(@Vector(n, T), @splat(0))));
    return @select(i32, fits, i, @as(@Vector(n, i32), @splat(std.math.minInt(i32))));
}

inline fn lowBytes(x: @Vector(4, i32)) Color {
    return @as(@Vector(4, u8), @truncate(@as(@Vector(4, u32), @bitCast(x))));
}

/// toByte for the colour by its strength, with an alpha as it is
pub inline fn toColor(rgb: Vec3, strength: f32, alpha: u8) Color {
    const v: @Vector(4, f32) = .{ rgb[0], rgb[1], rgb[2], 0 };
    var color = lowBytes(toInts(4, f32, v * @as(@Vector(4, f32), @splat(strength))));
    color[3] = alpha;
    return color;
}

/// A colour less bright, its alpha as it is
pub inline fn dimmed(color: Color, light: f32) Color {
    const v: @Vector(4, f32) = @floatFromInt(@as(@Vector(4, u8), color));
    var to = lowBytes(toInts(4, f32, v * @as(@Vector(4, f32), @splat(light))));
    to[3] = color[3];
    return to;
}

inline fn byteFloat(x: u8) f32 {
    return cast(f32, x);
}

inline fn dot(a: anytype, b: anytype) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

inline fn scaled(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// v + s * b
inline fn along(v: Vec3, s: f32, b: Vec3) Vec3 {
    return .{ v[0] + b[0] * s, v[1] + b[1] * s, v[2] + b[2] * s };
}

inline fn xyzOf(v: anytype) Vec3 {
    return .{ v[0], v[1], v[2] };
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

const Four = @Vector(4, f32);

/// Of four [4]f32s, all the x, all the y and all the z
inline fn columns(v: *const [4][4]f32) [3]Four {
    const a: Four = v[0];
    const b: Four = v[1];
    const d: Four = v[2];
    const e: Four = v[3];
    const xy0 = @shuffle(f32, a, b, [4]i32{ 0, -1, 1, -2 });
    const xy1 = @shuffle(f32, d, e, [4]i32{ 0, -1, 1, -2 });
    const zw0 = @shuffle(f32, a, b, [4]i32{ 2, -3, 3, -4 });
    const zw1 = @shuffle(f32, d, e, [4]i32{ 2, -3, 3, -4 });
    return .{
        @shuffle(f32, xy0, xy1, [4]i32{ 0, 1, -1, -2 }),
        @shuffle(f32, xy0, xy1, [4]i32{ 2, 3, -3, -4 }),
        @shuffle(f32, zw0, zw1, [4]i32{ 0, 1, -1, -2 }),
    };
}

inline fn four(x: f32) Four {
    return @splat(x);
}

/// rsqrt for four at once
inline fn rsqrts(x: Four) Four {
    const i: @Vector(4, i32) = @bitCast(x);
    const y: Four = @bitCast(@as(@Vector(4, i32), @splat(0x5f3759df)) -% (i >> @splat(1)));
    return y * (four(1.5) - (x * four(0.5) * y * y));
}

/// Q_rsqrt: roughly 1 / sqrt(x)
inline fn rsqrt(x: f32) f32 {
    const y: f32 = @bitCast(0x5f3759df -% (@as(i32, @bitCast(x)) >> 1));
    return y * (1.5 - (x * 0.5 * y * y));
}

inline fn normalizedFast(v: Vec3) Vec3 {
    return scaled(v, rsqrt(dot(v, v)));
}

// ---- the batch -------------------------------------------------------------

pub inline fn count() usize {
    return cast(usize, tess.numVertexes);
}

inline fn positions() [][4]f32 {
    return tess.xyz[0..count()];
}

inline fn normals() [][4]f32 {
    return tess.normal[0..count()];
}

pub inline fn colors() []Color {
    return tess.svars.colors[0..count()];
}

// ---- waves -----------------------------------------------------------------

inline fn tableAt(table: *const Table, x: anytype) f32 {
    return table[@as(u10, @truncate(@as(u32, @bitCast(toInt(x)))))];
}

fn tableFor(func: anytype) *const Table {
    switch (func) {
        c.GF_SIN => return &c.tr.sinTable,
        c.GF_TRIANGLE => return &c.tr.triangleTable,
        c.GF_SQUARE => return &c.tr.squareTable,
        c.GF_SAWTOOTH => return &c.tr.sawToothTable,
        c.GF_INVERSE_SAWTOOTH => return &c.tr.inverseSawToothTable,
        else => {
            c.ri.Error.?(c.ERR_DROP, "TableForFunc called with invalid function '%d' in shader '%s'\n", func, &tess.shader.*.name);
            unreachable; // Error doesn't return
        },
    }
}

inline fn waveAt(table: *const Table, w: *const c.waveForm_t, phase: f32) f32 {
    return w.base + tableAt(table, (phase + tess.shaderTime * w.frequency) * c.FUNCTABLE_SIZE) * w.amplitude;
}

fn evalWave(w: *const c.waveForm_t) f32 {
    return waveAt(tableFor(w.func), w, w.phase);
}

/// Between 0 and 1; NaN stays NaN
fn unit(x: f32) f32 {
    if (x < 0) return 0;
    if (1 < x) return 1;
    return x;
}

// ---- deformations ----------------------------------------------------------

fn pushOut(v: *[4]f32, n: *const [4]f32, by: f32) void {
    v[0] += n[0] * by;
    v[1] += n[1] * by;
    v[2] += n[2] * by;
}

/// Moves the vertexes along their normals in a wave
fn deformWave(ds: *const c.deformStage_t) void {
    const w = &ds.deformationWave;
    if (w.frequency == 0) {
        const by = evalWave(w);
        for (positions(), normals()) |*v, *n| pushOut(v, n, by);
        return;
    }
    const table = tableFor(w.func);
    for (positions(), normals()) |*v, *n| {
        const off = (v[0] + v[1] + v[2]) * ds.deformationSpread;
        pushOut(v, n, waveAt(table, w, w.phase + off));
    }
}

/// Wiggles the normals, for wavy environment mapping
fn deformNormals(ds: *const c.deformStage_t) void {
    const w = &ds.deformationWave;
    const time = tess.shaderTime * w.frequency;
    for (positions(), normals()) |v, *n| {
        const at = scaled(xyzOf(v), 0.98);
        for (0..3, [_]f32{ 0, 100, 200 }) |i, off| {
            // adding 0 to the first would turn a -0 into 0, the same noise
            n[i] += w.amplitude * noise.R_NoiseGet4f(off + at[0], at[1], at[2], time);
        }
        n[0..3].* = normalizedFast(n[0..3].*);
    }
}

fn deformBulge(ds: *const c.deformStage_t) void {
    const now = cast(f32, c.backEnd.refdef.time) * ds.bulgeSpeed * 0.001;
    const turn: f32 = @as(comptime_float, c.FUNCTABLE_SIZE) / (std.math.pi * 2.0);
    for (positions(), normals(), tess.texCoords[0..count()]) |*v, *n, *st| {
        pushOut(v, n, tableAt(&c.tr.sinTable, turn * (st[0][0] * ds.bulgeWidth + now)) * ds.bulgeHeight);
    }
}

/// Moves the whole surface along a path, in a wave
fn deformMove(ds: *const c.deformStage_t) void {
    const offset = scaled(ds.moveVector, evalWave(&ds.deformationWave));
    for (positions()) |*v| {
        for (0..3) |i| v[i] += offset[i];
    }
}

/// Turns a quad into one quad for each character of a text
fn deformText(text: []const u8) void {
    var width = cross(xyzOf(tess.normal[0]), .{ 0, 0, -1 });

    var mid: Vec3 = @splat(0);
    var bottom: f32 = 999999;
    var top: f32 = -999999;
    for (tess.xyz[0..4]) |v| {
        for (0..3) |i| mid[i] += v[i];
        if (v[2] < bottom) bottom = v[2];
        if (top < v[2]) top = v[2];
    }
    var origin = scaled(mid, 0.25);

    // half a character's size, and where the first is
    var height: Vec3 = .{ 0, 0, (top - bottom) * 0.5 };
    width = scaled(width, height[2] * -0.75);
    origin = along(origin, cast(f32, text.len) - 1, width);

    tess.numIndexes = 0;
    tess.numVertexes = 0;
    var white: Color = @splat(255);
    for (text) |ch| {
        if (ch != ' ') {
            const size = 0.0625;
            const row = byteFloat(ch >> 4) * size;
            const col = byteFloat(ch & 15) * size;
            c.RB_AddQuadStampExt(&origin, &width, &height, &white, col, row, col + size, row + size);
        }
        origin = along(origin, -2, width);
    }
}

/// A direction of the view, as the entity that is drawn sees it
fn viewAxis(i: usize) Vec3 {
    const v = c.backEnd.viewParms.@"or".axis[i];
    if (c.backEnd.currentEntity == &c.tr.worldEntity) return v;
    const axis = &c.backEnd.@"or".axis;
    return .{ dot(v, axis[0]), dot(v, axis[1]), dot(v, axis[2]) };
}

fn checkQuads(comptime what: [:0]const u8) void {
    const print = c.ri.Printf.?;
    const name = &tess.shader.*.name;
    if (tess.numVertexes & 3 != 0) print(c.PRINT_WARNING, what ++ " shader %s had odd vertex count", name);
    if (tess.numIndexes != (tess.numVertexes >> 2) * 6) print(c.PRINT_WARNING, what ++ " shader %s had odd index count", name);
}

/// Every quad of the batch is drawn facing the view instead
fn deformAutosprite() void {
    checkQuads("Autosprite");
    const old = count();
    tess.numVertexes = 0;
    tess.numIndexes = 0;

    const left_dir = viewAxis(1);
    const up_dir = viewAxis(2);

    // Adding the quads overwrites the ones already read (and a full batch is
    // drawn in between, through RB_CheckOverflow)
    var i: usize = 0;
    while (i < old) : (i += 4) {
        const q = tess.xyz[i..][0..4];
        var mid: Vec3 = undefined;
        for (&mid, 0..) |*m, k| m.* = 0.25 * (q[0][k] + q[1][k] + q[2][k] + q[3][k]);
        const delta: Vec3 = .{ q[0][0] - mid[0], q[0][1] - mid[1], q[0][2] - mid[2] };
        const radius = @sqrt(dot(delta, delta)) * 0.707; // / sqrt(2)

        var left = scaled(left_dir, radius);
        var up = scaled(up_dir, radius);
        if (c.backEnd.viewParms.isMirror != 0) {
            for (&left) |*l| l.* = 0 - l.*;
        }
        // compensate for scale in the axes if necessary
        const e = &c.backEnd.currentEntity.*.e;
        if (e.nonNormalizedAxes != 0) {
            const len = @sqrt(dot(e.axis[0], e.axis[0]));
            const inverse = if (len == 0) 0 else 1 / len;
            left = scaled(left, inverse);
            up = scaled(up, inverse);
        }
        c.RB_AddQuadStamp(&mid, &left, &up, &tess.vertexColors[i]);
    }
}

/// Turns every quad around its long axis to face the view
fn deformAutosprite2() void {
    checkQuads("Autosprite2");
    const forward = viewAxis(0);
    const edges = [6][2]u8{ .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 2 }, .{ 1, 3 }, .{ 2, 3 } };

    var i: usize = 0;
    var first: usize = 0;
    while (i < count()) : ({
        i += 4;
        first += 6;
    }) {
        const q = tess.xyz[i..][0..4];

        // the two shortest edges
        var nums: [2]usize = .{ 0, 0 };
        var lengths: [2]f32 = .{ 999999, 999999 };
        for (edges, 0..) |e, j| {
            const d: Vec3 = .{ q[e[0]][0] - q[e[1]][0], q[e[0]][1] - q[e[1]][1], q[e[0]][2] - q[e[1]][2] };
            const l = dot(d, d);
            if (l < lengths[0]) {
                nums[1] = nums[0];
                nums[0] = j;
                lengths[1] = lengths[0];
                lengths[0] = l;
            } else if (l < lengths[1]) {
                nums[1] = j;
                lengths[1] = l;
            }
        }
        var mid: [2]Vec3 = undefined;
        for (&mid, nums) |*m, n| {
            for (m, 0..) |*x, k| x.* = 0.5 * (q[edges[n][0]][k] + q[edges[n][1]][k]);
        }

        // the long axis goes through their middles; the short one is across
        // it and the view
        const major: Vec3 = .{ mid[1][0] - mid[0][0], mid[1][1] - mid[0][1], mid[1][2] - mid[0][2] };
        var minor = cross(major, forward);
        _ = VectorNormalize(&minor);

        for (mid, nums, lengths) |m, n, length| {
            const e = edges[n];
            const l: f32 = cast(f32, 0.5 * @sqrt(@as(f64, length)));
            // which way do the triangles go along this edge?
            const forwards = for (tess.indexes[first..][0..5], tess.indexes[first + 1 ..][0..5]) |a, b| {
                if (a == i + e[0] and b == i + e[1]) break true;
            } else false;
            q[e[0]][0..3].* = along(m, if (forwards) -l else l, minor);
            q[e[1]][0..3].* = along(m, if (forwards) l else -l, minor);
        }
    }
}

pub fn deform() void {
    const shader = tess.shader;
    var i: usize = 0;
    while (i < shader.*.numDeforms) : (i += 1) {
        const ds = &shader.*.deforms[i];
        switch (ds.deformation) {
            c.DEFORM_NORMALS => deformNormals(ds),
            c.DEFORM_WAVE => deformWave(ds),
            c.DEFORM_BULGE => deformBulge(ds),
            c.DEFORM_MOVE => deformMove(ds),
            c.DEFORM_PROJECTION_SHADOW => c.RB_ProjectionShadowDeform(),
            c.DEFORM_AUTOSPRITE => deformAutosprite(),
            c.DEFORM_AUTOSPRITE2 => deformAutosprite2(),
            c.DEFORM_TEXT0...c.DEFORM_TEXT7 => {
                const text = &c.backEnd.refdef.text[cast(usize, ds.deformation - c.DEFORM_TEXT0)];
                deformText(text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len]);
            },
            else => {},
        }
    }
}

// ---- colours ---------------------------------------------------------------

pub fn colorFromEntity(inverted: bool) void {
    if (c.backEnd.currentEntity == null) return;
    var color = c.backEnd.currentEntity.*.e.shaderRGBA;
    if (inverted) for (&color) |*v| {
        v.* = 255 - v.*;
    };
    @memset(colors(), color);
}

pub fn alphaFromEntity(inverted: bool) void {
    if (c.backEnd.currentEntity == null) return;
    const a = c.backEnd.currentEntity.*.e.shaderRGBA[3];
    setAlpha(if (inverted) 255 - a else a);
}

pub fn setAlpha(a: u8) void {
    for (colors()) |*color| color[3] = a;
}

pub fn waveColor(w: *const c.waveForm_t) void {
    const glow = if (w.func == c.GF_NOISE)
        w.base + noise.R_NoiseGet4f(0, 0, 0, (tess.shaderTime + w.phase) * w.frequency) * w.amplitude
    else
        evalWave(w) * c.tr.identityLight;
    const v = toByte(255 * unit(glow));
    @memset(colors(), .{ v, v, v, 255 });
}

pub fn waveAlpha(w: *const c.waveForm_t) void {
    setAlpha(toByte(255 * unit(evalWave(w))));
}

/// Fades the colours or the alpha out as the fog gets thicker
pub fn modulateByFog(to: []Color, rgb: bool, alpha: bool) void {
    var buffer: [c.SHADER_MAX_VERTEXES][2]f32 = undefined;
    const st = buffer[0..count()];
    fogTexCoords(st);
    for (to, st) |*color, at| {
        const f = 1 - c.R_FogFactor(at[0], at[1]);
        if (rgb) for (color[0..3]) |*v| {
            v.* = toByte(byteFloat(v.*) * f);
        };
        if (alpha) color[3] = toByte(byteFloat(color[3]) * f);
    }
}

/// The same for the colour of a flare (flares.zig), which is in fog at the
/// first vertex of the batch
export fn RB_CalcModulateColorsByFog(to: [*]Color) void {
    modulateByFog(to[0..count()], true, false);
}

/// Where the light of the specular alpha is
const light_origin: Vec3 = .{ -960, 1980, 96 };

pub fn specularAlpha() void {
    const eye = c.backEnd.@"or".viewOrigin;
    for (colors(), positions(), normals()) |*color, v, n| {
        const light = normalizedFast(.{ light_origin[0] - v[0], light_origin[1] - v[1], light_origin[2] - v[2] });
        // not cut off below 0: that makes the facets show
        const d = dot(n, light);
        const reflected: Vec3 = .{ n[0] * 2 * d - light[0], n[1] * 2 * d - light[1], n[2] * 2 * d - light[2] };
        const viewer: Vec3 = .{ eye[0] - v[0], eye[1] - v[1], eye[2] - v[2] };
        var l = dot(reflected, viewer) * rsqrt(dot(viewer, viewer));
        color[3] = if (l < 0) 0 else b: {
            l = l * l;
            l = l * l;
            break :b @truncate(@as(u32, @bitCast(@min(toInt(l * 255), 255))));
        };
    }
}

/// The light on the entity, for the GPU to do what diffuseColor does
pub fn modelLight() c.gpuModelLight_t {
    const ent = c.backEnd.currentEntity;
    const a = ent.*.ambientLight;
    const b = ent.*.directedLight;
    const dir = ent.*.lightDir;
    const dark: Color = @bitCast(ent.*.ambientLightInt);
    return .{
        .ambient = .{ a[0], a[1], a[2], 0 },
        .directed = .{ b[0], b[1], b[2], 0 },
        .dir = .{ dir[0], dir[1], dir[2], 0 },
        .dark = .{ byteFloat(dark[0]), byteFloat(dark[1]), byteFloat(dark[2]), byteFloat(dark[3]) },
        .eye = @splat(0),
        .moved = @splat(0),
    };
}

/// The light on the entity
pub fn diffuseColor() void {
    const ent = c.backEnd.currentEntity;
    const ambient_color: Color = @bitCast(ent.*.ambientLightInt);
    const a = ent.*.ambientLight;
    const b = ent.*.directedLight;
    const ambient: @Vector(4, f32) = .{ a[0], a[1], a[2], 0 };
    const directed: @Vector(4, f32) = .{ b[0], b[1], b[2], 0 };
    const dir = ent.*.lightDir;

    // Four at a time, with the same arithmetic as for one
    const all = colors();
    const facing = normals();
    const whole = all.len & ~@as(usize, 3);
    const Ints = @Vector(4, i32);
    var i: usize = 0;
    while (i < whole) : (i += 4) {
        const n = columns(facing[i..][0..4]);
        const incoming = n[0] * four(dir[0]) + n[1] * four(dir[1]) + n[2] * four(dir[2]);
        var lit: Ints = @splat(@bitCast([4]u8{ 0, 0, 0, 255 }));
        inline for (0..3) |k| {
            // the low byte of @min(toInts(light), 255), with less: it is 0
            // of the lowest int, so of what doesn't fit too
            const light = four(a[k]) + incoming * four(b[k]);
            const fits: Ints = @select(i32, light < four(2147483648.0), @as(Ints, @splat(255)), @as(Ints, @splat(0)));
            const whole_light: Ints = @intFromFloat(@max(@min(light, four(255)), four(-2147483648.0)));
            lit |= (whole_light & fits) << @splat(8 * k);
        }
        const dark: Ints = @splat(@bitCast(ambient_color));
        const four_colors: *[4]Color = all[i..][0..4];
        four_colors.* = @bitCast(@select(i32, incoming <= four(0), dark, lit));
    }

    for (all[whole..], facing[whole..]) |*color, n| {
        const incoming = dot(n, dir);
        if (incoming <= 0) {
            color.* = ambient_color;
            continue;
        }
        const light = ambient + @as(@Vector(4, f32), @splat(incoming)) * directed;
        color.* = lowBytes(@min(toInts(4, f32, light), @as(@Vector(4, i32), @splat(255))));
        color[3] = 255;
    }
}

// ---- texture coordinates ---------------------------------------------------

pub fn fogTexCoords(st: [][2]f32) void {
    const fog = &c.tr.world.*.fogs[cast(usize, tess.fogNum)];
    const at = &c.backEnd.@"or";
    const view = &c.backEnd.viewParms.@"or";

    // all fogging distance is based on world Z units, scaled by the fog's
    // thickness
    const local: Vec3 = .{ at.origin[0] - view.origin[0], at.origin[1] - view.origin[1], at.origin[2] - view.origin[2] };
    const m = &at.modelMatrix;
    var distance: [4]f32 = .{ -m[2], -m[6], -m[10], dot(local, view.axis[0]) };
    for (&distance) |*d| d.* *= fog.tcScale;
    distance[3] += 1.0 / 512.0;

    // the surface, as the entity sees it; a fog without one always has the
    // eye inside
    var depth: [4]f32 = @splat(0);
    var eye: f32 = 1;
    if (fog.hasSurface != 0) {
        for (0..3) |i| depth[i] = dot(fog.surface, at.axis[i]);
        depth[3] = -fog.surface[3] + dot(at.origin, fog.surface);
        eye = dot(at.viewOrigin, depth) + depth[3];
    }
    const outside = eye < 0;

    for (st, positions()) |*to, v| {
        const t = dot(v, depth) + depth[3];
        to.* = .{
            dot(v, distance) + distance[3],
            if (outside)
                // from the fog's surface on
                if (t < 1) 1.0 / 32.0 else cast(f32, 1.0 / 32.0 + 30.0 / 32.0 * @as(f64, t) / @as(f64, t - eye))
            else if (t < 0) 1.0 / 32.0 else 31.0 / 32.0,
        };
    }
}

pub fn environmentTexCoords(st: [][2]f32) void {
    const eye = c.backEnd.@"or".viewOrigin;

    // Four at a time, with the same arithmetic as for one
    const at = positions();
    const facing = normals();
    const whole = st.len & ~@as(usize, 3);
    var i: usize = 0;
    while (i < whole) : (i += 4) {
        const v = columns(at[i..][0..4]);
        const n = columns(facing[i..][0..4]);
        const to_eye = [3]Four{ four(eye[0]) - v[0], four(eye[1]) - v[1], four(eye[2]) - v[2] };
        const by = rsqrts(to_eye[0] * to_eye[0] + to_eye[1] * to_eye[1] + to_eye[2] * to_eye[2]);
        const viewer = [3]Four{ to_eye[0] * by, to_eye[1] * by, to_eye[2] * by };
        const d = n[0] * viewer[0] + n[1] * viewer[1] + n[2] * viewer[2];
        const s = four(0.5) + (n[1] * four(2) * d - viewer[1]) * four(0.5);
        const t = four(0.5) - (n[2] * four(2) * d - viewer[2]) * four(0.5);
        st[i..][0..2].* = @bitCast(@shuffle(f32, s, t, [4]i32{ 0, -1, 1, -2 }));
        st[i + 2 ..][0..2].* = @bitCast(@shuffle(f32, s, t, [4]i32{ 2, -3, 3, -4 }));
    }

    for (st[whole..], at[whole..], facing[whole..]) |*to, v, n| {
        const viewer = normalizedFast(.{ eye[0] - v[0], eye[1] - v[1], eye[2] - v[2] });
        const d = dot(n, viewer);
        to.* = .{
            0.5 + (n[1] * 2 * d - viewer[1]) * 0.5,
            0.5 - (n[2] * 2 * d - viewer[2]) * 0.5,
        };
    }
}

pub fn turbulent(w: *const c.waveForm_t, st: [][2]f32) void {
    const now: f64 = w.phase + tess.shaderTime * w.frequency;
    const table = &c.tr.sinTable;
    for (st, positions()) |*to, v| {
        const at: @Vector(2, f64) = .{ v[0] + v[2], v[1] };
        const turns = at * @as(@Vector(2, f64), @splat(1.0 / 1024.0)) + @as(@Vector(2, f64), @splat(now));
        const i = toInts(2, f64, turns * @as(@Vector(2, f64), @splat(c.FUNCTABLE_SIZE))) & @as(@Vector(2, i32), @splat(c.FUNCTABLE_MASK));
        to[0] += table[cast(usize, i[0])] * w.amplitude;
        to[1] += table[cast(usize, i[1])] * w.amplitude;
    }
}

pub fn scale(by: [2]f32, st: [][2]f32) void {
    for (st) |*to| to.* = .{ to[0] * by[0], to[1] * by[1] };
}

/// How far that is now
pub fn scrolled(speed: [2]f32) [2]f32 {
    const s = speed[0] * tess.shaderTime;
    const t = speed[1] * tess.shaderTime;
    // without the whole turns, so the coordinates don't grow for ever
    return .{ s - @floor(s), t - @floor(t) };
}

pub fn scroll(speed: [2]f32, st: [][2]f32) void {
    const by = scrolled(speed);
    for (st) |*to| to.* = .{ to[0] + by[0], to[1] + by[1] };
}

pub fn transform(m: [2][2]f32, translate: [2]f32, st: [][2]f32) void {
    for (st) |*to| {
        const s = to[0];
        const t = to[1];
        to.* = .{
            s * m[0][0] + t * m[1][0] + translate[0],
            s * m[0][1] + t * m[1][1] + translate[1],
        };
    }
}

pub fn stretch(w: *const c.waveForm_t, st: [][2]f32) void {
    const p = 1 / evalWave(w);
    transform(.{ .{ p, 0 }, .{ 0, p } }, @splat(0.5 - 0.5 * p), st);
}

pub fn rotate(degrees_per_second: f32, st: [][2]f32) void {
    const index = toInt(-degrees_per_second * tess.shaderTime * (@as(f32, c.FUNCTABLE_SIZE) / 360.0));
    const at: u10 = @truncate(@as(u32, @bitCast(index)));
    const sin = c.tr.sinTable[at];
    const cos = c.tr.sinTable[at +% @as(u10, c.FUNCTABLE_SIZE / 4)];
    const s: f64 = sin;
    const k: f64 = cos;
    transform(.{ .{ cos, sin }, .{ -sin, cos } }, .{
        cast(f32, 0.5 - 0.5 * k + 0.5 * s),
        cast(f32, 0.5 - 0.5 * s - 0.5 * k),
    }, st);
}
