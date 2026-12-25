//! The map from the card's vertexes (still.zig) vs. from the batch's: the same
//! surfaces, drawn both ways, give the same triangles with the same vertexes
//! to the last bit, in the same order and the same state.
//!
//! STILL_FUZZ=n does n random maps (400).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const shade = @import("shade.zig");
const surface = @import("surface.zig");
const still = @import("still.zig");
const vertex = @import("vertex.zig");
const Vertex = vertex.Vertex;

const testing = std.testing;
const gpa = testing.allocator;

extern fn t_init() void;

// ---- what is drawn ---------------------------------------------------------

/// All that a draw is, but for its triangles
const State = extern struct {
    bits: u64,
    source: c_uint,
    cull: c_int,
    offset: c_uint,
    map: c_uint,
    images: [2]c_int,
    env: c_int,
    numbers: [12]f32,
};
const Triangle = [3]Vertex;

const Drawn = struct {
    of: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(Triangle)) = .empty,
    triangles: usize = 0,
    stored: usize = 0,

    fn deinit(d: *Drawn) void {
        for (d.of.values()) |*list| list.deinit(gpa);
        d.of.deinit(gpa);
    }
};
var into: *Drawn = undefined;
var on_card: []Vertex = &.{};
var given: usize = 0;
var refuse = false;

fn storeMap(n: c_int, vertexes: ?*const anyopaque) callconv(.c) c.qboolean {
    gpa.free(on_card);
    on_card = &.{};
    if (n == 0) return c.qtrue;
    given += 1;
    if (refuse) return c.qfalse;
    const from: [*]const Vertex = @ptrCast(@alignCast(vertexes.?));
    on_card = gpa.dupe(Vertex, from[0..cast(usize, n)]) catch @panic("memory");
    return c.qtrue;
}

fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
    drawn(d) catch @panic("memory");
}

/// As gpu.zig puts the vertexes together
fn drawn(d: *const c.rhiDraw_t) !void {
    var state = std.mem.zeroes(State);
    state.bits = d.stateBits;
    state.source = d.source;
    state.cull = d.cullType;
    state.offset = d.polygonOffset;
    state.map = d.map;
    for (&state.images, d.image) |*to, image| to.* = if (image == null) -1 else @bitCast(image.*.texnum);
    // (which only counts with a second image)
    if (d.image[1] != null) state.env = d.texEnv1;
    state.numbers = d.color ++ d.light ++ [_]f32{ d.soft, d.shine[0], d.shine[1], cast(f32, d.shadow) };

    var own: []Vertex = &.{};
    defer gpa.free(own);
    if (d.stored == 0) {
        own = try gpa.alloc(Vertex, cast(usize, d.numVertexes));
        vertex.fill(own, .{
            .xyz = @ptrCast(d.xyz),
            .xyz_stride = cast(usize, d.xyzStride),
            .colors = @ptrCast(d.colors),
            .color = @splat(255),
            .st = .{ @ptrCast(d.st[0]), @ptrCast(d.st[1]) },
            .st_stride = .{ cast(usize, d.stStride[0]), cast(usize, d.stStride[1]) },
        });
    }
    const from = if (d.stored == 0) own else on_card[cast(usize, d.storedFirst)..];

    const got = try into.of.getOrPut(gpa, std.hash.Wyhash.hash(1, std.mem.asBytes(&state)));
    if (!got.found_existing) got.value_ptr.* = .empty;
    const n: usize = cast(usize, d.numIndexes);
    try testing.expectEqual(0, n % 3);
    var i: usize = 0;
    while (i < n) : (i += 3) {
        var tri: Triangle = undefined;
        for (&tri, d.indexes[i..][0..3]) |*v, index| {
            v.* = from[index];
            if (d.image[1] == null) v.st1 = .{ 0, 0 }; // not looked at
        }
        try got.value_ptr.append(gpa, tri);
    }
    into.triangles += n / 3;
    if (d.stored != 0) into.stored += n / 3;
}

// ---- random maps -----------------------------------------------------------

const num_shaders = 10;
const Map = struct {
    arena: std.heap.ArenaAllocator,
    r: std.Random,
    images: [80]c.image_t = undefined,
    used: usize = 0,
    shaders: [num_shaders]c.shader_t = undefined,
    surfaces: []c.msurface_t = &.{},

    fn init(map: *Map, r: std.Random) !void {
        map.* = .{ .arena = .init(gpa), .r = r };
        for (&map.images, 0..) |*image, i| {
            image.* = std.mem.zeroes(c.image_t);
            image.texnum = cast(c_uint, i + 1);
        }
        for (&map.shaders, 0..) |*shader, i| try map.newShader(shader, i);
        const surfaces = try map.arena.allocator().alloc(c.msurface_t, 1 + r.uintLessThan(usize, 90));
        for (surfaces) |*s| {
            s.* = std.mem.zeroes(c.msurface_t);
            s.shader = &map.shaders[r.uintLessThan(usize, num_shaders)];
            s.data = switch (r.uintLessThan(u32, 3)) {
                0 => try map.face(),
                1 => try map.grid(),
                else => try map.triangles(),
            };
        }
        map.surfaces = surfaces;
    }

    fn one(map: *Map, in: u32) bool {
        return map.r.uintLessThan(u32, in) == 0;
    }

    fn pick(map: *Map, comptime n: usize, list: [n]c_uint) c_uint {
        return list[map.r.uintLessThan(usize, n)];
    }

    /// (each stage has its own, so that what it draws can be told apart)
    fn newImage(map: *Map) *c.image_t {
        map.used += 1;
        return &map.images[map.used - 1];
    }

    fn newShader(map: *Map, shader: *c.shader_t, index: usize) !void {
        const r = map.r;
        shader.* = std.mem.zeroes(c.shader_t);
        shader.index = cast(c_int, index);
        shader.sort = 3;
        shader.multitextureEnv = if (r.boolean()) c.GL_MODULATE else c.GL_ADD;
        shader.cullType = map.pick(3, .{ c.CT_FRONT_SIDED, c.CT_BACK_SIDED, c.CT_TWO_SIDED });
        shader.polygonOffset = @intFromBool(map.one(5));
        shader.needsNormal = c.qtrue;
        shader.fogPass = if (map.one(2)) c.FP_EQUAL else c.FP_NONE;
        if (map.one(6)) shader.shine = .{ 0.5, 0.25 };
        const lightmapped = map.one(3);
        shader.optimalStageIteratorFunc = if (lightmapped) &c.RB_StageIteratorLightmappedMultitexture else &c.RB_StageIteratorGeneric;
        const count = if (lightmapped) 1 else 1 + r.uintLessThan(usize, 4);
        const list = try map.arena.allocator().alloc(c.shaderStage_t, count);
        for (list, 0..) |*stage, i| {
            stage.* = map.newStage(lightmapped);
            shader.stages[i] = stage;
        }
        shader.numUnfoggedPasses = cast(c_int, count);
        if (!lightmapped and map.one(8)) {
            shader.numDeforms = 1;
            shader.deforms[0].deformation = c.DEFORM_MOVE;
            shader.deforms[0].moveVector = .{ 3, 2, 1 };
            shader.deforms[0].deformationWave = .{ .func = c.GF_SIN, .base = 1, .amplitude = 2, .phase = 0, .frequency = 1 };
        }
    }

    fn newStage(map: *Map, lightmapped: bool) c.shaderStage_t {
        const r = map.r;
        var stage = std.mem.zeroes(c.shaderStage_t);
        stage.active = c.qtrue;
        stage.stateBits = c.GLS_DEPTHMASK_TRUE;
        stage.rgbGen = map.pick(6, .{ c.CGEN_IDENTITY, c.CGEN_IDENTITY, c.CGEN_IDENTITY_LIGHTING, c.CGEN_CONST, c.CGEN_EXACT_VERTEX, c.CGEN_VERTEX });
        stage.alphaGen = map.pick(5, .{ c.AGEN_IDENTITY, c.AGEN_IDENTITY, c.AGEN_SKIP, c.AGEN_CONST, c.AGEN_VERTEX });
        // what changes, now and then
        if (map.one(25)) stage.rgbGen = map.pick(4, .{ c.CGEN_WAVEFORM, c.CGEN_ONE_MINUS_VERTEX, c.CGEN_ENTITY, c.CGEN_LIGHTING_DIFFUSE });
        if (map.one(25)) stage.alphaGen = map.pick(4, .{ c.AGEN_WAVEFORM, c.AGEN_ONE_MINUS_VERTEX, c.AGEN_LIGHTING_SPECULAR, c.AGEN_PORTAL });
        // (its alpha would be what the batch before left)
        if (stage.rgbGen == c.CGEN_ONE_MINUS_VERTEX and stage.alphaGen == c.AGEN_SKIP) stage.alphaGen = c.AGEN_IDENTITY;
        stage.rgbWave = .{ .func = c.GF_SIN, .base = 0.5, .amplitude = 0.5, .phase = 0.1, .frequency = 1 };
        stage.alphaWave = stage.rgbWave;
        r.bytes(&stage.constantColor);
        stage.adjustColorsForFog = map.pick(2, .{ c.ACFF_NONE, c.ACFF_MODULATE_RGB });
        stage.bundle[0] = map.bundle(c.TCGEN_TEXTURE);
        if (map.one(4)) stage.bundle[0].tcGen = c.TCGEN_LIGHTMAP;
        if (lightmapped or map.one(3)) stage.bundle[1] = map.bundle(c.TCGEN_LIGHTMAP);
        if (!lightmapped and map.one(5)) stage.bundle[1].tcGen = c.TCGEN_TEXTURE;
        return stage;
    }

    fn bundle(map: *Map, tc_gen: c_uint) c.textureBundle_t {
        var b = std.mem.zeroes(c.textureBundle_t);
        b.image[0] = map.newImage();
        b.numImageAnimations = 1;
        b.tcGen = if (map.one(25)) c.TCGEN_ENVIRONMENT_MAPPED else tc_gen;
        if (map.one(20)) {
            const mods = map.arena.allocator().alloc(c.texModInfo_t, 1) catch @panic("memory");
            mods[0] = std.mem.zeroes(c.texModInfo_t);
            mods[0].type = c.TMOD_SCROLL;
            mods[0].scroll = .{ 0.3, 0.7 };
            b.texMods = mods.ptr;
            b.numTexMods = 1;
        }
        return b;
    }

    fn number(map: *Map) f32 {
        return (map.r.float(f32) * 2 - 1) * 500;
    }

    fn drawVert(map: *Map) c.drawVert_t {
        var v = std.mem.zeroes(c.drawVert_t);
        for (&v.xyz) |*x| x.* = map.number();
        for (&v.st, &v.lightmap) |*a, *b| {
            a.* = map.number();
            b.* = map.number();
        }
        v.normal = .{ 0, 0.6, 0.8 };
        map.r.bytes(&v.color);
        return v;
    }

    fn face(map: *Map) !*c.surfaceType_t {
        const points = 3 + map.r.uintLessThan(usize, 20);
        const indexes = 3 * (1 + map.r.uintLessThan(usize, 30));
        const head = @offsetOf(c.srfSurfaceFace_t, "points");
        const size = head + points * 32;
        const bytes = try map.arena.allocator().alignedAlloc(u8, .of(c.srfSurfaceFace_t), size + indexes * 4 + 64);
        @memset(bytes, 0);
        const f: *c.srfSurfaceFace_t = @ptrCast(bytes.ptr);
        f.surfaceType = c.SF_FACE;
        f.plane.normal = .{ 0, 0, 1 };
        f.numPoints = cast(c_int, points);
        f.numIndices = cast(c_int, indexes);
        f.ofsIndices = cast(c_int, size);
        const to: [*][8]f32 = @ptrCast(@alignCast(bytes.ptr + head));
        for (to[0..points]) |*p| {
            const v = map.drawVert();
            p.* = v.xyz ++ v.st ++ v.lightmap ++ [1]f32{@bitCast(v.color)};
        }
        const list: [*]c_uint = @ptrCast(@alignCast(bytes.ptr + size));
        for (list[0..indexes]) |*x| x.* = map.r.uintLessThan(c_uint, cast(c_uint, points));
        return @ptrCast(f);
    }

    fn triangles(map: *Map) !*c.surfaceType_t {
        const alloc = map.arena.allocator();
        const verts = try alloc.alloc(c.drawVert_t, 3 + map.r.uintLessThan(usize, 200));
        for (verts) |*v| v.* = map.drawVert();
        const indexes = try alloc.alloc(c_int, 3 * (1 + map.r.uintLessThan(usize, 200)));
        for (indexes) |*x| x.* = map.r.uintLessThan(u31, cast(u31, verts.len));
        const t = try alloc.create(c.srfTriangles_t);
        t.* = std.mem.zeroes(c.srfTriangles_t);
        t.surfaceType = c.SF_TRIANGLES;
        t.numVerts = cast(c_int, verts.len);
        t.verts = verts.ptr;
        t.numIndexes = cast(c_int, indexes.len);
        t.indexes = indexes.ptr;
        return @ptrCast(t);
    }

    fn grid(map: *Map) !*c.surfaceType_t {
        const alloc = map.arena.allocator();
        // (now and then with more triangles than fit into a batch)
        const most: usize = if (map.one(12)) 63 else 12;
        const w = 2 + map.r.uintLessThan(usize, most);
        const h = 2 + map.r.uintLessThan(usize, most);
        const bytes = try alloc.alignedAlloc(u8, .of(c.srfGridMesh_t), @sizeOf(c.srfGridMesh_t) + w * h * @sizeOf(c.drawVert_t));
        @memset(bytes, 0);
        const g: *c.srfGridMesh_t = @ptrCast(bytes.ptr);
        g.surfaceType = c.SF_GRID;
        g.width = cast(c_int, w);
        g.height = cast(c_int, h);
        for (&g.lodOrigin) |*x| x.* = map.number();
        for ([_]usize{ w, h }, [_]*[*c]f32{ &g.widthLodError, &g.heightLodError }) |n, to| {
            const errors = try alloc.alloc(f32, n);
            for (errors) |*e| e.* = map.r.float(f32) * 2;
            to.* = errors.ptr;
        }
        const verts: [*]c.drawVert_t = @ptrCast(&g.verts);
        for (verts[0 .. w * h]) |*v| v.* = map.drawVert();
        return @ptrCast(g);
    }

    /// The map as back end does it: by shader, fog and whether it is lit, some
    /// with a polygon of the game's in between
    fn drawAll(map: *Map, seed: u64) void {
        var random = std.Random.DefaultPrng.init(seed);
        const r = random.random();
        for (&map.shaders) |*shader| for ([_]c_int{ 0, 1 }) |fog| for ([_]bool{ false, true }) |lit| {
            var begun = false;
            for (map.surfaces) |s| {
                if (s.shader != shader or r.uintLessThan(u32, 6) == 0) continue;
                const mine = r.uintLessThan(u32, 8);
                if ((fog == 1) != (mine == 0) or lit != (mine == 1)) continue;
                if (!begun) {
                    c.RB_BeginSurface(shader, fog);
                    if (mine == 5) still.never();
                }
                begun = true;
                setLights(s.data, if (lit) 5 else 0);
                c.rb_surfaceTable[s.data.*].?(@ptrCast(s.data));
                if (r.uintLessThan(u32, 15) == 0) poly();
            }
            if (begun) c.RB_EndSurface();
        };
    }
};

fn setLights(data: *c.surfaceType_t, bits: c_int) void {
    switch (data.*) {
        c.SF_FACE => @as(*c.srfSurfaceFace_t, @ptrCast(@alignCast(data))).dlightBits[0] = bits,
        c.SF_GRID => @as(*c.srfGridMesh_t, @ptrCast(@alignCast(data))).dlightBits[0] = bits,
        else => @as(*c.srfTriangles_t, @ptrCast(@alignCast(data))).dlightBits[0] = bits,
    }
}

fn poly() void {
    var verts: [4]c.polyVert_t = undefined;
    for (&verts, 0..) |*v, i| v.* = .{ .xyz = .{ cast(f32, i), 7, 9 }, .st = .{ 1, cast(f32, i) }, .modulate = .{ 1, 2, 3, 4 } };
    var p = std.mem.zeroes(c.srfPoly_t);
    p.surfaceType = c.SF_POLY;
    p.numVerts = 4;
    p.verts = &verts;
    // (it leaves these of its vertexes as they are)
    c.RB_CheckOverflow(4, 6);
    const first = cast(usize, c.tess.numVertexes);
    for (first..first + 4) |i| {
        c.tess.texCoords[i][1] = .{ 0, 0 };
        c.tess.normal[i] = @splat(0);
    }
    c.rb_surfaceTable[c.SF_POLY].?(@ptrCast(&p));
}

fn setup() void {
    t_init();
    @memset(std.mem.asBytes(&c.tess.constantColor255), 255); // as R_Init
    c.rhi.Draw = &draw;
    c.rhi.StoreMap = &storeMap;
    const static = struct {
        var world: c.world_t = undefined;
        var fogs: [2]c.fog_t = undefined;
        var images: [3]c.image_t = undefined;
        var lights: [3]c.dlight_t = undefined;
    };
    static.world = std.mem.zeroes(c.world_t);
    static.fogs = @splat(std.mem.zeroes(c.fog_t));
    static.fogs[1].colorInt = 0x44332211;
    static.fogs[1].tcScale = 0.01;
    static.world.fogs = &static.fogs;
    static.world.numfogs = 2;
    c.tr.world = &static.world;
    for (&static.images, 0..) |*image, i| {
        image.* = std.mem.zeroes(c.image_t);
        image.texnum = cast(c_uint, 1000 + i);
    }
    c.tr.whiteImage = &static.images[0];
    c.tr.dlightImage = &static.images[1];
    c.tr.fogImage = &static.images[2];
    for (&static.lights) |*l| {
        l.* = std.mem.zeroes(c.dlight_t);
        l.color = .{ 1, 0.5, 0.2 };
        l.radius = 400;
    }
    c.backEnd = std.mem.zeroes(c.backEndState_t);
    c.backEnd.refdef.floatTime = 12.25;
    c.backEnd.refdef.num_dlights = 3;
    c.backEnd.refdef.dlights = &static.lights;
    c.backEnd.viewParms.@"or".axis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    c.backEnd.@"or" = c.backEnd.viewParms.@"or";
    c.backEnd.currentEntity = &c.tr.worldEntity;
    c.r_dlightMode.*.integer = 1;
    c.r_dlightBrightness.*.value = 2;
    c.r_lodCurveError.*.value = 250;
}

test "the map from the card is the map" {
    setup();
    defer _ = storeMap(0, null);
    const rounds = if (std.c.getenv("STILL_FUZZ")) |n| try std.fmt.parseInt(usize, std.mem.span(n), 10) else 400;
    var triangles: usize = 0;
    var stored: usize = 0;
    for (0..rounds) |round| {
        var random = std.Random.DefaultPrng.init(round);
        c.tr.identityLight = if (round % 3 == 0) 0.5 else 1;
        c.tr.identityLightByte = if (round % 3 == 0) 127 else 255;
        var map: Map = undefined;
        try map.init(random.random());
        defer map.arena.deinit();

        var results: [2]Drawn = .{ .{}, .{} };
        defer for (&results) |*d| d.deinit();
        for (&results, 0..) |*d, on| {
            c.r_mapOnCard.*.integer = cast(c_int, on);
            still.store(map.surfaces);
            into = d;
            for (0..2) |i| map.drawAll(round * 2 + i);
        }
        try testing.expectEqual(0, results[0].stored);
        try testing.expectEqual(results[0].triangles, results[1].triangles);
        try testing.expectEqual(results[0].of.count(), results[1].of.count());
        for (results[0].of.keys(), results[0].of.values()) |key, list| {
            const other = results[1].of.get(key) orelse return error.StateMissing;
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(list.items), std.mem.sliceAsBytes(other.items));
        }
        triangles += results[1].triangles;
        stored += results[1].stored;
    }
    // and the card really had a part in it
    // (what is lit is drawn several times, never from there)
    if (stored * 5 <= triangles) {
        std.debug.print("only {d} of {d} triangles were the card's\n", .{ stored, triangles });
        return error.TooFew;
    }
}

test "without memory on the card all is as before" {
    setup();
    defer _ = storeMap(0, null);
    refuse = true;
    defer refuse = false;
    c.r_mapOnCard.*.integer = 1;
    var random = std.Random.DefaultPrng.init(5);
    var map: Map = undefined;
    try map.init(random.random());
    defer map.arena.deinit();
    given = 0;
    still.store(map.surfaces);
    try testing.expectEqual(1, given);
    for (&map.shaders) |*shader| try testing.expectEqual(0, shader.stillVerts);
    var all: Drawn = .{};
    defer all.deinit();
    into = &all;
    map.drawAll(3);
    try testing.expectEqual(0, all.stored);
    try testing.expect(0 < all.triangles);
}

comptime {
    _ = shade;
    _ = surface;
}
