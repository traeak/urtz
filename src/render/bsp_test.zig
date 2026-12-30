//! Differential test: the renderer's world map loader (bsp.zig, with
//! curve.zig and stitch.zig) against
//! code/renderer/tr_bsp.c (test/r_bsp_ref.c), over stubs of the rest of the
//! renderer that log what each asks of it.
//!
//! Generated maps (faces, patches in strips that share edges so they are
//! stitched, triangle soups, flares, fogs, lightmaps, visibility, a light
//! grid, worldspawn keys) load both ways under varied settings (overbright
//! shifts up and down, vertex light, r_lightmap 2, fullbright, single
//! shader, shared visibility, subdivision): the worlds must match, pointers
//! as indexes, and so must the logs (shaders found, images and their
//! pixels, models, remaps, messages), the inline models and the entity
//! tokens.  Maps tr_bsp.c refused must be refused with its message.
//! Damaged maps, which tr_bsp.c read and wrote out of bounds, go through
//! the Zig loader alone: each one it accepts must pass an invariant check
//! of everything the renderer follows.
//!
//! BSP_CORPUS=dir also loads every .bsp in dir/*.pk3 both ways.
const std = @import("std");
const cast = @import("cast").cast;
const bsp = @import("bsp");
const pk3 = @import("pk3");
const r = @import("bsp.zig");
const light_pages = @import("light_pages.zig");
const c_ = @import("renderer_c");

const testing = std.testing;
const gpa = testing.allocator;

extern fn r_settings(map_over_bright_bits: c_int, over_bright_bits: c_int, vertex_light: c_int, lightmap: c_int, fullbright: c_int, single_shader: c_int, subdivisions: f32, max_models: c_int) void;
extern fn r_permedia2(on: c_int) void;
extern fn r_merge(largest: c_int) void;
extern fn r_lightmap_pixels(i: c_int) ?[*]const light_pages.Pixel;
extern fn r_num_lightmaps() c_int;
extern fn r_lightfrom_pixels(i: c_int) ?[*]const light_pages.Pixel;
extern fn r_relief_on(on: c_int) void;
extern fn r_loaded_already(on: c_int) void;
extern fn r_set_vis(vis: ?[*]const u8) void;
extern fn r_reset() void;
extern fn r_try_load(ref: c_int, name: [*:0]const u8, data: ?[*]const u8, len: c_int) c_int;
extern fn r_error() [*:0]const u8;
extern fn r_log() [*:0]const u8;
extern fn r_files_out() c_int;
extern fn r_hunk_reset() void;
extern fn r_hunk_down(on: c_int) void;
extern fn r_tr_world() ?*const anyopaque;
extern fn r_compare() ?[*:0]const u8;
extern fn r_compare_models(half: c_int) ?[*:0]const u8;
extern fn r_num_models() c_int;
extern fn r_compare_tokens() ?[*:0]const u8;
extern const r_layout: [70]c_int;
extern const r_layout_len: c_int;

const w = &r.s_worldData;

test "layout of tr_local.h" {
    const W = r.World;
    const want = [_]usize{
        @sizeOf(W),                             @offsetOf(W, "dataSize"),              @offsetOf(W, "shaders"),                @offsetOf(W, "bmodels"),
        @offsetOf(W, "planes"),                 @offsetOf(W, "nodes"),                 @offsetOf(W, "surfaces"),               @offsetOf(W, "marksurfaces"),
        @offsetOf(W, "fogs"),                   @offsetOf(W, "lightGridOrigin"),       @offsetOf(W, "lightGridBounds"),        @offsetOf(W, "lightGridData"),
        @offsetOf(W, "numClusters"),            @offsetOf(W, "vis"),                   @offsetOf(W, "novis"),                  @offsetOf(W, "entityParsePoint"),
        @sizeOf(r.Node),                        @offsetOf(r.Node, "parent"),           @offsetOf(r.Node, "plane"),             @offsetOf(r.Node, "children"),
        @offsetOf(r.Node, "cluster"),           @offsetOf(r.Node, "firstmarksurface"), @offsetOf(r.Node, "nummarksurfaces"),   @sizeOf(r.Surface),
        @offsetOf(r.Surface, "shader"),         @offsetOf(r.Surface, "fogIndex"),      @offsetOf(r.Surface, "data"),           @sizeOf(r.BModel),
        @offsetOf(r.BModel, "firstSurface"),    @offsetOf(r.BModel, "numSurfaces"),    @sizeOf(r.Fog),                         @offsetOf(r.Fog, "colorInt"),
        @offsetOf(r.Fog, "parms"),              @offsetOf(r.Fog, "hasSurface"),        @offsetOf(r.Fog, "surface"),            @sizeOf(r.SurfaceFace),
        @offsetOf(r.SurfaceFace, "plane"),      @offsetOf(r.SurfaceFace, "numPoints"), @offsetOf(r.SurfaceFace, "ofsIndices"), @offsetOf(r.SurfaceFace, "points"),
        @sizeOf(r.Triangles),                   @offsetOf(r.Triangles, "bounds"),      @offsetOf(r.Triangles, "numIndexes"),   @offsetOf(r.Triangles, "indexes"),
        @offsetOf(r.Triangles, "numVerts"),     @offsetOf(r.Triangles, "verts"),       @sizeOf(r.Flare),                       @offsetOf(r.Flare, "color"),
        @sizeOf(r.GridMesh),                    @offsetOf(r.GridMesh, "lodOrigin"),    @offsetOf(r.GridMesh, "lodRadius"),     @offsetOf(r.GridMesh, "width"),
        @offsetOf(r.GridMesh, "widthLodError"), @offsetOf(r.GridMesh, "verts"),        @sizeOf(r.Plane),                       @sizeOf(r.DrawVert),
        @sizeOf(bsp.Shader),
    };
    const consts = [_]c_int{ r.SF.skip, r.SF.face, r.SF.grid, r.SF.triangles, r.SF.flare, -4, -3, 64, 32, 65, 256, 0x80, 46 };
    try testing.expectEqual(@as(c_int, want.len + consts.len), r_layout_len);
    for (want, r_layout[0..want.len], 0..) |a, c, i| {
        errdefer std.debug.print("layout entry {d}\n", .{i});
        try testing.expectEqual(a, cast(usize, c));
    }
    for (consts, r_layout[want.len..], 0..) |a, c, i| {
        errdefer std.debug.print("constant {d}\n", .{i});
        try testing.expectEqual(a, c);
    }
}

// ---- a map generator ----------------------------------------------------------

const Gen = struct {
    r: std.Random,
    thin_pair: bool = false,
    shaders: std.ArrayList(bsp.Shader) = .empty,
    planes: std.ArrayList(bsp.Plane) = .empty,
    nodes: std.ArrayList(bsp.Node) = .empty,
    leafs: std.ArrayList(bsp.Leaf) = .empty,
    leaf_surfaces: std.ArrayList(i32) = .empty,
    models: std.ArrayList(bsp.Model) = .empty,
    brushes: std.ArrayList(bsp.Brush) = .empty,
    sides: std.ArrayList(bsp.BrushSide) = .empty,
    verts: std.ArrayList(bsp.DrawVert) = .empty,
    indexes: std.ArrayList(i32) = .empty,
    fogs: std.ArrayList(bsp.Fog) = .empty,
    surfaces: std.ArrayList(bsp.Surface) = .empty,
    lightmaps: std.ArrayList(u8) = .empty,
    grid: std.ArrayList(u8) = .empty,
    vis: std.ArrayList(u8) = .empty,
    entities: std.ArrayList(u8) = .empty,
    num_lightmaps: i32 = 0,
    world: [2][3]f32 = .{ .{ -1024, -1024, -1024 }, .{ 1024, 1024, 1024 } },

    fn deinit(g: *Gen) void {
        inline for (.{ "shaders", "planes", "nodes", "leafs", "leaf_surfaces", "models", "brushes", "sides", "verts", "indexes", "fogs", "surfaces", "lightmaps", "grid", "vis", "entities" }) |f| @field(g, f).deinit(gpa);
    }

    fn plane(g: *Gen, normal: [3]f32, dist: f32) !i32 {
        try g.planes.append(gpa, .{ .normal = normal, .dist = dist });
        return cast(i32, g.planes.items.len - 1);
    }

    fn shader(g: *Gen) i32 {
        return g.r.intRangeLessThan(i32, 0, cast(i32, g.shaders.items.len));
    }

    fn vert(g: *Gen, xyz: [3]f32) bsp.DrawVert {
        const rr = g.r;
        return .{
            .xyz = xyz,
            .st = .{ rr.float(f32) * 4, rr.float(f32) * 4 },
            .lightmap = .{ rr.float(f32), rr.float(f32) },
            .normal = .{ rr.float(f32) - 0.5, rr.float(f32) - 0.5, rr.float(f32) },
            .color = .{ rr.int(u8), rr.int(u8), rr.int(u8), rr.int(u8) },
        };
    }

    fn point(g: *Gen) [3]f32 {
        return .{ (g.r.float(f32) * 2 - 1) * 900, (g.r.float(f32) * 2 - 1) * 900, (g.r.float(f32) * 2 - 1) * 900 };
    }

    fn surfaceBase(g: *Gen, t: bsp.SurfaceType) bsp.Surface {
        const rr = g.r;
        var s = std.mem.zeroes(bsp.Surface);
        s.surface_type = t;
        s.shader_num = g.shader();
        s.fog_num = rr.intRangeLessThan(i32, -1, cast(i32, g.fogs.items.len));
        s.lightmap_num = rr.intRangeAtMost(i32, -3, g.num_lightmaps + 1);
        s.lightmap_origin = g.point();
        for (&s.lightmap_vecs) |*v| v.* = .{ rr.float(f32) - 0.5, rr.float(f32) - 0.5, rr.float(f32) - 0.5 };
        if (rr.boolean()) s.lightmap_vecs[2] = .{ 0, 0, 1 };
        return s;
    }

    /// A convex face of n points, a fan of triangles.
    fn face(g: *Gen, n: usize) !void {
        var s = g.surfaceBase(.planar);
        s.first_vert = cast(i32, g.verts.items.len);
        s.num_verts = cast(i32, n);
        const c = g.point();
        for (0..n) |k| {
            const a = cast(f32, k) / cast(f32, n) * 6.2831855;
            try g.verts.append(gpa, g.vert(.{ c[0] + @cos(a) * 64, c[1] + @sin(a) * 64, c[2] }));
        }
        s.first_index = cast(i32, g.indexes.items.len);
        // (indexes only among the first 64 points: tr_bsp.c keeps 64)
        const used = @min(n, 64);
        for (1..used - 1) |k| try g.indexes.appendSlice(gpa, &.{ 0, cast(i32, k), cast(i32, k + 1) });
        s.num_indexes = cast(i32, g.indexes.items.len) - s.first_index;
        try g.surfaces.append(gpa, s);
    }

    /// A strip of patches in one LoD group, each sharing its first column
    /// with the one before, curved differently so their subdivisions differ.
    fn patchStrip(g: *Gen) !void {
        const rr = g.r;
        const count = rr.intRangeAtMost(usize, 1, 4);
        const h: usize = ([_]usize{ 3, 5, 7 })[rr.uintLessThan(usize, 3)];
        const origin = g.point();
        var lod: [2][3]f32 = .{ origin, origin };
        lod[1][0] += 300;
        lod[1][1] += 300;
        var prev: ?[]bsp.DrawVert = null;
        defer if (prev) |p| gpa.free(p);
        var x0: f32 = origin[0];
        for (0..count) |_| {
            const wdt: usize = ([_]usize{ 3, 5, 7, 9 })[rr.uintLessThan(usize, 4)];
            const pts = try gpa.alloc(bsp.DrawVert, wdt * h);
            const bump = rr.float(f32) * 200;
            for (0..h) |y| for (0..wdt) |x| {
                const fx: f32 = cast(f32, x);
                const fy: f32 = cast(f32, y);
                const z = origin[2] + if (x % 2 == 1 or y % 2 == 1) bump * rr.float(f32) else 0;
                pts[y * wdt + x] = g.vert(.{ x0 + fx * 32, origin[1] + fy * 32, z });
            };
            // The shared edge: this patch's first column is the last one's last.
            if (prev) |p| {
                const pw = p.len / h;
                for (0..h) |y| pts[y * wdt] = p[y * pw + pw - 1];
            }
            var s = g.surfaceBase(.patch);
            s.first_vert = cast(i32, g.verts.items.len);
            s.num_verts = cast(i32, wdt * h);
            s.patch_width = cast(i32, wdt);
            s.patch_height = cast(i32, h);
            s.lightmap_vecs[0] = lod[0];
            s.lightmap_vecs[1] = lod[1];
            try g.verts.appendSlice(gpa, pts);
            try g.surfaces.append(gpa, s);
            x0 += cast(f32, wdt - 1) * 32;
            if (prev) |p| gpa.free(p);
            prev = pts;
        }
    }

    /// Patches cut from one sheet of control points, so neighbours share
    /// whole edges along both rows and columns, each stored turned and
    /// reversed at random and added in shuffled order; some in another LoD
    /// group. The sheet's steps are sometimes 0 (repeated points), or
    /// exactly 0.1f or 0.01f from 0, where comparing the difference in
    /// float rather than double changes which points count as the same.
    fn patchCluster(g: *Gen) !void {
        const rr = g.r;
        const cols = rr.intRangeAtMost(usize, 1, 3);
        const rows = rr.intRangeAtMost(usize, 1, 3);
        var cw: [3]usize = undefined;
        var rh: [3]usize = undefined;
        var sw: usize = 1;
        var sh: usize = 1;
        for (cw[0..cols]) |*c| {
            c.* = 2 * rr.intRangeAtMost(usize, 1, 3) + 1;
            sw += c.* - 1;
        }
        for (rh[0..rows]) |*c| {
            c.* = 2 * rr.intRangeAtMost(usize, 1, 3) + 1;
            sh += c.* - 1;
        }
        const tricky = rr.boolean();
        const origin: [3]f32 = if (tricky) .{ 0, 0, 0 } else g.point();
        const steps = [_]f32{ 0, 0.1, 0.01, -0.1, 0.05, 32, 16 };
        const step = struct {
            fn f(rnd: std.Random, t: bool) f32 {
                if (t and rnd.uintLessThan(u8, 3) == 0) return steps[rnd.uintLessThan(usize, steps.len)];
                return 32;
            }
        }.f;
        var xs: [32]f32 = undefined;
        var ys: [32]f32 = undefined;
        xs[0] = origin[0];
        ys[0] = origin[1];
        for (1..sw) |i| xs[i] = xs[i - 1] + step(rr, tricky);
        for (1..sh) |i| ys[i] = ys[i - 1] + step(rr, tricky);
        const bump = rr.float(f32) * 200;
        const sheet = try gpa.alloc([3]f32, sw * sh);
        defer gpa.free(sheet);
        for (0..sh) |y| for (0..sw) |x| {
            var z = origin[2];
            if (x % 2 == 1 or y % 2 == 1) z += if (tricky and rr.uintLessThan(u8, 4) == 0) steps[rr.uintLessThan(usize, steps.len)] else bump * rr.float(f32);
            sheet[y * sw + x] = .{ xs[x], ys[y], z };
        };
        var lod: [2][3]f32 = .{ origin, origin };
        lod[1][0] += 400;
        const first = g.surfaces.items.len;
        var y0: usize = 0;
        for (rh[0..rows]) |h| {
            var x0: usize = 0;
            for (cw[0..cols]) |cwid| {
                const turn = rr.boolean();
                const flip_x = rr.boolean();
                const flip_y = rr.boolean();
                const pw = if (turn) h else cwid;
                const ph = if (turn) cwid else h;
                var s = g.surfaceBase(.patch);
                s.first_vert = cast(i32, g.verts.items.len);
                s.num_verts = cast(i32, pw * ph);
                s.patch_width = cast(i32, pw);
                s.patch_height = cast(i32, ph);
                s.lightmap_vecs[0] = lod[0];
                s.lightmap_vecs[1] = lod[1];
                // another group: another origin, or the same origin and
                // another radius
                switch (rr.uintLessThan(u8, 10)) {
                    0 => s.lightmap_vecs[1][2] += 1,
                    1 => {
                        s.lightmap_vecs[0][2] -= 1;
                        s.lightmap_vecs[1][2] += 1;
                    },
                    else => {},
                }
                for (0..ph) |j| for (0..pw) |i| {
                    var u = if (turn) j else i;
                    var v = if (turn) i else j;
                    if (flip_x) u = cwid - 1 - u;
                    if (flip_y) v = h - 1 - v;
                    try g.verts.append(gpa, g.vert(sheet[(y0 + v) * sw + x0 + u]));
                };
                try g.surfaces.append(gpa, s);
                x0 += cwid - 1;
            }
            y0 += h - 1;
        }
        rr.shuffle(bsp.Surface, g.surfaces.items[first..]);
    }

    /// Two patches in one group sharing an edge whose ends are exactly
    /// 0.01f apart in x: a flat one 0.01f wide, which subdivides to its
    /// four corners, and a bent one that keeps a vertex between them.
    /// Stitching takes points less than 0.01 apart (in double) as one and
    /// inserts nothing there; in float, 0.01f is not below 0.01f.
    fn thinPair(g: *Gen) !void {
        const xs = [3]f32{ 0, 0.005, 0.01 };
        for (0..2) |n| {
            var s = g.surfaceBase(.patch);
            s.first_vert = cast(i32, g.verts.items.len);
            s.num_verts = 9;
            s.patch_width = 3;
            s.patch_height = 3;
            s.lightmap_vecs[0] = .{ -100, -100, -100 };
            s.lightmap_vecs[1] = .{ 100, 100, 100 };
            for (0..3) |y| for (0..3) |x| {
                const z: f32 = if (n == 1 and x == 1 and y == 1) 4 else 0;
                try g.verts.append(gpa, g.vert(.{ xs[x], cast(f32, y) * 16, z }));
            };
            try g.surfaces.append(gpa, s);
        }
    }

    fn triangleSoup(g: *Gen) !void {
        const rr = g.r;
        var s = g.surfaceBase(.triangle_soup);
        const n = rr.intRangeAtMost(usize, 3, 20);
        s.first_vert = cast(i32, g.verts.items.len);
        s.num_verts = cast(i32, n);
        for (0..n) |_| try g.verts.append(gpa, g.vert(g.point()));
        s.first_index = cast(i32, g.indexes.items.len);
        for (0..3 * rr.intRangeAtMost(usize, 1, 10)) |_| try g.indexes.append(gpa, rr.intRangeLessThan(i32, 0, cast(i32, n)));
        s.num_indexes = cast(i32, g.indexes.items.len) - s.first_index;
        try g.surfaces.append(gpa, s);
    }

    /// An axial box brush for a fog, its sides in -x, +x, -y, +y, -z, +z order.
    fn fogBrush(g: *Gen) !i32 {
        const c = g.point();
        const first: i32 = cast(i32, g.sides.items.len);
        for (0..3) |axis| {
            var n: [3]f32 = .{ 0, 0, 0 };
            n[axis] = -1;
            try g.sides.append(gpa, .{ .plane_num = try g.plane(n, -(c[axis] - 100)), .shader_num = 0 });
            n[axis] = 1;
            try g.sides.append(gpa, .{ .plane_num = try g.plane(n, c[axis] + 100), .shader_num = 0 });
        }
        try g.brushes.append(gpa, .{ .first_side = first, .num_sides = 6, .shader_num = 0 });
        return cast(i32, g.brushes.items.len - 1);
    }

    /// The node tree: node or -1 - leaf.
    fn tree(g: *Gen, depth: u32) !i32 {
        const rr = g.r;
        if (depth == 0 or rr.uintLessThan(u8, 5) == 0) {
            var leaf = std.mem.zeroes(bsp.Leaf);
            leaf.cluster = if (rr.uintLessThan(u8, 8) == 0) -1 else cast(i32, g.leafs.items.len);
            leaf.area = if (leaf.cluster == -1) -1 else rr.intRangeLessThan(i32, 0, 4);
            for (0..3) |j| {
                leaf.mins[j] = rr.intRangeAtMost(i32, -1024, 0);
                leaf.maxs[j] = rr.intRangeAtMost(i32, 0, 1024);
            }
            leaf.first_leaf_surface = cast(i32, g.leaf_surfaces.items.len);
            for (0..g.surfaces.items.len) |i| if (rr.uintLessThan(u8, 3) == 0) try g.leaf_surfaces.append(gpa, cast(i32, i));
            leaf.num_leaf_surfaces = cast(i32, g.leaf_surfaces.items.len) - leaf.first_leaf_surface;
            try g.leafs.append(gpa, leaf);
            return -cast(i32, g.leafs.items.len);
        }
        const at = g.nodes.items.len;
        try g.nodes.append(gpa, std.mem.zeroes(bsp.Node));
        var n: [3]f32 = .{ 0, 0, 0 };
        n[rr.uintLessThan(usize, 3)] = 1;
        g.nodes.items[at].plane_num = try g.plane(n, @round((rr.float(f32) * 2 - 1) * 500));
        for (0..3) |j| {
            g.nodes.items[at].mins[j] = rr.intRangeAtMost(i32, -2048, 0);
            g.nodes.items[at].maxs[j] = rr.intRangeAtMost(i32, 0, 2048);
        }
        const c0 = try g.tree(depth - 1);
        const c1 = try g.tree(depth - 1);
        g.nodes.items[at].children = .{ c0, c1 };
        return cast(i32, at);
    }

    fn generate(g: *Gen) !void {
        const rr = g.r;
        const kinds = [_][]const u8{ "textures/t/{d}", "textures/sky/{d}", "textures/missing/{d}", "textures/a/very/long/path/that/goes/on/for/quite/a/while/{d}_x" };
        for (0..rr.intRangeAtMost(usize, 1, 8)) |i| {
            var s = std.mem.zeroes(bsp.Shader);
            const k = if (i == 0) 0 else rr.uintLessThan(usize, kinds.len);
            inline for (kinds, 0..) |fmt, kk| {
                if (k == kk) _ = std.fmt.bufPrint(&s.shader, fmt, .{i}) catch {};
            }
            // A name of the longest length, now and then (an unterminated
            // one ran R_FindShader's copy past MAX_QPATH: see the damaged maps).
            if (k == 3 and rr.boolean()) @memset(s.shader[50..63], 'z');
            s.surface_flags = if (rr.uintLessThan(u8, 4) == 0) 0x80 else rr.int(i32) & 0x7f;
            s.content_flags = 1;
            try g.shaders.append(gpa, s);
        }
        // (in a third of the maps: they are most of the work)
        g.num_lightmaps = if (rr.uintLessThan(u8, 3) == 0) rr.intRangeAtMost(i32, 1, 3) else 0;
        for (0..cast(usize, g.num_lightmaps * 128 * 128 * 3)) |_| try g.lightmaps.append(gpa, rr.int(u8));

        for (0..rr.uintLessThan(usize, 4)) |i| {
            var f = std.mem.zeroes(bsp.Fog);
            _ = std.fmt.bufPrint(&f.shader, "textures/fog/{d}", .{i}) catch {};
            f.brush_num = try g.fogBrush();
            f.visible_side = rr.intRangeAtMost(i32, -1, 5);
            try g.fogs.append(gpa, f);
        }

        if (g.thin_pair) try g.thinPair();
        const n = rr.intRangeAtMost(usize, 1, 24);
        while (g.surfaces.items.len < n) {
            switch (rr.uintLessThan(u8, 10)) {
                0...3 => try g.face(rr.intRangeAtMost(usize, 3, 10)),
                4 => try g.face(if (rr.boolean()) 65 else 70),
                5 => try g.patchStrip(),
                6 => try g.patchCluster(),
                7...8 => try g.triangleSoup(),
                else => {
                    var s = g.surfaceBase(.flare);
                    s.lightmap_vecs[0] = .{ rr.float(f32), rr.float(f32), rr.float(f32) };
                    try g.surfaces.append(gpa, s);
                },
            }
        }
        _ = try g.tree(rr.intRangeAtMost(u32, 0, 6));
        if (g.nodes.items.len == 0 and rr.boolean()) {
            // A world of one leaf, or a node with both sides the only leaf.
            try g.nodes.append(gpa, .{ .plane_num = try g.plane(.{ 1, 0, 0 }, 0), .children = .{ -1, -1 }, .mins = @splat(0), .maxs = @splat(0) });
        }

        // The world model and some inline models, over the surfaces.
        const ns: i32 = cast(i32, g.surfaces.items.len);
        const world_surfaces = rr.intRangeAtMost(i32, 0, ns);
        for (0..3) |j| {
            g.world[0][j] = @round(-(rr.float(f32) * 900 + 100));
            g.world[1][j] = @round(rr.float(f32) * 900 + 100);
        }
        try g.models.append(gpa, .{ .mins = g.world[0], .maxs = g.world[1], .first_surface = 0, .num_surfaces = world_surfaces, .first_brush = 0, .num_brushes = 0 });
        var at = world_surfaces;
        while (at < ns) {
            const k = rr.intRangeAtMost(i32, 1, ns - at);
            try g.models.append(gpa, .{ .mins = g.point(), .maxs = g.point(), .first_surface = at, .num_surfaces = k, .first_brush = 0, .num_brushes = 0 });
            at += k;
        }
        if (rr.boolean()) try g.models.append(gpa, .{ .mins = g.point(), .maxs = g.point(), .first_surface = 0, .num_surfaces = 0, .first_brush = 0, .num_brushes = 0 });

        // Visibility: none, or a row per cluster (as many as the leaves
        // have, as q3map writes).
        if (rr.boolean()) {
            var clusters: i32 = 0;
            for (g.leafs.items) |l| clusters = @max(clusters, l.cluster + 1);
            const row: i32 = @divFloor(clusters + 7, 8) + rr.intRangeAtMost(i32, 0, 3);
            var head: [8]u8 = undefined;
            std.mem.writeInt(i32, head[0..4], clusters, .little);
            std.mem.writeInt(i32, head[4..8], row, .little);
            try g.vis.appendSlice(gpa, &head);
            for (0..cast(usize, clusters * row)) |_| try g.vis.append(gpa, rr.int(u8));
        }

        // The worldspawn's keys, then another entity.
        var size: [3]f32 = .{ 64, 64, 128 };
        try g.entities.appendSlice(gpa, "{\n\"classname\" \"worldspawn\"\n");
        if (rr.boolean()) {
            size = .{ cast(f32, rr.intRangeAtMost(i32, 32, 256)), cast(f32, rr.intRangeAtMost(i32, 32, 256)), cast(f32, rr.intRangeAtMost(i32, 32, 256)) };
            try g.entities.print(gpa, "\"gridsize\" \"{d} {d} {d}\"\n", .{ size[0], size[1], size[2] });
        }
        if (rr.boolean()) try g.entities.appendSlice(gpa, "\"remapshader\" \"textures/t/0;textures/t/9\"\n");
        if (rr.boolean()) try g.entities.appendSlice(gpa, "\"vertexremapshader\" \"textures/t/1;textures/t/8\"\n");
        if (rr.uintLessThan(u8, 8) == 0) try g.entities.appendSlice(gpa, "\"remapshader\" \"no semicolon\"\n");
        try g.entities.appendSlice(gpa, "// a comment\n\"message\" \"hello\"\n}\n{\n\"classname\" \"light\"\n\"origin\" \"0 0 64\"\n}\n");
        // (terminated: tr_bsp.c's strcpy ran past an unterminated one)
        try g.entities.append(gpa, 0);

        // The light grid over the world model, as many points as it has; or not.
        var points: i64 = 1;
        for (0..3) |j| {
            const origin = size[j] * @ceil(g.world[0][j] / size[j]);
            const maxs = size[j] * @floor(g.world[1][j] / size[j]);
            points *= cast(i64, (maxs - origin) / size[j] + 1);
        }
        if (rr.uintLessThan(u8, 6) != 0) {
            const len: usize = cast(usize, points * 8 + if (rr.uintLessThan(u8, 8) == 0) @as(i64, 8) else 0);
            for (0..len) |_| try g.grid.append(gpa, rr.int(u8));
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
            .{ bsp.Lump.entities, g.entities.items },
            .{ bsp.Lump.shaders, std.mem.sliceAsBytes(g.shaders.items) },
            .{ bsp.Lump.planes, std.mem.sliceAsBytes(g.planes.items) },
            .{ bsp.Lump.nodes, std.mem.sliceAsBytes(g.nodes.items) },
            .{ bsp.Lump.leafs, std.mem.sliceAsBytes(g.leafs.items) },
            .{ bsp.Lump.leaf_surfaces, std.mem.sliceAsBytes(g.leaf_surfaces.items) },
            .{ bsp.Lump.models, std.mem.sliceAsBytes(g.models.items) },
            .{ bsp.Lump.brushes, std.mem.sliceAsBytes(g.brushes.items) },
            .{ bsp.Lump.brush_sides, std.mem.sliceAsBytes(g.sides.items) },
            .{ bsp.Lump.draw_verts, std.mem.sliceAsBytes(g.verts.items) },
            .{ bsp.Lump.draw_indexes, std.mem.sliceAsBytes(g.indexes.items) },
            .{ bsp.Lump.fogs, std.mem.sliceAsBytes(g.fogs.items) },
            .{ bsp.Lump.surfaces, std.mem.sliceAsBytes(g.surfaces.items) },
            .{ bsp.Lump.lightmaps, g.lightmaps.items },
            .{ bsp.Lump.light_grid, g.grid.items },
            .{ bsp.Lump.visibility, g.vis.items },
        };
        inline for (lumps) |l| {
            while (out.items.len % 4 != 0) try out.append(gpa, 0);
            header.lumps[@backingInt(l[0])] = .{ .fileofs = cast(i32, out.items.len), .filelen = cast(i32, l[1].len) };
            try out.appendSlice(gpa, l[1]);
        }
        // tr_bsp.c makes a second lightmap from the 49,152 bytes after a
        // single one, past the file's end in a small map: some to read.
        if (g.num_lightmaps == 1) {
            for (0..128 * 128 * 3) |_| try out.append(gpa, g.r.int(u8));
        }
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

test "stitching takes points under 0.01 apart, in double, as one" {
    defer defaultSettings();
    var loaded: usize = 0;
    for (0..40) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        var g: Gen = .{ .r = prng.random(), .thin_pair = true };
        defer g.deinit();
        try g.generate();
        const m = try g.bytes();
        defer gpa.free(m);
        errdefer std.debug.print("seed {d}\n", .{seed});
        if (try compareLoad(m, "maps/test.bsp") == .loaded) loaded += 1;
    }
    try testing.expect(10 < loaded);
}

// ---- loading both ways ----------------------------------------------------------

const Outcome = enum { loaded, refused };

fn check(d: ?[*:0]const u8) !void {
    if (d) |m| {
        std.debug.print("{s}\n", .{m});
        return error.Differs;
    }
}

/// Loads `data` both ways: the same world, log, models and tokens, or the
/// same refusal.
fn compareLoad(data: ?[]const u8, name: [*:0]const u8) !Outcome {
    r_reset();
    r_hunk_reset();
    const ptr = if (data) |d| d.ptr else null;
    const len: c_int = if (data) |d| cast(c_int, d.len) else 0;
    const rz = r_try_load(0, name, ptr, len);
    const err_z = try gpa.dupe(u8, std.mem.span(r_error()));
    defer gpa.free(err_z);
    const log_z = try gpa.dupe(u8, std.mem.span(r_log()));
    defer gpa.free(log_z);
    const out_z = r_files_out();
    const models_z = r_num_models();
    const rr = r_try_load(1, name, ptr, len);
    errdefer std.debug.print("Zig {d} '{s}', C {d} '{s}'\n", .{ rz, err_z, rr, r_error() });
    try testing.expectEqual(rr, rz);
    if (rz != 0) {
        try testing.expectEqualStrings(std.mem.span(r_error()), err_z);
        return .refused;
    }
    try testing.expectEqualStrings(std.mem.span(r_log()), log_z);
    // The Zig side gives the file back; so does tr_bsp.c when it loads.
    try testing.expectEqual(@as(c_int, 0), out_z);
    try testing.expectEqual(@as(c_int, 0), r_files_out());
    try testing.expectEqual(2 * models_z, r_num_models());
    try check(r_compare());
    try check(r_compare_models(models_z));
    try check(r_compare_tokens());
    return .loaded;
}

/// Random settings for the next loads.
fn randomSettings(rr: std.Random) void {
    r_permedia2(@intFromBool(rr.uintLessThan(u8, 10) == 0));
    r_settings(
        rr.intRangeAtMost(c_int, 0, 3),
        rr.intRangeAtMost(c_int, 0, 2),
        @intFromBool(rr.uintLessThan(u8, 6) == 0),
        ([_]c_int{ 0, 0, 1, 2 })[rr.uintLessThan(usize, 4)],
        @intFromBool(rr.uintLessThan(u8, 8) == 0),
        @intFromBool(rr.uintLessThan(u8, 8) == 0),
        ([_]f32{ 4, 4, 1.5, 16 })[rr.uintLessThan(usize, 4)],
        1024,
    );
}

fn defaultSettings() void {
    r_permedia2(0);
    r_settings(0, 0, 0, 0, 0, 0, 4, 1024);
    r_set_vis(null);
}

test "generated maps load as tr_bsp.c loads them, under varied settings" {
    var prng: std.Random.DefaultPrng = .init(1);
    const rr = prng.random();
    defer defaultSettings();
    var stitched: usize = 0;
    for (0..400) |i| {
        const map = try makeMap(i);
        defer gpa.free(map);
        randomSettings(rr);
        // Visibility shared by the collision map, as RE_SetWorldVisData
        // offers (any bytes: they are not read here).
        r_set_vis(if (rr.boolean()) map.ptr else null);
        errdefer std.debug.print("map {d}\n", .{i});
        try testing.expectEqual(Outcome.loaded, try compareLoad(map, "maps/test.bsp"));
        if (std.mem.indexOf(u8, std.mem.span(r_log()), "stitched 0 ") == null) stitched += 1;
    }
    // Some maps had cracks to stitch.
    std.debug.print("generated maps: {d} of 400 stitched cracks\n", .{stitched});
    try testing.expect(0 < stitched);
}

fn lightmapOf(s: *const r.Surface) c_int {
    return @as(*const c_.shader_t, @ptrCast(@alignCast(s.shader.?))).lightmapIndex;
}

test {
    _ = @import("relief.zig");
}

test "r_relief: a map with where its light comes from has the same light, and that too" {
    defer defaultSettings();
    defer r_merge(0);
    defer r_relief_on(0);
    const size = 128 * 128 * 3;
    var maps: usize = 0;
    var odd: usize = 0;
    var merged: usize = 0;
    for (0..300) |seed| {
        errdefer std.debug.print("map {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const rr = prng.random();
        var g: Gen = .{ .r = rr };
        defer g.deinit();
        try g.generate();
        const n = cast(usize, g.num_lightmaps);
        if (n < 2) continue;
        maps += 1;
        r_settings(rr.intRangeAtMost(c_int, 0, 2), 0, 0, 0, 0, 0, 4, 1024);
        const pages: usize = if (rr.boolean()) 1 else 0;
        if (pages != 0) merged += 1;
        r_merge(if (pages != 0) 2048 else 0);

        // without: what each surface has, and the light itself
        const map = try g.bytes();
        defer gpa.free(map);
        r_reset();
        r_hunk_reset();
        try testing.expectEqual(0, r_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len)));
        const total = cast(usize, r_num_lightmaps());
        try testing.expectEqual(pages + n, total);
        const surfaces = try gpa.alloc(c_int, cast(usize, w.numsurfaces));
        defer gpa.free(surfaces);
        for (surfaces, w.surfaces.?) |*to, *s| to.* = lightmapOf(s);
        const layout = light_pages.Layout.init(n, 2048).?;
        const page = layout.width * layout.height;
        const light = try gpa.alloc(light_pages.Pixel, page + n * 128 * 128);
        defer gpa.free(light);
        if (pages != 0) @memcpy(light[0..page], r_lightmap_pixels(0).?);
        // (with pages, those of single lightmaps are only made for the surfaces that need them)
        var has: [8]bool = @splat(false);
        for (surfaces) |lm| if (cast(c_int, pages) <= lm and lm < cast(c_int, total)) {
            const k = cast(usize, lm) - pages;
            has[k] = true;
            @memcpy(light[page + k * 128 * 128 ..][0 .. 128 * 128], r_lightmap_pixels(lm).?);
        };

        // the same map with a second one after each
        const from = try gpa.alloc(u8, n * size);
        defer gpa.free(from);
        rr.bytes(from);
        const alone = try gpa.dupe(u8, g.lightmaps.items[0 .. n * size]);
        defer gpa.free(alone);
        g.lightmaps.clearRetainingCapacity();
        for (0..n) |i| {
            try g.lightmaps.appendSlice(gpa, alone[i * size ..][0..size]);
            try g.lightmaps.appendSlice(gpa, from[i * size ..][0..size]);
        }
        for (g.surfaces.items) |*s| if (0 < s.lightmap_num) {
            s.lightmap_num *= 2;
        };
        try g.entities.insertSlice(gpa, 2, "\"_q3map2_cmdline\" \"-light -fast -deluxe\"\n");
        const both = try g.bytes();
        defer gpa.free(both);
        for ([_]c_int{ 0, 1 }) |on| {
            r_reset();
            r_hunk_reset();
            r_relief_on(on);
            try testing.expectEqual(0, r_try_load(0, "maps/test.bsp", both.ptr, cast(c_int, both.len)));
            r_relief_on(0);
            try testing.expectEqual(total, cast(usize, r_num_lightmaps()));
            for (surfaces, w.surfaces.?) |lm, *s| try testing.expectEqual(lm, lightmapOf(s));
            if (pages != 0) {
                try testing.expectEqualSlices(light_pages.Pixel, light[0..page], r_lightmap_pixels(0).?[0..page]);
                if (on == 0) try testing.expectEqual(null, r_lightfrom_pixels(0)) else {
                    const want = try gpa.alloc(light_pages.Pixel, page);
                    defer gpa.free(want);
                    @memset(want, .{ 128, 128, 128, 255 });
                    for (0..n) |i| {
                        const t = tileOf(from[i * size ..][0..size]);
                        layout.put(want, i, &t);
                    }
                    try testing.expectEqualSlices(light_pages.Pixel, want, r_lightfrom_pixels(0).?[0..page]);
                }
            }
            for (has[0..n], 0..) |used, i| if (used) {
                const lm = cast(c_int, pages + i);
                try testing.expectEqualSlices(light_pages.Pixel, light[page + i * 128 * 128 ..][0 .. 128 * 128], r_lightmap_pixels(lm).?[0 .. 128 * 128]);
                if (on == 0) try testing.expectEqual(null, r_lightfrom_pixels(lm)) else {
                    const t = tileOf(from[i * size ..][0..size]);
                    try testing.expectEqualSlices(light_pages.Pixel, &t, r_lightfrom_pixels(lm).?[0 .. 128 * 128]);
                }
            };
        }
        // a surface with one of the second: they aren't pairs, and all are light
        for (g.surfaces.items) |*s| if (0 <= s.lightmap_num) {
            s.lightmap_num = 1;
            const other = try g.bytes();
            defer gpa.free(other);
            r_reset();
            r_hunk_reset();
            try testing.expectEqual(0, r_try_load(0, "maps/test.bsp", other.ptr, cast(c_int, other.len)));
            try testing.expectEqual(pages + 2 * n, cast(usize, r_num_lightmaps()));
            odd += 1;
            break;
        };
    }
    std.debug.print("maps with where their light comes from: {d}, {d} of them on pages, {d} not in pairs\n", .{ maps, merged, odd });
    try testing.expect(30 < maps and 10 < merged and 10 < odd);
}

fn tileOf(rgb: *const [128 * 128 * 3]u8) light_pages.Tile {
    var out: light_pages.Tile = undefined;
    for (&out, 0..) |*to, i| to.* = rgb[i * 3 ..][0..3].* ++ [1]u8{255};
    return out;
}

test "r_mergeLightmaps: the same light, from larger pages" {
    defer defaultSettings();
    defer r_merge(0);
    var moved: usize = 0;
    var stayed: usize = 0;
    var outside: usize = 0;
    var several: usize = 0;
    for (0..400) |seed| {
        errdefer std.debug.print("map {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const rr = prng.random();
        var g: Gen = .{ .r = rr };
        defer g.deinit();
        try g.generate();
        const n: usize = cast(usize, g.num_lightmaps);
        if (n < 2) continue;
        // some past the edges of their lightmap
        if (rr.boolean()) for (0..3) |_| {
            const at = rr.uintLessThan(usize, g.verts.items.len);
            g.verts.items[at].lightmap[rr.uintLessThan(usize, 2)] = if (rr.boolean()) -0.25 else 1.5;
        };
        const map = try g.bytes();
        defer gpa.free(map);
        r_settings(rr.intRangeAtMost(c_int, 0, 2), 0, 0, 0, 0, 0, 4, 1024);

        // as it was, then on pages
        r_reset();
        r_hunk_reset();
        r_merge(0);
        try testing.expectEqual(0, r_try_load(1, "maps/test.bsp", map.ptr, cast(c_int, map.len)));
        const plain: *const r.World = @ptrCast(@alignCast(r_tr_world().?));
        const tiles = try gpa.alloc(light_pages.Tile, n);
        defer gpa.free(tiles);
        for (tiles, 0..) |*t, i| t.* = r_lightmap_pixels(cast(c_int, i)).?[0..t.len].*;

        const largest: usize = if (rr.boolean()) 256 else 2048;
        r_merge(cast(c_int, largest));
        try testing.expectEqual(0, r_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len)));
        const layout = light_pages.Layout.init(n, largest).?;
        const pages = layout.pages(n);
        if (1 < pages) several += 1;
        try testing.expectEqual(cast(c_int, pages + n), r_num_lightmaps());
        for (0..pages) |p| {
            const want = try gpa.alloc(light_pages.Pixel, layout.width * layout.height);
            defer gpa.free(want);
            @memset(want, .{ 0, 0, 0, 255 });
            for (tiles, 0..) |*t, i| if (i / layout.room() == p) layout.put(want, i, t);
            try testing.expectEqualSlices(light_pages.Pixel, want, r_lightmap_pixels(cast(c_int, p)).?[0..want.len]);
        }

        try testing.expectEqual(plain.numsurfaces, w.numsurfaces);
        const count = cast(usize, w.numsurfaces);
        for (plain.surfaces.?[0..count], w.surfaces.?[0..count], 0..) |*a, *b, i| {
            errdefer std.debug.print("surface {d}\n", .{i});
            try testing.expectEqual(a.data.?.*, b.data.?.*);
            var before: [2][*]const [2]f32 = undefined;
            var stride: usize = undefined;
            var points: usize = undefined;
            if (a.data.?.* == r.SF.face) {
                const faces = [2]*const r.SurfaceFace{ @ptrCast(@alignCast(a.data.?)), @ptrCast(@alignCast(b.data.?)) };
                points = cast(usize, faces[0].numPoints);
                stride = @sizeOf(@TypeOf(faces[0].points[0])) / 8;
                for (&before, faces) |*to, f| to.* = @ptrCast(@as([*]const f32, @ptrCast(&f.points)) + 5);
            } else if (a.data.?.* == r.SF.grid) {
                const grids = [2]*const r.GridMesh{ @ptrCast(@alignCast(a.data.?)), @ptrCast(@alignCast(b.data.?)) };
                points = cast(usize, grids[0].width * grids[0].height);
                for (&before, grids) |*to, f| to.* = @ptrCast(&@as([*]const r.DrawVert, @ptrCast(&f.verts))[0].lightmap);
                stride = 0;
            } else continue;
            const step = if (stride != 0) stride * 8 else @sizeOf(r.DrawVert);
            const lm = lightmapOf(a);
            const now = lightmapOf(b);
            // (the default shader, for a face with too many points or errors)
            const is_default = @as(*const c_.shader_t, @ptrCast(@alignCast(a.shader.?))).name[0] == '<';
            var all_within = true;
            var on_page = false;
            if (is_default) continue;
            if (0 <= lm and cast(usize, lm) < n) {
                on_page = now < cast(c_int, pages);
                if (on_page) {
                    try testing.expectEqual(cast(c_int, cast(usize, lm) / layout.room()), now);
                } else {
                    try testing.expectEqual(cast(c_int, pages) + lm, now);
                    // its own texture, as it was
                    try testing.expectEqualSlices(light_pages.Pixel, &tiles[cast(usize, lm)], r_lightmap_pixels(now).?[0..tiles[0].len]);
                }
            } else if (0 <= lm) try testing.expectEqual(-3, now) else try testing.expectEqual(lm, now);
            for (0..points) |k| {
                const x: *const [2]f32 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(before[0])) + k * step));
                const y: *const [2]f32 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(before[1])) + k * step));
                if (!light_pages.within(x.*)) all_within = false;
                const want = if (on_page) layout.place(cast(usize, lm), x.*) else x.*;
                for (want, y) |p, q| try testing.expectApproxEqAbs(p, q, 1e-6);
            }
            // only where the shader takes the light, and it alone, from there
            const sh: *const c_.shader_t = @ptrCast(@alignCast(b.shader.?));
            var plain_use = true;
            for (sh.stages) |stage| {
                if (stage == null) break;
                for (&stage.*.bundle) |*x| {
                    if (0 < x.numTexMods or (x.tcGen == c_.TCGEN_LIGHTMAP) != (x.isLightmap != 0)) plain_use = false;
                }
            }
            if (on_page) try testing.expect(plain_use);
            // (of a patch, places between those the file has can be within)
            if (a.data.?.* == r.SF.face and 0 <= lm and cast(usize, lm) < n) try testing.expectEqual(all_within and plain_use, on_page);
            if (on_page) {
                moved += 1;
                try testing.expect(all_within);
            } else if (0 <= lm and cast(usize, lm) < n) {
                stayed += 1;
                if (!all_within) outside += 1;
            }
        }
    }
    std.debug.print("lightmaps on pages: {d} surfaces, {d} not, {d} of them past the edges; {d} maps with several pages\n", .{ moved, stayed, outside, several });
    try testing.expect(50 < moved and 20 < stayed and 3 < outside and 5 < several);
}

test "a hunk that grows down, as the engine's high side" {
    // The world's size is how far the hunk moved over the load: below 0
    // here, as in tr_bsp.c.
    defer defaultSettings();
    r_hunk_down(1);
    defer r_hunk_down(0);
    for (0..40) |i| {
        const map = try makeMap(i);
        defer gpa.free(map);
        errdefer std.debug.print("map {d}\n", .{i});
        try testing.expectEqual(Outcome.loaded, try compareLoad(map, "maps/test.bsp"));
        try testing.expect(r.s_worldData.dataSize < 0);
    }
}

/// Edits the generated map's records.
const Edit = struct {
    map: []u8,

    fn header(e: Edit) *align(1) bsp.Header {
        return std.mem.bytesAsValue(bsp.Header, e.map[0..@sizeOf(bsp.Header)]);
    }

    fn lumpDesc(e: Edit, l: bsp.Lump) *align(1) bsp.LumpDesc {
        return &e.header().lumps[@backingInt(l)];
    }

    fn record(e: Edit, comptime T: type, l: bsp.Lump, i: usize) *align(1) T {
        const d = e.lumpDesc(l);
        return std.mem.bytesAsValue(T, e.map[cast(usize, d.fileofs) + i * @sizeOf(T) ..][0..@sizeOf(T)]);
    }

    fn count(e: Edit, comptime T: type, l: bsp.Lump) usize {
        return cast(usize, e.lumpDesc(l).filelen) / @sizeOf(T);
    }

    /// The first surface of the type, if any.
    fn surface(e: Edit, t: bsp.SurfaceType) ?*align(1) bsp.Surface {
        for (0..e.count(bsp.Surface, .surfaces)) |i| {
            const s = e.record(bsp.Surface, .surfaces, i);
            if (s.surface_type == t) return s;
        }
        return null;
    }
};

test "the worldspawn's keys, whatever its text" {
    var prng: std.Random.DefaultPrng = .init(11);
    const rr = prng.random();
    defer defaultSettings();
    var remapped: usize = 0;
    var resized: usize = 0;
    for (0..1500) |i| {
        var g: Gen = .{ .r = rr };
        defer g.deinit();
        try g.generate();
        const text = &g.entities;
        text.clearRetainingCapacity();
        if (rr.uintLessThan(u8, 12) != 0) try text.appendSlice(gpa, if (rr.uintLessThan(u8, 8) == 0) "{x " else "{\n");
        for (0..rr.uintLessThan(usize, 12)) |_| {
            const keys = [_][]const u8{ "remapshader", "vertexremapshader", "gridsize", "remapshader2", "vertexremapshaders", "REMAPSHADER", "GridSize", "gridsizes", "message", "remapshade", "" };
            const values = [_][]const u8{ "a;b", "a;b;c", ";", ";b", "a;", "none", "64 64 128", "32", "96 48", "64 x 32", "x", "16.5 32 64", "}", "{", "" };
            const key = keys[rr.uintLessThan(usize, if (rr.uintLessThan(u8, 8) == 0) keys.len else keys.len - 1)];
            // (mostly a value that goes with it)
            const value = if (rr.uintLessThan(u8, 4) == 0)
                values[rr.uintLessThan(usize, values.len)]
            else if (std.ascii.eqlIgnoreCase(key, "gridsize"))
                values[6 + rr.uintLessThan(usize, 6)]
            else
                values[rr.uintLessThan(usize, 5)];
            try text.print(gpa, "\"{s}\"{s}\"{s}\"\n", .{ key, if (rr.boolean()) " " else "\n", value });
        }
        // one longer than a word can be
        if (rr.uintLessThan(u8, 10) == 0) try text.print(gpa, "\"remapshader\" \"{s};b\"\n", .{@as([1100]u8, @splat('n'))});
        if (rr.uintLessThan(u8, 6) != 0) try text.appendSlice(gpa, "}\n\"remapshader\" \"past;end\"\n");
        try text.append(gpa, 0);

        const map = try g.bytes();
        defer gpa.free(map);
        randomSettings(rr);
        errdefer std.debug.print("text {d}:\n{s}\n", .{ i, text.items });
        try testing.expectEqual(Outcome.loaded, try compareLoad(map, "maps/test.bsp"));
        if (std.mem.indexOf(u8, std.mem.span(r_log()), "remap ") != null) remapped += 1;
        if (w.lightGridSize[0] != 64) resized += 1;
    }
    try testing.expect(300 < remapped and 200 < resized);
}

test "a map while one is loaded is refused" {
    defer r_loaded_already(0);
    r_loaded_already(1);
    const map = try makeMap(1);
    defer gpa.free(map);
    try testing.expectEqual(Outcome.refused, try compareLoad(map, "maps/test.bsp"));
    try testing.expectEqualStrings("ERROR: attempted to redundantly load world map\n", std.mem.span(r_error()));
}

test "refusals, with tr_bsp.c's messages" {
    defaultSettings();
    try testing.expectEqual(Outcome.refused, try compareLoad(null, "maps/none.bsp"));
    try testing.expectEqualStrings("RE_LoadWorldMap: maps/none.bsp not found", std.mem.span(r_error()));

    const Case = struct { []const u8, *const fn (Edit) bool };
    const funny = "LoadMap: funny lump size in maps/test.bsp";
    // (a lump is only shortened if it has something to lose: an empty one
    // would go below 0, which the two refuse with different messages)
    const cases = [_]Case{
        .{ "RE_LoadWorldMap: maps/test.bsp has wrong version number (45 should be 46)", struct {
            fn f(e: Edit) bool {
                e.header().version = 45;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.shaders).filelen == 0) return false;
                e.lumpDesc(.shaders).filelen -= 1;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.planes).filelen == 0) return false;
                e.lumpDesc(.planes).filelen -= 4;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.surfaces).filelen == 0) return false;
                e.lumpDesc(.surfaces).filelen -= 4;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.draw_verts).filelen == 0) return false;
                e.lumpDesc(.draw_verts).filelen -= 4;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.draw_indexes).filelen == 0) return false;
                e.lumpDesc(.draw_indexes).filelen -= 1;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.leaf_surfaces).filelen == 0) return false;
                e.lumpDesc(.leaf_surfaces).filelen -= 1;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.leafs).filelen == 0) return false;
                e.lumpDesc(.leafs).filelen -= 4;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.lumpDesc(.models).filelen == 0) return false;
                e.lumpDesc(.models).filelen -= 4;
                return true;
            }
        }.f },
        .{ funny, struct {
            fn f(e: Edit) bool {
                if (e.count(bsp.Fog, .fogs) == 0) return false;
                if (e.lumpDesc(.fogs).filelen == 0) return false;
                e.lumpDesc(.fogs).filelen -= 4;
                return true;
            }
        }.f },
        .{ "fog brushNumber out of range", struct {
            fn f(e: Edit) bool {
                if (e.count(bsp.Fog, .fogs) == 0) return false;
                e.record(bsp.Fog, .fogs, 0).brush_num = 99999;
                return true;
            }
        }.f },
        .{ "fog brush sideNumber out of range", struct {
            fn f(e: Edit) bool {
                if (e.count(bsp.Fog, .fogs) == 0) return false;
                const b = e.record(bsp.Fog, .fogs, 0).brush_num;
                e.record(bsp.Brush, .brushes, cast(usize, b)).first_side = cast(i32, e.count(bsp.BrushSide, .brush_sides) - 5);
                return true;
            }
        }.f },
        .{ "ShaderForShaderNum: bad num 99", struct {
            fn f(e: Edit) bool {
                e.record(bsp.Surface, .surfaces, 0).shader_num = 99;
                return true;
            }
        }.f },
        .{ "Bad surfaceType", struct {
            fn f(e: Edit) bool {
                e.record(bsp.Surface, .surfaces, 0).surface_type = @fromBackingInt(cast(i32, 7));
                return true;
            }
        }.f },
        .{ "Bad index in triangle surface", struct {
            fn f(e: Edit) bool {
                const s = e.surface(.triangle_soup) orelse return false;
                e.record(i32, .draw_indexes, cast(usize, s.first_index)).* = s.num_verts;
                return true;
            }
        }.f },
    };
    for (cases) |c| {
        var done = false;
        var seed: u64 = 100;
        while (!done and seed < 300) : (seed += 1) {
            const m = try makeMap(seed);
            defer gpa.free(m);
            if (!c[1](.{ .map = m })) continue;
            done = true;
            errdefer std.debug.print("case '{s}', seed {d}\n", .{ c[0], seed });
            try testing.expectEqual(Outcome.refused, try compareLoad(m, "maps/test.bsp"));
            try testing.expectEqualStrings(c[0], std.mem.span(r_error()));
        }
        try testing.expect(done);
    }
}

test "inline models past the renderer's table: refused, not a crash" {
    defer defaultSettings();
    const map = try makeMap(5);
    defer gpa.free(map);
    r_settings(0, 0, 0, 0, 0, 0, 4, 0);
    r_reset();
    r_hunk_reset();
    try testing.expectEqual(@as(c_int, -1), r_try_load(0, "maps/test.bsp", map.ptr, cast(c_int, map.len)));
    try testing.expectEqualStrings("R_LoadSubmodels: too many models", std.mem.span(r_error()));
    try testing.expectEqual(@as(c_int, 0), r_files_out());
}

test "patch sides below 3 or even: refused, as collision loading does" {
    defer defaultSettings();
    // (tr_bsp.c subdivided them, reading control points past the patch's)
    const sizes = [_][2]i32{ .{ 1, 3 }, .{ 3, 1 }, .{ 2, 3 }, .{ 3, 2 }, .{ 4, 5 }, .{ 5, 4 }, .{ 3, 64 }, .{ 64, 3 }, .{ 0, 0 } };
    for (sizes) |wh| {
        var done = false;
        var seed: u64 = 0;
        while (!done and seed < 200) : (seed += 1) {
            const m = try makeMap(seed);
            defer gpa.free(m);
            const e: Edit = .{ .map = m };
            const sf = e.surface(.patch) orelse continue;
            // a patch that is drawn (nodraw ones are not subdivided)
            const sh = e.record(bsp.Shader, .shaders, cast(usize, sf.shader_num));
            if (sh.surface_flags & 0x80 != 0) continue;
            r_reset();
            r_hunk_reset();
            if (r_try_load(0, "maps/test.bsp", m.ptr, cast(c_int, m.len)) != 0) continue;
            done = true;
            errdefer std.debug.print("{d} x {d}, seed {d}\n", .{ wh[0], wh[1], seed });
            sf.patch_width = wh[0];
            sf.patch_height = wh[1];
            r_reset();
            r_hunk_reset();
            try testing.expectEqual(@as(c_int, -1), r_try_load(0, "maps/test.bsp", m.ptr, cast(c_int, m.len)));
            try testing.expect(std.mem.indexOf(u8, std.mem.span(r_error()), "has a bad patch size") != null);
        }
        try testing.expect(done);
    }
}

// ---- damaged maps: the Zig loader alone ----------------------------------------

fn index(comptime T: type, base: ?[*]T, p: anytype) usize {
    return @divExact(@intFromPtr(p) - @intFromPtr(base.?), @sizeOf(T));
}

/// Everything the renderer follows from the world is in range: node planes,
/// children and parents; leaf surface lists and their surfaces; surface
/// fogs, data and their vertexes and indexes; inline model surfaces; PVS
/// rows; the light grid; the entity string.
fn checkInvariants() !void {
    const nn: usize = cast(usize, w.numnodes);
    const nodes = w.nodes.?;
    try testing.expect(0 < nn);
    try testing.expect(nodes[0].parent == null);
    // From the root: a tree, each node's parent the one above it, each
    // leaf's one of those above it (leaves may be shared).
    var stack: std.ArrayList(*r.Node) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, &nodes[0]);
    while (stack.pop()) |n| {
        if (n.contents != r.CONTENTS_NODE) {
            if (n != &nodes[0]) {
                const p = n.parent.?;
                try testing.expect(p.children[0] == n or p.children[1] == n);
            }
            continue;
        }
        try testing.expect(stack.items.len <= bsp.max_tree_depth + 8);
        for (n.children) |c| {
            try testing.expect(index(r.Node, w.nodes, c.?) < nn);
            if (c.?.contents == r.CONTENTS_NODE) try testing.expect(c.?.parent == n);
            try stack.append(gpa, c.?);
        }
    }
    for (nodes[0..nn], 0..) |*n, i| {
        if (n.contents == r.CONTENTS_NODE) {
            try testing.expect(i < cast(usize, w.numDecisionNodes));
            try testing.expect(index(r.Plane, w.planes, n.plane.?) < cast(usize, w.numplanes));
            for (n.children) |c| try testing.expect(index(r.Node, w.nodes, c.?) < nn);
        } else {
            try testing.expect(-1 <= n.area and n.area < 256);
            try testing.expect(0 <= n.nummarksurfaces);
            if (0 < n.nummarksurfaces) {
                const first = index(?*r.Surface, w.marksurfaces, n.firstmarksurface.?);
                try testing.expect(first + cast(usize, n.nummarksurfaces) <= cast(usize, w.nummarksurfaces));
            }
        }
    }
    for (w.marksurfaces.?[0..cast(usize, w.nummarksurfaces)]) |s| try testing.expect(index(r.Surface, w.surfaces, s.?) < cast(usize, w.numsurfaces));
    for (w.surfaces.?[0..cast(usize, w.numsurfaces)]) |s| {
        try testing.expect(0 <= s.fogIndex and s.fogIndex < w.numfogs);
        try testing.expect(s.shader != null);
        const t = s.data.?.*;
        switch (t) {
            r.SF.skip => {},
            r.SF.face => {
                const f: *const r.SurfaceFace = @ptrCast(@alignCast(s.data.?));
                try testing.expect(0 <= f.numPoints and f.numPoints <= 64 and 0 <= f.numIndices);
                const idx: [*]const c_int = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(f)) + cast(usize, f.ofsIndices)));
                for (idx[0..cast(usize, f.numIndices)]) |x| try testing.expect(0 <= x and x < f.numPoints);
            },
            r.SF.grid => {
                const g: *const r.GridMesh = @ptrCast(@alignCast(s.data.?));
                try testing.expect(1 <= g.width and g.width <= 65 and 1 <= g.height and g.height <= 65);
            },
            r.SF.triangles => {
                const tri: *const r.Triangles = @ptrCast(@alignCast(s.data.?));
                for (tri.indexes.?[0..cast(usize, tri.numIndexes)]) |x| try testing.expect(0 <= x and x < tri.numVerts);
            },
            r.SF.flare => {},
            else => return error.BadSurfaceType,
        }
    }
    for (w.fogs.?[1..cast(usize, w.numfogs)]) |f| _ = f;
    if (w.vis != null) {
        try testing.expect(0 <= w.numClusters and @divFloor(w.numClusters + 7, 8) <= w.clusterBytes);
    }
    try testing.expect(w.novis != null);
    if (w.lightGridData != null) {
        for (w.lightGridBounds) |b| try testing.expect(1 <= b);
    }
    try testing.expect(std.mem.indexOfScalar(u8, std.mem.span(w.entityString.?), 0) == null);
}

fn loadDamaged(m: []const u8) !?[]const u8 {
    r_reset();
    r_hunk_reset();
    if (r_try_load(0, "maps/test.bsp", m.ptr, cast(c_int, m.len)) != 0) {
        try testing.expectEqual(@as(c_int, 0), r_files_out());
        return std.mem.span(r_error());
    }
    try testing.expectEqual(@as(c_int, 0), r_files_out());
    try testing.expect(r_tr_world() == @as(*const anyopaque, w));
    try checkInvariants();
    return null;
}

fn fuzzCount(default: usize) usize {
    const v = std.c.getenv("R_FUZZ") orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

test "damaged maps: refused, or safe to render" {
    defer defaultSettings();
    var prng: std.Random.DefaultPrng = .init(2);
    const rr = prng.random();
    var loaded: usize = 0;
    var messages: std.StringHashMapUnmanaged(usize) = .empty;
    defer {
        var it = messages.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        messages.deinit(gpa);
    }
    const n = fuzzCount(2000);
    for (0..n) |i| {
        const map = try makeMap(rr.int(u64));
        defer gpa.free(map);
        randomSettings(rr);
        r_set_vis(null);
        var m = map;
        const e: Edit = .{ .map = map };
        switch (rr.uintLessThan(u8, 5)) {
            0 => {
                const d = &e.header().lumps[rr.uintLessThan(usize, 17)];
                const v = ([_]i32{ -1, -8, 0, 4, 1 << 30, std.math.maxInt(i32), cast(i32, map.len), rr.int(i32) })[rr.uintLessThan(usize, 8)];
                if (rr.boolean()) d.fileofs = v else d.filelen = v;
            },
            1 => m = map[0..rr.uintLessThan(usize, map.len)],
            else => for (0..1 + rr.uintLessThan(usize, 3)) |_| {
                const at = @sizeOf(bsp.Header) + 4 * rr.uintLessThan(usize, (map.len - @sizeOf(bsp.Header)) / 4);
                const old = std.mem.readInt(i32, map[at..][0..4], .little);
                const v = switch (rr.uintLessThan(u8, 6)) {
                    0 => old +% 1,
                    1 => old -% 1,
                    2 => 0 -% old -% 2,
                    3 => old +% rr.intRangeAtMost(i32, -64, 64),
                    4 => rr.int(i32),
                    else => ([_]i32{ 0, -1, std.math.maxInt(i32), std.math.minInt(i32), 1 << 20 })[rr.uintLessThan(usize, 5)],
                };
                std.mem.writeInt(i32, map[at..][0..4], v, .little);
            },
        }
        errdefer std.debug.print("damaged map {d}\n", .{i});
        if (try loadDamaged(m)) |msg| {
            const kind = msg[0 .. std.mem.indexOfAny(u8, msg, "0123456789(") orelse msg.len];
            const got = try messages.getOrPut(gpa, kind);
            if (got.found_existing) got.value_ptr.* += 1 else {
                got.key_ptr.* = try gpa.dupe(u8, kind);
                got.value_ptr.* = 1;
            }
        } else loaded += 1;
    }
    std.debug.print("damaged maps: {d} loaded, {d} refused\n", .{ loaded, n - loaded });
    var it = messages.iterator();
    while (it.next()) |kv| std.debug.print("  {d:5} {s}\n", .{ kv.value_ptr.*, kv.key_ptr.* });
    try testing.expect(0 < loaded and loaded < n);
}

test "damaged maps: every word of a map set to each boundary value" {
    defaultSettings();
    var seed: u64 = 0;
    const map = while (true) : (seed += 1) {
        const m = try makeMap(seed);
        const e: Edit = .{ .map = m };
        // (small, without lightmaps, so the sweep is quick under emulation)
        if (m.len < 9000 and e.lumpDesc(.lightmaps).filelen == 0 and e.surface(.patch) != null and e.surface(.planar) != null and e.surface(.triangle_soup) != null and
            0 < e.count(bsp.Fog, .fogs) and 2 < e.count(bsp.Model, .models) and 0 < e.lumpDesc(.visibility).filelen and 0 < e.lumpDesc(.light_grid).filelen) break m;
        gpa.free(m);
    };
    defer gpa.free(map);
    const e: Edit = .{ .map = map };
    var values: std.ArrayList(i32) = .empty;
    defer values.deinit(gpa);
    try values.appendSlice(gpa, &.{ std.math.minInt(i32), -65536, -5, -2, -1, 0, 1, 2, 63, 64, 65, 1 << 20, std.math.maxInt(i32) });
    inline for (.{ .{ bsp.Shader, .shaders }, .{ bsp.Plane, .planes }, .{ bsp.Node, .nodes }, .{ bsp.Leaf, .leafs }, .{ i32, .leaf_surfaces }, .{ bsp.Model, .models }, .{ bsp.Brush, .brushes }, .{ bsp.BrushSide, .brush_sides }, .{ bsp.DrawVert, .draw_verts }, .{ i32, .draw_indexes }, .{ bsp.Fog, .fogs }, .{ bsp.Surface, .surfaces } }) |t| {
        const n: i32 = cast(i32, e.count(t[0], t[1]));
        try values.appendSlice(gpa, &.{ n - 1, n, n + 1 });
    }
    // Every word but the lightmaps' pixels (any value is a pixel).
    const lm = e.lumpDesc(.lightmaps).*;
    var loaded: usize = 0;
    var refused: usize = 0;
    var words: usize = 0;
    var at: usize = @sizeOf(bsp.Header);
    while (at + 4 <= map.len) : (at += 4) {
        if (lm.fileofs <= at and at < cast(usize, lm.fileofs + lm.filelen)) continue;
        words += 1;
        const old = std.mem.readInt(i32, map[at..][0..4], .little);
        for (values.items) |v| {
            std.mem.writeInt(i32, map[at..][0..4], v, .little);
            errdefer std.debug.print("byte {d} = {d}\n", .{ at, v });
            if (try loadDamaged(map)) |_| refused += 1 else loaded += 1;
        }
        std.mem.writeInt(i32, map[at..][0..4], old, .little);
    }
    std.debug.print("boundary sweep: {d} words, {d} loaded, {d} refused\n", .{ words, loaded, refused });
}

test "a node tree that loops, or a node with two parents, is refused" {
    defaultSettings();
    var seed: u64 = 0;
    const map = while (true) : (seed += 1) {
        const m = try makeMap(seed);
        if (2 <= (Edit{ .map = m }).count(bsp.Node, .nodes)) break m;
        gpa.free(m);
    };
    defer gpa.free(map);
    const node = (Edit{ .map = map }).record(bsp.Node, .nodes, 0);
    node.children[0] = 0;
    try testing.expectEqualStrings("LoadMap: the node tree loops", (try loadDamaged(map)).?);
    node.children = .{ 1, 1 };
    try testing.expectEqualStrings("LoadMap: a node has two parents", (try loadDamaged(map)).?);
}

// ---- the game's maps -------------------------------------------------------------

test "corpus (BSP_CORPUS=dir of pk3s)" {
    const dir_path = std.c.getenv("BSP_CORPUS") orelse return error.SkipZigTest;
    defer defaultSettings();
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var path: [4096]u8 = undefined;
    var maps: usize = 0;
    var prng: std.Random.DefaultPrng = .init(3);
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
            // The game's settings, then some others.
            for (0..2) |k| {
                if (k == 0) defaultSettings() else randomSettings(prng.random());
                try testing.expectEqual(Outcome.loaded, try compareLoad(data, name));
                try checkInvariants();
            }
            maps += 1;
        }
    }
    std.debug.print("corpus: {d} maps\n", .{maps});
}

test {
    _ = @import("pictures.zig");
}
