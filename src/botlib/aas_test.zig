//! The bot library's AAS layer (aasmain.zig, aasfile.zig, bspq3.zig,
//! entity.zig, cluster.zig, optimize.zig, debug.zig) vs. the C it replaced
//! (code/botlib/be_aas_main.c, be_aas_file.c, be_aas_bspq3.c,
//! be_aas_entity.c, be_aas_cluster.c, be_aas_optimize.c, be_aas_debug.c,
//! renamed ref_* through test/botaas_ref_*.c).  Both work on the one
//! aasworld, so the sides take turns: the same world is put in place, a
//! side does the same calls, and what it gives back, prints, allocates, logs
//! and calls (the engine and the rest of the library are logged stubs,
//! test/botaas_ref.c) is logged with the world it leaves; then the world is
//! taken away and the other side does the same.  The logs must be the same.
//!
//! The scenarios: loading .aas files and broken ones (cut short, lumps
//! outside, out of order, old version, wrong id, version or checksum) and
//! writing them back; optimizing; clustering (with portals, presence types
//! and reachabilities changed); the BSP's entities (from the maps' .bsp,
//! made-up, and broken); the game's entities; the frames that finish loading
//! a map and write it; the debug drawing.  On made-up worlds (BOT_AAS_WORLDS,
//! 60, from BOT_AAS_SEED) and, with BOT_AAS_MAPS=dir[:dir...], the .aas
//! files there (BOT_AAS_ONLY=name for one); BOT_AAS_BSP=dir has their .bsp
//! for the entity strings.  BOT_ROUTE_DUMP=dir writes both logs on a
//! difference; BOT_AAS_CONLY runs only the C (for a sanitizer to watch it).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("aasmain.zig");
    _ = @import("aasfile.zig");
    _ = @import("bspq3.zig");
    _ = @import("entity.zig");
    _ = @import("cluster.zig");
    _ = @import("optimize.zig");
    _ = @import("debug.zig");
    _ = @import("script.zig");
}

const testing = std.testing;
const gpa = testing.allocator;
const Vec = [*c]f32;
const V3 = [3]f32;
const Rng = std.Random;
const I = c_int;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_log_quiet(off: c_int) void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_file_set(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn u_file_get(name: [*:0]const u8, len: *c_int) ?[*]const u8;
extern fn u_file_remove(name: [*:0]const u8) void;
extern fn u_file_fail(nowrite: c_int, noseek: c_int) void;
extern fn strlen(s: [*:0]const u8) usize;
extern fn u_unset_libvar(name: [*:0]const u8) void;

/// The next name in a directory.  (On Linux through readdir64: std.c's
/// dirent is the 64-bit one, which a 32-bit glibc's readdir doesn't give.)
fn readDir(d: *std.c.DIR) ?[*:0]const u8 {
    if (@import("builtin").os.tag == .linux) {
        const Dirent64 = extern struct { ino: u64, off: i64, reclen: u16, type: u8, name: [256]u8 };
        const ext = struct {
            extern fn readdir64(d: *std.c.DIR) ?*Dirent64;
        };
        const e = ext.readdir64(d) orelse return null;
        return @ptrCast(&e.name);
    }
    const e = std.c.readdir(d) orelse return null;
    return @ptrCast(&e.name);
}
extern fn u_developer(on: c_int) void;
extern fn u_set_checksum(sum: c_int) void;
extern fn u_set_libvar(name: [*:0]const u8, value: f32) void;
extern fn u_clear_libvars() void;
extern fn u_aas_start() void;
extern fn u_aas_salt(s: c_uint) void;
extern fn u_aas_entities(s: [*:0]const u8) void;
extern fn u_aas_reach_frames(n: c_int) void;
extern fn u_aas_side() void;

const Trace = c.bsp_trace_t;

/// Either side, with the same names
fn Side(comptime prefix: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) *const T {
            return @extern(*const T, .{ .name = prefix ++ name });
        }
    };
    const Void = fn () callconv(.c) void;
    const Str = [*c]u8;
    return struct {
        const name = if (prefix.len == 0) "zig" else "c";
        // the file
        const loadAAS = F.f("AAS_LoadAASFile", fn (Str) callconv(.c) I);
        const writeAAS = F.f("AAS_WriteAASFile", fn (Str) callconv(.c) c.qboolean);
        const dumpAAS = F.f("AAS_DumpAASData", Void);
        const dData = F.f("AAS_DData", fn ([*c]u8, I) callconv(.c) void);
        const swap = F.f("AAS_SwapAASData", Void);
        // optimizing, clustering
        const optimize = F.f("AAS_Optimize", Void);
        const initClustering = F.f("AAS_InitClustering", Void);
        const removeAllPortals = F.f("AAS_RemoveAllPortals", Void);
        const clearCluster = F.f("AAS_ClearCluster", fn (I) callconv(.c) void);
        const removePortalsRef = F.f("AAS_RemovePortalsClusterReference", fn (I) callconv(.c) void);
        const numberPortals = F.f("AAS_NumberClusterPortals", fn (I) callconv(.c) void);
        const checkPortal = F.f("AAS_CheckAreaForPossiblePortals", fn (I) callconv(.c) I);
        const testPortals = F.f("AAS_TestPortals", fn () callconv(.c) I);
        const connected = F.f("AAS_ConnectedAreas", fn ([*c]I, I) callconv(.c) c.qboolean);
        // the BSP
        const loadBSP = F.f("AAS_LoadBSPFile", fn () callconv(.c) I);
        const dumpBSP = F.f("AAS_DumpBSPData", Void);
        const nextEnt = F.f("AAS_NextBSPEntity", fn (I) callconv(.c) I);
        const inRange = F.f("AAS_BSPEntityInRange", fn (I) callconv(.c) I);
        const value = F.f("AAS_ValueForBSPEpairKey", fn (I, [*c]const u8, Str, I) callconv(.c) I);
        const vector = F.f("AAS_VectorForBSPEpairKey", fn (I, [*c]const u8, Vec) callconv(.c) I);
        const float = F.f("AAS_FloatForBSPEpairKey", fn (I, [*c]const u8, *f32) callconv(.c) I);
        const int = F.f("AAS_IntForBSPEpairKey", fn (I, [*c]const u8, *I) callconv(.c) I);
        const trace = F.f("AAS_Trace", fn (Vec, Vec, Vec, Vec, I, I) callconv(.c) Trace);
        const pointContents = F.f("AAS_PointContents", fn (Vec) callconv(.c) I);
        const entityCollision = F.f("AAS_EntityCollision", fn (I, Vec, Vec, Vec, Vec, I, *Trace) callconv(.c) c.qboolean);
        const inPVS = F.f("AAS_inPVS", fn (Vec, Vec) callconv(.c) c.qboolean);
        const inPHS = F.f("AAS_inPHS", fn (Vec, Vec) callconv(.c) c.qboolean);
        const model = F.f("AAS_BSPModelMinsMaxsOrigin", fn (I, Vec, Vec, Vec, Vec) callconv(.c) void);
        const linkEntity = F.f("AAS_BSPLinkEntity", fn (Vec, Vec, I, I) callconv(.c) ?*anyopaque);
        const boxEntities = F.f("AAS_BoxEntities", fn (Vec, Vec, [*c]I, I) callconv(.c) I);
        const traceLight = F.f("AAS_BSPTraceLight", fn (Vec, Vec, Vec, [*c]I, [*c]I, [*c]I) callconv(.c) I);
        // the entities
        const update = F.f("AAS_UpdateEntity", fn (I, ?*c.bot_entitystate_t) callconv(.c) I);
        const info = F.f("AAS_EntityInfo", fn (I, *c.aas_entityinfo_t) callconv(.c) void);
        const origin = F.f("AAS_EntityOrigin", fn (I, Vec) callconv(.c) void);
        const modelindex = F.f("AAS_EntityModelindex", fn (I) callconv(.c) I);
        const etype = F.f("AAS_EntityType", fn (I) callconv(.c) I);
        const modelnum = F.f("AAS_EntityModelNum", fn (I) callconv(.c) I);
        const mover = F.f("AAS_OriginOfMoverWithModelNum", fn (I, Vec) callconv(.c) I);
        const size = F.f("AAS_EntitySize", fn (I, Vec, Vec) callconv(.c) void);
        const bspData = F.f("AAS_EntityBSPData", fn (I, *c.bsp_entdata_t) callconv(.c) void);
        const resetLinks = F.f("AAS_ResetEntityLinks", Void);
        const invalidate = F.f("AAS_InvalidateEntities", Void);
        const unlinkInvalid = F.f("AAS_UnlinkInvalidEntities", Void);
        const nearest = F.f("AAS_NearestEntity", fn (Vec, I) callconv(.c) I);
        const bestArea = F.f("AAS_BestReachableEntityArea", fn (I) callconv(.c) I);
        const nextEntity = F.f("AAS_NextEntity", fn (I) callconv(.c) I);
        // the world
        const stringFromIndex = F.f("AAS_StringFromIndex", fn (Str, [*c]Str, I, I) callconv(.c) Str);
        const indexFromString = F.f("AAS_IndexFromString", fn (Str, [*c]Str, I, Str) callconv(.c) I);
        const modelFromIndex = F.f("AAS_ModelFromIndex", fn (I) callconv(.c) Str);
        const indexFromModel = F.f("AAS_IndexFromModel", fn (Str) callconv(.c) I);
        const updateStrings = F.f("AAS_UpdateStringIndexes", fn (I, [*c]Str) callconv(.c) void);
        const loaded = F.f("AAS_Loaded", fn () callconv(.c) I);
        const initialized = F.f("AAS_Initialized", fn () callconv(.c) I);
        const setInitialized = F.f("AAS_SetInitialized", Void);
        const continueInit = F.f("AAS_ContinueInit", fn (f32) callconv(.c) void);
        const startFrame = F.f("AAS_StartFrame", fn (f32) callconv(.c) I);
        const time = F.f("AAS_Time", fn () callconv(.c) f32);
        const project = F.f("AAS_ProjectPointOntoVector", fn (Vec, Vec, Vec, Vec) callconv(.c) void);
        const loadMap = F.f("AAS_LoadMap", fn ([*c]const u8) callconv(.c) I);
        const setup = F.f("AAS_Setup", fn () callconv(.c) I);
        const shutdown = F.f("AAS_Shutdown", Void);
        // the debug drawing
        const clearPolygons = F.f("AAS_ClearShownPolygons", Void);
        const showPolygon = F.f("AAS_ShowPolygon", fn (I, I, [*c]c.vec3_t) callconv(.c) void);
        const clearLines = F.f("AAS_ClearShownDebugLines", Void);
        const debugLine = F.f("AAS_DebugLine", fn (Vec, Vec, I) callconv(.c) void);
        const permanentLine = F.f("AAS_PermanentLine", fn (Vec, Vec, I) callconv(.c) void);
        const permanentCross = F.f("AAS_DrawPermanentCross", fn (Vec, f32, I) callconv(.c) void);
        const planeCross = F.f("AAS_DrawPlaneCross", fn (Vec, Vec, f32, I, I) callconv(.c) void);
        const showBox = F.f("AAS_ShowBoundingBox", fn (Vec, Vec, Vec) callconv(.c) void);
        const showFace = F.f("AAS_ShowFace", fn (I) callconv(.c) void);
        const showFacePolygon = F.f("AAS_ShowFacePolygon", fn (I, I, I) callconv(.c) void);
        const showArea = F.f("AAS_ShowArea", fn (I, I) callconv(.c) void);
        const showAreaPolygons = F.f("AAS_ShowAreaPolygons", fn (I, I, I) callconv(.c) void);
        const drawCross = F.f("AAS_DrawCross", fn (Vec, f32, I) callconv(.c) void);
        const drawArrow = F.f("AAS_DrawArrow", fn (Vec, Vec, I, I) callconv(.c) void);
        const showReach = F.f("AAS_ShowReachability", fn (*c.aas_reachability_t) callconv(.c) void);
        const showReachable = F.f("AAS_ShowReachableAreas", fn (I) callconv(.c) void);
        const floodAreas = F.f("AAS_FloodAreas", fn (Vec) callconv(.c) void);
    };
}
const C = Side("ref_");
const Z = Side("");

fn w() *c.aas_t {
    return &c.aasworld;
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", line.ptr);
}

fn bits(f: f32) u32 {
    return @bitCast(f);
}

/// A vector's floats' bits, as one number (printed in hex)
fn vb(v: anytype) u96 {
    return @as(u96, bits(v[0])) << 64 | @as(u96, bits(v[1])) << 32 | bits(v[2]);
}

fn envNum(name: [:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn quiet(on: bool) void {
    u_log_quiet(@intFromBool(on));
}

// ---- the world --------------------------------------------------------------

/// The arrays of aasworld, with their counts
const arrays = .{
    .{ "bboxes", "numbboxes" },             .{ "vertexes", "numvertexes" },
    .{ "planes", "numplanes" },             .{ "edges", "numedges" },
    .{ "edgeindex", "edgeindexsize" },      .{ "faces", "numfaces" },
    .{ "faceindex", "faceindexsize" },      .{ "areas", "numareas" },
    .{ "areasettings", "numareasettings" }, .{ "reachability", "reachabilitysize" },
    .{ "nodes", "numnodes" },               .{ "portals", "numportals" },
    .{ "portalindex", "portalindexsize" },  .{ "clusters", "numclusters" },
};

fn hashOf(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

/// What the world is now, in the log
fn logWorld(label: []const u8) void {
    const a = w();
    log("{s}: loaded {d} initialized {d} save {d} checksum {d} time {x} frames {d} indexes {d}", .{ label, a.loaded, a.initialized, a.savefile, a.bspchecksum, bits(a.time), a.numframes, a.indexessetup });
    log("  file '{s}' map '{s}' clients {d} entities {d}", .{ std.mem.sliceTo(&a.filename, 0), std.mem.sliceTo(&a.mapname, 0), a.maxclients, a.maxentities });
    inline for (arrays) |p| {
        const n = @field(a, p[1]);
        const ptr = @field(a, p[0]);
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        if (ptr == null) {
            log("  {s} {d} none", .{ p[0], n });
        } else {
            const items: [*]const T = @ptrCast(ptr);
            const k: usize = cast(usize, @max(0, n));
            log("  {s} {d} {x}", .{ p[0], n, hashOf(std.mem.sliceAsBytes(items[0..k])) });
        }
    }
    // every reachability, to find a difference (BOT_AAS_DETAIL)
    if (std.c.getenv("BOT_AAS_DETAIL") != null and a.reachability != null) {
        const re: [*]const c.aas_reachability_t = @ptrCast(a.reachability);
        for (re[0..cast(usize, @max(0, a.reachabilitysize))], 0..) |x, i| log("  reach {d}: {d} {d} {d} {d}", .{ i, x.areanum, x.facenum, x.edgenum, x.traveltype });
    }
    // (the boxes as they are)
    if (a.bboxes != null) {
        const boxes: [*]const c.aas_bbox_t = @ptrCast(a.bboxes);
        for (boxes[0..cast(usize, @min(8, @max(0, a.numbboxes)))]) |b| log("  box {d} {d} {x} {x}", .{ b.presencetype, b.flags, vb(b.mins), vb(b.maxs) });
    }
    if (a.entities != null and 0 < a.maxentities) {
        const e: [*]const c.aas_entity_t = @ptrCast(a.entities);
        log("  entity data {x}", .{hashOf(std.mem.sliceAsBytes(e[0..cast(usize, a.maxentities)]))});
    }
    for (a.configstrings, 0..) |s, i| {
        if (s != null) log("  configstring {d} '{s}'", .{ i, std.mem.span(s) });
    }
}

/// Takes the world away (as neither side would: the test's own)
fn clearWorld() void {
    const a = w();
    inline for (arrays) |p| {
        if (@field(a, p[0]) != null) c.FreeMemory(@field(a, p[0]));
    }
    if (a.entities != null) c.FreeMemory(a.entities);
    for (a.configstrings) |s| {
        if (s != null) c.FreeMemory(s);
    }
    a.* = std.mem.zeroes(c.aas_t);
}

/// An .aas file of a world: its bytes, and the checksum it was made with
const World = struct {
    name: []u8,
    data: []u8,
    checksum: c_int,
};

/// The world of the file put in place (loaded by the Zig, quietly)
fn putWorld(world: *const World) void {
    quiet(true);
    defer quiet(false);
    clearWorld();
    u_file_set("maps/world.aas", world.data.ptr, cast(c_int, world.data.len));
    u_set_checksum(world.checksum);
    const rc = Z.loadAAS(@constCast("maps/world.aas"));
    if (rc != 0) @panic("a world that doesn't load");
}

/// The header of a version 5 file is scrambled after its first 8 bytes
fn scramble(data: []u8) void {
    const n = @min(data.len, @sizeOf(c.aas_header_t));
    if (n <= 8) return;
    for (data[8..n], 0..) |*b, i| b.* ^= @as(u8, @truncate(i)) *% 119;
}

fn headerInt(data: []const u8, at: usize) c_int {
    return std.mem.readInt(i32, data[at..][0..4], .little);
}

fn setHeaderInt(data: []u8, at: usize, v: c_int) void {
    std.mem.writeInt(i32, data[at..][0..4], v, .little);
}

// ---- running both sides -------------------------------------------------------

var stats: struct { scenarios: usize = 0, lines: usize = 0 } = .{};

/// Runs body(S, ctx) for each side from the same start and compares what
/// they did.  start(ctx) puts the world (and the rest) in place.
fn both(label: []const u8, ctx: anytype, comptime start: fn (@TypeOf(ctx)) void, comptime body: anytype) !void {
    var logs: [2][]u8 = .{ &.{}, &.{} };
    var blocks: [2]c_long = .{ 0, 0 };
    inline for (.{ C, Z }, 0..) |S, side| run: {
        // (BOT_AAS_CONLY: the C by itself, for a sanitizer to watch)
        if (side == 1 and std.c.getenv("BOT_AAS_CONLY") != null) break :run;
        u_side(side);
        u_aas_side();
        start(ctx);
        u_log_clear();
        const before = u_blocks();
        body(S, ctx);
        logWorld("after");
        quiet(true);
        clearWorld();
        quiet(false);
        blocks[side] = u_blocks() - before;
        var len: usize = 0;
        const text = u_log_text(&len);
        logs[side] = try gpa.dupe(u8, text[0..len]);
    }
    defer for (logs) |l| gpa.free(l);
    if (std.c.getenv("BOT_AAS_CONLY") != null) return;
    stats.scenarios += 1;
    stats.lines += std.mem.count(u8, logs[0], "\n");
    if (!std.mem.eql(u8, logs[0], logs[1])) return differ(label, logs[0], logs[1]);
    if (blocks[0] != blocks[1]) {
        std.debug.print("{s}: blocks left: c {d}, zig {d}\n", .{ label, blocks[0], blocks[1] });
        return error.Differ;
    }
}

fn lineAt(s: []const u8, i: usize) []const u8 {
    var start = @min(i, s.len);
    while (0 < start and s[start - 1] != '\n') start -= 1;
    const end = std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
    return s[start..end];
}

fn differ(label: []const u8, a: []const u8, b: []const u8) error{Differ} {
    const i = std.mem.indexOfDiff(u8, a, b) orelse 0;
    std.debug.print("{s}: the sides differ at line {d}:\n  c:   {s}\n  zig: {s}\n", .{ label, std.mem.count(u8, a[0..@min(i, a.len)], "\n") + 1, lineAt(a, i), lineAt(b, i) });
    dump(a, b);
    return error.Differ;
}

fn dump(a: []const u8, b: []const u8) void {
    const dir = std.c.getenv("BOT_ROUTE_DUMP") orelse return;
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "c.log", "zig.log" }, [_][]const u8{ a, b }) |n, text| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ std.mem.span(dir), n }, 0) catch return;
        const f = std.c.fopen(path, "wb") orelse return;
        _ = std.c.fwrite(text.ptr, 1, text.len, f);
        _ = std.c.fclose(f);
    }
}

// ---- made-up worlds -------------------------------------------------------------

/// A world made up: a grid of box rooms on one or two floors that share
/// their walls, vertexes and edges, with ladders, narrow rooms (fewer ways
/// to be in them), rooms off the ground, and walks between neighbours plus
/// some jumps one way.  Written out by the Zig to an .aas file.
fn makeWorld(r: Rng, name: []const u8) !World {
    const nx = r.intRangeAtMost(usize, 1, 7);
    const ny = r.intRangeAtMost(usize, 1, 7);
    const nz = r.intRangeAtMost(usize, 1, 2);
    var verts: std.ArrayList(V3) = .empty;
    defer verts.deinit(gpa);
    var vmap: std.AutoHashMap([3]i32, c_int) = .init(gpa);
    defer vmap.deinit();
    var edges: std.ArrayList([2]c_int) = .empty;
    defer edges.deinit(gpa);
    var emap: std.AutoHashMap([2]c_int, c_int) = .init(gpa);
    defer emap.deinit();
    var planes: std.ArrayList(c.aas_plane_t) = .empty;
    defer planes.deinit(gpa);
    var pmap: std.AutoHashMap([2]i32, c_int) = .init(gpa);
    defer pmap.deinit();
    var edgeindex: std.ArrayList(c_int) = .empty;
    defer edgeindex.deinit(gpa);
    var faces: std.ArrayList(c.aas_face_t) = .empty;
    defer faces.deinit(gpa);
    var faceindex: std.ArrayList(c_int) = .empty;
    defer faceindex.deinit(gpa);
    var areas: std.ArrayList(c.aas_area_t) = .empty;
    defer areas.deinit(gpa);
    var settings: std.ArrayList(c.aas_areasettings_t) = .empty;
    defer settings.deinit(gpa);
    var reach: std.ArrayList(c.aas_reachability_t) = .empty;
    defer reach.deinit(gpa);
    // the dummies at 0
    try verts.append(gpa, .{ 0, 0, 0 });
    try edges.append(gpa, .{ 0, 0 });
    try faces.append(gpa, std.mem.zeroes(c.aas_face_t));
    try areas.append(gpa, std.mem.zeroes(c.aas_area_t));
    try settings.append(gpa, std.mem.zeroes(c.aas_areasettings_t));
    try planes.append(gpa, std.mem.zeroes(c.aas_plane_t));
    try planes.append(gpa, std.mem.zeroes(c.aas_plane_t));
    const H = 128;
    const S = 64;
    const cell = struct {
        fn of(x: usize, y: usize, z: usize, ny_: usize, nx_: usize) c_int {
            return cast(c_int, 1 + x + y * nx_ + z * nx_ * ny_);
        }
    }.of;
    _ = &ny;
    const vertex = struct {
        fn f(vs: *std.ArrayList(V3), m: *std.AutoHashMap([3]i32, c_int), p: [3]i32) !c_int {
            const g = try m.getOrPut(p);
            if (!g.found_existing) {
                g.value_ptr.* = cast(c_int, vs.items.len);
                try vs.append(gpa, .{ cast(f32, p[0]), cast(f32, p[1]), cast(f32, p[2]) });
            }
            return g.value_ptr.*;
        }
    }.f;
    const heights = try gpa.alloc(i32, nx * ny * nz);
    defer gpa.free(heights);
    for (heights) |*h| h.* = if (r.uintLessThan(u32, 4) == 0) cast(i32, r.intRangeAtMost(i32, 0, 3) * 8) else 0;
    // the areas, their faces made as they are met
    var facemap: std.AutoHashMap([2]c_int, c_int) = .init(gpa);
    defer facemap.deinit();
    for (0..nz) |z| for (0..ny) |y| for (0..nx) |x| {
        const a = cell(x, y, z, ny, nx);
        const lo = [3]i32{ cast(i32, x * S), cast(i32, y * S), cast(i32, z * H) };
        const hi = [3]i32{ lo[0] + S, lo[1] + S, lo[2] + H };
        var area = std.mem.zeroes(c.aas_area_t);
        area.areanum = a;
        area.firstface = cast(c_int, faceindex.items.len);
        for (0..3) |i| {
            area.mins[i] = cast(f32, lo[i]);
            area.maxs[i] = cast(f32, hi[i]);
            area.center[i] = cast(f32, lo[i] + hi[i]) / 2;
        }
        // six sides: -x +x -y +y -z +z, with the neighbour there
        for (0..6) |side| {
            const axis = side / 2;
            const up = side % 2 == 1;
            var n: [3]i32 = .{ cast(i32, x), cast(i32, y), cast(i32, z) };
            n[axis] += if (up) 1 else -1;
            const dims = [3]i32{ cast(i32, nx), cast(i32, ny), cast(i32, nz) };
            const inside = 0 <= n[axis] and n[axis] < dims[axis];
            const other: c_int = if (inside) cell(cast(usize, n[0]), cast(usize, n[1]), cast(usize, n[2]), ny, nx) else 0;
            const key = [2]c_int{ @min(a, if (other == 0) -cast(c_int, side) - 1 else other), @max(a, if (other == 0) -cast(c_int, side) - 1 else other) };
            var facenum: c_int = undefined;
            if (other != 0 and facemap.get(key) != null) {
                facenum = -facemap.get(key).?;
            } else {
                const at: i32 = if (up) hi[axis] else lo[axis];
                const pg = try pmap.getOrPut(.{ cast(i32, axis), at });
                if (!pg.found_existing) {
                    pg.value_ptr.* = cast(c_int, planes.items.len);
                    var p = std.mem.zeroes(c.aas_plane_t);
                    p.normal[axis] = 1;
                    p.dist = cast(f32, at);
                    p.type = cast(c_int, axis);
                    try planes.append(gpa, p);
                    p.normal[axis] = -1;
                    p.dist = -p.dist;
                    try planes.append(gpa, p);
                }
                var f = std.mem.zeroes(c.aas_face_t);
                f.planenum = pg.value_ptr.* + @intFromBool(!up);
                f.frontarea = a;
                f.backarea = other;
                if (other == 0) f.faceflags |= c.FACE_SOLID;
                if (axis == 2 and !up) f.faceflags |= c.FACE_GROUND;
                if (other == 0 and axis != 2 and r.uintLessThan(u32, 5) == 0) f.faceflags |= c.FACE_LADDER;
                if (other != 0 and r.uintLessThan(u32, 12) == 0) f.faceflags |= c.FACE_LADDER;
                // its four corners
                const u = (axis + 1) % 3;
                const v = (axis + 2) % 3;
                var corners: [4][3]i32 = undefined;
                for (0..4) |k| {
                    corners[k][axis] = at;
                    corners[k][u] = if (k == 1 or k == 2) hi[u] else lo[u];
                    corners[k][v] = if (k >= 2) hi[v] else lo[v];
                }
                f.firstedge = cast(c_int, edgeindex.items.len);
                for (0..4) |k| {
                    const v0 = try vertex(&verts, &vmap, corners[k]);
                    const v1 = try vertex(&verts, &vmap, corners[(k + 1) % 4]);
                    const ek = [2]c_int{ @min(v0, v1), @max(v0, v1) };
                    const eg = try emap.getOrPut(ek);
                    if (!eg.found_existing) {
                        eg.value_ptr.* = cast(c_int, edges.items.len);
                        try edges.append(gpa, .{ v0, v1 });
                    }
                    const e = eg.value_ptr.*;
                    try edgeindex.append(gpa, if (edges.items[cast(usize, e)][0] == v0) e else -e);
                    f.numedges += 1;
                }
                facenum = cast(c_int, faces.items.len);
                try faces.append(gpa, f);
                if (other != 0) try facemap.put(key, facenum);
            }
            try faceindex.append(gpa, facenum);
            area.numfaces += 1;
        }
        try areas.append(gpa, area);
        var s = std.mem.zeroes(c.aas_areasettings_t);
        s.areaflags = if (r.uintLessThan(u32, 8) == 0) 0 else c.AREA_GROUNDED;
        s.presencetype = switch (r.uintLessThan(u32, 6)) {
            0 => c.PRESENCE_CROUCH,
            1 => c.PRESENCE_NORMAL,
            else => c.PRESENCE_NORMAL | c.PRESENCE_CROUCH,
        };
        if (r.uintLessThan(u32, 10) == 0) s.contents |= c.AREACONTENTS_WATER;
        try settings.append(gpa, s);
    };
    const numareas: c_int = cast(c_int, areas.items.len);
    // the reachabilities: to the neighbours through the faces, some jumps
    for (1..areas.items.len) |ai| {
        const a: c_int = cast(c_int, ai);
        const s = &settings.items[ai];
        s.firstreachablearea = cast(c_int, reach.items.len);
        if (r.uintLessThan(u32, 10) == 0) continue;
        const area = areas.items[ai];
        for (0..cast(usize, area.numfaces)) |k| {
            const facenum = faceindex.items[cast(usize, area.firstface + cast(c_int, k))];
            const f = faces.items[@abs(facenum)];
            const other = if (f.frontarea == a) f.backarea else f.frontarea;
            if (other == 0 or r.uintLessThan(u32, 6) == 0) continue;
            var re = std.mem.zeroes(c.aas_reachability_t);
            re.areanum = other;
            re.facenum = facenum;
            re.edgenum = edgeindex.items[cast(usize, f.firstedge)];
            re.start = area.center;
            re.end = areas.items[cast(usize, other)].center;
            re.traveltype = if (r.uintLessThan(u32, 8) == 0) c.TRAVEL_LADDER else c.TRAVEL_WALK;
            re.traveltime = cast(c_ushort, r.intRangeAtMost(u16, 1, 400));
            try reach.append(gpa, re);
            s.numreachableareas += 1;
        }
        if (1 < numareas and r.uintLessThan(u32, 6) == 0) {
            var re = std.mem.zeroes(c.aas_reachability_t);
            re.areanum = r.intRangeAtMost(c_int, 1, numareas - 1);
            re.traveltype = switch (r.uintLessThan(u32, 5)) {
                0 => c.TRAVEL_JUMPPAD,
                1 => c.TRAVEL_ELEVATOR,
                2 => c.TRAVEL_FUNCBOB,
                3 => c.TRAVEL_TELEPORT,
                else => c.TRAVEL_JUMP,
            };
            re.facenum = r.intRangeAtMost(c_int, -cast(c_int, faces.items.len - 1), cast(c_int, faces.items.len - 1));
            re.edgenum = r.intRangeAtMost(c_int, -cast(c_int, edges.items.len - 1), cast(c_int, edges.items.len - 1));
            re.start = area.center;
            re.end = areas.items[cast(usize, re.areanum)].center;
            re.traveltime = 100;
            try reach.append(gpa, re);
            s.numreachableareas += 1;
        }
    }
    // into aasworld, and written
    quiet(true);
    defer quiet(false);
    clearWorld();
    const a = w();
    const put = struct {
        fn f(comptime T: type, items: []const T) [*c]T {
            const p: [*]T = @ptrCast(@alignCast(c.GetMemory(@max(1, items.len) * @sizeOf(T))));
            @memcpy(p[0..items.len], items);
            return p;
        }
    }.f;
    var boxes = [2]c.aas_bbox_t{ std.mem.zeroes(c.aas_bbox_t), std.mem.zeroes(c.aas_bbox_t) };
    boxes[0] = .{ .presencetype = c.PRESENCE_NORMAL, .flags = 0, .mins = .{ -15, -15, -24 }, .maxs = .{ 15, 15, 32 } };
    boxes[1] = .{ .presencetype = c.PRESENCE_CROUCH, .flags = 1, .mins = .{ -15.5, -15, -24 }, .maxs = .{ 15, 15, 16.25 } };
    a.bboxes = put(c.aas_bbox_t, &boxes);
    a.numbboxes = 2;
    a.vertexes = put(V3, verts.items);
    a.numvertexes = cast(c_int, verts.items.len);
    a.planes = put(c.aas_plane_t, planes.items);
    a.numplanes = cast(c_int, planes.items.len);
    a.edges = put(c.aas_edge_t, @ptrCast(edges.items));
    a.numedges = cast(c_int, edges.items.len);
    a.edgeindex = put(c_int, edgeindex.items);
    a.edgeindexsize = cast(c_int, edgeindex.items.len);
    a.faces = put(c.aas_face_t, faces.items);
    a.numfaces = cast(c_int, faces.items.len);
    a.faceindex = put(c_int, faceindex.items);
    a.faceindexsize = cast(c_int, faceindex.items.len);
    a.areas = put(c.aas_area_t, areas.items);
    a.numareas = numareas;
    a.areasettings = put(c.aas_areasettings_t, settings.items);
    a.numareasettings = numareas;
    a.reachability = put(c.aas_reachability_t, reach.items);
    a.reachabilitysize = cast(c_int, reach.items.len);
    a.bspchecksum = r.int(c_int);
    a.loaded = c.qtrue;
    const checksum = a.bspchecksum;
    if (Z.writeAAS(@constCast("maps/made.aas")) == 0) return error.CantWrite;
    clearWorld();
    var len: c_int = 0;
    const p = u_file_get("maps/made.aas", &len) orelse return error.CantWrite;
    return .{ .name = try gpa.dupe(u8, name), .data = try gpa.dupe(u8, p[0..cast(usize, len)]), .checksum = checksum };
}

fn freeWorld(world: *World) void {
    gpa.free(world.name);
    gpa.free(world.data);
}

// ---- the scenarios ----------------------------------------------------------------

/// Loading a file (perhaps broken), writing it back and loading that
const Load = struct {
    data: []const u8,
    missing: bool,
    checksum: c_int,
    nowrite: bool = false,
    noseek: bool = false,

    fn start(x: *const Load) void {
        quiet(true);
        defer quiet(false);
        clearWorld();
        if (x.missing) u_file_remove("maps/test.aas") else u_file_set("maps/test.aas", x.data.ptr, cast(c_int, x.data.len));
        u_file_remove("maps/out.aas");
        u_set_checksum(x.checksum);
    }

    fn body(comptime S: type, x: *const Load) void {
        u_file_fail(0, @intFromBool(x.noseek));
        log("load: {d}", .{S.loadAAS(@constCast("maps/test.aas"))});
        u_file_fail(0, 0);
        logWorld("loaded");
        if (w().loaded != 0 and x.nowrite) {
            u_file_fail(1, 0);
            log("write: {d}", .{S.writeAAS(@constCast("maps/out.aas"))});
            u_file_fail(0, 0);
            logWorld("not written");
        } else if (w().loaded != 0) {
            log("write: {d}", .{S.writeAAS(@constCast("maps/out.aas"))});
            var len: c_int = 0;
            const p = u_file_get("maps/out.aas", &len).?;
            log("written {d} {x}", .{ len, hashOf(p[0..cast(usize, len)]) });
            logWorld("after writing");
            log("load again: {d}", .{S.loadAAS(@constCast("maps/out.aas"))});
            logWorld("loaded again");
        }
        S.dumpAAS();
    }
};

/// The file's bytes broken one of the ways (by the seed); the checksum to
/// load it with
fn breakFile(r: Rng, data: []u8, checksum: *c_int, missing: *bool) []const u8 {
    const hsize = @sizeOf(c.aas_header_t);
    if (data.len < hsize) return data;
    const v5 = headerInt(data, 4) == c.AASVERSION;
    if (v5) scramble(data);
    defer if (v5 and headerInt(data, 4) == c.AASVERSION) scramble(data);
    const lump = 12 + 8 * r.uintLessThan(usize, c.AAS_LUMPS);
    switch (r.uintLessThan(u32, 17)) {
        0 => return data[0..r.uintLessThan(usize, data.len)],
        1 => setHeaderInt(data, lump + 4, -r.intRangeAtMost(c_int, 1, 100000)),
        2 => setHeaderInt(data, lump + 4, cast(c_int, data.len + r.uintLessThan(usize, 1000))),
        3 => setHeaderInt(data, lump, cast(c_int, data.len + r.uintLessThan(usize, 1000))),
        4 => {
            const other = 12 + 8 * r.uintLessThan(usize, c.AAS_LUMPS);
            if (other == lump) return data;
            const a = data[lump..][0..8].*;
            @memcpy(data[lump..][0..8], data[other..][0..8]);
            @memcpy(data[other..][0..8], &a);
        },
        5 => setHeaderInt(data, 4, c.AASVERSION_OLD),
        6 => setHeaderInt(data, 0, headerInt(data, 0) ^ 1),
        7 => setHeaderInt(data, 4, r.intRangeAtMost(c_int, 6, 9)),
        8 => checksum.* +%= 1,
        9 => {
            for (0..r.intRangeAtMost(usize, 1, 4)) |_| data[r.uintLessThan(usize, hsize)] ^= r.int(u8);
        },
        10 => setHeaderInt(data, lump + 4, 0),
        11 => setHeaderInt(data, lump + 4, @max(0, headerInt(data, lump + 4) - r.intRangeAtMost(c_int, 1, 3))),
        12 => missing.* = true,
        // a lump that goes on just past the end, a file just short of a header
        15 => {
            if (headerInt(data, lump + 4) <= 0) setHeaderInt(data, lump + 4, 8);
            const length = headerInt(data, lump + 4);
            setHeaderInt(data, lump, cast(c_int, data.len) - length + r.intRangeAtMost(c_int, 0, 4));
        },
        16 => return data[0 .. hsize - r.intRangeAtMost(usize, 0, 8)],
        13 => {
            setHeaderInt(data, lump, -r.intRangeAtMost(c_int, 1, 1000));
            if (headerInt(data, lump + 4) == 0) setHeaderInt(data, lump + 4, 4);
        },
        else => {
            // a lump shorter (the rest of the file still there)
            setHeaderInt(data, lump + 4, @divTrunc(headerInt(data, lump + 4), 2));
        },
    }
    return data;
}

fn loadScenarios(world: *const World, r: Rng, broken: usize) !void {
    var plain: Load = .{ .data = world.data, .missing = false, .checksum = world.checksum };
    try both("load", &plain, Load.start, Load.body);
    for (0..broken) |_| {
        const copy = try gpa.dupe(u8, world.data);
        defer gpa.free(copy);
        var x: Load = .{ .data = undefined, .missing = false, .checksum = world.checksum };
        x.data = breakFile(r, copy, &x.checksum, &x.missing);
        x.nowrite = r.uintLessThan(u32, 8) == 0;
        x.noseek = r.uintLessThan(u32, 8) == 0;
        try both("load broken", &x, Load.start, Load.body);
    }
}

/// The file the Zig writes from a world it loads is the file
fn roundTrip(world: *const World) !bool {
    putWorld(world);
    quiet(true);
    defer quiet(false);
    defer clearWorld();
    if (Z.writeAAS(@constCast("maps/round.aas")) == 0) return error.CantWrite;
    var len: c_int = 0;
    const p = u_file_get("maps/round.aas", &len).?;
    return std.mem.eql(u8, p[0..cast(usize, len)], world.data);
}

/// The world, and a seed for what is changed in it before and done after
const OnWorld = struct {
    world: *const World,
    seed: u64,

    fn start(x: *const OnWorld) void {
        putWorld(x.world);
        u_clear_libvars();
        u_aas_salt(@truncate(x.seed));
    }
};

fn optimizeStart(x: *const OnWorld) void {
    x.start();
    var prng = std.Random.DefaultPrng.init(x.seed);
    const r = prng.random();
    const a = w();
    // reachabilities of the kinds that keep their face and edge, and not
    for (0..cast(usize, a.reachabilitysize)) |i| {
        if (r.uintLessThan(u32, 4) != 0) continue;
        const re = &a.reachability[i];
        re.traveltype = r.intRangeAtMost(c_int, 1, 19) | (if (r.boolean()) @as(c_int, c.TRAVELFLAG_NOTTEAM1) else 0);
        // (a jump pad's are speeds: in range now, whatever the kind)
        re.facenum = if (1 < a.numfaces) r.intRangeAtMost(c_int, -(a.numfaces - 1), a.numfaces - 1) else 0;
        re.edgenum = if (1 < a.numedges) r.intRangeAtMost(c_int, -(a.numedges - 1), a.numedges - 1) else 0;
    }
    // faces met first from their back
    if (r.boolean()) {
        for (0..cast(usize, a.faceindexsize)) |i| if (r.uintLessThan(u32, 4) == 0) {
            a.faceindex[i] = -a.faceindex[i];
        };
    }
    // more ladders now and then (and all of them)
    const all = r.uintLessThan(u32, 8) == 0;
    for (1..cast(usize, a.numfaces)) |i| {
        if (all or r.uintLessThan(u32, 10) == 0) a.faces[i].faceflags |= c.FACE_LADDER;
    }
}

fn optimizeBody(comptime S: type, x: *const OnWorld) void {
    _ = x;
    S.optimize();
    logWorld("optimized");
    log("write: {d}", .{S.writeAAS(@constCast("maps/opt.aas"))});
    var len: c_int = 0;
    const p = u_file_get("maps/opt.aas", &len).?;
    log("written {d} {x}", .{ len, hashOf(p[0..cast(usize, len)]) });
}

fn clusterStart(x: *const OnWorld) void {
    x.start();
    var prng = std.Random.DefaultPrng.init(x.seed);
    const r = prng.random();
    const a = w();
    const n: usize = cast(usize, a.numareas);
    const portals = c.AREACONTENTS_CLUSTERPORTAL | c.AREACONTENTS_VIEWPORTAL | c.AREACONTENTS_ROUTEPORTAL;
    if (r.uintLessThan(u32, 3) == 0) {
        for (1..n) |i| a.areasettings[i].contents &= ~@as(c_int, portals);
    }
    if (r.uintLessThan(u32, 3) == 0) {
        for (1..n) |i| if (r.uintLessThan(u32, 60) == 0) {
            a.areasettings[i].contents |= c.AREACONTENTS_VIEWPORTAL;
        };
    }
    if (r.uintLessThan(u32, 3) == 0) {
        for (1..n) |i| if (r.uintLessThan(u32, 60) == 0) {
            a.areasettings[i].contents |= c.AREACONTENTS_CLUSTERPORTAL;
        };
    }
    if (r.uintLessThan(u32, 5) == 0) {
        for (1..n) |i| if (r.uintLessThan(u32, 20) == 0) {
            a.areasettings[i].presencetype = r.intRangeAtMost(c_int, 1, 7);
        };
    }
    if (r.uintLessThan(u32, 5) == 0) {
        for (1..n) |i| if (r.uintLessThan(u32, 20) == 0) {
            a.areasettings[i].areaflags ^= c.AREA_GROUNDED;
        };
    }
    if (r.uintLessThan(u32, 5) == 0) {
        for (1..n) |i| if (r.uintLessThan(u32, 30) == 0 and 0 < a.areasettings[i].numreachableareas) {
            a.areasettings[i].numreachableareas = r.intRangeLessThan(c_int, 0, a.areasettings[i].numreachableareas);
        };
    }
    if (r.uintLessThan(u32, 5) == 0 and 1 < n) {
        for (0..cast(usize, a.reachabilitysize)) |i| if (r.uintLessThan(u32, 100) == 0) {
            a.reachability[i].areanum = r.intRangeLessThan(c_int, 1, cast(c_int, n));
        };
    }
    if (r.uintLessThan(u32, 5) == 0) {
        for (0..cast(usize, a.reachabilitysize)) |i| if (r.uintLessThan(u32, 100) == 0) {
            a.reachability[i].areanum = 0;
        };
    }
    u_set_libvar("forceclustering", if (r.uintLessThan(u32, 5) == 0) 0 else 1);
    u_set_libvar("forcereachability", if (r.uintLessThan(u32, 5) == 0) 1 else 0);
    if (r.uintLessThan(u32, 5) == 0) a.numclusters = 0;
    if (r.uintLessThan(u32, 30) == 0) a.loaded = 0;
    // the clusters that can't be found: no portals, and an area out of
    // range reached from the first one the flood starts at
    if (r.uintLessThan(u32, 25) == 0) {
        for (1..n) |i| {
            a.areasettings[i].contents &= ~@as(c_int, portals);
            a.areasettings[i].areaflags &= ~@as(c_int, c.AREA_GROUNDED);
        }
        a.numclusters = 0;
        for (1..n) |i| {
            const s = &a.areasettings[i];
            if (s.numreachableareas == 0) continue;
            a.reachability[cast(usize, s.firstreachablearea)].areanum = -1;
            break;
        }
    }
}

fn clusterBody(comptime S: type, x: *const OnWorld) void {
    S.initClustering();
    logWorld("clustered");
    const a = w();
    if (a.loaded == 0 or a.clusters == null or a.numclusters <= 1) return;
    var prng = std.Random.DefaultPrng.init(x.seed +% 1);
    const r = prng.random();
    for (0..8) |_| {
        switch (r.uintLessThan(u32, 6)) {
            0 => S.numberPortals(r.intRangeLessThan(c_int, 1, a.numclusters)),
            1 => S.clearCluster(r.intRangeLessThan(c_int, 0, a.numclusters)),
            2 => S.removePortalsRef(r.intRangeLessThan(c_int, 0, a.numclusters)),
            3 => log("check portal: {d}", .{S.checkPortal(r.intRangeLessThan(c_int, 1, a.numareas))}),
            4 => log("test portals: {d}", .{S.testPortals()}),
            else => {
                var list: [16]c_int = undefined;
                const k = r.intRangeAtMost(usize, 0, 16);
                for (list[0..k]) |*l| l.* = r.intRangeLessThan(c_int, 1, a.numareas);
                log("connected: {d}", .{S.connected(&list, cast(c_int, k))});
            },
        }
        logWorld("then");
    }
    if (r.boolean()) {
        S.removeAllPortals();
        logWorld("no portals");
    }
}

fn randVec(r: Rng, scale: f32) V3 {
    return .{ (r.float(f32) - 0.5) * scale, (r.float(f32) - 0.5) * scale, (r.float(f32) - 0.5) * scale };
}

fn debugStart(x: *const OnWorld) void {
    x.start();
    var prng = std.Random.DefaultPrng.init(x.seed ^ 0xdeb);
    const r = prng.random();
    const a = w();
    for (0..cast(usize, a.reachabilitysize)) |i| if (r.uintLessThan(u32, 50) == 0) {
        a.reachability[i].areanum = 0;
    };
}

fn debugBody(comptime S: type, x: *const OnWorld) void {
    var prng = std.Random.DefaultPrng.init(x.seed);
    const r = prng.random();
    const a = w();
    const ops = envNum("BOT_AAS_OPS", 150);
    for (0..ops) |_| {
        var p1 = randVec(r, 2000);
        var p2 = randVec(r, 2000);
        var p3 = randVec(r, 64);
        const color = r.intRangeAtMost(c_int, 0, 5);
        const facenum: c_int = if (r.uintLessThan(u32, 10) == 0) r.intRangeAtMost(c_int, -3, a.numfaces + 3) else r.intRangeLessThan(c_int, 0, @max(1, a.numfaces));
        const areanum: c_int = if (r.uintLessThan(u32, 10) == 0) r.intRangeAtMost(c_int, -3, a.numareas + 3) else r.intRangeLessThan(c_int, 0, @max(1, a.numareas));
        switch (r.uintLessThan(u32, 19)) {
            0 => S.debugLine(&p1, &p2, color),
            1 => S.clearLines(),
            2 => S.permanentLine(&p1, &p2, color),
            3 => S.permanentCross(&p1, r.float(f32) * 20, color),
            4 => {
                var normal = p3;
                if (r.boolean()) normal = .{ 0, 0, 1 };
                S.planeCross(&p1, &normal, r.float(f32) * 500, r.intRangeAtMost(c_int, 0, 5), color);
            },
            5 => S.showBox(&p1, &p3, &p2),
            6 => S.showFace(facenum),
            7 => S.showFacePolygon(facenum, color, @intFromBool(r.boolean())),
            8 => S.showArea(areanum, @intFromBool(r.boolean())),
            9 => S.showAreaPolygons(areanum, color, @intFromBool(r.boolean())),
            10 => S.drawCross(&p1, r.float(f32) * 20, color),
            11 => {
                if (r.boolean()) p2 = .{ p1[0], p1[1], p1[2] + 100 };
                S.drawArrow(&p1, &p2, color, r.intRangeAtMost(c_int, 0, 5));
            },
            12 => if (0 < a.reachabilitysize) {
                var re = a.reachability[r.uintLessThan(usize, cast(usize, a.reachabilitysize))];
                if (r.uintLessThan(u32, 3) == 0) re.traveltype = switch (r.uintLessThan(u32, 4)) {
                    0 => c.TRAVEL_JUMP,
                    1 => c.TRAVEL_WALKOFFLEDGE,
                    2 => c.TRAVEL_ROCKETJUMP,
                    else => c.TRAVEL_JUMPPAD,
                };
                S.showReach(&re);
            },
            13 => {
                a.time += r.float(f32) * 2;
                S.showReachable(if (r.uintLessThan(u32, 8) == 0) r.intRangeAtMost(c_int, -2, a.numareas + 2) else r.intRangeLessThan(c_int, 0, @max(1, a.numareas)));
            },
            14 => if (r.uintLessThan(u32, 4) == 0) S.floodAreas(&p1),
            15 => S.clearPolygons(),
            16 => {
                var pts: [5]c.vec3_t = undefined;
                for (&pts) |*q| q.* = randVec(r, 100);
                S.showPolygon(color, r.intRangeAtMost(c_int, 0, 5), &pts);
            },
            else => {
                // many lines at once: all of them in use now and then
                for (0..r.intRangeAtMost(usize, 100, 1100)) |_| S.debugLine(&p1, &p2, color);
            },
        }
    }
    S.clearLines();
    S.clearPolygons();
}

/// The debug drawing of areas and faces whose face or edge index has numbers
/// out of range in it (one past, negative, the int that has no positive)
const BadIndexes = struct {
    on: OnWorld,
    edges: bool,

    fn start(x: *const BadIndexes) void {
        x.on.start();
        var prng = std.Random.DefaultPrng.init(x.on.seed ^ 0xbad);
        const r = prng.random();
        const a = w();
        if (x.edges) {
            for (0..cast(usize, a.edgeindexsize)) |i| if (r.uintLessThan(u32, 20) == 0) {
                a.edgeindex[i] = bad(r, a.numedges);
            };
        } else {
            for (0..cast(usize, a.faceindexsize)) |i| if (r.uintLessThan(u32, 20) == 0) {
                a.faceindex[i] = bad(r, a.numfaces);
            };
        }
    }

    fn bad(r: Rng, n: c_int) c_int {
        return switch (r.uintLessThan(u32, 3)) {
            0 => n + r.intRangeAtMost(c_int, 0, 3),
            1 => -(n + r.intRangeAtMost(c_int, 0, 3)),
            else => std.math.minInt(c_int),
        };
    }

    fn body(comptime S: type, x: *const BadIndexes) void {
        var prng = std.Random.DefaultPrng.init(x.on.seed);
        const r = prng.random();
        const a = w();
        for (0..envNum("BOT_AAS_OPS", 150)) |_| {
            const facenum = r.intRangeLessThan(c_int, 0, @max(1, a.numfaces));
            const areanum = r.intRangeLessThan(c_int, 0, @max(1, a.numareas));
            // (the area's polygons only with the face index broken: a face's
            // own edges it takes as they are)
            switch (r.uintLessThan(u32, 3)) {
                0 => S.showArea(areanum, @intFromBool(r.boolean())),
                1 => if (x.edges) S.showFace(facenum) else S.showAreaPolygons(areanum, r.intRangeAtMost(c_int, 0, 5), @intFromBool(r.boolean())),
                else => if (x.edges) S.showFace(facenum) else S.showArea(areanum, 0),
            }
        }
        S.clearLines();
        S.clearPolygons();
    }
};

/// The BSP's entity string loaded and asked about
const Bsp = struct {
    text: [:0]const u8,
    seed: u64,

    fn start(x: *const Bsp) void {
        quiet(true);
        clearWorld();
        quiet(false);
        u_aas_entities(x.text.ptr);
        u_aas_salt(@truncate(x.seed));
    }

    const keys = [_][:0]const u8{ "classname", "origin", "target", "targetname", "model", "angle", "spawnflags", "height", "speed", "notthere", "", "Classname", "origin2" };

    fn body(comptime S: type, x: *const Bsp) void {
        log("load bsp: {d}", .{S.loadBSP()});
        var prng = std.Random.DefaultPrng.init(x.seed);
        const r = prng.random();
        var count: c_int = 0;
        var e = S.nextEnt(0);
        while (e != 0 and count < 5000) : (e = S.nextEnt(e)) count += 1;
        log("entities: {d}", .{count});
        for ([_]c_int{ -1, 0, 1, count, count + 1, count + 2 }) |n| log("in range {d}: {d}", .{ n, S.inRange(n) });
        for (0..envNum("BOT_AAS_OPS", 150)) |_| {
            const ent = if (r.uintLessThan(u32, 10) == 0) r.intRangeAtMost(c_int, -2, count + 3) else r.intRangeAtMost(c_int, 1, @max(1, count));
            const key = keys[r.uintLessThan(usize, keys.len)];
            switch (r.uintLessThan(u32, 4)) {
                0 => {
                    var buf: [c.MAX_EPAIRKEY]u8 = @splat(0xee);
                    const size = r.intRangeAtMost(c_int, 1, c.MAX_EPAIRKEY);
                    const rc = S.value(ent, key, &buf, size);
                    log("value {d} {s} {d}: {d} '{s}' {x}", .{ ent, key, size, rc, std.mem.sliceTo(&buf, 0), hashOf(&buf) });
                },
                1 => {
                    var v: V3 = .{ 7, 7, 7 };
                    const rc = S.vector(ent, key, &v);
                    log("vector {d} {s}: {d} {x}", .{ ent, key, rc, vb(v) });
                },
                2 => {
                    var f: f32 = 7;
                    const rc = S.float(ent, key, &f);
                    log("float {d} {s}: {d} {x}", .{ ent, key, rc, bits(f) });
                },
                else => {
                    var n: c_int = 7;
                    const rc = S.int(ent, key, &n);
                    log("int {d} {s}: {d} {d}", .{ ent, key, rc, n });
                },
            }
        }
        // what goes to the engine
        for (0..20) |_| {
            var p1 = randVec(r, 1000);
            var p2 = randVec(r, 1000);
            var mins = randVec(r, 30);
            var maxs = randVec(r, 30);
            switch (r.uintLessThan(u32, 8)) {
                0 => {
                    const t = S.trace(&p1, &mins, &maxs, &p2, r.intRangeAtMost(c_int, -1, 64), r.int(c_int));
                    log("trace: {x} {x} {d} {d} {x}", .{ bits(t.fraction), vb(t.endpos), t.startsolid, t.ent, t.contents });
                },
                1 => log("contents: {d}", .{S.pointContents(&p1)}),
                2 => {
                    var t = std.mem.zeroes(Trace);
                    t.fraction = r.float(f32);
                    const rc = S.entityCollision(r.intRangeAtMost(c_int, 0, 64), &p1, &mins, &maxs, &p2, r.int(c_int), &t);
                    log("collision: {d} {x} {x} {d} {d}", .{ rc, bits(t.fraction), vb(t.endpos), t.startsolid, t.ent });
                },
                3 => log("pvs: {d} phs: {d}", .{ S.inPVS(&p1, &p2), S.inPHS(&p1, &p2) }),
                4 => {
                    var o: V3 = .{ 7, 7, 7 };
                    S.model(r.intRangeAtMost(c_int, 0, 40), &p1, &mins, &maxs, if (r.boolean()) &o else null);
                    log("model: {x} {x} {x}", .{ vb(mins), vb(maxs), vb(o) });
                },
                5 => log("link: {any}", .{S.linkEntity(&p1, &p2, 3, 4) == null}),
                6 => {
                    var list: [4]c_int = .{ 9, 9, 9, 9 };
                    log("box entities: {d}", .{S.boxEntities(&p1, &p2, &list, 4)});
                },
                else => {
                    var rgb: [3]c_int = .{ 9, 9, 9 };
                    log("light: {d} {any}", .{ S.traceLight(&p1, &p2, &mins, &rgb[0], &rgb[1], &rgb[2]), rgb });
                },
            }
        }
        S.dumpBSP();
        log("after dump: {d} {d}", .{ S.nextEnt(0), S.inRange(1) });
    }
};

/// An entity string made up (broken now and then)
fn makeEntities(r: Rng, out: *std.ArrayList(u8)) !void {
    const classes = [_][]const u8{ "worldspawn", "info_player_deathmatch", "trigger_push", "target_position", "func_plat", "misc_teleporter_dest", "item_health", "weapon_rocketlauncher" };
    const many = r.uintLessThan(u32, 10) == 0;
    const n = if (many) r.intRangeAtMost(usize, 2040, 2060) else r.intRangeAtMost(usize, 0, 40);
    for (0..n) |_| {
        try out.appendSlice(gpa, if (r.uintLessThan(u32, 3) == 0) "{\n" else "{ ");
        for (0..r.intRangeAtMost(usize, 0, 5)) |_| {
            const k = Bsp.keys[r.uintLessThan(usize, Bsp.keys.len)];
            try out.print(gpa, "\"{s}\" ", .{if (std.mem.eql(u8, k, "classname") or r.uintLessThan(u32, 3) != 0) k else "classname"});
            switch (r.uintLessThan(u32, 8)) {
                0 => try out.print(gpa, "\"{d} {d} {d}\"\n", .{ r.intRangeAtMost(i32, -4096, 4096), r.intRangeAtMost(i32, -4096, 4096), r.intRangeAtMost(i32, -4096, 4096) }),
                1 => try out.print(gpa, "\"{d:.3} {e}\"\n", .{ r.float(f32) * 100, r.float(f64) * 1e30 }),
                2 => try out.print(gpa, "\"{s}\"\n", .{classes[r.uintLessThan(usize, classes.len)]}),
                3 => try out.print(gpa, "\"*{d}\"\n", .{r.intRangeAtMost(i32, 0, 300)}),
                4 => {
                    try out.append(gpa, '"');
                    for (0..r.intRangeAtMost(usize, 100, 300)) |_| try out.append(gpa, 'a' + r.uintLessThan(u8, 26));
                    try out.appendSlice(gpa, "\"\n");
                },
                5 => try out.print(gpa, "\" -{d}abc \"\n", .{r.intRangeAtMost(i32, 0, 99999999)}),
                6 => try out.appendSlice(gpa, "\"\"\n"),
                else => try out.print(gpa, "\"0x{x} 1e{d}\"\n", .{ r.int(u16), r.intRangeAtMost(i32, -50, 50) }),
            }
        }
        try out.appendSlice(gpa, "}\n");
    }
    if (r.uintLessThan(u32, 4) == 0) try breakText(r, out);
    try out.append(gpa, 0);
}

/// An entity string broken: cut, a character taken out or put in, a
/// bare word or a long token
fn breakText(r: Rng, out: *std.ArrayList(u8)) !void {
    switch (r.uintLessThan(u32, 6)) {
        0 => out.shrinkRetainingCapacity(r.uintLessThan(usize, out.items.len + 1)),
        1 => if (out.items.len != 0) {
            _ = out.orderedRemove(r.uintLessThan(usize, out.items.len));
        },
        2 => try out.insert(gpa, r.uintLessThan(usize, out.items.len + 1), "{}\"\n a1"[r.uintLessThan(usize, 7)]),
        3 => try out.appendSlice(gpa, "{ classname \"x\" }"),
        4 => {
            try out.appendSlice(gpa, "{ \"k\" \"");
            for (0..1100) |_| try out.append(gpa, 'x');
            try out.appendSlice(gpa, "\" }");
        },
        else => try out.appendSlice(gpa, "{ \"key\" }"),
    }
}

/// The game's entities kept and asked about
const Ents = struct {
    seed: u64,
    maxentities: c_int,

    fn start(x: *const Ents) void {
        quiet(true);
        clearWorld();
        quiet(false);
        u_clear_libvars();
        u_set_libvar("maxentities", cast(f32, x.maxentities));
        u_set_libvar("maxclients", 64);
        u_aas_salt(@truncate(x.seed));
    }

    fn state(r: Rng) c.bot_entitystate_t {
        const palette = [_]V3{ .{ 0, 0, 0 }, .{ 10, 20, 30 }, .{ -15, -15, -24 }, .{ 15, 15, 32 }, .{ 39.5, -39.9, 5 }, .{ 3e9, -3e9, 1 }, .{ 100, 41, 0 } };
        var s = std.mem.zeroes(c.bot_entitystate_t);
        s.type = r.intRangeAtMost(c_int, 0, 5);
        s.flags = r.int(c_int);
        s.origin = if (r.boolean()) palette[r.uintLessThan(usize, palette.len)] else randVec(r, 300);
        s.angles = palette[r.uintLessThan(usize, palette.len)];
        s.old_origin = randVec(r, 300);
        s.mins = palette[r.uintLessThan(usize, 3)];
        s.maxs = palette[r.uintLessThan(usize, 4)];
        s.groundent = r.intRangeAtMost(c_int, -1, 1023);
        s.solid = switch (r.uintLessThan(u32, 5)) {
            0 => 0,
            1 => c.SOLID_BSP,
            2 => 1,
            else => c.SOLID_BBOX,
        };
        s.modelindex = r.intRangeAtMost(c_int, 0, 6);
        s.modelindex2 = r.int(c_int);
        s.frame = r.int(c_int);
        s.event = r.int(c_int);
        s.eventParm = r.int(c_int);
        s.powerups = r.int(c_int);
        s.weapon = r.int(c_int);
        s.legsAnim = r.int(c_int);
        s.torsoAnim = r.int(c_int);
        return s;
    }

    fn body(comptime S: type, x: *const Ents) void {
        log("setup: {d}", .{S.setup()});
        var prng = std.Random.DefaultPrng.init(x.seed);
        const r = prng.random();
        const a = w();
        const max = a.maxentities;
        a.loaded = @intFromBool(r.uintLessThan(u32, 10) != 0);
        a.initialized = @intFromBool(r.uintLessThan(u32, 5) != 0);
        for (0..envNum("BOT_AAS_OPS", 150) * 2) |_| {
            const valid = r.intRangeLessThan(c_int, 0, max);
            const any = r.intRangeAtMost(c_int, -3, max + 3);
            var v1: V3 = .{ 7, 7, 7 };
            var v2: V3 = .{ 7, 7, 7 };
            switch (r.uintLessThan(u32, 18)) {
                0...3 => {
                    var s = state(r);
                    const e = if (r.uintLessThan(u32, 10) == 0 and c.ENTITYNUM_WORLD < max) c.ENTITYNUM_WORLD else if (r.boolean()) r.intRangeLessThan(c_int, 0, @min(max, 8)) else valid;
                    log("update {d}: {d}", .{ e, S.update(e, if (r.uintLessThan(u32, 8) == 0) null else &s) });
                },
                4 => {
                    var info: c.aas_entityinfo_t = undefined;
                    @memset(std.mem.asBytes(&info), 0x77);
                    S.info(any, &info);
                    log("info {d}: {x}", .{ any, hashOf(std.mem.asBytes(&info)) });
                },
                5 => {
                    S.origin(any, &v1);
                    log("origin {d}: {x}", .{ any, vb(v1) });
                },
                6 => log("modelindex {d}: {d} type {d} modelnum {d}", .{ any, S.modelindex(any), S.etype(any), S.modelnum(any) }),
                7 => log("mover: {d} {x}", .{ S.mover(r.intRangeAtMost(c_int, 0, 6), &v1), vb(v1) }),
                8 => {
                    S.size(any, &v1, &v2);
                    log("size {d}: {x} {x}", .{ any, vb(v1), vb(v2) });
                },
                9 => {
                    var d: c.bsp_entdata_t = undefined;
                    @memset(std.mem.asBytes(&d), 0x77);
                    S.bspData(valid, &d);
                    log("bsp data {d}: {x}", .{ valid, hashOf(std.mem.asBytes(&d)) });
                },
                10 => S.resetLinks(),
                11 => S.invalidate(),
                12 => S.unlinkInvalid(),
                13 => {
                    var o = if (r.boolean()) randVec(r, 200) else V3{ 0, 0, 0 };
                    if (r.uintLessThan(u32, 6) == 0) o = .{ 3e9, -3e9, 0 };
                    log("nearest: {d}", .{S.nearest(&o, r.intRangeAtMost(c_int, 0, 6))});
                },
                14 => log("best area {d}: {d}", .{ valid, S.bestArea(valid) }),
                15 => log("next {d}: {d}", .{ any, S.nextEntity(any) }),
                16 => {
                    a.time += r.float(f32);
                    a.numframes = r.intRangeAtMost(c_int, 0, 2);
                },
                else => {
                    if (r.uintLessThan(u32, 4) == 0) a.loaded ^= 1;
                    if (r.uintLessThan(u32, 4) == 0) a.initialized ^= 1;
                },
            }
        }
    }
};

/// Loading a map, its frames until the AAS is done (and written), the
/// models' names, and shutting down
const Main = struct {
    world: *const World,
    text: [:0]const u8,
    seed: u64,

    fn start(x: *const Main) void {
        quiet(true);
        clearWorld();
        quiet(false);
        u_clear_libvars();
        u_file_set("maps/m1.aas", x.world.data.ptr, cast(c_int, x.world.data.len));
        u_set_checksum(x.world.checksum);
        u_aas_entities(x.text.ptr);
        u_aas_salt(@truncate(x.seed));
        u_developer(0);
    }

    fn body(comptime S: type, x: *const Main) void {
        var prng = std.Random.DefaultPrng.init(x.seed);
        const r = prng.random();
        u_set_libvar("maxentities", cast(f32, r.intRangeAtMost(c_int, 64, 1024)));
        u_set_libvar("maxclients", cast(f32, r.intRangeAtMost(c_int, 8, 128)));
        // (or their defaults)
        if (r.uintLessThan(u32, 4) == 0) u_unset_libvar("maxentities");
        if (r.uintLessThan(u32, 4) == 0) u_unset_libvar("maxclients");
        log("setup: {d}", .{S.setup()});
        const name: ?[*:0]const u8 = switch (r.uintLessThan(u32, 10)) {
            0 => null,
            1 => "nothere",
            else => "m1",
        };
        log("load map: {d}", .{S.loadMap(name)});
        logWorld("map");
        // the names before they are there, now and then
        if (r.uintLessThan(u32, 3) == 0) log("model 1: '{s}' index {d}", .{ std.mem.span(S.modelFromIndex(1)), S.indexFromModel(@constCast("x")) });
        var time: f32 = 0;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            for ([_][:0]const u8{ "forcewrite", "aasoptimize", "forceclustering", "showcacheupdates", "showmemoryusage", "memorydump", "saveroutingcache" }) |v| {
                if (r.uintLessThan(u32, 3) == 0) u_set_libvar(v, if (r.boolean()) 1 else 0);
            }
            u_developer(@intFromBool(r.uintLessThan(u32, 3) == 0));
            u_aas_reach_frames(r.intRangeAtMost(c_int, 0, 2));
            u_file_fail(@intFromBool(r.uintLessThan(u32, 6) == 0), 0);
            defer u_file_fail(0, 0);
            time += r.float(f32);
            switch (r.uintLessThan(u32, 8)) {
                0 => S.continueInit(time),
                1 => S.setInitialized(),
                else => log("frame: {d}", .{S.startFrame(time)}),
            }
            log("loaded {d} initialized {d} time {x}", .{ S.loaded(), S.initialized(), bits(S.time()) });
            var len: c_int = 0;
            if (u_file_get("maps/m1.aas", &len)) |p| log("file {d} {x}", .{ len, hashOf(p[0..cast(usize, len)]) });
        }
        logWorld("frames");
        // the models' names
        if (r.boolean()) {
            var strings: [c.MAX_CONFIGSTRINGS][*c]u8 = @splat(null);
            const models = [_][:0]const u8{ "*1", "*2", "models/a.md3", "MODELS/A.MD3", "" };
            for (0..r.intRangeAtMost(usize, 0, 12)) |_| {
                const i = if (r.boolean()) @as(usize, c.CS_MODELS) + r.uintLessThan(usize, 10) else r.uintLessThan(usize, c.MAX_CONFIGSTRINGS);
                strings[i] = @constCast(models[r.uintLessThan(usize, models.len)].ptr);
            }
            S.updateStrings(c.MAX_CONFIGSTRINGS, &strings);
            for (0..6) |_| {
                const i = r.intRangeAtMost(c_int, -2, c.MAX_MODELS + 2);
                const m = models[r.uintLessThan(usize, models.len)];
                log("model {d}: '{s}' index of {s}: {d}", .{ i, std.mem.span(S.modelFromIndex(i)), m, S.indexFromModel(@constCast(m.ptr)) });
                var list: [4][*c]u8 = .{ @constCast("a"), null, @constCast("B"), @constCast("c") };
                log("string {d}: '{s}' index {d}", .{ i, std.mem.span(S.stringFromIndex(@constCast("test"), &list, 4, @mod(i, 6) - 1)), S.indexFromString(@constCast("test"), &list, 4, @constCast("b")) });
            }
        }
        var p = randVec(r, 1000);
        var s = randVec(r, 1000);
        var e = if (r.uintLessThan(u32, 8) == 0) s else randVec(r, 1000);
        var out: V3 = undefined;
        S.project(&p, &s, &e, &out);
        log("projected: {x}", .{vb(out)});
        if (r.uintLessThan(u32, 3) != 0) {
            // (the names' strings are lost with the world)
            if (w().indexessetup == 0) S.shutdown() else S.dumpBSP();
        } else {
            S.dumpBSP();
        }
    }
};

// ---- the tests ----------------------------------------------------------------------

/// Every scenario on a world (n: how many of the seeded ones)
fn onWorld(world: *const World, text: ?[:0]const u8, seed: u64, n: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    try loadScenarios(world, r, 2 * n);
    if (!try roundTrip(world)) {
        std.debug.print("{s}: written back it isn't the file it was\n", .{world.name});
        return error.RoundTrip;
    }
    for (0..n) |i| {
        const x: OnWorld = .{ .world = world, .seed = seed +% i };
        try both("cluster", &x, OnWorld.start, clusterBody);
        // (clusterStart changes the world first)
        try both("cluster changed", &x, clusterStart, clusterBody);
        try both("optimize", &x, optimizeStart, optimizeBody);
        try both("debug", &x, debugStart, debugBody);
        for ([_]bool{ true, false }) |edges| {
            const b: BadIndexes = .{ .on = x, .edges = edges };
            try both("debug bad indexes", &b, BadIndexes.start, BadIndexes.body);
        }
    }
    var texts: std.ArrayList(u8) = .empty;
    defer texts.deinit(gpa);
    for (0..n) |i| {
        texts.clearRetainingCapacity();
        if (text != null and i % 2 == 0) {
            try texts.appendSlice(gpa, text.?);
            if (i != 0) try breakText(r, &texts);
            try texts.append(gpa, 0);
        } else try makeEntities(r, &texts);
        const t = texts.items[0 .. texts.items.len - 1 :0];
        const b: Bsp = .{ .text = t, .seed = seed +% i };
        try both("bsp", &b, Bsp.start, Bsp.body);
        const m: Main = .{ .world = world, .text = t, .seed = seed +% i };
        try both("main", &m, Main.start, Main.body);
        const e: Ents = .{ .seed = seed +% i, .maxentities = r.intRangeAtMost(c_int, 1, 1100) };
        try both("entities", &e, Ents.start, Ents.body);
    }
}

fn report(what: []const u8, worlds: usize) void {
    std.debug.print("{s}: {d} worlds the same, {d} scenarios, {d} lines\n", .{ what, worlds, stats.scenarios, stats.lines });
}

test "the AAS layer in made-up worlds" {
    u_start();
    u_aas_start();
    stats = .{};
    const n = envNum("BOT_AAS_WORLDS", 60);
    var prng = std.Random.DefaultPrng.init(envNum("BOT_AAS_SEED", 1));
    const r = prng.random();
    for (0..n) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "made{d}", .{i});
        var world = try makeWorld(r, name);
        defer freeWorld(&world);
        onWorld(&world, null, r.int(u64), 3) catch |err| {
            std.debug.print("{s} (world {d})\n", .{ @errorName(err), i });
            return err;
        };
    }
    report("made-up", n);
}

fn readFile(path: [:0]const u8) !?[]u8 {
    const f = std.c.fopen(path, "rb") orelse return null;
    defer _ = std.c.fclose(f);
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(gpa);
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        try data.appendSlice(gpa, chunk[0..n]);
    }
    return try data.toOwnedSlice(gpa);
}

/// Lump 0 of a Quake 3 BSP: its entity string
fn bspEntities(data: []const u8) ?[]const u8 {
    if (data.len < 8 + 17 * 8 or !std.mem.eql(u8, data[0..4], "IBSP")) return null;
    const ofs = std.mem.readInt(u32, data[8..][0..4], .little);
    const len = std.mem.readInt(u32, data[12..][0..4], .little);
    if (data.len < @as(u64, ofs) + len) return null;
    const text = data[ofs..][0..len];
    return text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse text.len];
}

test "the AAS layer on the maps" {
    const dirs = std.c.getenv("BOT_AAS_MAPS") orelse return error.SkipZigTest;
    const bspdir: ?[]const u8 = if (std.c.getenv("BOT_AAS_BSP")) |b| std.mem.span(b) else null;
    const only = std.c.getenv("BOT_AAS_ONLY");
    u_start();
    u_aas_start();
    stats = .{};
    var done: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.span(dirs), ':');
    while (it.next()) |dir| {
        var path_buf: [1024]u8 = undefined;
        const dirz = try std.fmt.bufPrintSentinel(&path_buf, "{s}", .{dir}, 0);
        const d = std.c.opendir(dirz) orelse return error.CantOpen;
        defer _ = std.c.closedir(d);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        while (readDir(d)) |name| {
            // (libc's strlen: sliceTo reads on past the name, for valgrind
            // a use of what readdir left)
            const n = name[0..strlen(name)];
            if (!std.mem.endsWith(u8, n, ".aas")) continue;
            if (only) |o| if (!std.mem.eql(u8, n[0 .. n.len - 4], std.mem.span(o))) continue;
            try names.append(gpa, try gpa.dupe(u8, n));
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (names.items) |n| {
            var pb: [1024]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, n }, 0);
            const data = (try readFile(path)) orelse return error.CantOpen;
            if (data.len < @sizeOf(c.aas_header_t)) {
                gpa.free(data);
                continue;
            }
            var head: [@sizeOf(c.aas_header_t)]u8 = data[0..@sizeOf(c.aas_header_t)].*;
            if (headerInt(&head, 4) == c.AASVERSION) scramble(&head);
            var world: World = .{ .name = try gpa.dupe(u8, n[0 .. n.len - 4]), .data = data, .checksum = headerInt(&head, 8) };
            defer freeWorld(&world);
            var text: ?[:0]u8 = null;
            defer if (text) |t| gpa.free(t);
            if (bspdir) |bd| {
                const bpath = try std.fmt.bufPrintSentinel(&pb, "{s}/{s}.bsp", .{ bd, world.name }, 0);
                if (try readFile(bpath)) |b| {
                    defer gpa.free(b);
                    if (bspEntities(b)) |e| text = try gpa.dupeSentinel(u8, e, 0);
                }
            }
            putWorld(&world);
            std.debug.print("{s}: {d} areas, {d} reachabilities, {d} clusters\n", .{ world.name, w().numareas, w().reachabilitysize, w().numclusters });
            quiet(true);
            clearWorld();
            quiet(false);
            const t: ?[:0]const u8 = text;
            onWorld(&world, t, std.hash.Wyhash.hash(0, world.name), envNum("BOT_AAS_RUNS", 2)) catch |err| {
                std.debug.print("{s}: {s}\n", .{ world.name, @errorName(err) });
                return err;
            };
            done += 1;
        }
    }
    report("maps", done);
}

/// A world for the portal finding's bounds: an area with 1100 neighbours,
/// of fewer ways to be in them (more areas than a portal can have), or as
/// many faces on one plane to them, or 1100 faces on one plane to only four
/// (more faces than it can keep)
const Many = struct {
    fewer: bool,
    few: bool = false,

    fn start(x: *const Many) void {
        quiet(true);
        defer quiet(false);
        clearWorld();
        u_clear_libvars();
        u_set_libvar("forceclustering", 1);
        const n = 1100;
        const numareas = n + 3;
        const a = w();
        const alloc = struct {
            fn f(comptime T: type, count: usize) [*c]T {
                return @ptrCast(@alignCast(c.GetClearedMemory(count * @sizeOf(T))));
            }
        }.f;
        a.areas = alloc(c.aas_area_t, numareas);
        a.areasettings = alloc(c.aas_areasettings_t, numareas);
        a.faces = alloc(c.aas_face_t, n + 3);
        a.faceindex = alloc(c_int, 2 * n + 4);
        a.numareas = numareas;
        a.numareasettings = numareas;
        a.numfaces = n + 3;
        // area 1: a face to each of 2..n+1 on one plane, one to n+2 on another
        var fi: c_int = 0;
        a.areas[1].firstface = 0;
        for (0..n + 1) |k| {
            const f = &a.faces[k + 1];
            f.planenum = if (k < n) 2 else 4;
            f.frontarea = 1;
            f.backarea = if (x.few and k < n) cast(c_int, 2 + k % 4) else cast(c_int, k + 2);
            a.faceindex[cast(usize, fi)] = cast(c_int, k + 1);
            fi += 1;
        }
        a.areas[1].numfaces = n + 1;
        a.areasettings[1].areaflags = c.AREA_GROUNDED;
        a.areasettings[1].presencetype = if (x.fewer) c.PRESENCE_NORMAL | c.PRESENCE_CROUCH else c.PRESENCE_NORMAL;
        for (2..numareas) |i| {
            a.areas[i].firstface = fi;
            a.areas[i].numfaces = 1;
            a.faceindex[cast(usize, fi)] = -cast(c_int, i - 1);
            fi += 1;
            a.areasettings[i].areaflags = c.AREA_GROUNDED;
            a.areasettings[i].presencetype = c.PRESENCE_NORMAL;
        }
        a.faceindexsize = fi;
        a.loaded = c.qtrue;
    }

    fn body(comptime S: type, x: *const Many) void {
        _ = x;
        log("check 1: {d}", .{S.checkPortal(1)});
        log("check 2: {d}", .{S.checkPortal(2)});
        S.initClustering();
        logWorld("clustered");
    }
};

test "portals of many areas and faces" {
    u_start();
    u_aas_start();
    stats = .{};
    for ([_]Many{ .{ .fewer = true }, .{ .fewer = false }, .{ .fewer = false, .few = true } }) |x| {
        try both(if (x.fewer) "many areas" else if (x.few) "many faces to few" else "many faces", &x, Many.start, Many.body);
    }
}
