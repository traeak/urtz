//! The map from the card's vertexes (still.zig) vs. from the batch's: the same
//! surfaces, drawn both ways, give the same triangles with the same vertexes
//! to the last bit, in the same order and the same state.
//!
//! The same for models of one pose (models_kept.zig).
//!
//! STILL_FUZZ=n does n random maps and n times random models (400).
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
    /// its light, if the card works that out
    light: u64,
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

var models_on_card: []Vertex = &.{};

fn storeModels(n: c_int, vertexes: ?*const anyopaque) callconv(.c) c.qboolean {
    gpa.free(models_on_card);
    models_on_card = &.{};
    if (n == 0) return c.qtrue;
    given += 1;
    if (refuse) return c.qfalse;
    const from: [*]const Vertex = @ptrCast(@alignCast(vertexes.?));
    models_on_card = gpa.dupe(Vertex, from[0..cast(usize, n)]) catch @panic("memory");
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
            .normals = @ptrCast(d.normals),
            .st = .{ @ptrCast(d.st[0]), @ptrCast(d.st[1]) },
            .st_stride = .{ cast(usize, d.stStride[0]), cast(usize, d.stStride[1]) },
        });
    }
    const from = switch (d.stored) {
        0 => own,
        c.RHI_STORED_MAP => on_card[cast(usize, d.storedFirst)..],
        else => models_on_card[cast(usize, d.storedFirst)..],
    };
    if (d.normals != null) state.light = std.hash.Wyhash.hash(2, std.mem.asBytes(@as(*const c.gpuModelLight_t, d.modelLight)));

    const got = try into.of.getOrPut(gpa, std.hash.Wyhash.hash(1, std.mem.asBytes(&state)));
    if (!got.found_existing) got.value_ptr.* = .empty;
    const n: usize = cast(usize, d.numIndexes);
    try testing.expectEqual(0, n % 3);
    var i: usize = 0;
    while (i < n) : (i += 3) {
        var tri: Triangle = undefined;
        for (&tri, d.indexes[i..][0..3]) |*v, index| {
            v.* = from[index];
            if (d.image[1] == null and d.normals == null) v.st1 = .{ 0, 0 }; // not looked at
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
    c.rhi.StoreModels = &storeModels;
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

// ---- random models -----------------------------------------------------------

const Models = struct {
    map: Map,
    shaders: [12]c.shader_t = undefined,
    models: [6]c.model_t = undefined,
    entities: [8]c.trRefEntity_t = undefined,

    /// A stage of the kind that models have: mostly lit, and nothing else
    fn stageOf(m: *Models) c.shaderStage_t {
        const map = &m.map;
        var stage = std.mem.zeroes(c.shaderStage_t);
        stage.active = c.qtrue;
        stage.stateBits = c.GLS_DEPTHMASK_TRUE;
        stage.rgbGen = c.CGEN_LIGHTING_DIFFUSE;
        stage.alphaGen = map.pick(2, .{ c.AGEN_IDENTITY, c.AGEN_SKIP });
        if (map.one(10)) stage.rgbGen = map.pick(3, .{ c.CGEN_ENTITY, c.CGEN_IDENTITY, c.CGEN_WAVEFORM });
        if (map.one(14)) stage.alphaGen = map.pick(3, .{ c.AGEN_ENTITY, c.AGEN_LIGHTING_SPECULAR, c.AGEN_CONST });
        // (their alpha would be what the batch before left)
        if (stage.rgbGen != c.CGEN_LIGHTING_DIFFUSE and stage.alphaGen == c.AGEN_SKIP) stage.alphaGen = c.AGEN_IDENTITY;
        stage.rgbWave = .{ .func = c.GF_SIN, .base = 0.5, .amplitude = 0.5, .phase = 0.1, .frequency = 1 };
        stage.bundle[0] = map.bundle(c.TCGEN_TEXTURE);
        if (map.one(25)) stage.bundle[1] = map.bundle(c.TCGEN_TEXTURE);
        return stage;
    }

    fn shaderOf(m: *Models, shader: *c.shader_t, index: usize) !void {
        const map = &m.map;
        shader.* = std.mem.zeroes(c.shader_t);
        shader.index = cast(c_int, index);
        shader.sort = 3;
        shader.multitextureEnv = c.GL_MODULATE;
        shader.cullType = map.pick(3, .{ c.CT_FRONT_SIDED, c.CT_BACK_SIDED, c.CT_TWO_SIDED });
        shader.needsNormal = c.qtrue;
        shader.entityMergable = @intFromBool(map.one(12));
        shader.fogPass = if (map.one(2)) c.FP_EQUAL else c.FP_NONE;
        const plain = map.one(4);
        const layered = !plain and map.one(2);
        shader.optimalStageIteratorFunc = if (plain) &c.RB_StageIteratorVertexLitTexture else &c.RB_StageIteratorGeneric;
        const count: usize = if (plain) 1 else if (layered) 3 + map.r.uintLessThan(usize, 2) else 1 + map.r.uintLessThan(usize, 3);
        const list = try map.arena.allocator().alloc(c.shaderStage_t, count);
        for (list, 0..) |*stage, i| {
            stage.* = m.stageOf();
            shader.stages[i] = stage;
        }
        if (layered) {
            for (list[0..3], [_]c_uint{ c.GLS_DEPTHMASK_TRUE, c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE, c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA }) |*stage, bits| {
                stage.rgbGen = c.CGEN_LIGHTING_DIFFUSE;
                stage.alphaGen = c.AGEN_IDENTITY;
                stage.stateBits = bits;
                stage.bundle[1].image[0] = null;
            }
            list[2].bundle[0] = list[0].bundle[0];
            list[1].bundle[0].tcGen = c.TCGEN_ENVIRONMENT_MAPPED;
            if (list[1].bundle[0].numTexMods != 0 and map.one(2)) list[1].bundle[0].texMods[0].type = c.TMOD_ENTITY_TRANSLATE;
        }
        shader.numUnfoggedPasses = cast(c_int, count);
        if (map.one(12)) {
            shader.numDeforms = 1;
            shader.deforms[0].deformation = c.DEFORM_MOVE;
            shader.deforms[0].moveVector = .{ 3, 2, 1 };
            shader.deforms[0].deformationWave = .{ .func = c.GF_SIN, .base = 1, .amplitude = 2, .phase = 0, .frequency = 1 };
        }
    }

    /// A file as it is in memory, its surfaces at odd places
    fn modelOf(m: *Models, frames: usize) !*c.md3Header_t {
        const r = m.map.r;
        var bytes: std.ArrayList(u8) = .empty;
        const alloc = m.map.arena.allocator();
        const head = @sizeOf(c.md3Header_t) + 4 * r.uintLessThan(usize, 3);
        try bytes.appendNTimes(alloc, 0, head);
        const num = 1 + r.uintLessThan(usize, 4);
        for (0..num) |_| {
            const verts = 3 + r.uintLessThan(usize, if (m.map.one(10)) c.SHADER_MAX_VERTEXES - 4 else 200);
            const tris = 1 + r.uintLessThan(usize, if (m.map.one(10)) c.SHADER_MAX_INDEXES / 3 - 1 else 200);
            var s = std.mem.zeroes(c.md3Surface_t);
            s.ident = c.SF_MD3;
            s.numFrames = cast(c_int, frames);
            s.numVerts = cast(c_int, verts);
            s.numTriangles = cast(c_int, tris);
            s.ofsTriangles = @sizeOf(c.md3Surface_t);
            s.ofsSt = s.ofsTriangles + cast(c_int, tris * 12);
            s.ofsXyzNormals = s.ofsSt + cast(c_int, verts * 8);
            s.ofsEnd = s.ofsXyzNormals + cast(c_int, verts * frames * 8);
            try bytes.appendSlice(alloc, std.mem.asBytes(&s));
            for (0..tris * 3) |_| try bytes.appendSlice(alloc, std.mem.asBytes(&r.uintLessThan(u32, cast(u32, verts))));
            for (0..verts * 2) |_| try bytes.appendSlice(alloc, std.mem.asBytes(&m.map.number()));
            const at = bytes.items.len;
            try bytes.appendNTimes(alloc, 0, verts * frames * 8);
            r.bytes(bytes.items[at..]);
        }
        const all = try alloc.alignedAlloc(u8, .of(c.md3Header_t), bytes.items.len);
        @memcpy(all, bytes.items);
        const header: *c.md3Header_t = @ptrCast(all.ptr);
        header.numFrames = cast(c_int, frames);
        header.numSurfaces = cast(c_int, num);
        header.ofsSurfaces = cast(c_int, head);
        return header;
    }

    fn init(m: *Models, r: std.Random) !void {
        m.map = .{ .arena = .init(gpa), .r = r };
        for (&m.map.images, 0..) |*image, i| {
            image.* = std.mem.zeroes(c.image_t);
            image.texnum = cast(c_uint, i + 1);
        }
        for (&m.shaders, 0..) |*shader, i| {
            m.map.used = i * 6;
            try m.shaderOf(shader, i);
        }
        for (&m.models, 0..) |*model, i| {
            model.* = std.mem.zeroes(c.model_t);
            model.type = c.MOD_MESH;
            const frames: usize = if (m.map.one(4)) 3 else 1;
            // (its levels of detail: another file, or the same one again)
            for (model.md3[0..2]) |*level| level.* = try m.modelOf(frames);
            model.md3[2] = model.md3[1];
            c.tr.models[i] = model;
        }
        c.tr.numModels = m.models.len;
        for (&m.entities) |*ent| {
            ent.* = std.mem.zeroes(c.trRefEntity_t);
            ent.e.reType = c.RT_MODEL;
            ent.e.hModel = 1; // (not one of the map)
            r.bytes(&ent.e.shaderRGBA);
            ent.e.shaderTexCoord = .{ m.map.number(), m.map.number() };
            ent.e.axis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
            for (&ent.ambientLight, &ent.directedLight) |*a, *b| {
                a.* = r.float(f32) * 99;
                b.* = r.float(f32) * 200;
            }
            ent.lightDir = .{ 0, 0.6, 0.8 };
        }
    }

    /// As the back end does it: a batch for each shader and entity
    fn drawAll(m: *Models, seed: u64) void {
        var random = std.Random.DefaultPrng.init(seed);
        const r = random.random();
        defer c.backEnd.currentEntity = &c.tr.worldEntity;
        for (0..40) |_| {
            const ent = &m.entities[r.uintLessThan(usize, m.entities.len)];
            c.backEnd.currentEntity = ent;
            c.RB_BeginSurface(&m.shaders[r.uintLessThan(usize, m.shaders.len)], @intFromBool(r.uintLessThan(u32, 10) == 0));
            if (r.uintLessThan(u32, 15) == 0) still.never();
            for (0..1 + r.uintLessThan(usize, 3)) |_| {
                const model = &m.models[r.uintLessThan(usize, m.models.len)];
                const md3 = model.md3[r.uintLessThan(usize, 3)];
                ent.e.frame = if (md3.*.numFrames == 1) 0 else r.uintLessThan(u31, cast(u31, md3.*.numFrames));
                ent.e.oldframe = if (md3.*.numFrames == 1) 0 else r.uintLessThan(u31, cast(u31, md3.*.numFrames));
                ent.e.backlerp = r.float(f32);
                var next = @as([*]const u8, @ptrCast(md3)) + cast(usize, md3.*.ofsSurfaces);
                for (0..cast(usize, md3.*.numSurfaces)) |_| {
                    const s: *align(1) const c.md3Surface_t = @ptrCast(next);
                    c.rb_surfaceTable[c.SF_MD3].?(@ptrCast(@alignCast(@constCast(next))));
                    next += cast(usize, s.ofsEnd);
                }
                if (r.uintLessThan(u32, 15) == 0) poly();
            }
            c.RB_EndSurface();
        }
    }
};

test "models from the card are the models" {
    setup();
    defer _ = storeModels(0, null);
    defer c.tr.numModels = 0;
    const rounds = if (std.c.getenv("STILL_FUZZ")) |n| try std.fmt.parseInt(usize, std.mem.span(n), 10) else 400;
    defer for ([_]*c.cvar_t{ c.r_modelLight, c.r_mergeLayers, c.r_modelsOnCard }) |v| {
        v.integer = 0;
    };
    var triangles: usize = 0;
    var stored: usize = 0;
    for (0..rounds) |round| {
        var random = std.Random.DefaultPrng.init(round);
        c.tr.identityLight = 1;
        c.tr.identityLightByte = 255;
        c.r_modelLight.*.integer = @intFromBool(round % 8 != 0);
        c.r_mergeLayers.*.integer = @intFromBool(round % 5 != 0);
        var m: Models = undefined;
        try m.init(random.random());
        defer m.map.arena.deinit();

        refuse = round % 50 == 49;
        defer refuse = false;
        var results: [2]Drawn = .{ .{}, .{} };
        defer for (&results) |*d| d.deinit();
        for (&results, 0..) |*d, on| {
            c.r_modelsOnCard.*.integer = cast(c_int, on);
            c.R_PrepareModels();
            into = d;
            m.drawAll(round);
        }
        try testing.expectEqual(0, results[0].stored);
        try testing.expectEqual(results[0].triangles, results[1].triangles);
        try testing.expectEqual(results[0].of.count(), results[1].of.count());
        for (results[0].of.keys(), results[0].of.values()) |key, list| {
            const other = results[1].of.get(key) orelse return error.StateMissing;
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(list.items), std.mem.sliceAsBytes(other.items));
        }
        if (refuse or c.r_modelLight.*.integer == 0) try testing.expectEqual(0, results[1].stored);
        triangles += results[1].triangles;
        stored += results[1].stored;
    }
    if (stored * 6 <= triangles) {
        std.debug.print("only {d} of {d} triangles were the card's\n", .{ stored, triangles });
        return error.TooFew;
    }
}

comptime {
    _ = shade;
    _ = surface;
}
