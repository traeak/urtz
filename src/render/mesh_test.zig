//! MD3 drawing (mesh.zig, with tr_mesh_glue.c) against tr_mesh.c, through
//! test/r_mesh_ref.c: generated models, skins, views, fogs and entities are
//! added to the scene both ways and what each asks of the renderer is
//! compared. MESH_CASES=n sets the number of cases (4,000).
const std = @import("std");
const cast = @import("cast").cast;
const testing = std.testing;
const md3 = @import("md3.zig");
const mesh = @import("mesh.zig");

extern fn x_shaders_(n: c_int, opaque_: [*]const c_int, isdefault: [*]const c_int) void;
extern fn x_skin(h: c_int, name: [*:0]const u8, n: c_int, names: [*]const [*:0]const u8, shaders: [*]const c_int) void;
extern fn x_skin_claims(h: c_int, n: c_int) void;
extern fn x_num_skins(n: c_int) void;
extern fn x_model_(name: [*:0]const u8, numLods: c_int, levels: [*]const *md3.Md3Header) void;
extern fn x_view(axis0: *const [3]f32, origin: *const [3]f32, projection: *const [16]f32, isPortal: c_int, rdflags: c_int) void;
extern fn x_lodbias(bias: c_int) void;
extern fn x_view_axis(axis0: *[3]f32) void;
extern fn x_fogs_(n: c_int, bounds: [*]const f32) void;
extern fn x_cvars(lodscale: f32, lodbias: c_int, shadows: c_int, seed: c_uint) void;
extern fn x_run(ref: c_int, e: *const mesh.RefEntity) [*:0]const u8;
extern fn x_lod(ref: c_int, e: *const mesh.RefEntity) c_int;
extern const x_layout: [33]c_int;
extern const x_layout_len: c_int;

const gpa = testing.allocator;

test "layouts and constants match tr_local.h's" {
    const E = mesh.RefEntity;
    const ours = [_]c_int{
        @sizeOf(E),                          @offsetOf(E, "renderfx"),              @offsetOf(E, "nonNormalizedAxes"),
        @offsetOf(E, "origin"),              @offsetOf(E, "frame"),                 @offsetOf(E, "oldframe"),
        @offsetOf(E, "skinNum"),             @offsetOf(E, "customSkin"),            @offsetOf(E, "customShader"),
        @offsetOf(E, "shaderRGBA"),          @offsetOf(E, "rotation"),              0,
        @sizeOf(mesh.SkinSurface),           @offsetOf(mesh.SkinSurface, "shader"), @sizeOf(mesh.Skin),
        @offsetOf(mesh.Skin, "numSurfaces"), @offsetOf(mesh.Skin, "surfaces"),      4,
        8,                                   12,                                    16,
        20,                                  32,                                    1,
        2,                                   8,                                     64,
        256,                                 512,                                   1,
        mesh.CULL_IN,                        mesh.CULL_CLIP,                        mesh.CULL_OUT,
    };
    try testing.expectEqual(@as(c_int, ours.len), x_layout_len);
    try testing.expectEqualSlices(c_int, &x_layout, &ours);
}

// ---- generated scenes ------------------------------------------------------

const surface_names = [_][:0]const u8{ "h_head", "u_torso", "l_legs", "w_gun", "tag_x", "s" };

fn put(comptime T: type, buf: []u8, off: usize, v: T) void {
    @as(*align(1) T, @ptrCast(buf.ptr + off)).* = v;
}

/// A level of detail as the loader leaves it in memory (only what drawing
/// reads is filled in): parts at offsets not always aligned.
fn makeLevel(r: std.Random, whole: bool, frames: usize, num_shaders_total: c_int, surfaces: usize, shader_counts: []const usize, names: []const usize) ![]align(4) u8 {
    var size: usize = @sizeOf(md3.Md3Header);
    const pad0 = r.uintLessThan(usize, 4);
    const ofs_frames = size + pad0;
    size = ofs_frames + frames * @sizeOf(md3.Md3Frame) + r.uintLessThan(usize, 4);
    const ofs_surfaces = size;
    var surf_offs: [8]usize = undefined;
    var shader_offs: [8]usize = undefined;
    var ends: [8]usize = undefined;
    for (0..surfaces) |s| {
        surf_offs[s] = size;
        shader_offs[s] = @sizeOf(md3.Md3Surface) + r.uintLessThan(usize, 4);
        ends[s] = shader_offs[s] + shader_counts[s] * @sizeOf(md3.Md3Shader) + r.uintLessThan(usize, 4);
        size += ends[s];
    }
    const buf = try gpa.alignedAlloc(u8, .@"4", size);
    @memset(buf, 0);

    var h = std.mem.zeroes(md3.Md3Header);
    h.ident = ('3' << 24) + ('P' << 16) + ('D' << 8) + 'I';
    h.version = 15;
    h.numFrames = cast(i32, frames);
    h.numSurfaces = cast(i32, surfaces);
    h.ofsFrames = cast(i32, ofs_frames);
    h.ofsSurfaces = cast(i32, ofs_surfaces);
    h.ofsEnd = cast(i32, size);
    put(md3.Md3Header, buf, 0, h);

    for (0..frames) |f| {
        var fr = std.mem.zeroes(md3.Md3Frame);
        for (0..3) |i| {
            const a = num(r, whole, 100);
            const b = num(r, whole, 100);
            fr.bounds[0][i] = @min(a, b);
            fr.bounds[1][i] = @max(a, b);
            fr.localOrigin[i] = num(r, whole, 20);
        }
        fr.radius = @abs(num(r, whole, 160));
        put(md3.Md3Frame, buf, ofs_frames + f * @sizeOf(md3.Md3Frame), fr);
    }

    for (0..surfaces) |s| {
        var sf = std.mem.zeroes(md3.Md3Surface);
        sf.ident = md3.SF_MD3;
        @memcpy(sf.name[0..surface_names[names[s]].len], surface_names[names[s]]);
        sf.numFrames = cast(i32, frames);
        sf.numShaders = cast(i32, shader_counts[s]);
        sf.ofsShaders = cast(i32, shader_offs[s]);
        sf.ofsEnd = cast(i32, ends[s]);
        put(md3.Md3Surface, buf, surf_offs[s], sf);
        for (0..shader_counts[s]) |k| {
            var sh = std.mem.zeroes(md3.Md3Shader);
            sh.shaderIndex = r.intRangeLessThan(c_int, 0, num_shaders_total);
            put(md3.Md3Shader, buf, surf_offs[s] + shader_offs[s] + k * @sizeOf(md3.Md3Shader), sh);
        }
    }
    return buf;
}

const Scene = struct {
    levels: [md3.MD3_MAX_LODS][]align(4) u8 = undefined,
    num_lods: usize = 0,
    frames: c_int = 0,
    num_skins: c_int = 1,
    /// Whole numbers in a small range, so that edges (a fog's, the eye's
    /// plane) are met exactly.
    whole: bool = false,
    eye: [3]f32 = .{ 0, 0, 0 },

    fn deinit(s: *Scene) void {
        for (s.levels[0..s.num_lods]) |l| gpa.free(l);
    }
};

const num_shaders = 12;

fn pick(r: std.Random, comptime T: type, items: []const T) T {
    return items[r.uintLessThan(usize, items.len)];
}

/// A number in [-scale/2, scale/2), whole if `whole`.
fn num(r: std.Random, whole: bool, scale: f32) f32 {
    const x = (r.float(f32) - 0.5) * scale;
    return if (whole) @round(x) else x;
}

fn vec(r: std.Random, scale: f32) [3]f32 {
    return .{ (r.float(f32) - 0.5) * scale, (r.float(f32) - 0.5) * scale, (r.float(f32) - 0.5) * scale };
}

fn wvec(r: std.Random, whole: bool, scale: f32) [3]f32 {
    return .{ num(r, whole, scale), num(r, whole, scale), num(r, whole, scale) };
}

/// Sets a scene up on both sides. `wild` allows views, cvars and fogs that
/// tr_mesh.c gives no defined answer for.
fn makeScene(r: std.Random, wild: bool) !Scene {
    var sc: Scene = .{ .whole = r.boolean() };
    errdefer sc.deinit();

    var opaque_: [num_shaders]c_int = undefined;
    var isdefault: [num_shaders]c_int = undefined;
    for (&opaque_, &isdefault) |*o, *d| {
        o.* = @intFromBool(r.uintLessThan(u8, 3) != 0);
        d.* = @intFromBool(r.uintLessThan(u8, 5) == 0);
    }
    isdefault[0] = 1;
    x_shaders_(num_shaders, &opaque_, &isdefault);

    // skins
    sc.num_skins = r.intRangeAtMost(c_int, 1, 7);
    x_num_skins(sc.num_skins);
    var h: c_int = 1;
    while (h < sc.num_skins) : (h += 1) {
        var names: [6][*:0]const u8 = undefined;
        var shaders: [6]c_int = undefined;
        const n = r.uintAtMost(usize, 6);
        for (0..n) |j| {
            names[j] = surface_names[r.uintLessThan(usize, surface_names.len)].ptr;
            shaders[j] = r.intRangeLessThan(c_int, 0, num_shaders);
        }
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "skin{d}", .{h}, 0);
        x_skin(h, name.ptr, cast(c_int, n), &names, &shaders);
    }

    // the model: every level has at least lod 0's frames, as the loader
    // makes sure
    sc.num_lods = r.intRangeAtMost(usize, 1, md3.MD3_MAX_LODS);
    const frames = r.intRangeAtMost(usize, 1, 6);
    sc.frames = cast(c_int, frames);
    var ptrs: [md3.MD3_MAX_LODS]*md3.Md3Header = undefined;
    for (0..sc.num_lods) |k| {
        const surfaces = r.uintAtMost(usize, 5);
        var counts: [8]usize = undefined;
        var names: [8]usize = undefined;
        for (0..surfaces) |s| {
            counts[s] = r.uintAtMost(usize, 4);
            names[s] = r.uintLessThan(usize, surface_names.len);
        }
        const f = if (k == 0) frames else frames + r.uintAtMost(usize, 2);
        sc.levels[k] = try makeLevel(r, sc.whole, f, num_shaders, surfaces, counts[0..surfaces], names[0..surfaces]);
        sc.num_lods = k + 1;
        ptrs[k] = @ptrCast(sc.levels[k].ptr);
    }
    x_model_("models/test.md3", cast(c_int, sc.num_lods), &ptrs);

    // the view: a perspective projection as R_SetupProjection makes, its
    // depth row giving w = the distance in front
    var axis0 = vec(r, 2);
    if (sc.whole) {
        axis0 = .{ 0, 0, 0 };
        axis0[r.uintLessThan(usize, 3)] = if (r.boolean()) 1 else -1;
    }
    const len = @sqrt(axis0[0] * axis0[0] + axis0[1] * axis0[1] + axis0[2] * axis0[2]);
    if (0.01 < len) {
        for (&axis0) |*a| a.* /= len;
    } else axis0 = .{ 1, 0, 0 };
    var proj: [16]f32 = @splat(0);
    proj[0] = 0.5 + r.float(f32) * 2;
    proj[5] = 0.5 + r.float(f32) * 2;
    proj[8] = (r.float(f32) - 0.5) * 0.2;
    proj[9] = (r.float(f32) - 0.5) * 0.2;
    proj[10] = -1.0;
    proj[11] = -1.0;
    proj[14] = -8.0;
    if (r.boolean()) {
        proj[12] = (r.float(f32) - 0.5) * 4;
        proj[13] = (r.float(f32) - 0.5) * 4;
    }
    if (wild) for (&proj) |*p| {
        if (r.uintLessThan(u8, 4) == 0) p.* = pick(r, f32, &.{ 0, -0.0, 1e30, -1e30, std.math.inf(f32), std.math.nan(f32), (r.float(f32) - 0.5) * 10 });
    };
    const origin = wvec(r, sc.whole, 400);
    sc.eye = origin;
    x_view(&axis0, &origin, &proj, @intFromBool(r.uintLessThan(u8, 4) == 0), pick(r, c_int, &.{ 0, 0, 0, 1, 4 }));

    // fogs around the origin, so some take the model
    var fog_bounds: [6 * 6]f32 = undefined;
    const fogs = r.intRangeAtMost(c_int, if (wild) -1 else 0, 6);
    for (0..6) |i| {
        const c = wvec(r, sc.whole, 300);
        for (0..3) |j| {
            const e = @abs(num(r, sc.whole, 400));
            fog_bounds[6 * i + j] = c[j] - e;
            fog_bounds[6 * i + 3 + j] = c[j] + e;
        }
    }
    x_fogs_(fogs, &fog_bounds);

    const lodscale = if (wild) pick(r, f32, &.{ std.math.nan(f32), std.math.inf(f32), -1e30, 1e30, 3 }) else pick(r, f32, &.{ 0, 1, 5, 30, -2, r.float(f32) * 10 });
    const lodbias = if (wild) pick(r, c_int, &.{ std.math.maxInt(c_int), std.math.minInt(c_int), 1 }) else r.intRangeAtMost(c_int, -2, 3);
    x_cvars(lodscale, lodbias, r.intRangeAtMost(c_int, 0, 3), r.int(c_uint));
    return sc;
}

fn makeEntity(r: std.Random, sc: *const Scene, negative_skins: bool) mesh.RefEntity {
    var e = std.mem.zeroes(mesh.RefEntity);
    const flags = [_]c_int{ 2, 8, 64, 256, 512, 1, 4 };
    for (flags) |f| {
        if (r.uintLessThan(u8, 3) == 0) e.renderfx |= f;
    }
    const n = sc.frames;
    const frame_choices = [_]c_int{ 0, 1, n - 1, n, n + 1, -1, -n, 2 * n + 1, std.math.maxInt(c_int), std.math.minInt(c_int) };
    e.frame = if (r.boolean()) r.intRangeLessThan(c_int, 0, n) else pick(r, c_int, &frame_choices);
    e.oldframe = switch (r.uintLessThan(u8, 3)) {
        0 => e.frame,
        1 => r.intRangeLessThan(c_int, 0, n),
        else => pick(r, c_int, &frame_choices),
    };
    e.nonNormalizedAxes = @intFromBool(r.uintLessThan(u8, 4) == 0);
    e.origin = wvec(r, sc.whole, 600);
    // sometimes level with the eye
    if (sc.whole and r.uintLessThan(u8, 4) == 0) e.origin = sc.eye;
    e.skinNum = if (negative_skins) r.intRangeAtMost(c_int, -9, -1) else pick(r, c_int, &.{ 0, 0, 1, 2, 3, 7, 1000, std.math.maxInt(c_int) });
    e.customSkin = if (r.uintLessThan(u8, 3) == 0) pick(r, c_int, &.{ -1, 0, sc.num_skins, sc.num_skins + 3, r.intRangeLessThan(c_int, 0, sc.num_skins) }) else 0;
    e.customShader = if (r.uintLessThan(u8, 6) == 0) pick(r, c_int, &.{ 1, 5, num_shaders - 1, num_shaders, -3, 1000 }) else 0;
    return e;
}

fn cases() usize {
    const v = std.c.getenv("MESH_CASES") orelse return 4000;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch 4000;
}

/// R_ComputeLOD reads the frame unchecked (R_AddMD3Surfaces checks it
/// first): the entity with frames R_AddMD3Surfaces would leave.
fn validFrames(e: *const mesh.RefEntity, n: c_int) mesh.RefEntity {
    var v = e.*;
    if (n <= v.frame or v.frame < 0 or n <= v.oldframe or v.oldframe < 0) {
        v.frame = 0;
        v.oldframe = 0;
    }
    return v;
}

/// Adds the entity on both sides; the two logs must match.
fn compare(e: *const mesh.RefEntity, n_frames: c_int) ![]u8 {
    const c = try gpa.dupe(u8, std.mem.span(x_run(1, e)));
    errdefer gpa.free(c);
    const z = std.mem.span(x_run(0, e));
    try testing.expectEqualStrings(c, z);
    const v = validFrames(e, n_frames);
    try testing.expectEqual(x_lod(1, &v), x_lod(0, &v));
    return c;
}

test "generated scenes add the same surfaces as tr_mesh.c" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const Seen = struct { level_with_eye: usize = 0, draws: usize = 0, lit: usize = 0, fogged: usize = 0, warned: usize = 0, deeper: usize = 0, sphere_out: usize = 0, box: usize = 0, shadows: usize = 0, frames_fixed: usize = 0, skins: usize = 0 };
    var seen: Seen = .{};
    const n = cases();
    for (0..n / 8) |i| {
        var sc = try makeScene(r, false);
        defer sc.deinit();
        for (0..8) |_| {
            const e = makeEntity(r, &sc, false);
            errdefer std.debug.print("scene {d}\n", .{i});
            const log = try compare(&e, sc.frames);
            defer gpa.free(log);
            const has = struct {
                fn f(l: []const u8, s: []const u8) bool {
                    return std.mem.indexOf(u8, l, s) != null;
                }
            }.f;
            if (std.mem.eql(f32, &e.origin, &sc.eye) and 2 <= sc.num_lods) seen.level_with_eye += 1;
            if (has(log, "drawsurf")) seen.draws += 1;
            if (has(log, "lighting")) seen.lit += 1;
            if (has(log, "dlight 0\n") and !has(log, "fog 0 dlight")) seen.fogged += 1;
            if (has(log, "WARNING")) seen.warned += 1;
            if (has(log, "drawsurf lod 1") or has(log, "drawsurf lod 2")) seen.deeper += 1;
            if (has(log, "counts 0 0 1")) seen.sphere_out += 1;
            if (has(log, "box")) seen.box += 1;
            if (has(log, "shadow fog")) seen.shadows += 1;
            if (has(log, "no such frame")) seen.frames_fixed += 1;
            if (has(log, "skin by handle")) seen.skins += 1;
            try testing.expect(!has(log, "OUTSIDE"));
        }
    }
    std.debug.print("mesh: {d} entities: {any}\n", .{ n / 8 * 8, seen });
    inline for (@typeInfo(Seen).@"struct".field_names) |name| try testing.expect(0 < @field(seen, name));
}

test "a skin number below 0 counts from the end of the surface's shaders" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    var checked: usize = 0;
    for (0..300) |_| {
        var sc = try makeScene(r, false);
        defer sc.deinit();
        var e = makeEntity(r, &sc, true);
        e.customShader = 0;
        e.customSkin = 0;
        e.renderfx &= ~@as(c_int, 2); // not third person: every surface is drawn
        const z = try gpa.dupe(u8, std.mem.span(x_run(0, &e)));
        defer gpa.free(z);
        // The same as the skin number plus a multiple of every count of
        // shaders (1 to 4): 12 does.
        var e2 = e;
        e2.skinNum = e.skinNum + 12 * 1000;
        try testing.expectEqualStrings(z, std.mem.span(x_run(1, &e2)));
        if (std.mem.indexOf(u8, z, "drawsurf") != null) checked += 1;
    }
    try testing.expect(50 < checked);
}

test "views, cvars and entities with no defined answer do not crash" {
    var prng: std.Random.DefaultPrng = .init(13);
    const r = prng.random();
    for (0..cases() / 4) |_| {
        var sc = try makeScene(r, true);
        defer sc.deinit();
        for (0..4) |_| {
            const e = makeEntity(r, &sc, r.boolean());
            const z = std.mem.span(x_run(0, &e));
            try testing.expect(std.mem.indexOf(u8, z, "OUTSIDE") == null);
            const v = validFrames(&e, sc.frames);
            const lod = x_lod(0, &v);
            try testing.expect(0 <= lod and lod < sc.num_lods);
        }
    }
}

test "levels of detail as tr_mesh.c picks them, near and far" {
    var prng: std.Random.DefaultPrng = .init(17);
    const r = prng.random();
    var by_lod: [md3.MD3_MAX_LODS]usize = @splat(0);
    for (0..200) |_| {
        var sc = try makeScene(r, false);
        defer sc.deinit();
        if (sc.num_lods < 2) continue;
        // (a bias would mostly pin the level to one end)
        x_lodbias(0);
        var axis: [3]f32 = undefined;
        x_view_axis(&axis);
        for (0..100) |_| {
            var e = makeEntity(r, &sc, false);
            e = validFrames(&e, sc.frames);
            // along the view, from just in front to far away
            const d = @exp(r.float(f32) * 9) - 1;
            for (0..3) |j| e.origin[j] = sc.eye[j] + axis[j] * d + num(r, false, 20);
            const lod = x_lod(1, &e);
            try testing.expectEqual(lod, x_lod(0, &e));
            by_lod[cast(usize, lod)] += 1;
        }
    }
    std.debug.print("mesh lods: {any}\n", .{by_lod});
    for (by_lod) |n| try testing.expect(100 < n);
}

test "a skin is read no further than skin_t holds" {
    var prng: std.Random.DefaultPrng = .init(19);
    const r = prng.random();
    var looked: usize = 0;
    for (0..200) |_| {
        var sc = try makeScene(r, false);
        defer sc.deinit();
        if (sc.num_skins < 2) continue;
        var e = makeEntity(r, &sc, false);
        e.customShader = 0;
        e.customSkin = 1;
        // Past skin_t's 32 slots is other memory.
        x_skin_claims(1, 1000);
        const z = std.mem.span(x_run(0, &e));
        if (std.mem.indexOf(u8, z, "skin by handle 1") != null) looked += 1;
    }
    try testing.expect(20 < looked);
}
