//! Collision map loading, replacing code/qcommon/cm_load.c: CM_LoadMap
//! builds `cm` (code/qcommon/cm_local.h) from a BSP for cm_test.c,
//! cm_trace.c and the server, plus the box hull and the small accessors
//! that lived beside it.
//!
//! The result is cm_load.c's, with its errors and their messages.  What
//! cm_load.c took on trust is checked as it is loaded, so that a map
//! cannot send the collision code, the PVS or the area bits out of bounds
//! or into a loop: every lump lies within the file; node planes and
//! children, brush sides, leaf brush and surface ranges and the numbers in
//! them, submodel ranges, patch vertexes and shaders are in range; the
//! node tree is a tree (no loops, no node reached twice) no deeper than
//! the traces' recursion can take; a leaf's cluster is -1 or a row of the visibility data, which
//! must be as long as its header says; areas fit the snapshots' area bits.
//! Such a map drops to the menu (ERR_DROP) with a message.
//!
//! Also changed: the entity string is NUL-terminated whatever the lump
//! holds, and submodels' brush and surface lists live at the end of
//! cm.leafbrushes and cm.leafsurfaces (after the box hull's slot) rather
//! than in blocks of their own reached by index arithmetic across the hunk.
const std = @import("std");
const bsp = @import("bsp");

// ---- code/qcommon/cm_local.h ------------------------------------------------

const vec3 = [3]f32;

pub const Plane = extern struct {
    normal: vec3,
    dist: f32,
    type: u8,
    signbits: u8,
    pad: [2]u8,
};

pub const Node = extern struct {
    plane: ?*Plane,
    children: [2]c_int,
};

pub const Leaf = extern struct {
    cluster: c_int,
    area: c_int,
    firstLeafBrush: c_int,
    numLeafBrushes: c_int,
    firstLeafSurface: c_int,
    numLeafSurfaces: c_int,
};

pub const Model = extern struct {
    mins: vec3,
    maxs: vec3,
    leaf: Leaf,
};

pub const BrushSide = extern struct {
    plane: ?*Plane,
    surfaceFlags: c_int,
    shaderNum: c_int,
};

pub const Brush = extern struct {
    shaderNum: c_int,
    contents: c_int,
    bounds: [2]vec3,
    numsides: c_int,
    sides: ?[*]BrushSide,
    checkcount: c_int,
};

pub const Patch = extern struct {
    checkcount: c_int,
    surfaceFlags: c_int,
    contents: c_int,
    pc: ?*anyopaque,
};

pub const Area = extern struct {
    floodnum: c_int,
    floodvalid: c_int,
};

pub const ClipMap = extern struct {
    name: [64]u8,

    numShaders: c_int,
    shaders: ?[*]bsp.Shader,

    numBrushSides: c_int,
    brushsides: ?[*]BrushSide,

    numPlanes: c_int,
    planes: ?[*]Plane,

    numNodes: c_int,
    nodes: ?[*]Node,

    numLeafs: c_int,
    leafs: ?[*]Leaf,

    numLeafBrushes: c_int,
    leafbrushes: ?[*]c_int,

    numLeafSurfaces: c_int,
    leafsurfaces: ?[*]c_int,

    numSubModels: c_int,
    cmodels: ?[*]Model,

    numBrushes: c_int,
    brushes: ?[*]Brush,

    numClusters: c_int,
    clusterBytes: c_int,
    visibility: ?[*]u8,
    vised: c_int,

    numEntityChars: c_int,
    entityString: ?[*]u8,

    numAreas: c_int,
    areas: ?[*]Area,
    areaPortals: ?[*]c_int,

    numSurfaces: c_int,
    surfaces: ?[*]?*Patch,

    floodvalid: c_int,
    checkcount: c_int,
};

const MAX_SUBMODELS = 256;
const BOX_MODEL_HANDLE = 255;
const MAX_PATCH_VERTS = 1024;
/// Areas whose bits fit a snapshot (MAX_MAP_AREA_BYTES * 8).
const MAX_AREAS = 32 * 8;
/// Clusters: far more than q3map makes (MAX_MAP_LEAFS is 0x20000), few
/// enough that a map without visibility data has a PVS row of reasonable
/// size.
const MAX_CLUSTERS = 1 << 20;
/// Deepest node tree taken: the traces recurse along it.
const MAX_TREE_DEPTH = 4096;

const BOX_BRUSHES = 1;
const BOX_SIDES = 6;
const BOX_LEAFS = 2;
const BOX_PLANES = 12;

const ERR_FATAL = 0;
const ERR_DROP = 1;
const h_high = 0;
const CVAR_ARCHIVE = 1;
const CVAR_CHEAT = 512;
const CONTENTS_BODY = 0x2000000;

// ---- the engine -------------------------------------------------------------

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Hunk_Alloc(size: c_int, preference: c_int) ?*anyopaque;
extern fn FS_ReadFile(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int;
extern fn FS_FreeFile(buffer: ?*anyopaque) void;
extern fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) ?*anyopaque;
extern fn Com_BlockChecksum(buffer: ?*const anyopaque, length: c_int) c_uint;
extern fn CM_ClearLevelPatches() void;
extern fn CM_GeneratePatchCollide(width: c_int, height: c_int, points: [*]vec3) ?*anyopaque;
extern fn CM_FloodAreaConnections() void;

// ---- the globals of cm_load.c -----------------------------------------------

pub export var cm: ClipMap = std.mem.zeroes(ClipMap);
export var c_pointcontents: c_int = 0;
export var c_traces: c_int = 0;
export var c_brush_traces: c_int = 0;
export var c_patch_traces: c_int = 0;
export var cm_noAreas: ?*anyopaque = null;
export var cm_noCurves: ?*anyopaque = null;
export var cm_playerCurveClip: ?*anyopaque = null;
var box_model: Model = std.mem.zeroes(Model);
var box_planes: ?[*]Plane = null;
var box_brush: ?*Brush = null;

/// Hunk memory for `n` T's, zeroed.
fn alloc(comptime T: type, n: usize) [*]T {
    const bytes = std.math.mul(usize, n, @sizeOf(T)) catch tooLarge();
    if (std.math.maxInt(c_int) < bytes) tooLarge();
    return @ptrCast(@alignCast(Hunk_Alloc(@intCast(bytes), h_high)));
}

fn tooLarge() noreturn {
    Com_Error(ERR_DROP, "CM_LoadMap: %s is too large", &map_name);
}

/// The map being loaded, for messages.
var map_name: [64:0]u8 = @splat(0);

fn count(n: usize) c_int {
    if (std.math.maxInt(c_int) < n) tooLarge();
    return @intCast(n);
}

const Loader = struct {
    file: bsp.File,

    fn lump(l: Loader, which: bsp.Lump) []const u8 {
        return l.file.lump(which) orelse
            Com_Error(ERR_DROP, "CM_LoadMap: %s has a lump outside the file (%i)", &map_name, @as(c_int, @backingInt(which)));
    }

    fn table(l: Loader, comptime T: type, which: bsp.Lump, funny: [*:0]const u8) bsp.Table(T) {
        return bsp.Table(T).init(l.lump(which)) orelse Com_Error(ERR_DROP, "%s", funny);
    }

    fn shaders(l: Loader) void {
        const in = l.table(bsp.Shader, .shaders, "CMod_LoadShaders: funny lump size");
        if (in.len() < 1) Com_Error(ERR_DROP, "Map with no shaders");
        cm.shaders = alloc(bsp.Shader, in.len());
        cm.numShaders = count(in.len());
        for (0..in.len()) |i| cm.shaders.?[i] = in.get(i);
    }

    fn leafs(l: Loader) void {
        const in = l.table(bsp.Leaf, .leafs, "MOD_LoadBmodel: funny lump size");
        if (in.len() < 1) Com_Error(ERR_DROP, "Map with no leafs");
        cm.leafs = alloc(Leaf, BOX_LEAFS + in.len());
        cm.numLeafs = count(in.len());
        for (0..in.len()) |i| {
            const d = in.get(i);
            cm.leafs.?[i] = .{
                .cluster = d.cluster,
                .area = d.area,
                .firstLeafBrush = d.first_leaf_brush,
                .numLeafBrushes = d.num_leaf_brushes,
                .firstLeafSurface = d.first_leaf_surface,
                .numLeafSurfaces = d.num_leaf_surfaces,
            };
            if (d.cluster < -1 or MAX_CLUSTERS <= d.cluster) Com_Error(ERR_DROP, "CMod_LoadLeafs: bad cluster %i", d.cluster);
            if (d.area < -1 or MAX_AREAS <= d.area) Com_Error(ERR_DROP, "CMod_LoadLeafs: bad area %i", d.area);
            if (cm.numClusters <= d.cluster) cm.numClusters = d.cluster + 1;
            if (cm.numAreas <= d.area) cm.numAreas = d.area + 1;
        }
        const areas: usize = @intCast(cm.numAreas);
        cm.areas = alloc(Area, areas);
        cm.areaPortals = alloc(c_int, areas * areas);
    }

    fn leafBrushes(l: Loader) void {
        const in = l.table(i32, .leaf_brushes, "MOD_LoadBmodel: funny lump size");
        cm.leafbrushes = alloc(c_int, in.len() + BOX_BRUSHES);
        cm.numLeafBrushes = count(in.len());
        for (0..in.len()) |i| cm.leafbrushes.?[i] = in.get(i);
        for (leafSlice(), 0..) |leaf, i| {
            if (!inRange(leaf.firstLeafBrush, leaf.numLeafBrushes, cm.numLeafBrushes)) {
                Com_Error(ERR_DROP, "CMod_LoadLeafBrushes: leaf %i has bad brushes", @as(c_int, @intCast(i)));
            }
        }
    }

    fn leafSurfaces(l: Loader) void {
        const in = l.table(i32, .leaf_surfaces, "MOD_LoadBmodel: funny lump size");
        cm.leafsurfaces = alloc(c_int, in.len());
        cm.numLeafSurfaces = count(in.len());
        for (0..in.len()) |i| cm.leafsurfaces.?[i] = in.get(i);
        for (leafSlice(), 0..) |leaf, i| {
            if (!inRange(leaf.firstLeafSurface, leaf.numLeafSurfaces, cm.numLeafSurfaces)) {
                Com_Error(ERR_DROP, "CMod_LoadLeafSurfaces: leaf %i has bad surfaces", @as(c_int, @intCast(i)));
            }
        }
    }

    fn planes(l: Loader) void {
        const in = l.table(bsp.Plane, .planes, "MOD_LoadBmodel: funny lump size");
        if (in.len() < 1) Com_Error(ERR_DROP, "Map with no planes");
        cm.planes = alloc(Plane, BOX_PLANES + in.len());
        cm.numPlanes = count(in.len());
        for (0..in.len()) |i| {
            const d = in.get(i);
            cm.planes.?[i] = .{ .normal = d.normal, .dist = d.dist, .type = planeType(d.normal), .signbits = signbits(d.normal), .pad = .{ 0, 0 } };
        }
    }

    fn brushSides(l: Loader) void {
        const in = l.table(bsp.BrushSide, .brush_sides, "MOD_LoadBmodel: funny lump size");
        cm.brushsides = alloc(BrushSide, BOX_SIDES + in.len());
        cm.numBrushSides = count(in.len());
        for (0..in.len()) |i| {
            const d = in.get(i);
            if (d.shader_num < 0 or cm.numShaders <= d.shader_num) {
                Com_Error(ERR_DROP, "CMod_LoadBrushSides: bad shaderNum: %i", d.shader_num);
            }
            if (d.plane_num < 0 or cm.numPlanes <= d.plane_num) {
                Com_Error(ERR_DROP, "CMod_LoadBrushSides: bad planeNum: %i", d.plane_num);
            }
            cm.brushsides.?[i] = .{
                .plane = &cm.planes.?[@intCast(d.plane_num)],
                .shaderNum = d.shader_num,
                .surfaceFlags = cm.shaders.?[@intCast(d.shader_num)].surface_flags,
            };
        }
    }

    fn brushes(l: Loader) void {
        const in = l.table(bsp.Brush, .brushes, "MOD_LoadBmodel: funny lump size");
        cm.brushes = alloc(Brush, BOX_BRUSHES + in.len());
        cm.numBrushes = count(in.len());
        for (0..in.len()) |i| {
            const d = in.get(i);
            if (d.shader_num < 0 or cm.numShaders <= d.shader_num) {
                Com_Error(ERR_DROP, "CMod_LoadBrushes: bad shaderNum: %i", d.shader_num);
            }
            // CM_BoundBrush reads six sides, however many the brush has.
            if (!inRange(d.first_side, @max(d.num_sides, 6), cm.numBrushSides)) {
                Com_Error(ERR_DROP, "CMod_LoadBrushes: bad sides: %i, %i", d.first_side, d.num_sides);
            }
            const sides = cm.brushsides.? + @as(usize, @intCast(d.first_side));
            cm.brushes.?[i] = .{
                .sides = sides,
                .numsides = d.num_sides,
                .shaderNum = d.shader_num,
                .contents = cm.shaders.?[@intCast(d.shader_num)].content_flags,
                .bounds = .{
                    .{ -sides[0].plane.?.dist, -sides[2].plane.?.dist, -sides[4].plane.?.dist },
                    .{ sides[1].plane.?.dist, sides[3].plane.?.dist, sides[5].plane.?.dist },
                },
                .checkcount = 0,
            };
        }
        for (0..@intCast(cm.numLeafBrushes)) |i| {
            const b = cm.leafbrushes.?[i];
            if (b < 0 or cm.numBrushes <= b) Com_Error(ERR_DROP, "CMod_LoadBrushes: bad leaf brush: %i", b);
        }
    }

    fn submodels(l: Loader) void {
        const in = l.table(bsp.Model, .models, "CMod_LoadSubmodels: funny lump size");
        if (in.len() < 1) Com_Error(ERR_DROP, "Map with no models");
        cm.cmodels = alloc(Model, in.len());
        cm.numSubModels = count(in.len());
        if (MAX_SUBMODELS < in.len()) Com_Error(ERR_DROP, "MAX_SUBMODELS exceeded");

        // Each submodel's brushes and surfaces as a list of its own, at the
        // end of cm.leafbrushes (after the box hull's) and cm.leafsurfaces.
        var brush_lists: usize = 0;
        var surface_lists: usize = 0;
        for (1..in.len()) |i| {
            const d = in.get(i);
            if (!inRange(d.first_brush, d.num_brushes, cm.numBrushes) or d.num_brushes < 0) {
                Com_Error(ERR_DROP, "CMod_LoadSubmodels: model %i has bad brushes", @as(c_int, @intCast(i)));
            }
            // Surfaces are checked against their lump with the patches.
            if (d.num_surfaces < 0 or d.first_surface < 0 or std.math.maxInt(i32) - d.num_surfaces < d.first_surface) {
                Com_Error(ERR_DROP, "CMod_LoadSubmodels: model %i has bad surfaces", @as(c_int, @intCast(i)));
            }
            brush_lists += @intCast(d.num_brushes);
            surface_lists += @intCast(d.num_surfaces);
        }
        const nlb: usize = @intCast(cm.numLeafBrushes);
        const nls: usize = @intCast(cm.numLeafSurfaces);
        const lb = alloc(c_int, nlb + BOX_BRUSHES + brush_lists);
        @memcpy(lb[0..nlb], cm.leafbrushes.?[0..nlb]);
        cm.leafbrushes = lb;
        const ls = alloc(c_int, nls + surface_lists);
        @memcpy(ls[0..nls], cm.leafsurfaces.?[0..nls]);
        cm.leafsurfaces = ls;
        var next_brush = nlb + BOX_BRUSHES;
        var next_surface = nls;
        _ = count(next_brush + brush_lists);
        _ = count(next_surface + surface_lists);

        for (0..in.len()) |i| {
            const d = in.get(i);
            const out = &cm.cmodels.?[i];
            // Spread the mins / maxs by a pixel.
            for (0..3) |j| {
                out.mins[j] = d.mins[j] - 1;
                out.maxs[j] = d.maxs[j] + 1;
            }
            if (i == 0) continue; // the world model needs no more
            // A "leaf" just to hold the model's brushes and surfaces.
            out.leaf.numLeafBrushes = d.num_brushes;
            out.leaf.firstLeafBrush = @intCast(next_brush);
            for (0..@intCast(d.num_brushes)) |j| lb[next_brush + j] = d.first_brush + @as(c_int, @intCast(j));
            next_brush += @intCast(d.num_brushes);
            out.leaf.numLeafSurfaces = d.num_surfaces;
            out.leaf.firstLeafSurface = @intCast(next_surface);
            for (0..@intCast(d.num_surfaces)) |j| ls[next_surface + j] = d.first_surface + @as(c_int, @intCast(j));
            next_surface += @intCast(d.num_surfaces);
        }
    }

    fn nodes(l: Loader) void {
        const in = l.table(bsp.Node, .nodes, "MOD_LoadBmodel: funny lump size");
        if (in.len() < 1) Com_Error(ERR_DROP, "Map has no nodes");
        cm.nodes = alloc(Node, in.len());
        cm.numNodes = count(in.len());
        for (0..in.len()) |i| {
            const d = in.get(i);
            if (d.plane_num < 0 or cm.numPlanes <= d.plane_num) {
                Com_Error(ERR_DROP, "CMod_LoadNodes: bad planeNum: %i", d.plane_num);
            }
            for (d.children) |c| {
                const ok = if (0 <= c) c < cm.numNodes else -1 - c < cm.numLeafs;
                if (!ok) Com_Error(ERR_DROP, "CMod_LoadNodes: bad child: %i", c);
            }
            cm.nodes.?[i] = .{ .plane = &cm.planes.?[@intCast(d.plane_num)], .children = d.children };
        }
        checkTree();
    }

    fn entityString(l: Loader) void {
        const s = l.lump(.entities);
        // One more byte, so that it ends in a NUL whatever the lump holds.
        const out = alloc(u8, s.len + 1);
        @memcpy(out[0..s.len], s);
        cm.entityString = out;
        cm.numEntityChars = count(s.len);
    }

    fn visibility(l: Loader) void {
        const v = l.lump(.visibility);
        if (v.len == 0) {
            const bytes: usize = @intCast((cm.numClusters + 31) & ~@as(c_int, 31));
            cm.clusterBytes = @intCast(bytes);
            cm.visibility = alloc(u8, bytes);
            @memset(cm.visibility.?[0..bytes], 255);
            return;
        }
        if (v.len < 8) Com_Error(ERR_DROP, "CMod_LoadVisibility: short lump");
        cm.vised = 1;
        cm.visibility = alloc(u8, v.len);
        cm.numClusters = std.mem.readInt(i32, v[0..4], .little);
        cm.clusterBytes = std.mem.readInt(i32, v[4..8], .little);
        @memcpy(cm.visibility.?[0 .. v.len - 8], v[8..]);
        // A row per cluster, a bit per cluster in each.
        const clusters = cm.numClusters;
        const bytes = cm.clusterBytes;
        if (clusters < 0 or bytes < 0 or bytes < @divFloor(@as(i64, clusters) + 7, 8) or
            v.len - 8 < @as(u64, @intCast(clusters)) * @as(u64, @intCast(bytes)))
        {
            Com_Error(ERR_DROP, "CMod_LoadVisibility: bad size: %i clusters of %i bytes", clusters, bytes);
        }
        for (leafSlice()) |leaf| {
            if (clusters <= leaf.cluster) Com_Error(ERR_DROP, "CMod_LoadVisibility: leaf cluster %i of %i", leaf.cluster, clusters);
        }
    }

    fn patches(l: Loader) void {
        const in = l.table(bsp.Surface, .surfaces, "MOD_LoadBmodel: funny lump size");
        cm.numSurfaces = count(in.len());
        cm.surfaces = alloc(?*Patch, in.len());
        const verts = l.table(bsp.DrawVert, .draw_verts, "MOD_LoadBmodel: funny lump size");

        for (0..@intCast(cm.numLeafSurfaces)) |i| {
            const s = cm.leafsurfaces.?[i];
            if (s < 0 or cm.numSurfaces <= s) Com_Error(ERR_DROP, "CMod_LoadPatches: bad leaf surface: %i", s);
        }
        for (1..@intCast(cm.numSubModels)) |i| {
            const leaf = cm.cmodels.?[i].leaf;
            const first = cm.leafsurfaces.?[@intCast(leaf.firstLeafSurface)..];
            if (0 < leaf.numLeafSurfaces and !inRange(first[0], leaf.numLeafSurfaces, cm.numSurfaces)) {
                Com_Error(ERR_DROP, "CMod_LoadSubmodels: model %i has bad surfaces", @as(c_int, @intCast(i)));
            }
        }

        // Only patches collide; planar faces and the rest are left out.
        var points: [MAX_PATCH_VERTS]vec3 = undefined;
        for (0..in.len()) |i| {
            const d = in.get(i);
            if (d.surface_type != .patch) continue;
            const patch = alloc(Patch, 1);
            cm.surfaces.?[i] = @ptrCast(patch);
            const width = d.patch_width;
            const height = d.patch_height;
            const c = @as(i64, width) * height;
            if (MAX_PATCH_VERTS < c) Com_Error(ERR_DROP, "ParseMesh: MAX_PATCH_VERTS");
            if (0 < c) {
                if (!inRange(d.first_vert, @intCast(c), count(verts.len()))) {
                    Com_Error(ERR_DROP, "CMod_LoadPatches: surface %i has bad vertexes", @as(c_int, @intCast(i)));
                }
                for (0..@intCast(c)) |j| points[j] = verts.get(@as(usize, @intCast(d.first_vert)) + j).xyz;
            }
            if (d.shader_num < 0 or cm.numShaders <= d.shader_num) {
                Com_Error(ERR_DROP, "CMod_LoadPatches: bad shaderNum: %i", d.shader_num);
            }
            const shader = cm.shaders.?[@intCast(d.shader_num)];
            patch[0].contents = shader.content_flags;
            patch[0].surfaceFlags = shader.surface_flags;
            // The facets; CM_GeneratePatchCollide refuses bad sizes.
            patch[0].pc = CM_GeneratePatchCollide(width, height, &points);
        }
    }
};

fn leafSlice() []const Leaf {
    return cm.leafs.?[0..@intCast(cm.numLeafs)];
}

/// first ..< first + n lies within 0 ..< len (an empty range anywhere).
fn inRange(first: c_int, n: c_int, len: c_int) bool {
    if (n <= 0) return true;
    return 0 <= first and @as(i64, first) + n <= len;
}

/// The node tree, from node 0 (where every walk starts), is a tree: no
/// node is its own descendant or reached by two paths.  (Leaves may be
/// shared.)
fn checkTree() void {
    const n: usize = @intCast(cm.numNodes);
    const gpa = std.heap.c_allocator;
    // 0: unseen, 1: on the path, 2: done.
    const state = gpa.alloc(u8, n) catch Com_Error(ERR_DROP, "CMod_LoadNodes: out of memory");
    defer gpa.free(state);
    @memset(state, 0);
    const Frame = struct { node: u32, child: u2 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);
    const err: ?[*:0]const u8 = walk: {
        stack.append(gpa, .{ .node = 0, .child = 0 }) catch break :walk "CMod_LoadNodes: out of memory";
        state[0] = 1;
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.child == 2) {
                state[top.node] = 2;
                _ = stack.pop();
                continue;
            }
            const c = cm.nodes.?[top.node].children[top.child];
            top.child += 1;
            if (c < 0) continue;
            // A node reached twice would be walked once per path to it,
            // and paths can double at every level.
            switch (state[@intCast(c)]) {
                1 => break :walk "CMod_LoadNodes: the node tree loops",
                2 => break :walk "CMod_LoadNodes: a node has two parents",
                else => {},
            }
            if (MAX_TREE_DEPTH <= stack.items.len) break :walk "CMod_LoadNodes: the node tree is too deep";
            state[@intCast(c)] = 1;
            stack.append(gpa, .{ .node = @intCast(c), .child = 0 }) catch break :walk "CMod_LoadNodes: out of memory";
        }
        break :walk null;
    };
    if (err) |e| {
        // Free first: Com_Error does not return.
        stack.deinit(gpa);
        gpa.free(state);
        Com_Error(ERR_DROP, "%s", e);
    }
}

/// PlaneTypeForNormal: 0, 1, 2 for an axial normal, else 3.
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

// ---- the C ABI --------------------------------------------------------------

var last_checksum: c_uint = 0;

export fn CM_LoadMap(name: ?[*:0]const u8, clientload: c_int, checksum: *c_int) void {
    const n = name orelse Com_Error(ERR_DROP, "CM_LoadMap: NULL name");
    if (n[0] == 0) Com_Error(ERR_DROP, "CM_LoadMap: NULL name");

    cm_noAreas = Cvar_Get("cm_noAreas", "0", CVAR_CHEAT);
    cm_noCurves = Cvar_Get("cm_noCurves", "0", CVAR_CHEAT);
    cm_playerCurveClip = Cvar_Get("cm_playerCurveClip", "1", CVAR_ARCHIVE | CVAR_CHEAT);
    Com_DPrintf("CM_LoadMap( %s, %i )\n", n, clientload);

    const span = std.mem.span(n);
    if (std.mem.eql(u8, std.mem.sliceTo(&cm.name, 0), span) and clientload != 0) {
        checksum.* = @bitCast(last_checksum);
        return;
    }

    // Free old stuff.
    cm = std.mem.zeroes(ClipMap);
    CM_ClearLevelPatches();

    var buf: ?*anyopaque = null;
    const length = FS_ReadFile(n, &buf);
    const base: [*]const u8 = @ptrCast(buf orelse Com_Error(ERR_DROP, "Couldn't load %s", n));

    last_checksum = Com_BlockChecksum(base, length);
    checksum.* = @bitCast(last_checksum);

    const len: usize = @intCast(@max(length, 0));
    map_name = @splat(0);
    @memcpy(map_name[0..@min(span.len, map_name.len)], span[0..@min(span.len, map_name.len)]);
    const file = bsp.File.init(base[0..len]) orelse Com_Error(ERR_DROP, "CM_LoadMap: %s is too short to be a map", n);
    if (file.header.version != bsp.version) {
        Com_Error(ERR_DROP, "CM_LoadMap: %s has wrong version number (%i should be %i)", n, file.header.version, @as(c_int, bsp.version));
    }

    // Into the hunk, in cm_load.c's order.
    const l: Loader = .{ .file = file };
    l.shaders();
    l.leafs();
    l.leafBrushes();
    l.leafSurfaces();
    l.planes();
    l.brushSides();
    l.brushes();
    l.submodels();
    l.nodes();
    l.entityString();
    l.visibility();
    l.patches();

    FS_FreeFile(buf);

    CM_InitBoxHull();
    CM_FloodAreaConnections();

    // Cached if the server loaded it.
    if (clientload == 0) {
        cm.name = @splat(0);
        const k = @min(span.len, cm.name.len - 1);
        @memcpy(cm.name[0..k], span[0..k]);
    }
}

export fn CM_ClearMap() void {
    cm = std.mem.zeroes(ClipMap);
    CM_ClearLevelPatches();
}

export fn CM_ClipHandleToModel(handle: c_int) *Model {
    if (handle < 0) Com_Error(ERR_DROP, "CM_ClipHandleToModel: bad handle %i", handle);
    if (handle < cm.numSubModels) return &cm.cmodels.?[@intCast(handle)];
    if (handle == BOX_MODEL_HANDLE) return &box_model;
    if (handle < MAX_SUBMODELS) {
        Com_Error(ERR_DROP, "CM_ClipHandleToModel: bad handle %i < %i < %i", cm.numSubModels, handle, @as(c_int, MAX_SUBMODELS));
    }
    Com_Error(ERR_DROP, "CM_ClipHandleToModel: bad handle %i", handle +% MAX_SUBMODELS);
}

export fn CM_InlineModel(index: c_int) c_int {
    if (index < 0 or cm.numSubModels <= index) Com_Error(ERR_DROP, "CM_InlineModel: bad number");
    return index;
}

export fn CM_NumClusters() c_int {
    return cm.numClusters;
}

export fn CM_NumInlineModels() c_int {
    return cm.numSubModels;
}

export fn CM_EntityString() ?[*]u8 {
    return cm.entityString;
}

export fn CM_LeafCluster(leafnum: c_int) c_int {
    if (leafnum < 0 or cm.numLeafs <= leafnum) Com_Error(ERR_DROP, "CM_LeafCluster: bad number");
    return cm.leafs.?[@intCast(leafnum)].cluster;
}

export fn CM_LeafArea(leafnum: c_int) c_int {
    if (leafnum < 0 or cm.numLeafs <= leafnum) Com_Error(ERR_DROP, "CM_LeafArea: bad number");
    return cm.leafs.?[@intCast(leafnum)].area;
}

/// The planes and brush of a box, so that a box can be clipped against as
/// a brush model; CM_TempBoxModel sets its size.
export fn CM_InitBoxHull() void {
    const np: usize = @intCast(cm.numPlanes);
    const nb: usize = @intCast(cm.numBrushes);
    const ns: usize = @intCast(cm.numBrushSides);
    const nlb: usize = @intCast(cm.numLeafBrushes);
    const planes = cm.planes.? + np;
    box_planes = planes;
    const brush = &cm.brushes.?[nb];
    box_brush = brush;
    brush.numsides = 6;
    brush.sides = cm.brushsides.? + ns;
    brush.contents = CONTENTS_BODY;

    box_model.leaf.numLeafBrushes = 1;
    box_model.leaf.firstLeafBrush = cm.numLeafBrushes;
    cm.leafbrushes.?[nlb] = cm.numBrushes;

    for (0..6) |i| {
        const side = i & 1;
        const s = &cm.brushsides.?[ns + i];
        s.plane = &cm.planes.?[np + i * 2 + side];
        s.surfaceFlags = 0;

        var p = &planes[i * 2];
        p.type = @intCast(i >> 1);
        p.signbits = 0;
        p.normal = .{ 0, 0, 0 };
        p.normal[i >> 1] = 1;

        p = &planes[i * 2 + 1];
        p.type = @intCast(3 + (i >> 1));
        p.signbits = 0;
        p.normal = .{ 0, 0, 0 };
        p.normal[i >> 1] = -1;
        p.signbits = signbits(p.normal);
    }
}

export fn CM_TempBoxModel(mins: *const vec3, maxs: *const vec3, capsule: c_int) c_int {
    box_model.mins = mins.*;
    box_model.maxs = maxs.*;
    if (capsule != 0) return 254; // CAPSULE_MODEL_HANDLE
    const p = box_planes.?;
    p[0].dist = maxs[0];
    p[1].dist = -maxs[0];
    p[2].dist = mins[0];
    p[3].dist = -mins[0];
    p[4].dist = maxs[1];
    p[5].dist = -maxs[1];
    p[6].dist = mins[1];
    p[7].dist = -mins[1];
    p[8].dist = maxs[2];
    p[9].dist = -maxs[2];
    p[10].dist = mins[2];
    p[11].dist = -mins[2];
    box_brush.?.bounds = .{ mins.*, maxs.* };
    return BOX_MODEL_HANDLE;
}

export fn CM_ModelBounds(model: c_int, mins: *vec3, maxs: *vec3) void {
    const m = CM_ClipHandleToModel(model);
    mins.* = m.mins;
    maxs.* = m.maxs;
}
