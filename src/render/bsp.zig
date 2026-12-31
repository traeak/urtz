//! The world map loader for the renderer: replaces code/renderer/tr_bsp.c
//! (kept as the test's reference).  RE_LoadWorldMap reads a .bsp through
//! src/bsp/bsp.zig into s_worldData, the renderer's world_t: shaders,
//! lightmaps, planes, fogs, surfaces (faces, patches, triangle soups,
//! flares), the leaf surface lists, the node tree, inline models,
//! visibility, the entity string and the light grid.
//!
//! Patch subdivision is in curve.zig and LoD crack stitching in stitch.zig.
//!
//! The same maps give the same world, in the same order of shader, image and
//! model registration, with the same messages.  What tr_bsp.c took on trust
//! is checked: lumps lie within the file; vertex and index ranges, index
//! values, patch sizes, leaf surface lists and values, node planes and
//! children, submodel surface ranges, fog brushes and sides are in range;
//! the node tree is a tree no deeper than bsp.max_tree_depth; leaf clusters
//! and areas, the visibility rows and the light grid fit what reads them;
//! shader names are terminated, and so is the entity string.  A map that
//! fails drops (ERR_DROP) with a message.  Cosmetic numbers out of range (a
//! surface's fog, a lightmap number below LIGHTMAP_2D, a fog's visible side)
//! are set to nothing, with a warning, as tr_bsp.c did for faces of too
//! many points.
const std = @import("std");
const cast = @import("cast").cast;
const bsp = @import("bsp");
const curve = @import("curve.zig");
const stitch = @import("stitch.zig");
const c = @import("renderer_c");
const pictures = @import("pictures.zig");
const sway = @import("sway.zig");
const light_pages = @import("light_pages.zig");
const relief = @import("relief.zig");
const at_hand = @import("at_hand.zig");

const vec3 = [3]f32;

// ---- the renderer's world (tr_local.h); checked by the test's layout table --

pub const Plane = extern struct { normal: vec3, dist: f32, type: u8, signbits: u8, pad: [2]u8 };
pub const DrawVert = bsp.DrawVert;

/// surfaceType_t (without RAVENMD4).
pub const SF = struct {
    pub const bad: c_int = 0;
    pub const skip: c_int = 1;
    pub const face: c_int = 2;
    pub const grid: c_int = 3;
    pub const triangles: c_int = 4;
    pub const flare: c_int = 8;
};

pub const FogParms = extern struct { color: vec3, depthForOpaque: f32 };

pub const Fog = extern struct {
    originalBrushNumber: c_int,
    bounds: [2]vec3,
    colorInt: c_uint,
    tcScale: f32,
    parms: FogParms,
    hasSurface: c_int,
    surface: [4]f32,
};

pub const VERTEXSIZE = 8;

pub const SurfaceFace = extern struct {
    surfaceType: c_int,
    plane: Plane,
    dlightBits: [2]c_int,
    numPoints: c_int,
    numIndices: c_int,
    ofsIndices: c_int,
    /// 1 + where its vertexes are on the graphics card, or 0 (still.zig)
    still: c_int,
    points: [1][VERTEXSIZE]f32,
};

pub const Triangles = extern struct {
    surfaceType: c_int,
    dlightBits: [2]c_int,
    bounds: [2]vec3,
    localOrigin: vec3,
    radius: f32,
    numIndexes: c_int,
    indexes: ?[*]c_int,
    numVerts: c_int,
    verts: ?[*]DrawVert,
    /// 1 + where its vertexes are on the graphics card, or 0 (still.zig)
    still: c_int,
};

pub const Flare = extern struct { surfaceType: c_int, origin: vec3, normal: vec3, color: vec3 };

pub const GridMesh = curve.GridMesh;

pub const Surface = extern struct {
    viewCount: c_int,
    /// (at_hand.zig, with those below)
    face: c_int = 0,
    shader: ?*anyopaque,
    fogIndex: c_int,
    lit: c_int = 0,
    data: ?*c_int,
    normal: vec3 = @splat(0),
    dist: f32 = 0,
};

pub const CONTENTS_NODE = -1;

pub const Node = extern struct {
    contents: c_int,
    visframe: c_int,
    mins: vec3,
    maxs: vec3,
    parent: ?*Node,
    plane: ?*Plane,
    children: [2]?*Node,
    cluster: c_int,
    area: c_int,
    firstmarksurface: ?[*]?*Surface,
    nummarksurfaces: c_int,
};

pub const BModel = extern struct { bounds: [2]vec3, firstSurface: ?[*]Surface, numSurfaces: c_int };

pub const MAX_QPATH = 64;

pub const World = extern struct {
    name: [MAX_QPATH]u8,
    baseName: [MAX_QPATH]u8,
    dataSize: c_int,
    numShaders: c_int,
    shaders: ?[*]bsp.Shader,
    bmodels: ?[*]BModel,
    numplanes: c_int,
    planes: ?[*]Plane,
    numnodes: c_int,
    numDecisionNodes: c_int,
    nodes: ?[*]Node,
    numsurfaces: c_int,
    surfaces: ?[*]Surface,
    nummarksurfaces: c_int,
    marksurfaces: ?[*]?*Surface,
    numfogs: c_int,
    fogs: ?[*]Fog,
    lightGridOrigin: vec3,
    lightGridSize: vec3,
    lightGridInverseSize: vec3,
    lightGridBounds: [3]c_int,
    lightGridData: ?[*]u8,
    numClusters: c_int,
    clusterBytes: c_int,
    vis: ?[*]const u8,
    novis: ?[*]u8,
    entityString: ?[*:0]u8,
    entityParsePoint: ?[*:0]u8,
};

/// The world; tr.world points here once a map has loaded.
pub export var s_worldData: World = std.mem.zeroes(World);

comptime {
    for (.{
        .{ World, c.world_t }, .{ Fog, c.fog_t },          .{ BModel, c.bmodel_t },
        .{ Node, c.mnode_t },  .{ Surface, c.msurface_t }, .{ Plane, c.cplane_t },
    }) |t| std.debug.assert(@sizeOf(t[0]) == @sizeOf(t[1]));
}

// ---- the rest of the renderer -----------------------------------------------

const Settings = struct {
    lightShift: c_int,
    /// r_vertexLight, or hardware that needs it
    vertexLight: bool,
    lightmapMode: c_int,
    externalVis: ?[*]const u8,
};

fn byVertex() bool {
    return c.r_vertexLight.*.integer != 0 or c.glConfig.hardwareType == c.GLHW_PERMEDIA2;
}

/// A map is about to be loaded
fn begin() Settings {
    const tr = &c.tr;
    if (tr.worldMapLoaded != 0) c.ri.Error.?(c.ERR_DROP, "ERROR: attempted to redundantly load world map\n");
    tr.worldMapLoaded = c.qtrue;

    // where the sun is, unless a shader says otherwise
    tr.sunDirection = .{ 0.45, 0.3, 0.9 };
    _ = c.VectorNormalize(&tr.sunDirection);

    return .{
        .lightShift = c.r_mapOverBrightBits.*.integer - tr.overbrightBits,
        .vertexLight = byVertex(),
        .lightmapMode = c.r_lightmap.*.integer,
        .externalVis = tr.externalVisData,
    };
}

/// The visibility that the collision map has read already
export fn RE_SetWorldVisData(vis: ?[*]const u8) void {
    c.tr.externalVisData = vis;
}

/// ShaderForShaderNum, from the shader's name
fn findShader(shader_name: [*:0]const u8, lightmap_num: c_int) *c.shader_t {
    const lightmap: c_int = if (c.r_fullbright.*.integer != 0)
        c.LIGHTMAP_WHITEIMAGE
    else if (byVertex())
        c.LIGHTMAP_BY_VERTEX
    else
        lightmap_num;
    const shader: *c.shader_t = c.R_FindShader(shader_name, lightmap, c.qtrue);
    // one with errors, or all but the sky for r_singleShader
    if (shader.defaultShader != 0 or (c.r_singleShader.*.integer != 0 and shader.isSky == 0)) return c.tr.defaultShader;
    return shader;
}

/// What a fog's shader says of it
fn fogFromShader(shader_name: [*:0]const u8, out: *Fog) void {
    const parms = c.R_FindShader(shader_name, c.LIGHTMAP_NONE, c.qtrue).*.fogParms;
    const light = c.tr.identityLight;
    out.parms = .{ .color = parms.color, .depthForOpaque = parms.depthForOpaque };
    out.colorInt = c.ColorBytes4(parms.color[0] * light, parms.color[1] * light, parms.color[2] * light, 1);
    const depth = if (parms.depthForOpaque < 1) 1 else parms.depthForOpaque;
    out.tcScale = 1 / (depth * 8);
}

/// The model "*i" for one in the map; false when there is no room
fn addSubmodel(i: usize, bmodel: *BModel) bool {
    const model: *c.model_t = c.R_AllocModel() orelse return false;
    model.type = c.MOD_BRUSH;
    model.bmodel = @ptrCast(bmodel);
    c.Com_sprintf(&model.name, model.name.len, "*%d", cast(c_int, i));
    return true;
}

const Word = [c.MAX_TOKEN_CHARS]u8;

/// The next word of the worldspawn; false at its end
fn takeWord(text: *[*c]u8, out: *Word) bool {
    const token = c.COM_ParseExt(text, c.qtrue);
    if (token[0] == 0 or token[0] == '}') return false;
    c.Q_strncpyz(out, token, out.len);
    return true;
}

/// Ends the first half of "old;new" and gives the second
fn splitRemap(value: *Word, key: [*:0]const u8) ?[*:0]u8 {
    const all = std.mem.sliceTo(value, 0);
    const at = std.mem.indexOfScalar(u8, all, ';') orelse {
        c.ri.Printf.?(c.PRINT_WARNING, "WARNING: no semi colon in %s '%s'\n", key, value);
        return null;
    };
    value[at] = 0;
    return @ptrCast(value[at + 1 ..]);
}

/// The worldspawn's keys: shaders to replace and the light grid's size
fn worldspawn(entities: [*:0]u8, light_grid_size: *vec3) void {
    var text: [*c]u8 = entities;
    if (c.COM_ParseExt(&text, c.qtrue)[0] != '{') return;

    var key_buf: Word = undefined;
    var value: Word = undefined;
    while (takeWord(&text, &key_buf) and takeWord(&text, &value)) {
        const key = std.mem.sliceTo(&key_buf, 0);
        if (std.mem.startsWith(u8, key, "vertexremapshader")) {
            // only for vertex lighting
            const new = splitRemap(&value, "vertexshaderremap") orelse return;
            if (c.r_vertexLight.*.integer != 0) c.R_RemapShader(&value, new, "0");
        } else if (std.mem.startsWith(u8, key, "remapshader")) {
            const new = splitRemap(&value, "shaderremap") orelse return;
            c.R_RemapShader(&value, new, "0");
        } else if (std.ascii.eqlIgnoreCase(key, "gridsize")) {
            // what it doesn't give stays
            const size = light_grid_size;
            _ = sscanf(&value, "%f %f %f", &size[0], &size[1], &size[2]);
        }
    }
}

/// For the client game: the next word of the entities; false after the last,
/// and then from the start again
export fn R_GetEntityToken(buffer: [*c]u8, size: c_int) c.qboolean {
    const w = &s_worldData;
    const token = c.COM_Parse(@ptrCast(&w.entityParsePoint));
    c.Q_strncpyz(buffer, token, size);
    if (w.entityParsePoint != null and token[0] != 0) return c.qtrue;
    w.entityParsePoint = w.entityString;
    return c.qfalse;
}

extern fn sscanf(s: [*c]const u8, fmt: [*:0]const u8, ...) c_int;

extern fn COM_SkipPath(path: [*:0]u8) [*:0]u8;
extern fn COM_StripExtension(in: [*:0]const u8, out: [*]u8) void;

const LIGHTMAP_2D = -4;
const LIGHTMAP_BY_VERTEX = -3;
const LIGHTMAP_NONE = -1;
const LIGHTMAP_SIZE = 128;
const MAX_LIGHTMAPS = 256;
const MAX_FACE_POINTS = 64;
const MAX_PATCH_SIZE = 32;
const MAX_GRID_SIZE = 65;
const SURF_NODRAW = 0x80;
/// As the collision map: areas whose bits fit a snapshot's area mask, and
/// clusters few enough for a PVS row of reasonable size.
const MAX_AREAS = 256;
const MAX_CLUSTERS = 1 << 20;

const BSP_VERSION = 46;

// ---- loading -----------------------------------------------------------------

/// The map file, freed before a refusal (ri.Error does not return).
var file_buffer: ?[*]u8 = null;

/// The message, cut short if it does not fit.
fn format(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch {
        buf[buf.len - 1] = 0;
        return buf[0 .. buf.len - 1 :0];
    };
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    const msg = format(&buf, fmt, args);
    if (file_buffer) |b| c.ri.FS_FreeFile.?(b);
    file_buffer = null;
    c.ri.Error.?(c.ERR_DROP, "%s", msg.ptr);
    unreachable; // Error doesn't return
}

fn print(warning: bool, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = format(&buf, fmt, args);
    c.ri.Printf.?(if (warning) c.PRINT_WARNING else c.PRINT_ALL, "%s", msg.ptr);
}

fn name() []const u8 {
    return std.mem.sliceTo(&s_worldData.name, 0);
}

/// n zeroed T on the hunk (h_low).
fn alloc(comptime T: type, n: i64) [*]T {
    return @ptrCast(@alignCast(allocBytes(@sizeOf(T) * n)));
}

fn allocBytes(size: i64) [*]u8 {
    if (std.math.maxInt(c_int) < size) fail("RE_LoadWorldMap: {s} is too large", .{name()});
    return @ptrCast(c.ri.Hunk_Alloc.?(cast(c_int, size), c.h_low) orelse fail("RE_LoadWorldMap: out of memory", .{}));
}

/// first ..< first + n lies within 0 ..< len.
fn inRange(first: i64, n: i64, len: usize) bool {
    return 0 <= first and 0 <= n and first + n <= cast(i64, len);
}

fn count(n: usize) c_int {
    return cast(c_int, n);
}

/// A shader name from the file, terminated (R_FindShader keeps 63
/// characters of it in any case).
fn shaderName(raw: [64]u8) [64:0]u8 {
    var out: [64:0]u8 = @splat(0);
    const len = std.mem.indexOfScalar(u8, &raw, 0) orelse 63;
    @memcpy(out[0..len], raw[0..len]);
    return out;
}

fn planeType(n: vec3) u8 {
    if (n[0] == 1.0) return 0;
    if (n[1] == 1.0) return 1;
    if (n[2] == 1.0) return 2;
    return 3;
}

fn signbits(n: vec3) u8 {
    var bits: u8 = 0;
    for (0..3) |j| {
        if (n[j] < 0) bits |= @as(u8, 1) << @intCast(j);
    }
    return bits;
}

fn dot(a: vec3, b: vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

const Loader = struct {
    file: bsp.File,
    settings: Settings,
    /// Surfaces whose fog or lightmap number was out of range.
    bad_fogs: u32 = 0,
    bad_lightmaps: u32 = 0,
    /// The file from the first lightmap on
    lightmap_data: []const u8 = &.{},
    /// 2: after each comes one of where its light comes from (relief.zig), and
    /// the numbers here are those of the pairs
    every: usize = 1,
    max_intensity: f32 = 0,
    /// r_mergeLightmaps
    merged: ?Merged = null,

    const Merged = struct { layout: light_pages.Layout, pages: usize, n: usize };

    fn lump(l: *const Loader, which: bsp.Lump) []const u8 {
        return l.file.lump(which) orelse
            fail("RE_LoadWorldMap: {s} has a lump outside the file ({d})", .{ name(), @backingInt(which) });
    }

    /// The lump as records, or "funny lump size".
    fn table(l: *const Loader, comptime T: type, which: bsp.Lump) bsp.Table(T) {
        return bsp.Table(T).init(l.lump(which)) orelse fail("LoadMap: funny lump size in {s}", .{name()});
    }

    /// R_ColorShiftLightingBytes: the overbright shift, normalized by color
    /// instead of saturating to white.
    fn colorShift(l: *const Loader, in: [4]u8) [4]u8 {
        const shift = l.settings.lightShift;
        var wide: [3]i64 = undefined;
        for (0..3) |j| {
            const v: i64 = in[j];
            wide[j] = if (0 <= shift) v << @intCast(@min(shift, 31)) else if (shift < -31) 0 else v >> @intCast(-shift);
        }
        if (255 < (wide[0] | wide[1] | wide[2])) {
            const max = @max(wide[0], wide[1], wide[2]);
            for (&wide) |*v| v.* = @divTrunc(v.* * 255, max);
        }
        return .{ @truncate(@as(u64, @bitCast(wide[0]))), @truncate(@as(u64, @bitCast(wide[1]))), @truncate(@as(u64, @bitCast(wide[2]))), in[3] };
    }

    fn shaders(l: *Loader) void {
        const t = l.table(bsp.Shader, .shaders);
        const out = alloc(bsp.Shader, cast(i64, t.len()));
        for (0..t.len()) |i| out[i] = t.get(i);
        s_worldData.shaders = out;
        s_worldData.numShaders = count(t.len());
    }

    fn lightmaps(l: *Loader) void {
        const buf = l.lump(.lightmaps);
        if (buf.len == 0) return;
        const size = LIGHTMAP_SIZE * LIGHTMAP_SIZE * 3;
        if (relief.directed(l.lump(.entities), buf.len / size) and l.inPairs()) l.every = 2;
        var n: c_int = count(buf.len / size / l.every);
        if (n == 1 and l.every == 1) {
            //FIXME: HACK: maps with only one lightmap turn up fullbright for some reason.
            //this avoids this, but isn't the correct solution.
            n += 1;
        } else if (MAX_LIGHTMAPS <= n) {
            print(true, "WARNING: number of lightmaps > MAX_LIGHTMAPS\n", .{});
            n = MAX_LIGHTMAPS;
        }
        // about to send images to the card
        c.R_SyncRenderThread();
        c.tr.numLightmaps = n;

        // if we are in r_vertexLight mode, we don't need the lightmaps at all
        if (l.settings.vertexLight) return;

        l.lightmap_data = l.file.data[@intFromPtr(buf.ptr) - @intFromPtr(l.file.data.ptr) ..];
        if (c.r_mergeLightmaps.*.integer == 0 or !l.mergeLightmaps(buf.len / size / l.every)) {
            for (0..cast(usize, n)) |i| l.ownLightmap(i, i);
        }
        if (l.settings.lightmapMode == 2) {
            print(false, "Brightest lightmap value: {d}\n", .{cast(c_int, l.max_intensity * 255)});
        }
    }

    /// Whether surfaces have only the first of each two lightmaps
    fn inPairs(l: *Loader) bool {
        const all = l.table(bsp.Surface, .surfaces);
        for (0..all.len()) |i| {
            const lm = all.get(i).lightmap_num;
            if (0 < lm and @rem(lm, 2) != 0) return false;
        }
        return true;
    }

    /// A surface's lightmap
    fn lightmapOf(l: *const Loader, ds: bsp.Surface) i32 {
        return if (0 < ds.lightmap_num) @divTrunc(ds.lightmap_num, cast(i32, l.every)) else ds.lightmap_num;
    }

    /// Where the light of tr.lightmaps[to] comes from, for r_relief
    fn directions(l: *Loader, to: usize, pixels: []light_pages.Pixel, width: usize, height: usize) void {
        if (!l.wantsDirections() or c.tr.lightmaps[to] == null) return;
        c.tr.lightmaps[to].*.relief = c.R_CreateImage(c.va(@constCast("*lightfrom%d"), cast(c_int, to)), @ptrCast(pixels.ptr), cast(c_int, width), cast(c_int, height), c.qfalse, c.qfalse, c.GL_CLAMP);
    }

    fn wantsDirections(l: *const Loader) bool {
        return l.every == 2 and 0 < c.r_relief.*.value;
    }

    /// The file's `i`th lightmap as an image of its own, tr.lightmaps[to]
    fn ownLightmap(l: *Loader, i: usize, to: usize) void {
        var image: light_pages.Tile = undefined;
        l.lightmapPixels(i, &image);
        c.tr.lightmaps[to] = c.R_CreateImage(c.va(@constCast("*lightmap%d"), cast(c_int, to)), @ptrCast(&image), LIGHTMAP_SIZE, LIGHTMAP_SIZE, c.qfalse, c.qfalse, c.GL_CLAMP);
        if (!l.wantsDirections()) return;
        l.directionPixels(i, &image);
        l.directions(to, &image, LIGHTMAP_SIZE, LIGHTMAP_SIZE);
    }

    /// r_mergeLightmaps: all on a few pages, the first of tr.lightmaps.  The
    /// numbers after those are the single ones', for what can't use a page
    /// (litShader).  False if they are to stay single.
    fn mergeLightmaps(l: *Loader, n: usize) bool {
        if (n < 2) return false;
        const layout = light_pages.Layout.init(n, cast(usize, std.math.clamp(c.glConfig.maxTextureSize, 0, 2048))) orelse return false;
        const pages = layout.pages(n);
        if (MAX_LIGHTMAPS < pages + n) return false;
        const memory = std.heap.page_allocator;
        const page = memory.alloc(light_pages.Pixel, layout.width * layout.height) catch return false;
        defer memory.free(page);
        for (0..pages) |p| {
            @memset(page, .{ 0, 0, 0, 255 });
            const first = p * layout.room();
            for (first..@min(first + layout.room(), n)) |i| {
                var image: light_pages.Tile = undefined;
                l.lightmapPixels(i, &image);
                layout.put(page, i, &image);
            }
            c.tr.lightmaps[p] = c.R_CreateImage(c.va(@constCast("*lightmap%d"), cast(c_int, p)), @ptrCast(page.ptr), cast(c_int, layout.width), cast(c_int, layout.height), c.qfalse, c.qfalse, c.GL_CLAMP);
            if (!l.wantsDirections()) continue;
            @memset(page, .{ 128, 128, 128, 255 });
            for (first..@min(first + layout.room(), n)) |i| {
                var image: light_pages.Tile = undefined;
                l.directionPixels(i, &image);
                layout.put(page, i, &image);
            }
            l.directions(p, page, layout.width, layout.height);
        }
        c.tr.numLightmaps = cast(c_int, pages + n);
        l.merged = .{ .layout = layout, .pages = pages, .n = n };
        return true;
    }

    /// Where the light of the `i`th comes from
    fn directionPixels(l: *Loader, i: usize, image: *light_pages.Tile) void {
        const size = LIGHTMAP_SIZE * LIGHTMAP_SIZE * 3;
        const src = l.lightmap_data[(2 * i + 1) * size ..][0..size]; // (within the lump: directed)
        for (image, 0..) |*to, j| to.* = src[j * 3 ..][0..3].* ++ [1]u8{255};
    }

    fn lightmapPixels(l: *Loader, i: usize, image: *light_pages.Tile) void {
        const size = LIGHTMAP_SIZE * LIGHTMAP_SIZE * 3;
        // The second lightmap of the hack lies past the lump: what
        // follows it in the file, and zeros past the file's end.
        var src: [size]u8 = @splat(0);
        const data = l.lightmap_data;
        const from = @min(i * l.every * size, data.len);
        const avail = data[from..][0..@min(size, data.len - from)];
        @memcpy(src[0..avail.len], avail);
        for (image, 0..) |*to, j| {
            const px = src[j * 3 ..][0..3];
            if (l.settings.lightmapMode == 2) {
                // color code by intensity as development tool (FIXME: check range)
                var intensity = 0.33 * cast(f32, px[0]) + 0.685 * cast(f32, px[1]) + 0.063 * cast(f32, px[2]);
                if (255 < intensity) intensity = 1.0 else intensity /= 255.0;
                if (l.max_intensity < intensity) l.max_intensity = intensity;
                const rgb = hsvToRgb(intensity, 1.0, 0.5);
                for (0..3) |k| to[k] = cast(u8, rgb[k] * 255);
            } else {
                const color = l.colorShift(.{ px[0], px[1], px[2], 0 });
                to[0..3].* = color[0..3].*;
            }
            to[3] = 255;
        }
    }

    fn planes(l: *Loader) void {
        const t = l.table(bsp.Plane, .planes);
        // (twice as many, as tr_bsp.c allocated)
        const out = alloc(Plane, 2 * cast(i64, t.len()));
        for (0..t.len()) |i| {
            const in = t.get(i);
            out[i] = .{ .normal = in.normal, .dist = in.dist, .type = planeType(in.normal), .signbits = signbits(in.normal), .pad = .{ 0, 0 } };
        }
        s_worldData.planes = out;
        s_worldData.numplanes = count(t.len());
    }

    fn plane(n: i32) *Plane {
        return &s_worldData.planes.?[cast(usize, n)];
    }

    fn validPlane(n: i32) bool {
        return 0 <= n and n < s_worldData.numplanes;
    }

    fn fogs(l: *Loader) void {
        const t = l.table(bsp.Fog, .fogs);
        const n = t.len();
        // create fog strucutres for them
        s_worldData.numfogs = count(n + 1);
        s_worldData.fogs = alloc(Fog, cast(i64, n + 1));
        if (n == 0) return;

        const brushes = l.table(bsp.Brush, .brushes);
        const sides = l.table(bsp.BrushSide, .brush_sides);
        for (0..n) |i| {
            const in = t.get(i);
            const out = &s_worldData.fogs.?[i + 1];
            out.originalBrushNumber = in.brush_num;
            if (in.brush_num < 0 or brushes.len() <= cast(usize, in.brush_num)) fail("fog brushNumber out of range", .{});
            const first_side: i64 = brushes.get(cast(usize, in.brush_num)).first_side;
            // (tr_bsp.c's unsigned test let every side through when the
            // map had fewer than six)
            if (first_side < 0 or cast(i64, sides.len()) - 6 < first_side) fail("fog brush sideNumber out of range", .{});
            const first: usize = cast(usize, first_side);

            // brushes are always sorted with the axial sides first
            for (0..6) |k| {
                const p = sides.get(first + k).plane_num;
                if (!validPlane(p)) fail("LoadMap: fog {d} has a bad plane: {d}", .{ i, p });
                const d = plane(p).dist;
                if (k % 2 == 0) out.bounds[0][k / 2] = -d else out.bounds[1][k / 2] = d;
            }

            // get information from the shader for fog parameters
            const fog_shader = shaderName(in.shader);
            fogFromShader(&fog_shader, out);

            // set the gradient vector
            const side = in.visible_side;
            out.hasSurface = 0;
            if (side != -1) {
                const at = first_side + side;
                const p = if (0 <= side and at < cast(i64, sides.len())) sides.get(cast(usize, at)).plane_num else -1;
                if (validPlane(p)) {
                    out.hasSurface = 1;
                    const pl = plane(p);
                    // (0 - n, as VectorSubtract from vec3_origin: +0.0 for 0)
                    out.surface = .{ 0 - pl.normal[0], 0 - pl.normal[1], 0 - pl.normal[2], -pl.dist };
                } else {
                    print(true, "WARNING: fog {d} has a bad visible side: {d}\n", .{ i, side });
                }
            }
        }
    }

    /// The surface's fog, with nothing for one out of range.
    fn fogIndex(l: *Loader, ds: bsp.Surface) c_int {
        if (ds.fog_num < -1 or s_worldData.numfogs - 1 <= ds.fog_num) {
            l.bad_fogs += 1;
            return 0;
        }
        return ds.fog_num + 1;
    }

    /// ShaderForShaderNum (and r_singleShader).
    fn shader(l: *Loader, shader_num: i32, lightmap_num: i32) ?*anyopaque {
        if (shader_num < 0 or s_worldData.numShaders <= shader_num) fail("ShaderForShaderNum: bad num {d}", .{shader_num});
        var lm = lightmap_num;
        // (R_FindShader takes a lightmap past the last as by vertex, but
        // indexes tr.lightmaps with any other)
        if (lm < LIGHTMAP_2D) {
            l.bad_lightmaps += 1;
            lm = LIGHTMAP_BY_VERTEX;
        }
        const n = shaderName(s_worldData.shaders.?[cast(usize, shader_num)].shader);
        return findShader(&n, lm);
    }

    /// Where a surface's lightmap is on its page; null: on none
    const OnPage = struct {
        layout: light_pages.Layout,
        number: usize,

        fn place(at: ?OnPage, st: [2]f32) [2]f32 {
            return if (at) |a| a.layout.place(a.number, st) else st;
        }
    };

    const Lit = struct { shader: ?*anyopaque, at: ?OnPage };

    /// The shader of a surface with a lightmap, and where that is
    fn litShader(l: *Loader, ds: bsp.Surface, verts: bsp.Table(DrawVert)) Lit {
        const lm = l.lightmapOf(ds);
        const m = l.merged orelse return .{ .shader = l.shader(ds.shader_num, lm), .at = null };
        if (lm < 0) return .{ .shader = l.shader(ds.shader_num, lm), .at = null };
        const number = cast(usize, lm);
        // (as R_FindShader takes one the map doesn't have)
        if (m.n <= number) return .{ .shader = l.shader(ds.shader_num, LIGHTMAP_BY_VERTEX), .at = null };

        const fits = inRange(ds.first_vert, ds.num_verts, verts.len()) and for (0..cast(usize, ds.num_verts)) |k| {
            if (!light_pages.within(verts.get(cast(usize, ds.first_vert) + k).lightmap)) break false;
        } else true;
        if (fits) {
            const found = l.shader(ds.shader_num, cast(i32, number / m.layout.room()));
            if (canMove(@ptrCast(@alignCast(found.?)))) return .{ .shader = found, .at = .{ .layout = m.layout, .number = number } };
        }
        const own = m.pages + number;
        if (c.tr.lightmaps[own] == null) l.ownLightmap(number, own);
        return .{ .shader = l.shader(ds.shader_num, cast(i32, own)), .at = null };
    }

    /// Whether the shader has the lightmap's coordinates for the lightmap
    /// alone, and doesn't change them
    fn canMove(found: *const c.shader_t) bool {
        for (found.stages) |stage| {
            if (stage == null) break;
            for (&stage.*.bundle) |*b| {
                const coordinates = b.tcGen == c.TCGEN_LIGHTMAP;
                const lightmap = b.isLightmap != 0;
                if (coordinates != lightmap or (lightmap and 0 < b.numTexMods)) return false;
            }
        }
        return true;
    }

    fn face(l: *Loader, i: usize, ds: bsp.Surface, verts: bsp.Table(DrawVert), indexes: bsp.Table(i32), surf: *Surface) void {
        // get fog volume
        surf.fogIndex = l.fogIndex(ds);
        // get shader value
        const lit = l.litShader(ds, verts);
        surf.shader = lit.shader;

        var num_points = ds.num_verts;
        var clamped = false;
        if (MAX_FACE_POINTS < num_points) {
            print(true, "WARNING: MAX_FACE_POINTS exceeded: {d}\n", .{num_points});
            num_points = MAX_FACE_POINTS;
            surf.shader = c.tr.defaultShader;
            clamped = true;
        }
        const num_indexes = ds.num_indexes;
        if (!inRange(ds.first_vert, num_points, verts.len())) fail("LoadMap: surface {d} has bad vertexes", .{i});
        if (!inRange(ds.first_index, num_indexes, indexes.len())) fail("LoadMap: surface {d} has bad indexes", .{i});

        // create the srfSurfaceFace_t
        const ofs_indexes = @offsetOf(SurfaceFace, "points") + @as(i64, num_points) * @sizeOf([VERTEXSIZE]f32);
        const bytes = allocBytes(ofs_indexes + @as(i64, num_indexes) * 4);
        const cv: *SurfaceFace = @ptrCast(@alignCast(bytes));
        cv.surfaceType = SF.face;
        cv.numPoints = num_points;
        cv.numIndices = num_indexes;
        cv.ofsIndices = cast(c_int, ofs_indexes);

        const points: [*][VERTEXSIZE]f32 = @ptrCast(&cv.points);
        const first_vert: usize = cast(usize, ds.first_vert);
        for (0..cast(usize, num_points)) |k| {
            const v = verts.get(first_vert + k);
            points[k][0..3].* = v.xyz;
            points[k][3..5].* = v.st;
            points[k][5..7].* = OnPage.place(lit.at, v.lightmap);
            @as(*[4]u8, @ptrCast(&points[k][7])).* = l.colorShift(v.color);
        }

        const out: [*]c_int = @ptrCast(@alignCast(bytes + cast(usize, ofs_indexes)));
        const first_index: usize = cast(usize, ds.first_index);
        var bad = false;
        for (0..cast(usize, num_indexes)) |k| {
            const x = indexes.get(first_index + k);
            if (x < 0 or num_points <= x) bad = true;
            out[k] = x;
        }
        if (bad) {
            // A face clamped to MAX_FACE_POINTS (drawn with the default
            // shader) is left out; any other is a damaged map.
            if (!clamped) fail("LoadMap: surface {d} has a bad index", .{i});
            cv.numIndices = 0;
        }

        // take the plane information from the lightmap vector
        cv.plane.normal = ds.lightmap_vecs[2];
        cv.plane.dist = if (0 < num_points) dot(points[0][0..3].*, cv.plane.normal) else 0;
        cv.plane.signbits = signbits(cv.plane.normal);
        cv.plane.type = planeType(cv.plane.normal);

        surf.data = &cv.surfaceType;
    }

    /// Where nodraw patches point (they are kept for movement clipping).
    var skip_data: c_int = SF.skip;

    fn mesh(l: *Loader, i: usize, ds: bsp.Surface, verts: bsp.Table(DrawVert), surf: *Surface) void {
        // get fog volume
        surf.fogIndex = l.fogIndex(ds);
        // get shader value
        const lit = l.litShader(ds, verts);
        surf.shader = lit.shader;

        // we may have a nodraw surface, because they might still need to
        // be around for movement clipping
        if (s_worldData.shaders.?[cast(usize, ds.shader_num)].surface_flags & SURF_NODRAW != 0) {
            surf.data = &skip_data;
            return;
        }

        const width = ds.patch_width;
        const height = ds.patch_height;
        const num_points = @as(i64, width) * height;
        // (the points go to a MAX_PATCH_SIZE squared array, then a grid of
        // MAX_GRID_SIZE on a side; subdividing reads past a side that is
        // even or below 3, which collision loading refuses as well)
        if (width < 3 or height < 3 or width & 1 == 0 or height & 1 == 0 or MAX_GRID_SIZE < width or MAX_GRID_SIZE < height or MAX_PATCH_SIZE * MAX_PATCH_SIZE < num_points) {
            fail("LoadMap: surface {d} has a bad patch size: {d} x {d}", .{ i, width, height });
        }
        if (!inRange(ds.first_vert, num_points, verts.len())) fail("LoadMap: surface {d} has bad vertexes", .{i});
        var points: [MAX_PATCH_SIZE * MAX_PATCH_SIZE]DrawVert = undefined;
        const first_vert: usize = cast(usize, ds.first_vert);
        for (0..cast(usize, num_points)) |k| {
            var v = verts.get(first_vert + k);
            v.color = l.colorShift(v.color);
            v.lightmap = OnPage.place(lit.at, v.lightmap);
            points[k] = v;
        }

        // pre-tesseleate
        const grid = curve.R_SubdividePatchToGrid(width, height, &points);
        surf.data = &grid.surfaceType;

        // copy the level of detail origin, which is the center
        // of the group of all curves that must subdivide the same
        // to avoid cracking
        const b0 = ds.lightmap_vecs[0];
        const b1 = ds.lightmap_vecs[1];
        var r: vec3 = undefined;
        for (0..3) |k| {
            grid.lodOrigin[k] = (b0[k] + b1[k]) * 0.5;
            r[k] = b0[k] - grid.lodOrigin[k];
        }
        grid.lodRadius = @sqrt(dot(r, r));
    }

    fn triangles(l: *Loader, i: usize, ds: bsp.Surface, verts: bsp.Table(DrawVert), indexes: bsp.Table(i32), surf: *Surface) void {
        // get fog volume
        surf.fogIndex = l.fogIndex(ds);
        // get shader
        surf.shader = l.shader(ds.shader_num, LIGHTMAP_BY_VERTEX);

        const num_verts = ds.num_verts;
        const num_indexes = ds.num_indexes;
        if (!inRange(ds.first_vert, num_verts, verts.len())) fail("LoadMap: surface {d} has bad vertexes", .{i});
        if (!inRange(ds.first_index, num_indexes, indexes.len())) fail("LoadMap: surface {d} has bad indexes", .{i});

        const bytes = allocBytes(@sizeOf(Triangles) + @as(i64, num_verts) * @sizeOf(DrawVert) + @as(i64, num_indexes) * 4);
        const tri: *Triangles = @ptrCast(@alignCast(bytes));
        tri.surfaceType = SF.triangles;
        tri.numVerts = num_verts;
        tri.numIndexes = num_indexes;
        const tv: [*]DrawVert = @ptrCast(@alignCast(bytes + @sizeOf(Triangles)));
        const ti: [*]c_int = @ptrCast(@alignCast(bytes + @sizeOf(Triangles) + cast(usize, num_verts) * @sizeOf(DrawVert)));
        tri.verts = tv;
        tri.indexes = ti;

        surf.data = &tri.surfaceType;

        // copy vertexes
        tri.bounds = .{ @splat(99999), @splat(-99999) };
        const first_vert: usize = cast(usize, ds.first_vert);
        for (0..cast(usize, num_verts)) |k| {
            var v = verts.get(first_vert + k);
            for (0..3) |j| {
                if (v.xyz[j] < tri.bounds[0][j]) tri.bounds[0][j] = v.xyz[j];
                if (tri.bounds[1][j] < v.xyz[j]) tri.bounds[1][j] = v.xyz[j];
            }
            v.color = l.colorShift(v.color);
            tv[k] = v;
        }

        // copy indexes
        const first_index: usize = cast(usize, ds.first_index);
        for (0..cast(usize, num_indexes)) |k| {
            ti[k] = indexes.get(first_index + k);
            if (ti[k] < 0 or num_verts <= ti[k]) fail("Bad index in triangle surface", .{});
        }
    }

    fn flare(l: *Loader, ds: bsp.Surface, surf: *Surface) void {
        // get fog volume
        surf.fogIndex = l.fogIndex(ds);
        // get shader
        surf.shader = l.shader(ds.shader_num, LIGHTMAP_BY_VERTEX);

        const f = alloc(Flare, 1);
        f[0] = .{ .surfaceType = SF.flare, .origin = ds.lightmap_origin, .color = ds.lightmap_vecs[0], .normal = ds.lightmap_vecs[2] };
        surf.data = &f[0].surfaceType;
    }

    fn surfaces(l: *Loader) void {
        const t = l.table(bsp.Surface, .surfaces);
        const verts = l.table(DrawVert, .draw_verts);
        const indexes = l.table(i32, .draw_indexes);
        const n = t.len();
        const out = alloc(Surface, cast(i64, n));
        s_worldData.surfaces = out;
        s_worldData.numsurfaces = count(n);

        var faces: c_int = 0;
        var meshes: c_int = 0;
        var tris: c_int = 0;
        var flares: c_int = 0;
        for (0..n) |i| {
            const ds = t.get(i);
            switch (ds.surface_type) {
                .patch => {
                    l.mesh(i, ds, verts, &out[i]);
                    meshes += 1;
                },
                .triangle_soup => {
                    l.triangles(i, ds, verts, indexes, &out[i]);
                    tris += 1;
                },
                .planar => {
                    l.face(i, ds, verts, indexes, &out[i]);
                    faces += 1;
                },
                .flare => {
                    l.flare(ds, &out[i]);
                    flares += 1;
                },
                else => fail("Bad surfaceType", .{}),
            }
        }

        stitch.stitchAllPatches();
        stitch.fixSharedVertexLodError();
        stitch.movePatchSurfacesToHunk();

        print(false, "...loaded {d} faces, {d} meshes, {d} trisurfs, {d} flares\n", .{ faces, meshes, tris, flares });
        if (l.bad_fogs != 0) print(true, "WARNING: {d} surfaces with bad fog numbers\n", .{l.bad_fogs});
        if (l.bad_lightmaps != 0) print(true, "WARNING: {d} surfaces with bad lightmap numbers\n", .{l.bad_lightmaps});
    }

    fn marksurfaces(l: *Loader) void {
        const t = l.table(i32, .leaf_surfaces);
        const out = alloc(?*Surface, cast(i64, t.len()));
        s_worldData.marksurfaces = out;
        s_worldData.nummarksurfaces = count(t.len());
        for (0..t.len()) |i| {
            const j = t.get(i);
            if (j < 0 or s_worldData.numsurfaces <= j) fail("LoadMap: bad leaf surface: {d}", .{j});
            out[i] = &s_worldData.surfaces.?[cast(usize, j)];
        }
    }

    fn nodesAndLeafs(l: *Loader) void {
        const nodes_in = bsp.Table(bsp.Node).init(l.lump(.nodes));
        const leafs_in = bsp.Table(bsp.Leaf).init(l.lump(.leafs));
        if (nodes_in == null or leafs_in == null) fail("LoadMap: funny lump size in {s}", .{name()});
        const nodes = nodes_in.?;
        const leafs = leafs_in.?;
        const num_nodes = nodes.len();
        const num_leafs = leafs.len();
        // (the walks start at the first)
        if (num_nodes + num_leafs == 0) fail("LoadMap: {s} has no nodes", .{name()});

        const out = alloc(Node, cast(i64, num_nodes + num_leafs));
        s_worldData.nodes = out;
        s_worldData.numnodes = count(num_nodes + num_leafs);
        s_worldData.numDecisionNodes = count(num_nodes);

        // load nodes
        for (0..num_nodes) |i| {
            const in = nodes.get(i);
            const o = &out[i];
            for (0..3) |j| {
                o.mins[j] = cast(f32, in.mins[j]);
                o.maxs[j] = cast(f32, in.maxs[j]);
            }
            if (!validPlane(in.plane_num)) fail("LoadMap: node {d} has a bad plane: {d}", .{ i, in.plane_num });
            o.plane = plane(in.plane_num);
            o.contents = CONTENTS_NODE; // differentiate from leafs
            for (0..2) |j| {
                const p = in.children[j];
                const at: i64 = if (0 <= p) p else cast(i64, num_nodes) + (-1 - @as(i64, p));
                if (if (0 <= p) num_nodes <= p else num_leafs <= -1 - @as(i64, p)) fail("LoadMap: node {d} has a bad child: {d}", .{ i, p });
                o.children[j] = &out[cast(usize, at)];
            }
        }

        // load leafs
        for (0..num_leafs) |i| {
            const in = leafs.get(i);
            const o = &out[num_nodes + i];
            for (0..3) |j| {
                o.mins[j] = cast(f32, in.mins[j]);
                o.maxs[j] = cast(f32, in.maxs[j]);
            }
            if (in.cluster < -1 or MAX_CLUSTERS <= in.cluster) fail("LoadMap: leaf {d} has a bad cluster: {d}", .{ i, in.cluster });
            if (in.area < -1 or MAX_AREAS <= in.area) fail("LoadMap: leaf {d} has a bad area: {d}", .{ i, in.area });
            o.cluster = in.cluster;
            o.area = in.area;
            if (s_worldData.numClusters <= o.cluster) s_worldData.numClusters = o.cluster + 1;

            if (in.num_leaf_surfaces < 0 or (0 < in.num_leaf_surfaces and !inRange(in.first_leaf_surface, in.num_leaf_surfaces, cast(usize, s_worldData.nummarksurfaces)))) {
                fail("LoadMap: leaf {d} has bad surfaces", .{i});
            }
            o.firstmarksurface = s_worldData.marksurfaces.? + firstOf(in.first_leaf_surface, s_worldData.nummarksurfaces);
            o.nummarksurfaces = in.num_leaf_surfaces;
        }

        // chain decendants (R_SetParent's recursion, on a tree)
        const children = struct {
            fn f(t: bsp.Table(bsp.Node), i: usize) [2]i32 {
                return t.get(i).children;
            }
        }.f;
        if (bsp.checkTree(num_nodes, nodes, children)) |err| fail("LoadMap: {s}", .{switch (err) {
            .loops => "the node tree loops",
            .two_parents => "a node has two parents",
            .too_deep => "the node tree is too deep",
            .out_of_memory => "out of memory",
        }});
        setParents(out);
    }

    fn submodels(l: *Loader) void {
        const t = l.table(bsp.Model, .models);
        // (the light grid spans the world, model 0)
        if (t.len() == 0) fail("LoadMap: {s} has no models", .{name()});
        const out = alloc(BModel, cast(i64, t.len()));
        s_worldData.bmodels = out;
        for (0..t.len()) |i| {
            const in = t.get(i);
            if (!addSubmodel(i, &out[i])) fail("R_LoadSubmodels: too many models", .{});
            out[i].bounds = .{ in.mins, in.maxs };
            if (in.num_surfaces < 0 or (0 < in.num_surfaces and !inRange(in.first_surface, in.num_surfaces, cast(usize, s_worldData.numsurfaces)))) {
                fail("LoadMap: model {d} has bad surfaces", .{i});
            }
            out[i].firstSurface = s_worldData.surfaces.? + firstOf(in.first_surface, s_worldData.numsurfaces);
            out[i].numSurfaces = in.num_surfaces;
        }
    }

    fn visibility(l: *Loader) void {
        const buf = l.lump(.visibility);
        var clusters: i64 = s_worldData.numClusters;
        var bytes: i64 = 0;
        if (buf.len != 0) {
            if (buf.len < 8) fail("LoadMap: {s} has a short visibility lump", .{name()});
            clusters = std.mem.readInt(i32, buf[0..4], .little);
            bytes = std.mem.readInt(i32, buf[4..8], .little);
            // Every row as long as the clusters need, and within the lump.
            if (clusters < 0 or bytes < @divFloor(clusters + 7, 8) or cast(i64, buf.len - 8) < clusters * bytes) {
                fail("LoadMap: {s} has bad visibility data: {d} clusters of {d} bytes", .{ name(), clusters, bytes });
            }
        }
        // All visible, for as many clusters as the leaves or the rows have
        // (R_MarkLeaves reads a bit of it for each of the latter).
        const len = @max((@as(i64, s_worldData.numClusters) + 63) & ~@as(i64, 63), @divFloor(clusters + 7, 8));
        s_worldData.novis = allocBytes(len);
        @memset(s_worldData.novis.?[0..cast(usize, len)], 0xff);
        if (buf.len == 0) return;

        s_worldData.numClusters = cast(c_int, clusters);
        s_worldData.clusterBytes = cast(c_int, bytes);

        // CM_Load should have given us the vis data to share, so
        // we don't need to allocate another copy
        if (l.settings.externalVis) |v| {
            s_worldData.vis = v;
        } else {
            const dest = allocBytes(cast(i64, buf.len - 8));
            @memcpy(dest[0 .. buf.len - 8], buf[8..]);
            s_worldData.vis = dest;
        }
    }

    fn entities(l: *Loader) void {
        const w = &s_worldData;
        w.lightGridSize = .{ 64, 64, 128 };
        const p = l.lump(.entities);
        // store for reference by the cgame (up to its terminator, which a
        // damaged map may leave out)
        const s = allocBytes(cast(i64, p.len) + 1);
        const end = std.mem.indexOfScalar(u8, p, 0) orelse p.len;
        @memcpy(s[0..end], p[0..end]);
        w.entityString = @ptrCast(s);
        w.entityParsePoint = w.entityString;
        worldspawn(@ptrCast(s), &w.lightGridSize);
    }

    fn lightGrid(l: *Loader) void {
        const w = &s_worldData;
        const data = l.lump(.light_grid);
        var points: i64 = 1;
        var ok = true;
        for (0..3) |i| {
            const size = w.lightGridSize[i];
            w.lightGridInverseSize[i] = 1.0 / size;
            const mins = w.bmodels.?[0].bounds[0][i];
            const maxs_w = w.bmodels.?[0].bounds[1][i];
            w.lightGridOrigin[i] = size * @ceil(mins / size);
            const maxs = size * @floor(maxs_w / size);
            const b = (maxs - w.lightGridOrigin[i]) / size + 1;
            // (a grid size of 0 or not a number, from the worldspawn, or
            // bounds of no points: nothing a lookup could take)
            if (!(1 <= b and b < 1 << 30)) {
                ok = false;
                w.lightGridBounds[i] = 0;
                continue;
            }
            w.lightGridBounds[i] = cast(c_int, b);
            // (more points than the lump could hold: a mismatch, before the
            // product overflows)
            if (cast(i64, data.len) < points * w.lightGridBounds[i] * 8) {
                ok = false;
                continue;
            }
            points *= w.lightGridBounds[i];
        }
        if (!ok or points * 8 != data.len) {
            print(true, "WARNING: light grid mismatch\n", .{});
            w.lightGridData = null;
            return;
        }
        const out = allocBytes(cast(i64, data.len));
        @memcpy(out[0..data.len], data);
        w.lightGridData = out;

        // deal with overbright bits
        for (0..cast(usize, points)) |i| {
            out[i * 8 ..][0..4].* = l.colorShift(out[i * 8 ..][0..4].*);
            out[i * 8 + 3 ..][0..4].* = l.colorShift(out[i * 8 + 3 ..][0..4].*);
        }
    }
};

/// A list's first index, as the file has it when it lies within the
/// array (an empty list may say anything: then the start).
fn firstOf(first: i32, len: c_int) usize {
    return if (0 <= first and first <= len) cast(usize, first) else 0;
}

/// R_SetParent: the parents along a walk from the root, children[0] first,
/// on a tree known to be one (so at most one sibling waits per level).
fn setParents(nodes: [*]Node) void {
    const Item = struct { node: *Node, parent: ?*Node };
    var stack: [bsp.max_tree_depth + 8]Item = undefined;
    var n: usize = 1;
    stack[0] = .{ .node = &nodes[0], .parent = null };
    while (n != 0) {
        n -= 1;
        const it = stack[n];
        it.node.parent = it.parent;
        if (it.node.contents != CONTENTS_NODE) continue;
        stack[n] = .{ .node = it.node.children[1].?, .parent = it.node };
        stack[n + 1] = .{ .node = it.node.children[0].?, .parent = it.node };
        n += 2;
    }
}

fn hsvToRgb(h_in: f32, s: f32, v: f32) vec3 {
    const h = h_in * 5;
    const i: i32 = cast(i32, @floor(h));
    const f = h - cast(f32, i);
    const p = v * (1 - s);
    const q = v * (1 - s * f);
    const t = v * (1 - s * (1 - f));
    return switch (i) {
        0 => .{ v, t, p },
        1 => .{ q, v, p },
        2 => .{ p, v, t },
        3 => .{ p, q, v },
        4 => .{ t, p, v },
        5 => .{ v, p, q },
        else => .{ 0, 0, 0 },
    };
}

/// Called directly from cgame.
export fn RE_LoadWorldMap(map_name: [*:0]const u8) void {
    var l: Loader = .{ .file = undefined, .settings = begin() };

    // load it
    var buffer: ?[*]u8 = null;
    const len = c.ri.FS_ReadFile.?(map_name, @ptrCast(&buffer));
    const buf = buffer orelse {
        var msg: [MAX_QPATH + 64]u8 = undefined;
        const m: [*:0]const u8 = if (std.fmt.bufPrintSentinel(&msg, "RE_LoadWorldMap: {s} not found", .{std.mem.span(map_name)}, 0)) |x| x.ptr else |_| "RE_LoadWorldMap: not found";
        c.ri.Error.?(c.ERR_DROP, "%s", m);
        unreachable;
    };
    file_buffer = buf;

    // clear tr.world so if the level fails to load, the next
    // try will not look at the partially loaded version
    c.tr.world = null;

    s_worldData = std.mem.zeroes(World);
    const n = std.mem.span(map_name);
    const nl = @min(n.len, MAX_QPATH - 1);
    @memcpy(s_worldData.name[0..nl], n[0..nl]);
    const base = std.mem.span(COM_SkipPath(@ptrCast(&s_worldData.name)));
    @memcpy(s_worldData.baseName[0..base.len], base);
    COM_StripExtension(@ptrCast(&s_worldData.baseName), &s_worldData.baseName);

    const start = c.ri.Hunk_Alloc.?(0, c.h_low);

    l.file = bsp.File.init(buf[0..cast(usize, @max(len, 0))]) orelse fail("RE_LoadWorldMap: {s} is too short to be a map", .{n});
    const version = l.file.header.version;
    if (version != BSP_VERSION) {
        fail("RE_LoadWorldMap: {s} has wrong version number ({d} should be {d})", .{ n, version, BSP_VERSION });
    }

    // load into heap
    l.shaders();
    l.lightmaps();
    l.planes();
    l.fogs();
    l.surfaces();
    relief.load();
    l.marksurfaces();
    l.nodesAndLeafs();
    l.submodels();
    l.visibility();
    l.entities();
    l.lightGrid();

    // (As tr_bsp.c: with temporary memory in use, as the map file is, the
    // hunk may give the high side, which grows down, so this can be below 0.)
    s_worldData.dataSize = @truncate(@as(isize, @bitCast(@intFromPtr(c.ri.Hunk_Alloc.?(0, c.h_low)) -% @intFromPtr(start))));

    // only set tr.world now that we know the entire level has loaded properly
    c.tr.world = @ptrCast(&s_worldData);
    if (s_worldData.surfaces) |all| {
        pictures.find(all[0..cast(usize, s_worldData.numsurfaces)]);
        sway.findFeet(@ptrCast(all[0..cast(usize, s_worldData.numsurfaces)]));
        at_hand.keep(@ptrCast(all[0..cast(usize, s_worldData.numsurfaces)]));
    }

    file_buffer = null;
    c.ri.FS_FreeFile.?(buf);
}
