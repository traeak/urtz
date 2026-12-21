//! The bot library's reachability (reach.zig) vs. the C it replaced
//! (code/botlib/be_aas_reach.c, through test/botreach_ref_reach.c): on each
//! side the same random calls in the same order, then the whole working out
//! of a map's reachabilities, with what each side gives back, prints and
//! allocates logged, and its links, the stored reachabilities and the areas'
//! settings compared.  Both sides use the one sampling and movement
//! (sample.zig, move.zig); the BSP traces and contents are stubs that answer a
//! hash of what they are given (test/botmove_ref.c), the BSP's entities and
//! models a table (here) of the map's or made-up ones, with broken ones among
//! them.
//!
//! Made-up worlds (BOT_REACH_WORLDS=n, 200, from BOT_REACH_SEED): grids of
//! rooms whose neighbours share faces, edges and vertexes: floors at
//! different heights, ceilings, rooms of two areas one above the other,
//! ladders on the walls, liquids, jump pads, teleporters, platforms.
//! BOT_REACH_MAPS=dir: the .aas files there too (unoptimized ones keep their
//! ground faces: bspc -bsp2aas without -optimize), with the entities and
//! models of the .bsp of the same name in BOT_REACH_BSP=dir if it is there;
//! BOT_REACH_ONLY=name for one map, BOT_REACH_RUNS=n runs a map (2).
//! BOT_REACH_OPS=n calls a run before the whole (1500).  BOT_ROUTE_DUMP=dir
//! writes both logs to dir/c.log and dir/zig.log on a difference.
const std = @import("std");
const c = @import("botlib_c");
comptime {
    _ = @import("sample.zig");
    _ = @import("move.zig");
    _ = @import("reach.zig");
}

const testing = std.testing;
const gpa = testing.allocator;
const Vec = [*c]f32;
const V3 = [3]f32;
const Rng = std.Random;
const Link = c.aas_link_t;
const LinkP = [*c]Link;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_log_quiet(off: c_int) void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_file_set(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn u_file_remove(name: [*:0]const u8) void;
extern fn u_developer(on: c_int) void;
extern fn u_set_checksum(sum: c_int) void;
extern fn u_set_libvar(name: [*:0]const u8, value: f32) void;
extern fn u_clear_libvars() void;
extern fn u_stub_salt(s: c_uint) void;
extern fn u_set_clock(start: c_int, step: c_int) void;
extern fn AAS_LoadAASFile(filename: [*:0]const u8) c_int;
extern fn AAS_DumpAASData() void;
extern fn AAS_DData(data: [*]u8, size: c_int) void;
extern fn AAS_InitSettings() void;
extern fn AAS_InitAASLinkHeap() void;
extern fn AAS_FreeAASLinkHeap() void;
extern fn AAS_InitAASLinkedEntities() void;
extern fn AAS_FreeAASLinkedEntities() void;
extern fn AAS_LinkEntityClientBBox(absmins: Vec, absmaxs: Vec, entnum: c_int, presencetype: c_int) LinkP;
extern fn AAS_UnlinkFromAreas(areas: LinkP) void;

/// A link while the reachabilities are worked out (as both sides have it)
const LReach = extern struct {
    areanum: c_int,
    facenum: c_int,
    edgenum: c_int,
    start: V3,
    end: V3,
    traveltype: c_int,
    traveltime: c_ushort,
    next: ?*LReach,
};

const counter_names = [_][]const u8{ "reach_swim", "reach_equalfloor", "reach_step", "reach_walk", "reach_barrier", "reach_waterjump", "reach_walkoffledge", "reach_jump", "reach_ladder", "reach_teleport", "reach_elevator", "reach_funcbob", "reach_grapple", "reach_doublejump", "reach_rampjump", "reach_strafejump", "reach_rocketjump", "reach_bfgjump", "reach_jumppad" };

/// Either side, with the same names
fn Side(comptime prefix: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) *const T {
            return @extern(*const T, .{ .name = prefix ++ name });
        }
        fn v(comptime name: []const u8, comptime T: type) *T {
            return @extern(*T, .{ .name = prefix ++ name });
        }
    };
    const I = c_int;
    const Two = fn (I, I) callconv(.c) I;
    const Area = fn (I) callconv(.c) I;
    const Void = fn () callconv(.c) void;
    return struct {
        const counters = blk: {
            var list: [counter_names.len]*I = undefined;
            for (counter_names, 0..) |n, i| list[i] = F.v(n, I);
            break :blk list;
        };
        const calcgrapplereach = F.v("calcgrapplereach", I);
        const heap = F.v("reachabilityheap", ?[*]LReach);
        const next = F.v("nextreachability", ?*LReach);
        const lists = F.v("areareachability", ?[*]?*LReach);
        const count = F.v("numlreachabilities", I);
        const faceArea = F.f("AAS_FaceArea", fn ([*c]c.aas_face_t) callconv(.c) f32);
        const areaVolume = F.f("AAS_AreaVolume", fn (I) callconv(.c) f32);
        const bestLinkArea = F.f("AAS_BestReachableLinkArea", fn (LinkP) callconv(.c) I);
        const jumpPadInfo = F.f("AAS_GetJumpPadInfo", fn (I, Vec, Vec, Vec, Vec) callconv(.c) I);
        const bestFromJumpPad = F.f("AAS_BestReachableFromJumpPadArea", fn (Vec, Vec, Vec) callconv(.c) I);
        const bestArea = F.f("AAS_BestReachableArea", fn (Vec, Vec, Vec, Vec) callconv(.c) I);
        const setupHeap = F.f("AAS_SetupReachabilityHeap", Void);
        const shutDownHeap = F.f("AAS_ShutDownReachabilityHeap", Void);
        const alloc = F.f("AAS_AllocReachability", fn () callconv(.c) ?*LReach);
        const free = F.f("AAS_FreeReachability", fn (*LReach) callconv(.c) void);
        const areaReachability = F.f("AAS_AreaReachability", Area);
        const groundFaceArea = F.f("AAS_AreaGroundFaceArea", fn (I) callconv(.c) f32);
        const faceCenter = F.f("AAS_FaceCenter", fn (I, Vec) callconv(.c) void);
        const fallDamageDistance = F.f("AAS_FallDamageDistance", fn () callconv(.c) I);
        const fallDelta = F.f("AAS_FallDelta", fn (f32) callconv(.c) f32);
        const maxJumpHeight = F.f("AAS_MaxJumpHeight", fn (f32) callconv(.c) f32);
        const maxJumpDistance = F.f("AAS_MaxJumpDistance", fn (f32) callconv(.c) f32);
        const predicates = [_]*const Area{ F.f("AAS_AreaCrouch", Area), F.f("AAS_AreaSwim", Area), F.f("AAS_AreaLiquid", Area), F.f("AAS_AreaLava", Area), F.f("AAS_AreaSlime", Area), F.f("AAS_AreaGrounded", Area), F.f("AAS_AreaLadder", Area), F.f("AAS_AreaJumpPad", Area), F.f("AAS_AreaTeleporter", Area), F.f("AAS_AreaClusterPortal", Area), F.f("AAS_AreaDoNotEnter", Area) };
        const barrierJumpTime = F.f("AAS_BarrierJumpTravelTime", fn () callconv(.c) c_ushort);
        const exists = F.f("AAS_ReachabilityExists", Two);
        const nearbySolidOrGap = F.f("AAS_NearbySolidOrGap", fn (Vec, Vec) callconv(.c) I);
        const swim = F.f("AAS_Reachability_Swim", Two);
        const equalFloor = F.f("AAS_Reachability_EqualFloorHeight", Two);
        const step = F.f("AAS_Reachability_Step_Barrier_WaterJump_WalkOffLedge", Two);
        const distance = F.f("VectorDistance", fn (Vec, Vec) callconv(.c) f32);
        const between = F.f("VectorBetweenVectors", fn (Vec, Vec, Vec) callconv(.c) I);
        const middle = F.f("VectorMiddle", fn (Vec, Vec, Vec) callconv(.c) void);
        const closestEdgePoints = F.f("AAS_ClosestEdgePoints", fn (Vec, Vec, Vec, Vec, [*c]c.aas_plane_t, [*c]c.aas_plane_t, Vec, Vec, Vec, Vec, f32) callconv(.c) f32);
        const jump = F.f("AAS_Reachability_Jump", Two);
        const ladder = F.f("AAS_Reachability_Ladder", Two);
        const teamFlags = F.f("AAS_TravelFlagsForTeam", Area);
        const teleport = F.f("AAS_Reachability_Teleport", Void);
        const elevator = F.f("AAS_Reachability_Elevator", Void);
        const findFaceReach = F.f("AAS_FindFaceReachabilities", fn ([*c]c.vec3_t, I, [*c]c.aas_plane_t, I) callconv(.c) ?*LReach);
        const funcBobbing = F.f("AAS_Reachability_FuncBobbing", Void);
        const jumpPad = F.f("AAS_Reachability_JumpPad", Void);
        const grapple = F.f("AAS_Reachability_Grapple", Two);
        const weaponJumpFlags = F.f("AAS_SetWeaponJumpAreaFlags", Void);
        const weaponJump = F.f("AAS_Reachability_WeaponJump", Two);
        const walkOffLedge = F.f("AAS_Reachability_WalkOffLedge", fn (I) callconv(.c) void);
        const store = F.f("AAS_StoreReachability", Void);
        const continueInit = F.f("AAS_ContinueInitReachability", fn (f32) callconv(.c) I);
        const init = F.f("AAS_InitReachability", Void);
    };
}
const C = Side("ref_");
const Z = Side("");

fn w() *c.aas_t {
    return &c.aasworld;
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", line.ptr);
}

fn bits(f: f32) u32 {
    return @bitCast(f);
}

/// A vector's floats as their bytes (printed in hex)
fn vb(v: anytype) [12]u8 {
    const f: [3]f32 = .{ v[0], v[1], v[2] };
    return @bitCast(f);
}

fn envNum(name: [:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn logText() []const u8 {
    var len: usize = 0;
    const p = u_log_text(&len);
    return p[0..len];
}

/// The side running: its junk
var cur_side: c_int = 0;

fn junk(comptime T: type) T {
    var v: T = undefined;
    @memset(std.mem.asBytes(&v), if (cur_side == 0) 0x5a else 0xa5);
    return v;
}

fn seen() bool {
    return cur_side == 1;
}

// ---- the BSP's entities and models (both sides call these) ------------------

const Pair = struct { ent: c_int, key: [:0]u8, value: [:0]u8 };
var pairs: std.ArrayList(Pair) = .empty;
var num_ents: c_int = 1;
/// mins, maxs and origin
var models: std.ArrayList([3]V3) = .empty;

fn clearEnts() void {
    for (pairs.items) |p| {
        gpa.free(p.key);
        gpa.free(p.value);
    }
    pairs.clearAndFree(gpa);
    models.clearAndFree(gpa);
    num_ents = 1;
}

fn newEnt() c_int {
    const e = num_ents;
    num_ents += 1;
    return e;
}

fn setKey(ent: c_int, key: []const u8, value: []const u8) !void {
    try pairs.append(gpa, .{ .ent = ent, .key = try gpa.dupeSentinel(u8, key, 0), .value = try gpa.dupeSentinel(u8, value, 0) });
}

fn setKeyf(ent: c_int, key: []const u8, comptime fmt: []const u8, args: anytype) !void {
    var buf: [128]u8 = undefined;
    try setKey(ent, key, try std.fmt.bufPrint(&buf, fmt, args));
}

fn addModel(mins: V3, maxs: V3, origin: V3) !c_int {
    try models.append(gpa, .{ mins, maxs, origin });
    return @intCast(models.items.len - 1);
}

/// the last of the entity's pairs with the key (as the C parser prepends)
fn findKey(ent: c_int, key: []const u8) ?[:0]const u8 {
    var i = pairs.items.len;
    while (0 < i) {
        i -= 1;
        const p = pairs.items[i];
        if (p.ent == ent and std.mem.eql(u8, p.key, key)) return p.value;
    }
    return null;
}

export fn AAS_NextBSPEntity(ent: c_int) c_int {
    const e = ent +% 1;
    if (1 <= e and e < num_ents) return e;
    return 0;
}

export fn AAS_ValueForBSPEpairKey(ent: c_int, key: [*c]u8, value: [*c]u8, size: c_int) c_int {
    value[0] = 0;
    if (ent <= 0 or num_ents <= ent) {
        log("bsp entity out of range {d}", .{ent});
        return c.qfalse;
    }
    const v = findKey(ent, std.mem.span(key)) orelse return c.qfalse;
    // strncpy(value, v, size - 1), padded with zeros
    const n: usize = @intCast(size - 1);
    for (0..n) |j| value[j] = if (j < v.len) v[j] else 0;
    value[n] = 0;
    return c.qtrue;
}

fn parseFloat(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

export fn AAS_VectorForBSPEpairKey(ent: c_int, key: [*c]u8, v: Vec) c_int {
    v[0] = 0;
    v[1] = 0;
    v[2] = 0;
    var buf: [128]u8 = undefined;
    if (AAS_ValueForBSPEpairKey(ent, key, &buf, buf.len) == 0) return c.qfalse;
    var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(&buf, 0), " \t");
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const d = parseFloat(it.next() orelse break) orelse break;
        v[i] = @floatCast(d);
    }
    return c.qtrue;
}

export fn AAS_FloatForBSPEpairKey(ent: c_int, key: [*c]u8, value: *f32) c_int {
    value.* = 0;
    var buf: [128]u8 = undefined;
    if (AAS_ValueForBSPEpairKey(ent, key, &buf, buf.len) == 0) return c.qfalse;
    var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(&buf, 0), " \t");
    if (it.next()) |t| value.* = @floatCast(parseFloat(t) orelse 0);
    return c.qtrue;
}

fn atoi(s: []const u8) c_int {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or (9 <= s[i] and s[i] <= 13))) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        neg = s[i] == '-';
        i += 1;
    }
    var v: i64 = 0;
    while (i < s.len and '0' <= s[i] and s[i] <= '9') : (i += 1) v = v *% 10 +% (s[i] - '0');
    return @truncate(if (neg) -%v else v);
}

export fn AAS_IntForBSPEpairKey(ent: c_int, key: [*c]u8, value: *c_int) c_int {
    value.* = 0;
    var buf: [128]u8 = undefined;
    if (AAS_ValueForBSPEpairKey(ent, key, &buf, buf.len) == 0) return c.qfalse;
    value.* = atoi(std.mem.sliceTo(&buf, 0));
    return c.qtrue;
}

export fn AAS_BSPModelMinsMaxsOrigin(modelnum: c_int, angles: Vec, outmins: Vec, outmaxs: Vec, origin: Vec) void {
    log("model {d} angles {x}", .{ modelnum, vb(angles) });
    var m: [3]V3 = std.mem.zeroes([3]V3);
    // (a number past 65535 wraps round to a model: a bobbing platform puts
    // the model number in the low 16 bits of its face number)
    const mn = if (65536 <= modelnum) modelnum & 0xffff else modelnum;
    if (0 <= mn and mn < models.items.len) m = models.items[@intCast(mn)];
    // turned: a box round the farthest corner
    if (angles[0] != 0 or angles[1] != 0 or angles[2] != 0) {
        var corner: V3 = undefined;
        for (0..3) |i| corner[i] = @max(@abs(m[0][i]), @abs(m[1][i]));
        const r: f32 = @sqrt(corner[0] * corner[0] + corner[1] * corner[1] + corner[2] * corner[2]);
        m[0] = .{ -r, -r, -r };
        m[1] = .{ r, r, r };
    }
    for (0..3) |i| {
        if (outmins != null) outmins[i] = m[0][i];
        if (outmaxs != null) outmaxs[i] = m[1][i];
        if (origin != null) origin[i] = m[2][i];
    }
}

export fn AAS_PermanentLine(start: Vec, end: Vec, color: c_int) void {
    log("permanent line {x} > {x} {d}", .{ vb(start), vb(end), color });
}

// ---- what was seen (of the Zig side's runs) --------------------------------

const Stats = struct {
    counters: [counter_names.len]usize = @splat(0),
    stored: usize = 0,
    links_made: usize = 0,
    heap_out: usize = 0,
    best_area: usize = 0,
    best_jumppad: usize = 0,
    jumppad_info: usize = 0,
    face_links: usize = 0,
    full_runs: usize = 0,
    slices: usize = 0,
    early: usize = 0,
};
var stats: Stats = .{};

// ---- the world ---------------------------------------------------------------

const World = struct {
    name: [:0]const u8,
    lo: V3,
    hi: V3,
    /// the areas near each area (for the pairs tried)
    near: [][]c_int,
    /// as loaded: the reachabilities and the areas' settings
    reach: [*c]c.aas_reachability_t,
    reachsize: c_int,
    settings: []c.aas_areasettings_t,
};

fn bounds(name: [:0]const u8) !World {
    var lo: V3 = .{ 1e9, 1e9, 1e9 };
    var hi: V3 = .{ -1e9, -1e9, -1e9 };
    const n: usize = @intCast(w().numareas);
    for (w().areas[1..n]) |a| {
        for (0..3) |i| {
            lo[i] = @min(lo[i], a.mins[i]);
            hi[i] = @max(hi[i], a.maxs[i]);
        }
    }
    // the areas each area's box comes within 200 units of
    const near = try gpa.alloc([]c_int, n);
    for (near, 0..) |*list, i| {
        var l: std.ArrayList(c_int) = .empty;
        if (i != 0) {
            const a = w().areas[i];
            for (1..n) |j| {
                const b = w().areas[j];
                var ok = true;
                for (0..3) |k| {
                    if (b.maxs[k] + 200 < a.mins[k] or a.maxs[k] + 200 < b.mins[k]) ok = false;
                }
                if (ok) try l.append(gpa, @intCast(j));
            }
        }
        list.* = try l.toOwnedSlice(gpa);
    }
    return .{
        .name = name,
        .lo = lo,
        .hi = hi,
        .near = near,
        .reach = w().reachability,
        .reachsize = w().reachabilitysize,
        .settings = try gpa.dupe(c.aas_areasettings_t, w().areasettings[0..@intCast(w().numareasettings)]),
    };
}

fn freeWorld(world: *World) void {
    for (world.near) |l| gpa.free(l);
    gpa.free(world.near);
    gpa.free(world.settings);
    w().reachability = world.reach;
    w().reachabilitysize = world.reachsize;
}

fn randArea(r: Rng) c_int {
    return 1 + @as(c_int, @intCast(r.uintLessThan(u32, @intCast(w().numareas - 1))));
}

/// any area, the dummy 0 too
fn anyArea(r: Rng) c_int {
    return @intCast(r.uintLessThan(u32, @intCast(w().numareas)));
}

/// a pair of areas: mostly near each other
fn pair(r: Rng, world: *const World) [2]c_int {
    const a = randArea(r);
    const k = r.uintLessThan(u32, 10);
    if (k == 0) return .{ a, randArea(r) };
    if (k == 1) return .{ a, a };
    const near = world.near[@intCast(a)];
    if (near.len == 0) return .{ a, randArea(r) };
    return .{ a, near[r.uintLessThan(usize, near.len)] };
}

fn jitter(r: Rng, range: f32) f32 {
    if (r.boolean()) return @floatFromInt(r.intRangeAtMost(i32, @intFromFloat(-range), @intFromFloat(range)));
    return (r.float(f32) * 2 - 1) * range;
}

/// A point near the middle of an area, or anywhere in the world
fn point(r: Rng, world: *const World) V3 {
    const k = r.uintLessThan(u32, 20);
    if (k == 0) {
        var p: V3 = undefined;
        for (0..3) |i| p[i] = world.lo[i] - 64 + r.float(f32) * (world.hi[i] - world.lo[i] + 128);
        return p;
    }
    const a = w().areas[@intCast(randArea(r))];
    if (k == 1) return a.center;
    if (k == 2) {
        var p = a.center;
        p[2] = a.mins[2] + r.float(f32) * 0.01;
        return p;
    }
    return .{ a.center[0] + jitter(r, 72), a.center[1] + jitter(r, 72), a.center[2] + jitter(r, 40) };
}

fn odd(r: Rng) f32 {
    const v = [_]f32{ 0, -0.0, 1e-30, -1e30, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), 3e38 };
    return v[r.uintLessThan(usize, v.len)];
}

/// A float now and then odd
fn num(r: Rng, range: f32) f32 {
    if (r.uintLessThan(u32, 30) == 0) return odd(r);
    return jitter(r, range);
}

fn box(r: Rng) [2]V3 {
    const k = r.uintLessThan(u32, 4);
    if (k == 0) return .{ .{ -15, -15, -24 }, .{ 15, 15, 32 } };
    if (k == 1) return .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    return .{ .{ -jitter(r, 40), -jitter(r, 40), -jitter(r, 40) }, .{ jitter(r, 40), jitter(r, 40), jitter(r, 40) } };
}

// ---- logging what comes back -------------------------------------------------

fn heapIndex(comptime S: type, l: ?*const LReach) isize {
    const p = l orelse return -1;
    const base = S.heap.* orelse return -2;
    return @divExact(@as(isize, @bitCast(@intFromPtr(p) -% @intFromPtr(base))), @sizeOf(LReach));
}

fn hashLink(h: *std.hash.Wyhash, comptime S: type, l: *const LReach) void {
    const fields = .{ heapIndex(S, l), l.areanum, l.facenum, l.edgenum, vb(l.start), vb(l.end), l.traveltype, l.traveltime, heapIndex(S, l.next) };
    inline for (fields) |f| h.update(std.mem.asBytes(&f));
}

/// An area's links in full
fn logLinks(comptime S: type, areanum: c_int) void {
    const lists = S.lists.* orelse return;
    var l = lists[@intCast(areanum)];
    var n: usize = 0;
    while (l) |x| : (l = x.next) {
        log("  link {d}: #{d} area {d} face {d} edge {d} {x} > {x} type {d} time {d}", .{ areanum, heapIndex(S, x), x.areanum, x.facenum, x.edgenum, vb(x.start), vb(x.end), x.traveltype, x.traveltime });
        n += 1;
        if (5000 < n) break;
    }
}

/// All the areas' links, the heap's next and count, hashed
fn digestLinks(comptime S: type, label: []const u8) void {
    var h = std.hash.Wyhash.init(0);
    if (S.lists.*) |lists| {
        for (0..@intCast(w().numareas)) |a| {
            var l = lists[a];
            var n: usize = 0;
            while (l) |x| : (l = x.next) {
                hashLink(&h, S, x);
                n += 1;
                if (100000 < n) break;
            }
            h.update(std.mem.asBytes(&n));
        }
    }
    log("{s}: links {x} next #{d} count {d}", .{ label, h.final(), heapIndex(S, S.next.*), S.count.* });
}

/// The stored reachabilities and the areas' settings, hashed
fn digestStored(label: []const u8) void {
    var h = std.hash.Wyhash.init(0);
    const n: usize = @intCast(@max(0, w().reachabilitysize));
    if (w().reachability != null) {
        for (w().reachability[0..n]) |r| {
            const fields = .{ r.areanum, r.facenum, r.edgenum, vb(r.start), vb(r.end), r.traveltype, r.traveltime };
            inline for (fields) |f| h.update(std.mem.asBytes(&f));
        }
    }
    var hs = std.hash.Wyhash.init(0);
    hs.update(std.mem.sliceAsBytes(w().areasettings[0..@intCast(w().numareasettings)]));
    log("{s}: stored {d} {x} settings {x} areas {d} save {d}", .{ label, n, h.final(), hs.final(), w().numreachabilityareas, w().savefile });
}

/// The world both sides share, which neither may change: hashed
fn digestWorld(label: []const u8) void {
    var h = std.hash.Wyhash.init(0);
    const aw = w();
    const parts = .{
        .{ aw.areas, aw.numareas },          .{ aw.nodes, aw.numnodes },
        .{ aw.planes, aw.numplanes },        .{ aw.faces, aw.numfaces },
        .{ aw.faceindex, aw.faceindexsize }, .{ aw.edges, aw.numedges },
        .{ aw.edgeindex, aw.edgeindexsize }, .{ aw.vertexes, aw.numvertexes },
        .{ aw.portals, aw.numportals },      .{ aw.clusters, aw.numclusters },
    };
    inline for (parts) |p| {
        if (p[0] != null) h.update(std.mem.sliceAsBytes(p[0][0..@intCast(p[1])]));
    }
    log("{s}: world {x}", .{ label, h.final() });
}

fn logCounters(comptime S: type) void {
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    for (S.counters, 0..) |p, i| {
        const s = std.fmt.bufPrint(buf[n..], " {d}", .{p.*}) catch break;
        n += s.len;
        if (seen()) stats.counters[i] += @intCast(@max(0, p.*));
    }
    log("counters:{s}", .{buf[0..n]});
}

// ---- the calls -----------------------------------------------------------------

/// Links taken from the heap and not in any area's (both sides alike)
var held: std.ArrayList(*LReach) = .empty;

fn pairCall(comptime S: type, r: Rng, world: *const World) void {
    const p = pair(r, world);
    const k = r.uintLessThan(u32, 8);
    const name = [_][]const u8{ "swim", "equal floor", "step", "ladder", "jump", "jump", "grapple", "weapon jump" };
    const f = switch (k) {
        0 => S.swim,
        1 => S.equalFloor,
        2 => S.step,
        3 => S.ladder,
        4, 5 => S.jump,
        6 => S.grapple,
        else => S.weaponJump,
    };
    const before = S.count.*;
    const ret = f(p[0], p[1]);
    log("{s} {d} {d}: {d} count {d} next #{d}", .{ name[k], p[0], p[1], ret, S.count.*, heapIndex(S, S.next.*) });
    if (S.count.* != before) {
        logLinks(S, p[0]);
        if (p[1] != p[0]) logLinks(S, p[1]);
        if (seen()) stats.links_made += @intCast(S.count.* - before);
    }
}

fn op(comptime S: type, r: Rng, world: *const World) void {
    const k = r.uintLessThan(u32, 100);
    switch (k) {
        0...44 => pairCall(S, r, world),
        45...49 => {
            const a = randArea(r);
            S.walkOffLedge(a);
            log("walk off ledge {d}: count {d}", .{ a, S.count.* });
            logLinks(S, a);
        },
        50...52 => {
            const which = r.uintLessThan(u32, 4);
            switch (which) {
                0 => S.teleport(),
                1 => S.elevator(),
                2 => S.funcBobbing(),
                else => S.jumpPad(),
            }
            digestLinks(S, "entities");
        },
        53 => {
            S.weaponJumpFlags();
            digestStored("weapon jump flags");
        },
        54...58 => {
            var origin = point(r, world);
            var b = box(r);
            var goal = junk(V3);
            const ret = S.bestArea(&origin, &b[0], &b[1], &goal);
            log("best area {x}: {d} goal {x}", .{ vb(origin), ret, vb(goal) });
            if (seen() and ret != 0) stats.best_area += 1;
        },
        59, 60 => {
            var origin = point(r, world);
            var b = box(r);
            const ret = S.bestFromJumpPad(&origin, &b[0], &b[1]);
            log("best from jump pad {x}: {d}", .{ vb(origin), ret });
            if (seen() and ret != 0) stats.best_jumppad += 1;
        },
        61, 62 => {
            const o = point(r, world);
            const b = box(r);
            var mins: V3 = .{ o[0] + b[0][0], o[1] + b[0][1], o[2] + b[0][2] };
            var maxs: V3 = .{ o[0] + b[1][0], o[1] + b[1][1], o[2] + b[1][2] };
            const areas = AAS_LinkEntityClientBBox(&mins, &maxs, -1, if (r.boolean()) c.PRESENCE_NORMAL else c.PRESENCE_CROUCH);
            log("best link area: {d}", .{S.bestLinkArea(areas)});
            AAS_UnlinkFromAreas(areas);
        },
        63, 64 => {
            const ent = r.intRangeAtMost(c_int, -1, num_ents + 1);
            var areastart = junk(V3);
            var absmins = junk(V3);
            var absmaxs = junk(V3);
            var velocity = junk(V3);
            const ret = S.jumpPadInfo(ent, &areastart, &absmins, &absmaxs, &velocity);
            log("jump pad info {d}: {d} start {x} box {x} {x}", .{ ent, ret, vb(areastart), vb(absmins), vb(absmaxs) });
            if (ret != 0) log("  velocity {x}", .{vb(velocity)});
            if (seen() and ret != 0) stats.jumppad_info += 1;
        },
        65 => {
            const ent = r.intRangeAtMost(c_int, -1, num_ents + 1);
            log("team flags {d}: {d}", .{ ent, S.teamFlags(ent) });
        },
        66...68 => {
            const f: c_int = @intCast(r.uintLessThan(u32, @intCast(w().numfaces)));
            var center = junk(V3);
            S.faceCenter(f, &center);
            const a = anyArea(r);
            log("face {d}: area {x} center {x}; area {d}: volume {x} ground {x}", .{ f, bits(S.faceArea(&w().faces[@intCast(f)])), vb(center), a, bits(S.areaVolume(a)), bits(S.groundFaceArea(a)) });
        },
        69, 70 => {
            const a = anyArea(r);
            var buf: [128]u8 = undefined;
            var n: usize = 0;
            for (S.predicates) |p| {
                const s = std.fmt.bufPrint(buf[n..], " {d}", .{p(a)}) catch break;
                n += s.len;
            }
            log("area {d}:{s}", .{ a, buf[0..n] });
        },
        71 => {
            const d = num(r, 600);
            const v = num(r, 400);
            log("falls {d} delta {x} jump {x} {x} barrier {d}", .{ S.fallDamageDistance(), bits(S.fallDelta(d)), bits(S.maxJumpHeight(v)), bits(S.maxJumpDistance(v)), S.barrierJumpTime() });
        },
        72 => {
            const p = pair(r, world);
            log("exists {d} {d}: {d}", .{ p[0], p[1], S.exists(p[0], p[1]) });
        },
        73 => {
            var a = point(r, world);
            var b = point(r, world);
            if (r.uintLessThan(u32, 4) == 0) b = .{ a[0] + jitter(r, 2), a[1] + jitter(r, 2), a[2] };
            log("solid or gap {x} {x}: {d}", .{ vb(a), vb(b), S.nearbySolidOrGap(&a, &b) });
        },
        74 => {
            var a: V3 = .{ num(r, 300), num(r, 300), num(r, 300) };
            var b: V3 = .{ num(r, 300), num(r, 300), num(r, 300) };
            var v: V3 = .{ num(r, 300), num(r, 300), num(r, 300) };
            var m = junk(V3);
            S.middle(&a, &b, &m);
            log("vectors: {x} {d} {x}", .{ bits(S.distance(&a, &b)), S.between(&v, &a, &b), vb(m) });
        },
        75, 76 => closestEdges(S, r),
        77, 78 => {
            if (r.boolean() or held.items.len == 0) {
                const l = S.alloc();
                log("alloc: #{d} count {d}", .{ heapIndex(S, l), S.count.* });
                if (l) |x| held.append(gpa, x) catch {};
            } else {
                const x = held.swapRemove(r.uintLessThan(usize, held.items.len));
                S.free(x);
                log("free #{d}: count {d}", .{ heapIndex(S, x), S.count.* });
            }
        },
        79, 80 => faceReach(S, r, world),
        81 => {
            const bad = [_]c_int{ -1, w().numareas, w().numareas + 5, std.math.minInt(c_int) };
            const a = if (r.uintLessThan(u32, 3) == 0) bad[r.uintLessThan(usize, bad.len)] else anyArea(r);
            log("area reachability {d}: {d}", .{ a, S.areaReachability(a) });
        },
        82 => {
            S.store();
            digestStored("store");
        },
        83 => {
            // with no world loaded
            w().loaded = c.qfalse;
            var origin = point(r, world);
            var b = box(r);
            var goal = junk(V3);
            log("not loaded: best area {d}, continue {d}", .{ S.bestArea(&origin, &b[0], &b[1], &goal), S.continueInit(0) });
            w().loaded = c.qtrue;
        },
        else => pairCall(S, r, world),
    }
}

fn closestEdges(comptime S: type, r: Rng) void {
    var v: [4]V3 = undefined;
    for (0..2) |i| {
        if (w().numedges <= 1) return;
        const e = w().edges[1 + r.uintLessThan(usize, @intCast(w().numedges - 1))];
        v[2 * i] = w().vertexes[@intCast(e.v[0])];
        v[2 * i + 1] = w().vertexes[@intCast(e.v[1])];
        if (r.uintLessThan(u32, 4) == 0) v[2 * i + 1][2] += jitter(r, 20);
    }
    const p1 = &w().planes[r.uintLessThan(usize, @intCast(w().numplanes))];
    const p2 = &w().planes[r.uintLessThan(usize, @intCast(w().numplanes))];
    var best: [4]V3 = undefined;
    for (&best) |*b| b.* = .{ jitter(r, 500), jitter(r, 500), jitter(r, 100) };
    const bestdist: f32 = if (r.boolean()) 999999 else if (r.boolean()) num(r, 300) else @abs(jitter(r, 300));
    const d = S.closestEdgePoints(&v[0], &v[1], &v[2], &v[3], p1, p2, &best[0], &best[1], &best[2], &best[3], bestdist);
    log("closest edges: {x} {x} {x} {x} {x}", .{ bits(d), vb(best[0]), vb(best[1]), vb(best[2]), vb(best[3]) });
}

fn faceReach(comptime S: type, r: Rng, world: *const World) void {
    var pts: [4]c.vec3_t = undefined;
    const a = w().areas[@intCast(randArea(r))];
    const z = a.mins[2] + jitter(r, 40);
    const o = point(r, world);
    const half_x = 8 + r.float(f32) * 64;
    const half_y = 8 + r.float(f32) * 64;
    const cx = if (r.boolean()) a.center[0] else o[0];
    const cy = if (r.boolean()) a.center[1] else o[1];
    pts[0] = .{ cx + half_x, cy + half_y, z };
    pts[1] = .{ cx + half_x, cy - half_y, z };
    pts[2] = .{ cx - half_x, cy - half_y, z };
    pts[3] = .{ cx - half_x, cy + half_y, z };
    var p = std.mem.zeroes(c.aas_plane_t);
    p.normal = .{ 0, 0, 1 };
    p.dist = z;
    const n: c_int = if (r.uintLessThan(u32, 5) == 0) 3 else 4;
    const towards: c_int = @intFromBool(r.boolean());
    var l = S.findFaceReach(&pts, n, &p, towards);
    log("face reachabilities {x} {d}:", .{ vb(pts[0]), towards });
    while (l) |x| {
        log("  #{d} area {d} face {d} edge {d} {x} > {x} type {d} time {d}", .{ heapIndex(S, x), x.areanum, x.facenum, x.edgenum, vb(x.start), vb(x.end), x.traveltype, x.traveltime });
        if (seen()) stats.face_links += 1;
        l = x.next;
        S.free(x);
    }
    log("  count {d}", .{S.count.*});
}

// ---- a run ---------------------------------------------------------------------

const Plan = struct {
    seed: u64,
    ops: usize,
    clock_start: c_int,
    clock_step: c_int,
    /// run the heap out after this many calls
    exhaust_at: usize,
};

fn run(comptime S: type, side: c_int, world: *const World, plan: Plan) ![]u8 {
    u_log_clear();
    u_side(side);
    cur_side = side;
    u_developer(0);
    const blocks = u_blocks();
    // the world as loaded
    @memcpy(w().areasettings[0..world.settings.len], world.settings);
    w().reachability = null;
    w().reachabilitysize = world.reachsize;
    if (world.reachsize != 0) {
        const n: usize = @intCast(world.reachsize);
        w().reachability = @ptrCast(@alignCast(c.GetClearedMemory(@intCast(n * @sizeOf(c.aas_reachability_t)))));
        @memcpy(w().reachability[0..n], world.reach[0..n]);
    }
    w().numreachabilityareas = 0;
    w().savefile = 0;
    for (S.counters) |p| p.* = 0;
    S.calcgrapplereach.* = 0;
    S.heap.* = null;
    S.next.* = null;
    S.lists.* = null;
    S.count.* = 0;
    held.clearRetainingCapacity();
    w().linkheap = null;
    w().freelinks = null;
    w().arealinkedentities = null;
    AAS_InitAASLinkHeap();
    AAS_InitAASLinkedEntities();
    digestWorld("start");
    u_set_clock(plan.clock_start, plan.clock_step);
    S.init();
    digestStored("init");
    const live = S.heap.* != null and S.lists.* != null;
    if (seen() and !live) stats.early += 1;
    var prng = std.Random.DefaultPrng.init(plan.seed);
    const r = prng.random();
    if (live) {
        for (0..plan.ops) |i| {
            if (i == plan.exhaust_at) {
                var n: usize = 0;
                while (S.alloc() != null) n += 1;
                log("heap run out: {d} more", .{n});
                if (seen()) stats.heap_out += 1;
                // the entities' reachabilities with no links left
                S.jumpPad();
                S.teleport();
                S.elevator();
                S.funcBobbing();
                digestLinks(S, "entities, heap out");
            }
            if (i % 50 == 0) digestLinks(S, "links");
            op(S, r, world);
        }
        digestLinks(S, "before the whole");
    }
    // the whole
    var calls: usize = 0;
    const cap: usize = @intCast(2 * w().numareas + 10);
    while (calls < cap) : (calls += 1) {
        if (S.continueInit(0) == 0) break;
    }
    log("whole: {d} calls", .{calls});
    // links the jump pads etc. left linked are missing from the free list
    var free_links: usize = 0;
    var fl = w().freelinks;
    while (fl != null) : (fl = fl.*.next_ent) free_links += 1;
    log("free links {d}", .{free_links});
    digestStored("whole");
    digestWorld("end");
    logCounters(S);
    const finished = live and w().numreachabilityareas == w().numareas + 2;
    if (seen()) {
        if (finished) stats.full_runs += 1;
        stats.slices += calls;
        stats.stored += @intCast(@max(0, w().reachabilitysize));
    }
    if (live and !finished) {
        S.shutDownHeap();
        c.FreeMemory(@ptrCast(S.lists.*));
    }
    S.heap.* = null;
    S.lists.* = null;
    S.next.* = null;
    if (w().reachability != null) c.FreeMemory(w().reachability);
    w().reachability = null;
    AAS_FreeAASLinkedEntities();
    AAS_FreeAASLinkHeap();
    if (u_blocks() != blocks) log("LEFT {d} blocks", .{u_blocks() - blocks});
    return gpa.dupe(u8, logText());
}

fn worldKept(name: []const u8, text: []const u8) !void {
    const s = std.mem.indexOf(u8, text, "start: world ") orelse return;
    const e = std.mem.indexOf(u8, text, "end: world ") orelse return;
    const sv = std.mem.sliceTo(text[s + 13 ..], '\n');
    const ev = std.mem.sliceTo(text[e + 11 ..], '\n');
    if (std.mem.eql(u8, sv, ev)) return;
    std.debug.print("{s}: the world was changed ({s} > {s})\n", .{ name, sv, ev });
    return error.WorldChanged;
}

fn same(name: []const u8, a: []const u8, b: []const u8) !void {
    try worldKept(name, a);
    try worldKept(name, b);
    if (std.mem.indexOf(u8, a, "LEFT ") != null or std.mem.indexOf(u8, b, "LEFT ") != null) {
        std.debug.print("{s}: blocks left allocated\n", .{name});
        dump(a, b);
        return error.Leaked;
    }
    if (std.mem.eql(u8, a, b)) return;
    var line: usize = 1;
    var i: usize = 0;
    while (i < @min(a.len, b.len) and a[i] == b[i]) : (i += 1) {
        if (a[i] == '\n') line += 1;
    }
    std.debug.print("{s}: the logs differ at line {d}\n  c:   {s}\n  zig: {s}\n", .{ name, line, lineAt(a, i), lineAt(b, i) });
    dump(a, b);
    return error.Differ;
}

fn lineAt(s: []const u8, i: usize) []const u8 {
    var start = @min(i, s.len);
    while (0 < start and s[start - 1] != '\n') start -= 1;
    const end = std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
    return s[start..end];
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

/// The physics and the library's variables, now and then changed
fn settle(r: Rng) void {
    u_clear_libvars();
    u_set_libvar("forcereachability", if (r.uintLessThan(u32, 6) == 0) 0 else 1);
    u_set_libvar("grapplereach", if (r.boolean()) 1 else 0);
    u_set_libvar("bot_visualizejumppads", if (r.uintLessThan(u32, 8) == 0) 1 else 0);
    if (r.boolean()) u_set_libvar("rs_maxfallheight", @floatFromInt(r.intRangeAtMost(i32, 0, 400)));
    if (r.boolean()) return;
    u_set_libvar("phys_gravity", @floatFromInt(r.intRangeAtMost(i32, 400, 1200)));
    u_set_libvar("phys_maxstep", @floatFromInt(r.intRangeAtMost(i32, 8, 30)));
    u_set_libvar("phys_jumpvel", @floatFromInt(r.intRangeAtMost(i32, 150, 400)));
    u_set_libvar("phys_maxbarrier", @floatFromInt(r.intRangeAtMost(i32, 20, 60)));
    u_set_libvar("phys_maxwaterjump", @floatFromInt(r.intRangeAtMost(i32, 10, 40)));
    u_set_libvar("phys_maxwalkvelocity", @floatFromInt(r.intRangeAtMost(i32, 150, 400)));
    u_set_libvar("phys_maxvelocity", @floatFromInt(r.intRangeAtMost(i32, 200, 500)));
    u_set_libvar("phys_falldelta5", @floatFromInt(r.intRangeAtMost(i32, 10, 60)));
    u_set_libvar("phys_falldelta10", @floatFromInt(r.intRangeAtMost(i32, 20, 90)));
    // (the second falling damage applies only with its delta below the first's)
    if (r.uintLessThan(u32, 3) == 0) {
        u_set_libvar("phys_falldelta5", @floatFromInt(r.intRangeAtMost(i32, 30, 60)));
        u_set_libvar("phys_falldelta10", @floatFromInt(r.intRangeAtMost(i32, 1, 25)));
    }
    u_set_libvar("rs_maxjumpfallheight", @floatFromInt(r.intRangeAtMost(i32, 100, 600)));
    // (now and then with fractions: the C adds them to a time in float)
    // (and below 0: the C truncates the sum, not the setting)
    const frac: f32 = if (r.boolean()) r.float(f32) else 0;
    const neg = r.uintLessThan(u32, 4) == 0;
    u_set_libvar("rs_startcrouch", if (neg) -r.float(f32) * 40 else @as(f32, @floatFromInt(r.intRangeAtMost(i32, 0, 70000))) + frac);
    u_set_libvar("rs_falldamage5", if (neg) -r.float(f32) * 40 else @as(f32, @floatFromInt(r.intRangeAtMost(i32, 0, 500))) + frac);
    u_set_libvar("rs_falldamage10", if (neg) -r.float(f32) * 40 else @as(f32, @floatFromInt(r.intRangeAtMost(i32, 0, 900))) + frac);
}

fn runBoth(world: *const World, seed: u64, ops: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    settle(r);
    AAS_InitSettings();
    u_stub_salt(r.int(u32));
    const steps = [_]c_int{ 0, 0, 1, 300, 1500 };
    const plan: Plan = .{
        .seed = r.int(u64),
        .ops = ops,
        .clock_start = r.int(c_int),
        .clock_step = steps[r.uintLessThan(usize, steps.len)],
        .exhaust_at = if (r.uintLessThan(u32, 4) == 0) r.uintLessThan(usize, ops + 1) else std.math.maxInt(usize),
    };
    const a = try run(C, 0, world, plan);
    defer gpa.free(a);
    const b = try run(Z, 1, world, plan);
    defer gpa.free(b);
    try same(world.name, a, b);
}

fn report(what: []const u8, n: usize) void {
    const s = stats;
    std.debug.print("{s}: {d} the same; {d} whole runs done ({d} slices, {d} stopped at once), {d} reachabilities stored; {d} links from single calls, {d} face links; heap run out {d}; best areas {d}, from jump pads {d}, jump pad infos {d}; made:", .{ what, n, s.full_runs, s.slices, s.early, s.stored, s.links_made, s.face_links, s.heap_out, s.best_area, s.best_jumppad, s.jumppad_info });
    for (counter_names, s.counters) |name, v| std.debug.print(" {s} {d}", .{ name[6..], v });
    std.debug.print("\n", .{});
}

// ---- made-up worlds -------------------------------------------------------------
// A grid of rooms 128 units wide whose neighbours share faces, edges and
// vertexes: floors at different heights, ceilings (some so low only crouching
// fits), some cells solid, some columns two areas one above the other with
// ladders up their walls; the walls split where either side's floor, ceiling
// or middle is.  Pools of water, lava and slime, jump pads, teleporters; the
// BSP splits along the grid's lines and then at each room's heights.

const Synth = struct {
    areas: []c.aas_area_t,
    settings: []c.aas_areasettings_t,
    nodes: []c.aas_node_t,
    planes: []c.aas_plane_t,
    portals: []c.aas_portal_t,
    clusters: []c.aas_cluster_t,
    faces: []c.aas_face_t,
    faceindex: []c.aas_faceindex_t,
    edges: []c.aas_edge_t,
    edgeindex: []c.aas_edgeindex_t,
    vertexes: []c.aas_vertex_t,
};

const CELL: f32 = 128;

const Planes = struct {
    list: std.ArrayList(c.aas_plane_t) = .empty,
    map: std.AutoHashMapUnmanaged(u64, c_int) = .empty,

    /// The plane of the axis at dist (its normal positive; the next one flipped)
    fn get(self: *Planes, axis: usize, dist: f32) !c_int {
        const key = (@as(u64, axis) << 32) | bits(dist);
        if (self.map.get(key)) |n| return n;
        var p = std.mem.zeroes(c.aas_plane_t);
        p.normal[axis] = 1;
        p.dist = dist;
        p.type = @intCast(axis);
        try self.list.append(gpa, p);
        var q = p;
        q.normal[axis] = -1;
        q.dist = -dist;
        try self.list.append(gpa, q);
        const n: c_int = @intCast(self.list.items.len - 2);
        try self.map.put(gpa, key, n);
        return n;
    }
};

const Cell = struct {
    solid: bool,
    floor: f32,
    /// the ceiling (none: open to the top of the world)
    top: f32,
    closed: bool,
    /// the height of the floor between the two areas (0: one area)
    mid: f32,
    /// the area at the bottom and the one above it (the same with no mid)
    low: c_int,
    high: c_int,
    /// the side the ladder is on (0..3) in a stacked column
    ladder_side: u2,
    platform: bool,
    /// a thin area on the floor under an open one (for a jump pad's trigger)
    pad: bool,

    /// the area open at the height (0: none)
    fn areaAt(cl: Cell, z0: f32, z1: f32) c_int {
        if (cl.solid or z0 < cl.floor or cl.top < z1) return 0;
        if (cl.mid != 0 and cl.mid <= z0) return cl.high;
        return cl.low;
    }
};

const Geometry = struct {
    faces: std.ArrayList(c.aas_face_t) = .empty,
    edges: std.ArrayList(c.aas_edge_t) = .empty,
    edgeindex: std.ArrayList(c.aas_edgeindex_t) = .empty,
    vertexes: std.ArrayList(c.aas_vertex_t) = .empty,
    vmap: std.AutoHashMapUnmanaged([3]u32, c_int) = .empty,
    emap: std.AutoHashMapUnmanaged([2]c_int, c_int) = .empty,

    fn deinit(self: *Geometry) void {
        self.vmap.deinit(gpa);
        self.emap.deinit(gpa);
    }

    fn vertex(self: *Geometry, p: V3) !c_int {
        const key: [3]u32 = .{ bits(p[0]), bits(p[1]), bits(p[2]) };
        if (self.vmap.get(key)) |n| return n;
        const n: c_int = @intCast(self.vertexes.items.len);
        try self.vertexes.append(gpa, p);
        try self.vmap.put(gpa, key, n);
        return n;
    }

    /// The edge from a to b: the one there is (its number minus if it runs
    /// from b to a) or a new one either way round
    fn edge(self: *Geometry, r: Rng, a: c_int, b: c_int) !c_int {
        const key: [2]c_int = .{ @min(a, b), @max(a, b) };
        if (self.emap.get(key)) |e| return if (self.edges.items[@intCast(e)].v[0] == a) e else -e;
        const e: c_int = @intCast(self.edges.items.len);
        try self.emap.put(gpa, key, e);
        if (r.boolean()) {
            try self.edges.append(gpa, .{ .v = .{ a, b } });
            return e;
        }
        try self.edges.append(gpa, .{ .v = .{ b, a } });
        return -e;
    }

    /// A face of 4 corners in the order its plane's normal wants
    fn face(self: *Geometry, r: Rng, planenum: c_int, flags: c_int, corners: [4]V3, front: c_int, back: c_int) !c_int {
        var f = std.mem.zeroes(c.aas_face_t);
        f.planenum = planenum;
        f.faceflags = flags;
        f.numedges = 4;
        f.firstedge = @intCast(self.edgeindex.items.len);
        f.frontarea = front;
        f.backarea = back;
        var v: [4]c_int = undefined;
        for (corners, 0..) |p, k| v[k] = try self.vertex(p);
        for (0..4) |k| try self.edgeindex.append(gpa, try self.edge(r, v[k], v[(k + 1) % 4]));
        const n: c_int = @intCast(self.faces.items.len);
        try self.faces.append(gpa, f);
        return n;
    }
};

fn synthWorld(r: Rng, name: [:0]const u8) !World {
    const gx = r.intRangeAtMost(usize, 2, 9);
    const gy = r.intRangeAtMost(usize, 2, 9);
    const cells = try gpa.alloc(Cell, gx * gy);
    defer gpa.free(cells);
    var numareas: c_int = 1;
    const floors = [_]f32{ 0, 0, 0, 8, 16, 18, 24, 32, 40, 48, 64, 80, 96, 128, 200, 320, 600 };
    const heights = [_]f32{ 48, 56, 72, 96, 128, 128, 200, 300 };
    for (cells, 0..) |*cl, k| {
        cl.* = .{ .solid = r.uintLessThan(u32, 10) == 0, .floor = 0, .top = 0, .closed = r.uintLessThan(u32, 4) != 0, .mid = 0, .low = 0, .high = 0, .ladder_side = r.int(u2), .platform = r.uintLessThan(u32, 3) == 0, .pad = r.uintLessThan(u32, 12) == 0 };
        // mostly near the floor of the cell before
        cl.floor = if (0 < k and r.boolean()) cells[k - 1].floor + floors[r.uintLessThan(usize, 9)] else floors[r.uintLessThan(usize, floors.len)];
        const h = heights[r.uintLessThan(usize, heights.len)];
        cl.top = cl.floor + (if (cl.closed) h else 512);
        if (cl.pad) {
            cl.closed = false;
            cl.top = cl.floor + 512;
            cl.mid = cl.floor + 24;
            cl.platform = false;
        } else if (r.uintLessThan(u32, 6) == 0 and 120 <= cl.top - cl.floor) {
            cl.mid = cl.floor + @floor((cl.top - cl.floor) * (0.3 + 0.4 * r.float(f32)));
        }
        if (cl.solid) continue;
        cl.low = numareas;
        numareas += 1;
        cl.high = cl.low;
        if (cl.mid != 0) {
            cl.high = numareas;
            numareas += 1;
        }
    }
    if (numareas == 1) {
        cells[0].solid = false;
        cells[0].mid = 0;
        cells[0].low = 1;
        cells[0].high = 1;
        numareas = 2;
    }
    const at = struct {
        fn f(cs: []Cell, gx_: usize, i: usize, j: usize) *Cell {
            return &cs[j * gx_ + i];
        }
    }.f;

    var planes: Planes = .{};
    defer planes.map.deinit(gpa);
    var geo: Geometry = .{};
    defer geo.deinit();
    try geo.faces.append(gpa, std.mem.zeroes(c.aas_face_t));
    try geo.edges.append(gpa, std.mem.zeroes(c.aas_edge_t));
    try geo.vertexes.append(gpa, .{ 0, 0, 0 });

    const n_areas: usize = @intCast(numareas);
    const areas = try gpa.alloc(c.aas_area_t, n_areas);
    @memset(std.mem.sliceAsBytes(areas), 0);
    const settings = try gpa.alloc(c.aas_areasettings_t, n_areas);
    @memset(std.mem.sliceAsBytes(settings), 0);
    const lists = try gpa.alloc(std.ArrayList(c.aas_faceindex_t), n_areas);
    defer {
        for (lists) |*l| l.deinit(gpa);
        gpa.free(lists);
    }
    for (lists) |*l| l.* = .empty;

    // pools: a block of cells of one liquid
    const pools = r.uintLessThan(u32, 3);
    for (0..pools) |_| {
        const liquid = [_]c_int{ c.AREACONTENTS_WATER, c.AREACONTENTS_WATER, c.AREACONTENTS_LAVA, c.AREACONTENTS_SLIME };
        const what = liquid[r.uintLessThan(usize, liquid.len)];
        const pi = r.uintLessThan(usize, gx);
        const pj = r.uintLessThan(usize, gy);
        for (pj..@min(gy, pj + 1 + r.uintLessThan(usize, 3))) |j| for (pi..@min(gx, pi + 1 + r.uintLessThan(usize, 3))) |i| {
            const cl = at(cells, gx, i, j);
            if (cl.solid) continue;
            settings[@intCast(cl.low)].contents |= what;
            if (cl.high != cl.low and r.boolean()) settings[@intCast(cl.high)].contents |= what;
        };
    }

    // the rooms: their floors, middles and ceilings
    for (0..gy) |j| for (0..gx) |i| {
        const cl = at(cells, gx, i, j);
        if (cl.solid) continue;
        const x0 = @as(f32, @floatFromInt(i)) * CELL;
        const y0 = @as(f32, @floatFromInt(j)) * CELL;
        const x1 = x0 + CELL;
        const y1 = y0 + CELL;
        const lo: usize = @intCast(cl.low);
        const hi: usize = @intCast(cl.high);
        const lowtop = if (cl.mid != 0) cl.mid else cl.top;
        areas[lo] = .{ .areanum = @intCast(lo), .mins = .{ x0, y0, cl.floor }, .maxs = .{ x1, y1, lowtop }, .center = .{ x0 + CELL / 2, y0 + CELL / 2, cl.floor + @min(24, (lowtop - cl.floor) / 2) } };
        const fp = try planes.get(2, cl.floor);
        const gflags: c_int = if (r.uintLessThan(u32, 5) == 0) c.FACE_GROUND | c.FACE_LADDER else c.FACE_GROUND;
        const ground = if (r.uintLessThan(u32, 12) == 0)
            try geo.face(r, fp, gflags, .{ .{ x1, y0, cl.floor }, .{ x1, y1, cl.floor }, .{ x0, y1, cl.floor }, .{ x0, y0, cl.floor } }, @intCast(lo), 0)
        else
            try geo.face(r, fp, gflags, .{ .{ x0, y0, cl.floor }, .{ x0, y1, cl.floor }, .{ x1, y1, cl.floor }, .{ x1, y0, cl.floor } }, @intCast(lo), 0);
        if (gflags & c.FACE_LADDER != 0) settings[lo].areaflags |= c.AREA_LADDER;
        try lists[lo].append(gpa, ground);
        if (cl.mid != 0) {
            areas[hi] = .{ .areanum = @intCast(hi), .mins = .{ x0, y0, cl.mid }, .maxs = .{ x1, y1, cl.top }, .center = .{ x0 + CELL / 2, y0 + CELL / 2, cl.mid + @min(24, (cl.top - cl.mid) / 2) } };
            const m = cl.mid;
            const mf = try geo.face(r, try planes.get(2, m), if (cl.platform) c.FACE_GROUND else 0, .{ .{ x0, y0, m }, .{ x0, y1, m }, .{ x1, y1, m }, .{ x1, y0, m } }, @intCast(hi), @intCast(lo));
            try lists[hi].append(gpa, mf);
            try lists[lo].append(gpa, -mf);
        }
        if (cl.closed) {
            const t = cl.top;
            const ceil = try geo.face(r, try planes.get(2, t) ^ 1, c.FACE_SOLID, .{ .{ x0, y0, t }, .{ x1, y0, t }, .{ x1, y1, t }, .{ x0, y1, t } }, @intCast(hi), 0);
            try lists[hi].append(gpa, ceil);
        }
        for ([_]usize{ lo, hi }, 0..) |a, k| {
            if (k == 1 and hi == lo) break;
            const s = &settings[a];
            const bottom = areas[a].mins[2];
            const room = areas[a].maxs[2] - bottom;
            s.presencetype = if (room <= 56) c.PRESENCE_CROUCH else if (r.uintLessThan(u32, 20) == 0) c.PRESENCE_NORMAL else c.PRESENCE_NORMAL | c.PRESENCE_CROUCH;
            const kk = r.uintLessThan(u32, 40);
            if (s.contents == 0) s.contents = if (kk < 3) c.AREACONTENTS_JUMPPAD else if (kk < 5) c.AREACONTENTS_TELEPORTER else if (kk < 6) c.AREACONTENTS_DONOTENTER else if (kk < 7) c.AREACONTENTS_CLUSTERPORTAL else 0;
            // the air over a jump pad's thin area plain
            if (cl.pad and k == 1) s.contents = 0;
            if (s.contents & (c.AREACONTENTS_WATER | c.AREACONTENTS_LAVA | c.AREACONTENTS_SLIME) != 0) s.areaflags |= c.AREA_LIQUID;
            const grounded = k == 0 or cl.platform;
            if (grounded != (r.uintLessThan(u32, 25) == 0)) s.areaflags |= c.AREA_GROUNDED;
            s.numreachableareas = 0;
            // now and then the center in the solid below the floor
            if (r.uintLessThan(u32, 40) == 0) areas[a].center[2] = bottom - 4;
        }
    };
    // the walls between the rooms, and between rooms and solid: split where
    // either side's heights are
    for (0..gy) |j| for (0..gx) |i| for (0..2) |axis| {
        const ni = if (axis == 0) i + 1 else i;
        const nj = if (axis == 1) j + 1 else j;
        const back = at(cells, gx, i, j).*;
        const outside: Cell = .{ .solid = true, .floor = 0, .top = 0, .closed = true, .mid = 0, .low = 0, .high = 0, .ladder_side = 0, .platform = false, .pad = false };
        const front = if (gx <= ni or gy <= nj) outside else at(cells, gx, ni, nj).*;
        // the walls of the grid's first row and column
        for (0..2) |edge_side| {
            if (edge_side == 1 and ((axis == 0 and i != 0) or (axis == 1 and j != 0))) continue;
            const b_cell = if (edge_side == 0) back else outside;
            const f_cell = if (edge_side == 0) front else back;
            if (b_cell.solid and f_cell.solid) continue;
            var zs: [8]f32 = undefined;
            var nz: usize = 0;
            for ([_]Cell{ b_cell, f_cell }) |cl| {
                if (cl.solid) continue;
                for ([_]f32{ cl.floor, cl.mid, cl.top }, 0..) |z, zk| {
                    if (zk == 1 and cl.mid == 0) continue;
                    zs[nz] = z;
                    nz += 1;
                }
            }
            std.mem.sort(f32, zs[0..nz], {}, std.sort.asc(f32));
            const line = @as(f32, @floatFromInt(if (edge_side == 1) 0 else if (axis == 0) ni else nj)) * CELL;
            const lo = @as(f32, @floatFromInt(if (axis == 0) j else i)) * CELL;
            const hi = lo + CELL;
            for (0..nz -| 1) |k| {
                const z0 = zs[k];
                const z1 = zs[k + 1];
                if (z1 <= z0) continue;
                const ba = b_cell.areaAt(z0, z1);
                const fa = f_cell.areaAt(z0, z1);
                if (ba == 0 and fa == 0) continue;
                const corners: [4]V3 = if (axis == 0)
                    .{ .{ line, lo, z0 }, .{ line, lo, z1 }, .{ line, hi, z1 }, .{ line, hi, z0 } }
                else
                    .{ .{ lo, line, z0 }, .{ hi, line, z0 }, .{ hi, line, z1 }, .{ lo, line, z1 } };
                var flags: c_int = if (ba == 0 or fa == 0) c.FACE_SOLID else 0;
                // the side of a stacked column its ladder is on (0: +x, 1: -x, 2: +y, 3: -y)
                const back_side: u2 = if (axis == 0) 0 else 2;
                const front_side: u2 = if (axis == 0) 1 else 3;
                if (ba != 0 and b_cell.mid != 0 and b_cell.ladder_side == back_side) flags |= c.FACE_LADDER;
                if (fa != 0 and f_cell.mid != 0 and f_cell.ladder_side == front_side) flags |= c.FACE_LADDER;
                if (flags & c.FACE_SOLID != 0 and r.uintLessThan(u32, 6) == 0) flags |= c.FACE_LADDER;
                const f = try geo.face(r, try planes.get(axis, line), flags, corners, fa, ba);
                for ([_]c_int{ fa, ba }, [_]c_int{ f, -f }) |a, fi| {
                    if (a == 0) continue;
                    try lists[@intCast(a)].append(gpa, fi);
                    if (flags & c.FACE_LADDER != 0) settings[@intCast(a)].areaflags |= c.AREA_LADDER;
                }
            }
        }
    };
    var faceindex: std.ArrayList(c.aas_faceindex_t) = .empty;
    for (1..n_areas) |a| {
        areas[a].firstface = @intCast(faceindex.items.len);
        areas[a].numfaces = @intCast(lists[a].items.len);
        try faceindex.appendSlice(gpa, lists[a].items);
    }

    // the BSP
    var nodes: std.ArrayList(c.aas_node_t) = .empty;
    try nodes.append(gpa, std.mem.zeroes(c.aas_node_t));
    const Bsp = struct {
        nodes: *std.ArrayList(c.aas_node_t),
        planes: *Planes,
        cells: []Cell,
        gx: usize,
        fn node(self: @This(), planenum: c_int, front: c_int, back: c_int) !c_int {
            const n: c_int = @intCast(self.nodes.items.len);
            try self.nodes.append(gpa, .{ .planenum = planenum, .children = .{ front, back } });
            return n;
        }
        fn build(self: @This(), x0: usize, x1: usize, y0: usize, y1: usize) !c_int {
            if (x1 - x0 == 1 and y1 - y0 == 1) {
                const cl = self.cells[y0 * self.gx + x0];
                if (cl.solid) return 0;
                var above: c_int = -cl.high;
                if (cl.closed) above = try self.node(try self.planes.get(2, cl.top), 0, -cl.high);
                if (cl.mid != 0) above = try self.node(try self.planes.get(2, cl.mid), above, -cl.low);
                return self.node(try self.planes.get(2, cl.floor), above, 0);
            }
            const n: c_int = @intCast(self.nodes.items.len);
            try self.nodes.append(gpa, undefined);
            var nd = std.mem.zeroes(c.aas_node_t);
            if (y1 - y0 <= x1 - x0) {
                const mid = (x0 + x1) / 2;
                nd.planenum = try self.planes.get(0, @as(f32, @floatFromInt(mid)) * CELL);
                nd.children[0] = try self.build(mid, x1, y0, y1);
                nd.children[1] = try self.build(x0, mid, y0, y1);
            } else {
                const mid = (y0 + y1) / 2;
                nd.planenum = try self.planes.get(1, @as(f32, @floatFromInt(mid)) * CELL);
                nd.children[0] = try self.build(x0, x1, mid, y1);
                nd.children[1] = try self.build(x0, x1, y0, mid);
            }
            self.nodes.items[@intCast(n)] = nd;
            return n;
        }
    };
    // the outside of the grid solid
    const bsp: Bsp = .{ .nodes = &nodes, .planes = &planes, .cells = cells, .gx = gx };
    const gw = @as(f32, @floatFromInt(gx)) * CELL;
    const gh = @as(f32, @floatFromInt(gy)) * CELL;
    const n1 = try bsp.node(try planes.get(0, 0), 0, 0);
    const n2 = try bsp.node(try planes.get(0, gw), 0, 0);
    const n3 = try bsp.node(try planes.get(1, 0), 0, 0);
    const n4 = try bsp.node(try planes.get(1, gh), 0, 0);
    const inner = try bsp.build(0, gx, 0, gy);
    nodes.items[@intCast(n1)].children[0] = n2;
    nodes.items[@intCast(n2)].children[1] = n3;
    nodes.items[@intCast(n3)].children[0] = n4;
    nodes.items[@intCast(n4)].children[1] = inner;

    const portals = try gpa.alloc(c.aas_portal_t, 1);
    @memset(std.mem.sliceAsBytes(portals), 0);
    const clusters = try gpa.alloc(c.aas_cluster_t, 1);
    @memset(std.mem.sliceAsBytes(clusters), 0);
    const sy: Synth = .{
        .areas = areas,
        .settings = settings,
        .nodes = try nodes.toOwnedSlice(gpa),
        .planes = try planes.list.toOwnedSlice(gpa),
        .portals = portals,
        .clusters = clusters,
        .faces = try geo.faces.toOwnedSlice(gpa),
        .faceindex = try faceindex.toOwnedSlice(gpa),
        .edges = try geo.edges.toOwnedSlice(gpa),
        .edgeindex = try geo.edgeindex.toOwnedSlice(gpa),
        .vertexes = try geo.vertexes.toOwnedSlice(gpa),
    };
    const aw = w();
    aw.areas = sy.areas.ptr;
    aw.numareas = @intCast(sy.areas.len);
    aw.areasettings = sy.settings.ptr;
    aw.numareasettings = @intCast(sy.settings.len);
    aw.nodes = sy.nodes.ptr;
    aw.numnodes = @intCast(sy.nodes.len);
    aw.planes = sy.planes.ptr;
    aw.numplanes = @intCast(sy.planes.len);
    aw.portals = sy.portals.ptr;
    aw.numportals = @intCast(sy.portals.len);
    aw.clusters = sy.clusters.ptr;
    aw.numclusters = @intCast(sy.clusters.len);
    aw.faces = sy.faces.ptr;
    aw.numfaces = @intCast(sy.faces.len);
    aw.faceindex = sy.faceindex.ptr;
    aw.faceindexsize = @intCast(sy.faceindex.len);
    aw.edges = sy.edges.ptr;
    aw.numedges = @intCast(sy.edges.len);
    aw.edgeindex = sy.edgeindex.ptr;
    aw.edgeindexsize = @intCast(sy.edgeindex.len);
    aw.vertexes = sy.vertexes.ptr;
    aw.numvertexes = @intCast(sy.vertexes.len);
    aw.reachability = null;
    aw.reachabilitysize = 0;
    aw.loaded = c.qtrue;
    synth_world = sy;
    try synthEntities(r, cells, gx, gy);
    var world = try bounds(name);
    for (0..3) |i| {
        world.lo[i] -= 64;
        world.hi[i] += 64;
    }
    return world;
}

var synth_world: ?Synth = null;

fn freeSynth() void {
    const sy = synth_world orelse return;
    inline for (@typeInfo(Synth).@"struct".field_names) |f| gpa.free(@field(sy, f));
    synth_world = null;
    w().* = std.mem.zeroes(c.aas_t);
}

// ---- made-up entities ------------------------------------------------------------

const items = [_][]const u8{ "item_armor_body", "item_armor_combat", "item_health_mega", "weapon_grenadelauncher", "weapon_rocketlauncher", "weapon_lightning", "weapon_plasmagun", "weapon_railgun", "weapon_bfg", "item_quad", "item_regen", "item_invulnerability", "item_health" };

fn cellBox(i: usize, j: usize, inset: f32) [2][2]f32 {
    const x0 = @as(f32, @floatFromInt(i)) * CELL;
    const y0 = @as(f32, @floatFromInt(j)) * CELL;
    return .{ .{ x0 + inset, y0 + inset }, .{ x0 + CELL - inset, y0 + CELL - inset } };
}

fn modelKey(ent: c_int, n: c_int) !void {
    try setKeyf(ent, "model", "*{d}", .{n});
}

/// The jump pads, teleporters, plats, bobbing platforms and items of a
/// made-up world, now and then with keys missing or wrong
fn synthEntities(r: Rng, cells: []Cell, gx: usize, gy: usize) !void {
    clearEnts();
    _ = try addModel(.{ 0, 0, 0 }, .{ @as(f32, @floatFromInt(gx)) * CELL, @as(f32, @floatFromInt(gy)) * CELL, 1024 }, .{ 0, 0, 0 });
    const world_ent = newEnt();
    try setKey(world_ent, "classname", "worldspawn");
    var names: usize = 0;
    const count = r.intRangeAtMost(usize, 2, 14);
    var pads: std.ArrayList(usize) = .empty;
    defer pads.deinit(gpa);
    for (cells, 0..) |cl, k| if (cl.pad and !cl.solid) try pads.append(gpa, k);
    for (0..count) |_| {
        const kind = r.uintLessThan(u32, 7);
        var i = r.uintLessThan(usize, gx);
        var j = r.uintLessThan(usize, gy);
        // jump pads mostly on the thin areas
        if (kind == 0 and pads.items.len != 0 and r.uintLessThan(u32, 4) != 0) {
            const k = pads.items[r.uintLessThan(usize, pads.items.len)];
            i = k % gx;
            j = k / gx;
        }
        const cl = cells[j * gx + i];
        const bx = cellBox(i, j, @floatFromInt(r.intRangeAtMost(i32, 0, 40)));
        // a cell to go to
        const ti = r.uintLessThan(usize, gx);
        const tj = r.uintLessThan(usize, gy);
        const tc = cells[tj * gx + ti];
        const tb = cellBox(ti, tj, CELL / 2);
        const broken = r.uintLessThan(u32, 8) == 0;
        const e = newEnt();
        switch (kind) {
            0 => {
                // a jump pad: its trigger just above the floor, its target up
                // in the air over the other cell
                try setKey(e, "classname", "trigger_push");
                if (!cl.solid and (!broken or r.boolean())) w().areasettings[@intCast(cl.low)].contents = c.AREACONTENTS_JUMPPAD;
                // (a tall one's middle above a thin area: the predictions start in the air)
                const tall: f32 = if (r.boolean()) 64 else 8;
                const m = try addModel(.{ bx[0][0], bx[0][1], cl.floor }, .{ bx[1][0], bx[1][1], cl.floor + tall + jitter(r, 8) }, .{ 0, 0, 0 });
                if (!broken or r.boolean()) try modelKey(e, m);
                names += 1;
                if (!broken or r.boolean()) try setKeyf(e, "target", "t{d}", .{names});
                if (r.boolean()) try setKeyf(e, "speed", "{d}", .{r.intRangeAtMost(i32, 0, 1500)});
                const t = newEnt();
                try setKey(t, "classname", if (r.boolean()) "target_position" else "info_notnull");
                try setKeyf(t, "targetname", "t{d}", .{names});
                const up: f32 = if (r.uintLessThan(u32, 6) == 0) -20 else @floatFromInt(r.intRangeAtMost(i32, 32, 400));
                const own = cellBox(i, j, CELL / 2);
                if (r.boolean())
                    try setKeyf(t, "origin", "{d} {d} {d}", .{ own[0][0] + (if (r.boolean()) 0 else jitter(r, 4)), own[0][1], cl.floor + up + 64 })
                else if (!broken or r.boolean())
                    try setKeyf(t, "origin", "{d} {d} {d}", .{ tb[0][0], tb[0][1], tc.floor + up });
            },
            1, 2 => {
                // a teleporter, straight or through a target_teleporter
                const through = r.boolean();
                try setKey(e, "classname", if (through) "trigger_multiple" else "trigger_teleport");
                if (!cl.solid and (!broken or r.boolean())) w().areasettings[@intCast(cl.low)].contents = c.AREACONTENTS_TELEPORTER;
                const m = try addModel(.{ bx[0][0], bx[0][1], cl.floor }, .{ bx[1][0], bx[1][1], cl.floor + 64 }, .{ 0, 0, 0 });
                if (!broken or r.boolean()) try modelKey(e, m);
                names += 1;
                if (!broken or r.boolean()) try setKeyf(e, "target", "t{d}", .{names});
                if (r.uintLessThan(u32, 4) == 0) try setKeyf(e, "bot_notteam", "{d}", .{r.intRangeAtMost(i32, 0, 3)});
                var name = names;
                if (through) {
                    const tt = newEnt();
                    try setKey(tt, "classname", "target_teleporter");
                    try setKeyf(tt, "targetname", "t{d}", .{name});
                    names += 1;
                    name = names;
                    if (!broken or r.boolean()) try setKeyf(tt, "target", "t{d}", .{name});
                }
                const d = newEnt();
                try setKey(d, "classname", "misc_teleporter_dest");
                try setKeyf(d, "targetname", "t{d}", .{name});
                const lift: f32 = if (r.uintLessThan(u32, 5) == 0) @floatFromInt(r.intRangeAtMost(i32, -30, 300)) else 24;
                if (!broken or r.boolean()) try setKeyf(d, "origin", "{d} {d} {d}", .{ tb[0][0], tb[0][1], tc.floor + lift });
                if (r.boolean()) try setKeyf(d, "angle", "{d}", .{r.intRangeAtMost(i32, 0, 359)});
            },
            3 => {
                // a plat: up level with a neighbour's floor
                try setKey(e, "classname", "func_plat");
                const top = if (i + 1 < gx) cells[j * gx + i + 1].floor else cl.floor + 64;
                const high = @max(top, cl.floor + 16);
                const m = try addModel(.{ bx[0][0], bx[0][1], high - 8 }, .{ bx[1][0], bx[1][1], high }, .{ 0, 0, 0 });
                if (broken) {
                    if (r.boolean()) try setKey(e, "model", if (r.boolean()) "*0" else "x");
                } else try modelKey(e, m);
                if (r.boolean()) try setKeyf(e, "height", "{d}", .{high - cl.floor});
                if (r.boolean()) try setKeyf(e, "lip", "{d}", .{r.intRangeAtMost(i32, 0, 16)});
                if (r.boolean()) try setKeyf(e, "speed", "{d}", .{r.intRangeAtMost(i32, 0, 400)});
                if (r.uintLessThan(u32, 4) == 0) try setKeyf(e, "origin", "{d} 0 0", .{jitter(r, 8)});
            },
            4 => {
                // a bobbing platform
                try setKey(e, "classname", "func_bobbing");
                const z = cl.floor + @as(f32, @floatFromInt(r.intRangeAtMost(i32, -8, 64)));
                const m = try addModel(.{ bx[0][0], bx[0][1], z - 8 }, .{ bx[1][0], bx[1][1], z }, .{ 0, 0, 0 });
                if (broken) {
                    if (r.boolean()) try setKey(e, "model", if (r.boolean()) "*-3" else "");
                } else try modelKey(e, m);
                if (r.boolean()) try setKeyf(e, "height", "{d}", .{r.intRangeAtMost(i32, 0, 200)});
                if (r.boolean()) try setKeyf(e, "spawnflags", "{d}", .{if (r.uintLessThan(u32, 3) == 0) r.intRangeAtMost(i32, 32768, 99999) else r.intRangeAtMost(i32, 0, 3)});
                // a model number past 65535 (with an odd spawnflags its bit 16
                // and the flags' bit 0 meet in the face number)
                if (r.uintLessThan(u32, 6) == 0) {
                    try setKeyf(e, "model", "*{d}", .{65536 + m});
                    try setKey(e, "spawnflags", if (r.boolean()) "1" else "3");
                }
                if (r.uintLessThan(u32, 4) == 0) try setKeyf(e, "origin", "{d} {d} {d}", .{ jitter(r, 16), jitter(r, 16), jitter(r, 16) });
            },
            else => {
                try setKey(e, "classname", items[r.uintLessThan(usize, items.len)]);
                if (!broken or r.boolean()) try setKeyf(e, "origin", "{d} {d} {d}", .{ bx[0][0] + jitter(r, 30), bx[0][1] + jitter(r, 30), cl.floor + @as(f32, @floatFromInt(r.intRangeAtMost(i32, -20, 120))) });
                if (r.uintLessThan(u32, 4) == 0) try setKeyf(e, "spawnflags", "{d}", .{r.intRangeAtMost(i32, 0, 3)});
            },
        }
        // now and then a key twice (the later wins) or one the size of a buffer
        if (r.uintLessThan(u32, 20) == 0) try setKey(e, "target", "t1");
        if (r.uintLessThan(u32, 30) == 0) try setKey(e, "target", &@as([200]u8, @splat('x')));
    }
}

// ---- the maps ----------------------------------------------------------------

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

/// The entities (lump 0) and models (lump 7) of a Quake 3 BSP
fn loadBsp(data: []const u8) !void {
    clearEnts();
    if (data.len < 8 + 17 * 8 or !std.mem.eql(u8, data[0..4], "IBSP")) return error.NotBsp;
    const lump = struct {
        fn f(d: []const u8, n: usize) []const u8 {
            const ofs = std.mem.readInt(u32, d[8 + n * 8 ..][0..4], .little);
            const len = std.mem.readInt(u32, d[8 + n * 8 + 4 ..][0..4], .little);
            if (d.len < @as(u64, ofs) + len) return d[0..0];
            return d[ofs..][0..len];
        }
    }.f;
    const ml = lump(data, 7);
    var k: usize = 0;
    while (k + 40 <= ml.len) : (k += 40) {
        var m: [3]V3 = undefined;
        for (0..6) |q| m[q / 3][q % 3] = @bitCast(std.mem.readInt(u32, ml[k + q * 4 ..][0..4], .little));
        m[2] = .{ 0, 0, 0 };
        try models.append(gpa, m);
    }
    // { "key" "value" ... } ...
    const text = lump(data, 0);
    var i: usize = 0;
    var ent: c_int = 0;
    var strs: [2][]const u8 = undefined;
    var ns: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '{' => ent = newEnt(),
            '}' => ent = 0,
            '"' => {
                const end = std.mem.indexOfScalarPos(u8, text, i + 1, '"') orelse break;
                strs[ns] = text[i + 1 .. end];
                ns += 1;
                i = end;
                if (ns == 2) {
                    if (ent != 0) try setKey(ent, strs[0], strs[1]);
                    ns = 0;
                }
            },
            else => {},
        }
    }
}

fn loadMap(dir: []const u8, bspdir: ?[]const u8, file: []const u8) !?World {
    var pbuf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ dir, file }, 0);
    const data = (try readFile(path)) orelse return error.CantOpen;
    defer gpa.free(data);
    const name = try gpa.dupeSentinel(u8, file[0 .. file.len - 4], 0);
    errdefer gpa.free(name);
    var nbuf: [256]u8 = undefined;
    const qpath = try std.fmt.bufPrintSentinel(&nbuf, "maps/{s}.aas", .{name}, 0);
    u_file_set(qpath, data.ptr, @intCast(data.len));
    var header: c.aas_header_t = undefined;
    @memcpy(std.mem.asBytes(&header), data[0..@sizeOf(c.aas_header_t)]);
    if (header.version == c.AASVERSION) AAS_DData(@as([*]u8, @ptrCast(&header)) + 8, @sizeOf(c.aas_header_t) - 8);
    u_set_checksum(header.bspchecksum);
    u_log_quiet(1);
    const err = AAS_LoadAASFile(qpath);
    u_log_quiet(0);
    u_file_remove(qpath);
    if (err != 0) {
        std.debug.print("{s}: not loaded ({d})\n", .{ file, err });
        gpa.free(name);
        return null;
    }
    w().loaded = c.qtrue;
    clearEnts();
    if (bspdir) |bd| {
        const bpath = try std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}.bsp", .{ bd, name }, 0);
        if (try readFile(bpath)) |b| {
            defer gpa.free(b);
            loadBsp(b) catch std.debug.print("{s}: not a BSP\n", .{bpath});
        }
    }
    if (num_ents == 1) std.debug.print("{s}: no entities\n", .{name});
    try decorate(name);
    return try bounds(name);
}

/// What the real maps lack, added to them: ladders on some walls, jump pads
/// and teleporters with their triggers, plats, bobbing platforms and weapons
fn decorate(name: []const u8) !void {
    var prng = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(7, name));
    const r = prng.random();
    const aw = w();
    // ladders: vertical solid faces
    var f: usize = 1;
    while (f < @as(usize, @intCast(aw.numfaces))) : (f += 1) {
        const fc = &aw.faces[f];
        if (fc.faceflags & c.FACE_SOLID == 0 or fc.faceflags & c.FACE_GROUND != 0) continue;
        if (0.01 < @abs(aw.planes[@intCast(fc.planenum)].normal[2])) continue;
        if (r.uintLessThan(u32, 12) != 0) continue;
        fc.faceflags |= c.FACE_LADDER;
        for ([_]c_int{ fc.frontarea, fc.backarea }) |a| {
            if (0 < a and a < aw.numareas) aw.areasettings[@intCast(a)].areaflags |= c.AREA_LADDER;
        }
    }
    // grounded areas to put things in
    var ground: std.ArrayList(c_int) = .empty;
    defer ground.deinit(gpa);
    var a: c_int = 1;
    while (a < aw.numareas) : (a += 1) {
        if (aw.areasettings[@intCast(a)].areaflags & c.AREA_GROUNDED != 0) try ground.append(gpa, a);
    }
    if (ground.items.len < 4) return;
    const pick = struct {
        fn one(rr: Rng, g: []const c_int) *c.aas_area_t {
            return @ptrCast(&w().areas[@intCast(g[rr.uintLessThan(usize, g.len)])]);
        }
    }.one;
    var names: usize = 1000;
    for (0..8) |k| {
        const ar = pick(r, ground.items);
        const s = &aw.areasettings[@intCast(ar.areanum)];
        const e = newEnt();
        const lo = ar.mins;
        const hi = ar.maxs;
        names += 1;
        switch (k % 4) {
            0 => {
                // a jump pad: straight up or towards another area
                s.contents |= c.AREACONTENTS_JUMPPAD;
                try setKey(e, "classname", "trigger_push");
                const m = try addModel(.{ lo[0], lo[1], lo[2] }, .{ hi[0], hi[1], lo[2] + @as(f32, if (r.boolean()) 16 else 64) }, .{ 0, 0, 0 });
                try modelKey(e, m);
                try setKeyf(e, "target", "d{d}", .{names});
                const t = newEnt();
                try setKey(t, "classname", "target_position");
                try setKeyf(t, "targetname", "d{d}", .{names});
                const to = if (r.boolean()) ar.center else pick(r, ground.items).center;
                try setKeyf(t, "origin", "{d} {d} {d}", .{ to[0], to[1], to[2] + @as(f32, @floatFromInt(r.intRangeAtMost(i32, 64, 400))) });
            },
            1 => {
                s.contents |= c.AREACONTENTS_TELEPORTER;
                try setKey(e, "classname", "trigger_teleport");
                const m = try addModel(lo, .{ hi[0], hi[1], lo[2] + 64 }, .{ 0, 0, 0 });
                try modelKey(e, m);
                try setKeyf(e, "target", "d{d}", .{names});
                const d = newEnt();
                try setKey(d, "classname", "misc_teleporter_dest");
                try setKeyf(d, "targetname", "d{d}", .{names});
                const to = pick(r, ground.items).center;
                try setKeyf(d, "origin", "{d} {d} {d}", .{ to[0], to[1], to[2] + 24 });
            },
            2 => {
                try setKey(e, "classname", if (r.boolean()) "func_plat" else "func_bobbing");
                const m = try addModel(.{ lo[0] + 8, lo[1] + 8, lo[2] + 56 }, .{ hi[0] - 8, hi[1] - 8, lo[2] + 64 }, .{ 0, 0, 0 });
                try modelKey(e, m);
                try setKeyf(e, "height", "{d}", .{r.intRangeAtMost(i32, 16, 128)});
                if (r.boolean()) try setKeyf(e, "spawnflags", "{d}", .{r.intRangeAtMost(i32, 0, 3)});
            },
            else => {
                try setKey(e, "classname", if (r.boolean()) "weapon_rocketlauncher" else "item_quad");
                try setKeyf(e, "origin", "{d} {d} {d}", .{ ar.center[0], ar.center[1], ar.center[2] + 16 });
            },
        }
    }
}

test "reachability on the maps" {
    const dir = std.c.getenv("BOT_REACH_MAPS") orelse return error.SkipZigTest;
    const bspdir: ?[]const u8 = if (std.c.getenv("BOT_REACH_BSP")) |b| std.mem.span(b) else null;
    u_start();
    stats = .{};
    defer clearEnts();
    defer held.clearAndFree(gpa);
    const only = std.c.getenv("BOT_REACH_ONLY");
    const runs = envNum("BOT_REACH_RUNS", 2);
    const ops = envNum("BOT_REACH_OPS", 1500);
    const d = std.c.opendir(dir) orelse return error.CantOpen;
    defer _ = std.c.closedir(d);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (std.c.readdir(d)) |ent| {
        const n = std.mem.sliceTo(&ent.name, 0);
        if (!std.mem.endsWith(u8, n, ".aas")) continue;
        if (only) |o| if (!std.mem.eql(u8, n[0 .. n.len - 4], std.mem.span(o))) continue;
        try names.append(gpa, try gpa.dupe(u8, n));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var done: usize = 0;
    for (names.items) |n| {
        var world = (try loadMap(std.mem.span(dir), bspdir, n)) orelse continue;
        defer {
            freeWorld(&world);
            gpa.free(world.name);
            u_log_quiet(1);
            AAS_DumpAASData();
            u_log_quiet(0);
        }
        std.debug.print("{s}: {d} areas, {d} entities\n", .{ world.name, w().numareas, num_ents - 1 });
        for (0..runs) |i| try runBoth(&world, std.hash.Wyhash.hash(i, world.name), ops);
        done += 1;
    }
    report("maps", done);
}

test "reachability in made-up worlds" {
    u_start();
    stats = .{};
    defer clearEnts();
    defer held.clearAndFree(gpa);
    const n = envNum("BOT_REACH_WORLDS", 200);
    const ops = envNum("BOT_REACH_OPS", 1500);
    var prng = std.Random.DefaultPrng.init(envNum("BOT_REACH_SEED", 1));
    const r = prng.random();
    for (0..n) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "made_up_{d}", .{i}, 0);
        var world = try synthWorld(r, name);
        defer {
            freeWorld(&world);
            freeSynth();
        }
        runBoth(&world, r.int(u64), ops) catch |e| {
            std.debug.print("{s}: {d} areas, {d} faces, {d} entities\n", .{ name, w().numareas, w().numfaces, num_ents - 1 });
            return e;
        };
    }
    report("made-up worlds", n);
    // every kind of reachability made (in the default run, or asked)
    if (n == 200 or std.c.getenv("BOT_REACH_COVER") != null) {
        for (counter_names, stats.counters) |cn, v| if (v == 0) {
            // counted nowhere in the C either
            if (std.mem.eql(u8, cn, "reach_doublejump") or std.mem.eql(u8, cn, "reach_rampjump") or std.mem.eql(u8, cn, "reach_strafejump") or std.mem.eql(u8, cn, "reach_bfgjump")) continue;
            std.debug.print("never made: {s}\n", .{cn});
            return error.NotCovered;
        };
    }
}
