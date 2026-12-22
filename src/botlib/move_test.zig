//! The bot library's AAS sampling and movement (sample.zig, move.zig) vs.
//! the C they replaced (code/botlib/be_aas_sample.c and be_aas_move.c,
//! through test/botmove_ref.c): on each side the same random calls in the
//! same order (which area a point is in, box and area traces, faces, entity
//! links in and out of the areas with a link heap that runs out, the ground,
//! ladders, water, weapon jumps, friction and acceleration, and the
//! prediction of client movement with every stop event, presence type and
//! physics setting), with what each side gives back, prints and allocates
//! logged, and what it fills in compared field by field over junk that
//! differs between the sides.  The BSP traces, contents, entity collisions
//! and debug lines the code calls are stubs that answer a hash of what they
//! are given, so both sides see the same world.
//!
//! Made-up worlds (BOT_MOVE_WORLDS=n, 40, from BOT_MOVE_SEED): grids of
//! rooms with floors at different heights, ceilings, low crouch-only rooms,
//! solid cells, walls with ladders, liquids, jump pads and teleporters, in
//! clusters with portals.  BOT_MOVE_MAPS=dir: the .aas files there too
//! (BOT_MOVE_ONLY=name for one), BOT_MOVE_RUNS=n runs a map (4).
//! BOT_MOVE_OPS=n calls a run (2000).  BOT_ROUTE_DUMP=dir writes both logs
//! to dir/c.log and dir/zig.log on a difference.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("sample.zig");
    _ = @import("move.zig");
}

const testing = std.testing;
const gpa = testing.allocator;
const Vec = [*c]f32;
const Rng = std.Random;
const Trace = c.aas_trace_t;
const Move = c.aas_clientmove_t;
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
extern fn AAS_LoadAASFile(filename: [*:0]const u8) c_int;
extern fn AAS_DumpAASData() void;
extern fn AAS_DData(data: [*]u8, size: c_int) void;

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
    const Face = [*c]c.aas_face_t;
    return struct {
        const settings = F.v("aassettings", c.aas_settings_t);
        const numaaslinks = F.v("numaaslinks", c_int);
        const presenceBox = F.f("AAS_PresenceTypeBoundingBox", fn (I, Vec, Vec) callconv(.c) void);
        const initLinkHeap = F.f("AAS_InitAASLinkHeap", fn () callconv(.c) void);
        const freeLinkHeap = F.f("AAS_FreeAASLinkHeap", fn () callconv(.c) void);
        const initLinked = F.f("AAS_InitAASLinkedEntities", fn () callconv(.c) void);
        const freeLinked = F.f("AAS_FreeAASLinkedEntities", fn () callconv(.c) void);
        const allocLink = F.f("AAS_AllocAASLink", fn () callconv(.c) LinkP);
        const deallocLink = F.f("AAS_DeAllocAASLink", fn (LinkP) callconv(.c) void);
        const pointAreaNum = F.f("AAS_PointAreaNum", fn (Vec) callconv(.c) I);
        const pointReachIndex = F.f("AAS_PointReachabilityAreaIndex", fn (Vec) callconv(.c) I);
        const areaCluster = F.f("AAS_AreaCluster", fn (I) callconv(.c) I);
        const areaPresence = F.f("AAS_AreaPresenceType", fn (I) callconv(.c) I);
        const pointPresence = F.f("AAS_PointPresenceType", fn (Vec) callconv(.c) I);
        const boxDist = F.f("AAS_BoxOriginDistanceFromPlane", fn (Vec, Vec, Vec, I) callconv(.c) f32);
        const areaEntityCollision = F.f("AAS_AreaEntityCollision", fn (I, Vec, Vec, I, I, *Trace) callconv(.c) I);
        const traceBox = F.f("AAS_TraceClientBBox", fn (Vec, Vec, I, I) callconv(.c) Trace);
        const traceAreas = F.f("AAS_TraceAreas", fn (Vec, Vec, [*c]I, [*c]c.vec3_t, I) callconv(.c) I);
        const insideFace = F.f("AAS_InsideFace", fn (*c.aas_face_t, Vec, Vec, f32) callconv(.c) I);
        const pointInsideFace = F.f("AAS_PointInsideFace", fn (I, Vec, f32) callconv(.c) I);
        const groundFace = F.f("AAS_AreaGroundFace", fn (I, Vec) callconv(.c) Face);
        const facePlane = F.f("AAS_FacePlane", fn (I, Vec, *f32) callconv(.c) void);
        const traceEndFace = F.f("AAS_TraceEndFace", fn (*Trace) callconv(.c) Face);
        const boxOnPlaneSide2 = F.f("AAS_BoxOnPlaneSide2", fn (Vec, Vec, *c.aas_plane_t) callconv(.c) I);
        const unlink = F.f("AAS_UnlinkFromAreas", fn (LinkP) callconv(.c) void);
        const linkEntity = F.f("AAS_AASLinkEntity", fn (Vec, Vec, I) callconv(.c) LinkP);
        const linkClientBBox = F.f("AAS_LinkEntityClientBBox", fn (Vec, Vec, I, I) callconv(.c) LinkP);
        const bboxAreas = F.f("AAS_BBoxAreas", fn (Vec, Vec, [*c]I, I) callconv(.c) I);
        const areaInfo = F.f("AAS_AreaInfo", fn (I, [*c]c.aas_areainfo_t) callconv(.c) I);
        const planeFromNum = F.f("AAS_PlaneFromNum", fn (I) callconv(.c) [*c]c.aas_plane_t);
        const dropToFloor = F.f("AAS_DropToFloor", fn (Vec, Vec, Vec) callconv(.c) I);
        const initSettings = F.f("AAS_InitSettings", fn () callconv(.c) void);
        const againstLadder = F.f("AAS_AgainstLadder", fn (Vec) callconv(.c) I);
        const onGround = F.f("AAS_OnGround", fn (Vec, I, I) callconv(.c) I);
        const swimming = F.f("AAS_Swimming", fn (Vec) callconv(.c) I);
        const setMovedir = F.f("AAS_SetMovedir", fn (Vec, Vec) callconv(.c) void);
        const jumpReachRunStart = F.f("AAS_JumpReachRunStart", fn (*c.aas_reachability_t, Vec) callconv(.c) void);
        const weaponJump = F.f("AAS_WeaponJumpZVelocity", fn (Vec, f32) callconv(.c) f32);
        const rocketJump = F.f("AAS_RocketJumpZVelocity", fn (Vec) callconv(.c) f32);
        const bfgJump = F.f("AAS_BFGJumpZVelocity", fn (Vec) callconv(.c) f32);
        const accelerate = F.f("AAS_Accelerate", fn (Vec, f32, Vec, f32, f32) callconv(.c) void);
        const airControl = F.f("AAS_AirControl", fn (Vec, Vec, Vec, Vec) callconv(.c) void);
        const applyFriction = F.f("AAS_ApplyFriction", fn (Vec, f32, f32, f32) callconv(.c) void);
        const clipToBBox = F.f("AAS_ClipToBBox", fn (*Trace, Vec, Vec, I, Vec, Vec) callconv(.c) I);
        const prediction = F.f("AAS_ClientMovementPrediction", fn (*Move, I, Vec, I, I, Vec, Vec, I, I, f32, I, I, Vec, Vec, I) callconv(.c) I);
        const predict = F.f("AAS_PredictClientMovement", fn (*Move, I, Vec, I, I, Vec, Vec, I, I, f32, I, I, I) callconv(.c) I);
        const hitBBox = F.f("AAS_ClientMovementHitBBox", fn (*Move, I, Vec, I, I, Vec, Vec, I, I, f32, Vec, Vec, I) callconv(.c) I);
        const testPrediction = F.f("AAS_TestMovementPrediction", fn (I, Vec, Vec) callconv(.c) void);
        const horizontalVelocity = F.f("AAS_HorizontalVelocityForJump", fn (f32, Vec, Vec, *f32) callconv(.c) I);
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

// ---- what was seen (of the Zig side's runs) --------------------------------

const Stats = struct {
    in_area: usize = 0,
    inside: usize = 0,
    in_solid: usize = 0,
    trace_hit: usize = 0,
    trace_startsolid: usize = 0,
    trace_entity: usize = 0,
    trace_presence: usize = 0,
    end_faces: usize = 0,
    ground_faces: usize = 0,
    links: usize = 0,
    heap_empty: usize = 0,
    ladders: usize = 0,
    on_ground: usize = 0,
    clips: usize = 0,
    events: [14]usize = @splat(0),
    predictions: usize = 0,
    overflows: [3]usize = @splat(0),
    loops: usize = 0,
};
var stats: Stats = .{};

fn seen() bool {
    return cur_side == 1;
}

fn countEvent(ev: c_int) void {
    if (!seen()) return;
    if (ev == 0) {
        stats.events[0] += 1;
        return;
    }
    for (0..13) |i| {
        if (ev & (@as(c_int, 1) << @intCast(i)) != 0) stats.events[i + 1] += 1;
    }
}

// ---- the world ---------------------------------------------------------------

const World = struct {
    name: [:0]const u8,
    lo: [3]f32,
    hi: [3]f32,
};

fn randArea(r: Rng) c_int {
    return 1 + cast(c_int, r.uintLessThan(u32, cast(u32, w().numareas - 1)));
}

fn badArea(r: Rng) c_int {
    const bad = [_]c_int{ -1, 0, w().numareas, w().numareas + 3 };
    return bad[r.uintLessThan(usize, bad.len)];
}

fn someArea(r: Rng) c_int {
    return if (r.uintLessThan(u32, 20) == 0) badArea(r) else randArea(r);
}

fn jitter(r: Rng, range: f32) f32 {
    if (r.boolean()) return cast(f32, r.intRangeAtMost(i32, cast(i32, -range), cast(i32, range)));
    return (r.float(f32) * 2 - 1) * range;
}

/// A point near the middle of an area, or anywhere in the world
fn point(r: Rng, world: *const World) [3]f32 {
    const k = r.uintLessThan(u32, 20);
    if (k == 0) {
        var p: [3]f32 = undefined;
        for (0..3) |i| p[i] = world.lo[i] + r.float(f32) * (world.hi[i] - world.lo[i]);
        return p;
    }
    const a = w().areas[cast(usize, randArea(r))];
    if (k == 1) return a.center;
    if (k == 2) {
        // a hair above its floor, where float and double part ways
        var p = a.center;
        p[0] += jitter(r, 60);
        p[1] += jitter(r, 60);
        p[2] = a.mins[2] + r.float(f32) * 0.01;
        return p;
    }
    if (k < 5) {
        // near one of its sides (where the walls and ladders are)
        var p = a.center;
        const axis = r.uintLessThan(usize, 2);
        p[axis] = (if (r.boolean()) a.mins[axis] else a.maxs[axis]) + jitter(r, 4);
        p[2] = a.mins[2] + 24 + jitter(r, 8);
        return p;
    }
    return .{ a.center[0] + jitter(r, 72), a.center[1] + jitter(r, 72), a.center[2] + jitter(r, 40) };
}

fn unit(r: Rng) [3]f32 {
    var v: [3]f32 = .{ jitter(r, 1), jitter(r, 1), jitter(r, 1) };
    switch (r.uintLessThan(u32, 8)) {
        0 => v = .{ 0, 0, if (r.boolean()) 1 else -1 },
        1 => v = .{ if (r.boolean()) 1 else -1, 0, 0 },
        2 => v = .{ 0.001, -0.001, 0.999 },
        3 => v = .{ 0.0011, -0.0009, 1 },
        else => {},
    }
    return v;
}

fn presence(r: Rng) c_int {
    const p = [_]c_int{ c.PRESENCE_NORMAL, c.PRESENCE_NORMAL, c.PRESENCE_NORMAL, c.PRESENCE_CROUCH, c.PRESENCE_CROUCH, c.PRESENCE_NORMAL | c.PRESENCE_CROUCH, c.PRESENCE_NONE, 0 };
    return p[r.uintLessThan(usize, p.len)];
}

fn passent(r: Rng) c_int {
    return r.intRangeAtMost(c_int, -1, 23);
}

fn odd(r: Rng) f32 {
    const v = [_]f32{ 0, -0.0, 1e-30, -1e30, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), 3e38 };
    return v[r.uintLessThan(usize, v.len)];
}

/// A float now and then odd
fn num(r: Rng, range: f32) f32 {
    if (r.uintLessThan(u32, 40) == 0) return odd(r);
    return jitter(r, range);
}

// ---- logging what comes back ---------------------------------------------------

fn logTrace(label: []const u8, t: Trace) void {
    log("{s}: solid {d} frac {x} end {x} ent {d} last {d} area {d} plane {d}", .{ label, t.startsolid, bits(t.fraction), vb(t.endpos), t.ent, t.lastarea, t.area, t.planenum });
    if (!seen()) return;
    if (t.fraction < 1) stats.trace_hit += 1;
    if (t.startsolid != 0) stats.trace_startsolid += 1;
    if (t.area != 0) stats.trace_presence += 1;
}

fn faceIndex(f: [*c]c.aas_face_t) isize {
    if (f == null) return -1;
    return @divExact(@as(isize, @bitCast(@intFromPtr(f) -% @intFromPtr(w().faces))), @sizeOf(c.aas_face_t));
}

fn planeIndex(p: [*c]c.aas_plane_t) isize {
    if (p == null) return -1;
    return @divExact(@as(isize, @bitCast(@intFromPtr(p) -% @intFromPtr(w().planes))), @sizeOf(c.aas_plane_t));
}

fn heapIndex(l: LinkP) isize {
    if (l == null) return -1;
    return @divExact(@as(isize, @bitCast(@intFromPtr(l) -% @intFromPtr(w().linkheap))), @sizeOf(Link));
}

fn logList(label: []const u8, list: LinkP) void {
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    var l = list;
    var count: usize = 0;
    while (l != null and count < 10000) : (l = l.*.next_area) {
        const s = std.fmt.bufPrint(buf[n..], " {d}:{d}:{d}", .{ heapIndex(l), l.*.areanum, l.*.entnum }) catch break;
        n += s.len;
        count += 1;
    }
    log("{s}:{s} ({d})", .{ label, buf[0..n], count });
    if (seen()) stats.links += count;
}

/// The link heap and the areas' lists of entities, hashed
fn digestLinks(comptime S: type, label: []const u8) void {
    var h = std.hash.Wyhash.init(0);
    const cap: usize = cast(usize, w().linkheapsize + 1);
    var free: usize = 0;
    var l = w().freelinks;
    while (l != null and free < cap) : (l = l.*.next_ent) {
        h.update(std.mem.asBytes(&heapIndex(l)));
        free += 1;
    }
    var linked: usize = 0;
    if (w().arealinkedentities != null) {
        for (0..cast(usize, w().numareas)) |a| {
            var e = w().arealinkedentities[a];
            var n: usize = 0;
            while (e != null and n < cap) : (e = e.*.next_ent) {
                const rec = [_]isize{ cast(isize, a), heapIndex(e), e.*.entnum, e.*.areanum, heapIndex(e.*.prev_ent) };
                h.update(std.mem.sliceAsBytes(&rec));
                n += 1;
            }
            linked += n;
        }
    }
    log("{s}: {d} links free, {d} linked, numaaslinks {d}, {x}", .{ label, free, linked, S.numaaslinks.*, h.final() });
}

fn logMove(label: []const u8, ret: c_int, m: *const Move) void {
    log("{s} {d}: end {x} area {d} vel {x} presence {d} event {d} contents {x} time {x} frames {d}", .{ label, ret, vb(m.endpos), m.endarea, vb(m.velocity), m.presencetype, m.stopevent, m.endcontents, bits(m.time), m.frames });
    logTrace("  trace", m.trace);
    if (seen()) {
        stats.predictions += 1;
        if (ret == 0) stats.loops += 1 else countEvent(m.stopevent);
    }
}

// ---- the calls ---------------------------------------------------------------

var ents: [24]LinkP = @splat(null);

const stopevents = [_]c_int{ c.SE_HITGROUND, c.SE_LEAVEGROUND, c.SE_ENTERWATER, c.SE_ENTERSLIME, c.SE_ENTERLAVA, c.SE_HITGROUNDDAMAGE, c.SE_GAP, c.SE_TOUCHJUMPPAD, c.SE_TOUCHTELEPORTER, c.SE_ENTERAREA, c.SE_HITGROUNDAREA, c.SE_HITBOUNDINGBOX, c.SE_TOUCHCLUSTERPORTAL };

fn stopEvent(r: Rng) c_int {
    return switch (r.uintLessThan(u32, 4)) {
        0 => stopevents[r.uintLessThan(usize, stopevents.len)],
        1 => cast(c_int, r.int(u32) & 0x1fff),
        2 => stopevents[r.uintLessThan(usize, stopevents.len)] | stopevents[r.uintLessThan(usize, stopevents.len)],
        else => c.SE_HITGROUND | c.SE_LEAVEGROUND | c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_GAP,
    };
}

const Predict = struct {
    entnum: c_int,
    origin: [3]f32,
    presence: c_int,
    onground: c_int,
    velocity: [3]f32,
    cmdmove: [3]f32,
    cmdframes: c_int,
    maxframes: c_int,
    frametime: f32,
    stopevent: c_int,
    stoparea: c_int,
    mins: [3]f32,
    maxs: [3]f32,
    visualize: c_int,
};

fn predictArgs(r: Rng, world: *const World) Predict {
    const a = randArea(r);
    const ar = w().areas[cast(usize, a)];
    var origin = ar.center;
    if (r.uintLessThan(u32, 3) != 0) origin = point(r, world);
    origin[2] += cast(f32, r.intRangeAtMost(i32, -8, 64));
    const zs = [_]f32{ 0, 0, 300, -400, 1.5, 200 };
    var p: Predict = .{
        .entnum = passent(r),
        .origin = origin,
        .presence = if (r.uintLessThan(u32, 10) < 6) c.PRESENCE_NORMAL else if (r.uintLessThan(u32, 4) != 0) c.PRESENCE_CROUCH else presence(r),
        .onground = @intFromBool(r.boolean()),
        .velocity = if (r.uintLessThan(u32, 3) == 0) .{ 0, 0, 0 } else .{ jitter(r, 400), jitter(r, 400), jitter(r, 500) },
        .cmdmove = .{ jitter(r, 400), jitter(r, 400), zs[r.uintLessThan(usize, zs.len)] },
        .cmdframes = r.intRangeAtMost(c_int, 0, 15),
        .maxframes = r.intRangeAtMost(c_int, 0, if (r.uintLessThan(u32, 8) == 0) 60 else 20),
        .frametime = ([_]f32{ 0.1, 0.1, 0.1, 0.05, 0.2, 0.016, 0, -0.1 })[r.uintLessThan(usize, 8)],
        .stopevent = stopEvent(r),
        .stoparea = if (r.boolean()) a else someArea(r),
        .mins = undefined,
        .maxs = undefined,
        .visualize = @intFromBool(r.uintLessThan(u32, 10) == 0),
    };
    if (r.uintLessThan(u32, 10) == 0) p.cmdmove = .{ 0, 0, 0 };
    const box_at = point(r, world);
    for (0..3) |i| {
        p.mins[i] = box_at[i] - cast(f32, r.intRangeAtMost(i32, 4, 40));
        p.maxs[i] = box_at[i] + cast(f32, r.intRangeAtMost(i32, 4, 40));
    }
    return p;
}

fn box(r: Rng, world: *const World, mins: *[3]f32, maxs: *[3]f32) void {
    const p = point(r, world);
    const big = r.uintLessThan(u32, 15) == 0;
    for (0..3) |i| {
        const lo: f32 = if (big) world.hi[i] - world.lo[i] else cast(f32, r.intRangeAtMost(i32, 0, 64));
        const hi: f32 = if (big) world.hi[i] - world.lo[i] else cast(f32, r.intRangeAtMost(i32, 0, 64));
        mins[i] = p[i] - lo;
        maxs[i] = p[i] + hi;
    }
}

fn op(comptime S: type, r: Rng, world: *const World) void {
    const k = r.uintLessThan(u32, 1000);
    if (k < 60) {
        var p = point(r, world);
        const a = S.pointAreaNum(&p);
        log("area {x}: {d}", .{ vb(p), a });
        if (seen()) {
            if (a == 0) stats.in_solid += 1 else stats.in_area += 1;
        }
    } else if (k < 80) {
        var p = point(r, world);
        log("presence {x}: {d} area {d}: {d}", .{ vb(p), S.pointPresence(&p), 0, 0 });
        const a = someArea(r);
        log("area presence {d}: {d} cluster {d}", .{ a, S.areaPresence(a), S.areaCluster(a) });
    } else if (k < 95) {
        var p = point(r, world);
        w().initialized = @intFromBool(r.uintLessThan(u32, 10) != 0);
        log("reach index {x}: {d}, all {d}", .{ vb(p), S.pointReachIndex(&p), S.pointReachIndex(null) });
        w().initialized = c.qtrue;
    } else if (k < 110) {
        var n = unit(r);
        var mins: [3]f32 = .{ jitter(r, 20), jitter(r, 20), jitter(r, 30) };
        var maxs: [3]f32 = .{ jitter(r, 20), jitter(r, 20), jitter(r, 30) };
        const side = r.intRangeAtMost(c_int, 0, 2);
        log("box dist {x} {x} {x} {d}: {x}", .{ vb(n), vb(mins), vb(maxs), side, bits(S.boxDist(&n, &mins, &maxs, side)) });
    } else if (k < 260) {
        // a box trace, and the face it ended in
        var start = point(r, world);
        const dir = unit(r);
        const len: f32 = if (r.uintLessThan(u32, 10) == 0) 0 else cast(f32, r.intRangeAtMost(i32, 1, 700));
        var end: [3]f32 = .{ start[0] + dir[0] * len, start[1] + dir[1] * len, start[2] + dir[2] * len };
        if (r.uintLessThan(u32, 3) == 0) end = point(r, world);
        const pres = presence(r);
        const pe = passent(r);
        var t = S.traceBox(&start, &end, pres, pe);
        log("trace {x} {x} {d} {d}", .{ vb(start), vb(end), pres, pe });
        logTrace("  =", t);
        const f = S.traceEndFace(&t);
        log("  end face {d}", .{faceIndex(f)});
        if (seen()) {
            if (f != null) stats.end_faces += 1;
            if (t.ent != 0) stats.trace_entity += 1;
        }
    } else if (k < 320) {
        var start = point(r, world);
        var end = point(r, world);
        var areas: [64]c_int = junk([64]c_int);
        var points: [64]c.vec3_t = junk([64]c.vec3_t);
        const maxareas = r.intRangeAtMost(c_int, 0, 40);
        const with_points = r.boolean();
        const n = S.traceAreas(&start, &end, &areas, if (with_points) &points else null, maxareas);
        log("trace areas {x} {x} {d} {}: {d} first {d}", .{ vb(start), vb(end), maxareas, with_points, n, areas[0] });
        for (0..cast(usize, n)) |i| {
            if (with_points) log("  {d} {x}", .{ areas[i], vb(points[i]) }) else log("  {d}", .{areas[i]});
        }
    } else if (k < 360) {
        const fnum = r.uintLessThan(u32, cast(u32, w().numfaces));
        const f: *c.aas_face_t = &w().faces[0..cast(usize, w().numfaces)][fnum];
        var pnormal: [3]f32 = if (r.boolean()) w().planes[cast(usize, f.planenum)].normal else unit(r);
        var p = point(r, world);
        if (r.boolean() and 0 < f.numedges) {
            const e = w().edges[cast(usize, @abs(w().edgeindex[cast(usize, f.firstedge)]))];
            p = w().vertexes[cast(usize, e.v[0])];
            for (&p) |*x| x.* += jitter(r, 40);
        }
        const eps = ([_]f32{ 0, 0.01, 0.1, 1, -0.5 })[r.uintLessThan(usize, 5)];
        if (seen() and S.pointInsideFace(cast(c_int, fnum), &p, eps) != 0) stats.inside += 1;
        log("inside face {d} {x} {x} {x}: {d} {d}", .{ fnum, vb(pnormal), vb(p), bits(eps), S.insideFace(f, &pnormal, &p, eps), S.pointInsideFace(cast(c_int, fnum), &p, eps) });
    } else if (k < 400) {
        const a = randArea(r);
        var p = point(r, world);
        if (r.boolean()) {
            const ar = w().areas[cast(usize, a)];
            p = .{ ar.center[0] + jitter(r, 60), ar.center[1] + jitter(r, 60), ar.mins[2] };
        }
        const f = S.groundFace(a, &p);
        log("ground face {d} {x}: {d}", .{ a, vb(p), faceIndex(f) });
        if (seen() and f != null) stats.ground_faces += 1;
    } else if (k < 410) {
        const fnum: c_int = cast(c_int, r.uintLessThan(u32, cast(u32, w().numfaces)));
        var n = junk([3]f32);
        var d = junk(f32);
        S.facePlane(fnum, &n, &d);
        log("face plane {d}: {x} {x}", .{ fnum, vb(n), bits(d) });
    } else if (k < 430) {
        var mins: [3]f32 = undefined;
        var maxs: [3]f32 = undefined;
        box(r, world, &mins, &maxs);
        const pn: c_int = cast(c_int, r.uintLessThan(u32, cast(u32, w().numplanes)));
        const p = S.planeFromNum(pn);
        log("plane {d}: {d} side {d}", .{ pn, planeIndex(p), S.boxOnPlaneSide2(&mins, &maxs, p) });
    } else if (k < 440) {
        const t = ([_]c_int{ c.PRESENCE_NORMAL, c.PRESENCE_CROUCH, 0, 1, 3, 6 })[r.uintLessThan(usize, 6)];
        var mins = junk([3]f32);
        var maxs = junk([3]f32);
        S.presenceBox(t, &mins, &maxs);
        log("presence box {d}: {x} {x}", .{ t, vb(mins), vb(maxs) });
    } else if (k < 470) {
        // an entity linked (again) into the areas it touches
        const e = r.uintLessThan(usize, ents.len);
        if (ents[e] != null) S.unlink(ents[e]);
        var mins: [3]f32 = undefined;
        var maxs: [3]f32 = undefined;
        box(r, world, &mins, &maxs);
        if (r.boolean()) {
            const pres = presence(r);
            ents[e] = S.linkClientBBox(&mins, &maxs, cast(c_int, e), pres);
            logList("link client", ents[e]);
        } else {
            ents[e] = S.linkEntity(&mins, &maxs, cast(c_int, e));
            logList("link", ents[e]);
        }
        if (seen() and w().freelinks == null) stats.heap_empty += 1;
    } else if (k < 480) {
        const e = r.uintLessThan(usize, ents.len);
        S.unlink(ents[e]);
        ents[e] = null;
        log("unlink {d}: {d} free", .{ e, S.numaaslinks.* });
    } else if (k < 495) {
        var mins: [3]f32 = undefined;
        var maxs: [3]f32 = undefined;
        box(r, world, &mins, &maxs);
        var areas = junk([64]c_int);
        const max = r.intRangeAtMost(c_int, 0, 40);
        const n = S.bboxAreas(&mins, &maxs, &areas, max);
        log("bbox areas {x} {x} {d}: {d}", .{ vb(mins), vb(maxs), max, n });
        for (areas[0..cast(usize, n)]) |a| log("  {d}", .{a});
    } else if (k < 500) {
        const l = S.allocLink();
        log("alloc link: {d} ({d})", .{ heapIndex(l), S.numaaslinks.* });
        if (l != null) S.deallocLink(l);
    } else if (k < 510) {
        const a = someArea(r);
        var info = junk(c.aas_areainfo_t);
        const n = S.areaInfo(a, if (r.uintLessThan(u32, 10) == 0) null else &info);
        log("area info {d}: {d}", .{ a, n });
        if (n != 0) log("  {d} {x} {x} {d} {x} {x} {x}", .{ info.cluster, info.contents, info.flags, info.presencetype, vb(info.mins), vb(info.maxs), vb(info.center) });
    } else if (k < 525) {
        const a = randArea(r);
        var start = point(r, world);
        var end = point(r, world);
        var t = junk(Trace);
        const pres = presence(r);
        const pe = passent(r);
        const hit = S.areaEntityCollision(a, &start, &end, pres, pe, &t);
        log("entity collision {d} {x} {x} {d} {d}: {d}", .{ a, vb(start), vb(end), pres, pe, hit });
        if (hit != 0) log("  {d} {d} {x} {d} {d}", .{ t.startsolid, t.ent, vb(t.endpos), t.area, t.planenum });
    } else if (k < 530) {
        // the link heap set up again, everything unlinked first
        for (&ents) |*e| {
            S.unlink(e.*);
            e.* = null;
        }
        S.initLinkHeap();
        digestLinks(S, "heap again");
    } else if (k < 540) {
        // calls with no AAS loaded
        w().loaded = c.qfalse;
        var p = point(r, world);
        var q = point(r, world);
        var areas = junk([4]c_int);
        const t = S.traceBox(&p, &q, c.PRESENCE_NORMAL, -1);
        logTrace("not loaded", t);
        log("  {d} {d} {d} {d} {d} {d}", .{ S.pointAreaNum(&p), S.traceAreas(&p, &q, &areas, null, 4), areas[0], S.pointPresence(&p), S.areaPresence(1), planeIndex(S.planeFromNum(0)) });
        log("  {d} {d} {d}", .{ heapIndex(S.linkEntity(&p, &q, 3)), S.insideFace(&w().faces[0..1][0], &p, &q, 0), S.pointInsideFace(0, &p, 0) });
        S.initLinked();
        w().loaded = c.qtrue;
    } else if (k < 550) {
        var p = point(r, world);
        var mins: [3]f32 = .{ -15, -15, -24 };
        var maxs: [3]f32 = .{ 15, 15, 32 };
        const ret = S.dropToFloor(&p, if (r.uintLessThan(u32, 5) == 0) null else &mins, if (r.uintLessThan(u32, 5) == 0) null else &maxs);
        log("drop to floor: {d} {x}", .{ ret, vb(p) });
    } else if (k < 600) {
        var p = point(r, world);
        const ret = S.againstLadder(&p);
        log("against ladder {x}: {d}", .{ vb(p), ret });
        if (seen() and ret != 0) stats.ladders += 1;
    } else if (k < 640) {
        var p = point(r, world);
        const pres = presence(r);
        const pe = passent(r);
        const ret = S.onGround(&p, pres, pe);
        log("on ground {x} {d} {d}: {d}", .{ vb(p), pres, pe, ret });
        if (seen() and ret != 0) stats.on_ground += 1;
    } else if (k < 650) {
        var p = point(r, world);
        log("swimming {x}: {d}", .{ vb(p), S.swimming(&p) });
    } else if (k < 660) {
        const choices = [_][3]f32{ .{ 0, -1, 0 }, .{ 0, -2, 0 }, .{ -0.0, -1, -0.0 }, .{ 0, -1, 0.0001 } };
        var angles: [3]f32 = if (r.boolean()) choices[r.uintLessThan(usize, choices.len)] else .{ jitter(r, 360), jitter(r, 360), jitter(r, 360) };
        var dir = junk([3]f32);
        S.setMovedir(&angles, &dir);
        log("movedir {x}: {x}", .{ vb(angles), vb(dir) });
    } else if (k < 690) {
        var reach = std.mem.zeroes(c.aas_reachability_t);
        reach.start = point(r, world);
        reach.end = if (r.uintLessThan(u32, 10) == 0) reach.start else point(r, world);
        var runstart = junk([3]f32);
        S.jumpReachRunStart(&reach, &runstart);
        log("run start {x} {x}: {x}", .{ vb(reach.start), vb(reach.end), vb(runstart) });
    } else if (k < 700) {
        var p = point(r, world);
        const dmg = num(r, 200);
        log("weapon jump {x} {x}: {x} {x} {x}", .{ vb(p), bits(dmg), bits(S.weaponJump(&p, dmg)), bits(S.rocketJump(&p)), bits(S.bfgJump(&p)) });
    } else if (k < 720) {
        var vel: [3]f32 = .{ num(r, 400), num(r, 400), num(r, 400) };
        var wish = unit(r);
        const ft = num(r, 0.2);
        const ws = num(r, 400);
        const acc = num(r, 10);
        S.accelerate(&vel, ft, &wish, ws, acc);
        log("accelerate {x} {x} {x} {x}: {x}", .{ vb(wish), bits(ft), bits(ws), bits(acc), vb(vel) });
        var fv: [3]f32 = .{ num(r, 400), num(r, 400), num(r, 400) };
        const fr = num(r, 6);
        const ss = num(r, 100);
        S.applyFriction(&fv, fr, ss, ft);
        log("friction {x} {x}: {x}", .{ bits(fr), bits(ss), vb(fv) });
        var a1 = point(r, world);
        var a2 = point(r, world);
        var a3 = vel;
        var a4 = wish;
        S.airControl(&a1, &a2, &a3, &a4);
        log("air control: {x} {x}", .{ vb(a3), vb(a4) });
    } else if (k < 740) {
        var start = point(r, world);
        var end = point(r, world);
        var mins: [3]f32 = undefined;
        var maxs: [3]f32 = undefined;
        box(r, world, &mins, &maxs);
        if (r.boolean()) {
            // a box on the line
            for (0..3) |i| {
                const m = (start[i] + end[i]) / 2;
                mins[i] = m - 10;
                maxs[i] = m + 10;
            }
        }
        if (r.uintLessThan(u32, 20) == 0) end = start;
        var t = junk(Trace);
        const pres = presence(r);
        const ret = S.clipToBBox(&t, &start, &end, pres, &mins, &maxs);
        log("clip {x} {x} {x} {x} {d}: {d} {x} {x}", .{ vb(start), vb(end), vb(mins), vb(maxs), pres, ret, bits(t.fraction), vb(t.endpos) });
        if (ret != 0) log("  {d} {d} {d} {d} {d}", .{ t.startsolid, t.ent, t.planenum, t.area, t.lastarea });
        if (seen() and ret != 0) stats.clips += 1;
    } else if (k < 960) {
        // movement prediction
        var p = predictArgs(r, world);
        var m = junk(Move);
        const which = r.uintLessThan(u32, 10);
        log("predict {d} {d} {x} {d} {d} {x} {x} {d} {d} {x} {x} {d} {x} {x} {d}", .{ which, p.entnum, vb(p.origin), p.presence, p.onground, vb(p.velocity), vb(p.cmdmove), p.cmdframes, p.maxframes, bits(p.frametime), p.stopevent, p.stoparea, vb(p.mins), vb(p.maxs), p.visualize });
        const ret = if (which < 6)
            S.predict(&m, p.entnum, &p.origin, p.presence, p.onground, &p.velocity, &p.cmdmove, p.cmdframes, p.maxframes, p.frametime, p.stopevent, p.stoparea, p.visualize)
        else if (which < 8)
            S.prediction(&m, p.entnum, &p.origin, p.presence, p.onground, &p.velocity, &p.cmdmove, p.cmdframes, p.maxframes, p.frametime, p.stopevent, p.stoparea, &p.mins, &p.maxs, p.visualize)
        else
            S.hitBBox(&m, p.entnum, &p.origin, p.presence, p.onground, &p.velocity, &p.cmdmove, p.cmdframes, p.maxframes, p.frametime, &p.mins, &p.maxs, p.visualize);
        logMove("  =", ret, &m);
    } else if (k < 970) {
        var p = point(r, world);
        var dir = unit(r);
        S.testPrediction(passent(r), &p, &dir);
        log("test prediction: {x}", .{vb(dir)});
    } else if (k < 990) {
        var start = point(r, world);
        var end = point(r, world);
        const zvel = if (r.uintLessThan(u32, 3) == 0) num(r, 400) else S.settings.phys_jumpvel;
        var vel = junk(f32);
        const ret = S.horizontalVelocity(zvel, &start, &end, &vel);
        log("horizontal velocity {x} {x} {x}: {d} {x}", .{ bits(zvel), vb(start), vb(end), ret, bits(vel) });
    } else {
        digestLinks(S, "links");
    }
}

// ---- a run ---------------------------------------------------------------------

/// Physics settings and the link heap's size for a pair of runs
fn settle(r: Rng) void {
    u_clear_libvars();
    const links = [_]f32{ 6144, 6144, 64, 16, 8, 2, 1, 0, -5 };
    u_set_libvar("max_aaslinks", links[r.uintLessThan(usize, links.len)]);
    if (r.boolean()) return;
    u_set_libvar("phys_gravity", cast(f32, r.intRangeAtMost(i32, 300, 1200)));
    u_set_libvar("phys_friction", r.float(f32) * 10);
    u_set_libvar("phys_waterfriction", r.float(f32) * 3);
    u_set_libvar("phys_stopspeed", cast(f32, r.intRangeAtMost(i32, 0, 200)));
    u_set_libvar("phys_maxsteepness", 0.4 + r.float(f32) * 0.5);
    u_set_libvar("phys_maxstep", cast(f32, r.intRangeAtMost(i32, 8, 30)));
    u_set_libvar("phys_jumpvel", cast(f32, r.intRangeAtMost(i32, 150, 400)));
    u_set_libvar("phys_maxbarrier", cast(f32, r.intRangeAtMost(i32, 20, 60)));
    u_set_libvar("phys_maxwalkvelocity", cast(f32, r.intRangeAtMost(i32, 100, 400)));
    u_set_libvar("phys_maxcrouchvelocity", cast(f32, r.intRangeAtMost(i32, 50, 200)));
    u_set_libvar("phys_maxswimvelocity", cast(f32, r.intRangeAtMost(i32, 50, 300)));
    u_set_libvar("phys_walkaccelerate", cast(f32, r.intRangeAtMost(i32, 1, 20)));
    u_set_libvar("phys_airaccelerate", r.float(f32) * 3);
    u_set_libvar("phys_swimaccelerate", cast(f32, r.intRangeAtMost(i32, 1, 10)));
    u_set_libvar("phys_maxvelocity", cast(f32, r.intRangeAtMost(i32, 200, 500)));
}

fn run(comptime S: type, side: c_int, world: *const World, seed: u64, ops: usize) ![]u8 {
    u_log_clear();
    u_side(side);
    cur_side = side;
    u_developer(0);
    const blocks = u_blocks();
    w().linkheap = null;
    w().linkheapsize = 0;
    w().freelinks = null;
    w().arealinkedentities = null;
    w().loaded = c.qtrue;
    w().initialized = c.qtrue;
    S.numaaslinks.* = 0;
    S.settings.* = std.mem.zeroes(c.aas_settings_t);
    S.initSettings();
    log("settings {x}", .{std.hash.Wyhash.hash(0, std.mem.asBytes(S.settings))});
    S.initLinkHeap();
    S.initLinked();
    digestLinks(S, "heap");
    ents = @splat(null);
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    for (0..ops) |i| {
        if (i % 97 == 0) u_developer(@intFromBool(r.uintLessThan(u32, 3) == 0));
        op(S, r, world);
    }
    for (&ents) |*e| {
        S.unlink(e.*);
        e.* = null;
    }
    digestLinks(S, "end");
    S.freeLinked();
    S.freeLinkHeap();
    if (u_blocks() != blocks) log("LEFT {d} blocks", .{u_blocks() - blocks});
    if (seen()) {
        for ([_][]const u8{ "AAS_TraceBoundingBox: stack overflow", "AAS_TraceAreas: stack overflow", "AAS_LinkEntity: stack overflow" }, 0..) |m, i|
            stats.overflows[i] += std.mem.count(u8, logText(), m);
    }
    return gpa.dupe(u8, logText());
}

fn same(name: []const u8, a: []const u8, b: []const u8) !void {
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

fn runBoth(world: *const World, seed: u64, ops: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    settle(r);
    u_stub_salt(r.int(u32));
    const run_seed = r.int(u64);
    const a = try run(C, 0, world, run_seed, ops);
    defer gpa.free(a);
    const b = try run(Z, 1, world, run_seed, ops);
    defer gpa.free(b);
    try same(world.name, a, b);
}

fn bounds(name: [:0]const u8) World {
    var lo: [3]f32 = .{ 1e9, 1e9, 1e9 };
    var hi: [3]f32 = .{ -1e9, -1e9, -1e9 };
    for (w().areas[1..cast(usize, w().numareas)]) |a| {
        for (0..3) |i| {
            lo[i] = @min(lo[i], a.mins[i]);
            hi[i] = @max(hi[i], a.maxs[i]);
        }
    }
    return .{ .name = name, .lo = lo, .hi = hi };
}

fn report(what: []const u8, n: usize) void {
    const s = stats;
    std.debug.print("{s}: {d} the same; {d} points in areas, {d} in solid; traces {d} hit ({d} start solid, {d} entities, {d} other presence), {d} end faces, {d} ground faces, {d} inside faces; {d} links ({d} with the heap empty); {d} ladders, {d} on ground, {d} clips; {d} predictions ({d} looped out), stack overflows {d} {d} {d}, stops", .{ what, n, s.in_area, s.in_solid, s.trace_hit, s.trace_startsolid, s.trace_entity, s.trace_presence, s.end_faces, s.ground_faces, s.inside, s.links, s.heap_empty, s.ladders, s.on_ground, s.clips, s.predictions, s.loops, s.overflows[0], s.overflows[1], s.overflows[2] });
    for (s.events) |e| std.debug.print(" {d}", .{e});
    std.debug.print("\n", .{});
}

// ---- the maps ----------------------------------------------------------------

fn loadMap(dir: []const u8, file: []const u8) !?World {
    var pbuf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ dir, file }, 0);
    const f = std.c.fopen(path, "rb") orelse return error.CantOpen;
    defer _ = std.c.fclose(f);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        try data.appendSlice(gpa, chunk[0..n]);
    }
    const name = try gpa.dupeSentinel(u8, file[0 .. file.len - 4], 0);
    errdefer gpa.free(name);
    var nbuf: [256]u8 = undefined;
    const qpath = try std.fmt.bufPrintSentinel(&nbuf, "maps/{s}.aas", .{name}, 0);
    u_file_set(qpath, data.items.ptr, cast(c_int, data.items.len));
    var header: c.aas_header_t = undefined;
    @memcpy(std.mem.asBytes(&header), data.items[0..@sizeOf(c.aas_header_t)]);
    if (header.version == c.AASVERSION) AAS_DData(@as([*]u8, @ptrCast(&header)) + 8, @sizeOf(c.aas_header_t) - 8);
    u_set_checksum(header.bspchecksum);
    u_log_quiet(1);
    defer u_log_quiet(0);
    const err = AAS_LoadAASFile(qpath);
    u_file_remove(qpath);
    if (err != 0) {
        std.debug.print("{s}: not loaded ({d})\n", .{ file, err });
        gpa.free(name);
        return null;
    }
    w().loaded = c.qtrue;
    return bounds(name);
}

test "sampling and movement on the maps" {
    const dir = std.c.getenv("BOT_MOVE_MAPS") orelse return error.SkipZigTest;
    u_start();
    stats = .{};
    const only = std.c.getenv("BOT_MOVE_ONLY");
    const runs = envNum("BOT_MOVE_RUNS", 4);
    const ops = envNum("BOT_MOVE_OPS", 2000);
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
        var world = (try loadMap(std.mem.span(dir), n)) orelse continue;
        defer {
            gpa.free(world.name);
            u_log_quiet(1);
            AAS_DumpAASData();
            u_log_quiet(0);
        }
        for (0..runs) |i| try runBoth(&world, std.hash.Wyhash.hash(i, world.name), ops);
        done += 1;
    }
    report("maps", done);
}

// ---- made-up worlds -------------------------------------------------------------
// A grid of rooms 128 units wide: floors at different heights, some with a
// ceiling (some so low only crouching fits), some cells solid; walls between
// the rooms (some with ladders) as faces with edges; liquids, jump pads,
// teleporters; clusters of blocks of rooms with portals between them.  The
// BSP splits along the grid's lines and then at each room's floor and ceiling.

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
        p.type = cast(c_int, axis);
        try self.list.append(gpa, p);
        var q = p;
        q.normal[axis] = -1;
        q.dist = -dist;
        try self.list.append(gpa, q);
        const n: c_int = cast(c_int, self.list.items.len - 2);
        try self.map.put(gpa, key, n);
        return n;
    }
};

const Cell = struct {
    solid: bool,
    floor: f32,
    /// the ceiling (0: none)
    top: f32,
    area: c_int,
};

const Geometry = struct {
    faces: std.ArrayList(c.aas_face_t) = .empty,
    edges: std.ArrayList(c.aas_edge_t) = .empty,
    edgeindex: std.ArrayList(c.aas_edgeindex_t) = .empty,
    vertexes: std.ArrayList(c.aas_vertex_t) = .empty,

    /// A face of 4 corners in the order its plane's normal wants
    fn face(self: *Geometry, r: Rng, planenum: c_int, flags: c_int, corners: [4][3]f32, front: c_int, back: c_int) !c_int {
        var f = std.mem.zeroes(c.aas_face_t);
        f.planenum = planenum;
        f.faceflags = flags;
        f.numedges = 4;
        f.firstedge = cast(c_int, self.edgeindex.items.len);
        f.frontarea = front;
        f.backarea = back;
        const v0: c_int = cast(c_int, self.vertexes.items.len);
        for (corners) |p| try self.vertexes.append(gpa, p);
        for (0..4) |k| {
            const a = v0 + cast(c_int, k);
            const b = v0 + cast(c_int, (k + 1) % 4);
            const e: c_int = cast(c_int, self.edges.items.len);
            // stored backwards now and then, with the minus of its number
            if (r.boolean()) {
                try self.edges.append(gpa, .{ .v = .{ a, b } });
                try self.edgeindex.append(gpa, e);
            } else {
                try self.edges.append(gpa, .{ .v = .{ b, a } });
                try self.edgeindex.append(gpa, -e);
            }
        }
        const n: c_int = cast(c_int, self.faces.items.len);
        try self.faces.append(gpa, f);
        return n;
    }
};

fn synthWorld(r: Rng, name: [:0]const u8) !World {
    // now and then a long strip of rooms split one at a time, a tree deeper
    // than the stacks of the traces and links
    const strip = r.uintLessThan(u32, 8) == 0;
    const gx = if (strip) r.intRangeAtMost(usize, 140, 220) else r.intRangeAtMost(usize, 3, 14);
    const gy = if (strip) 1 else r.intRangeAtMost(usize, 3, 14);
    const cells = try gpa.alloc(Cell, gx * gy);
    defer gpa.free(cells);
    var numareas: c_int = 1;
    const floors = [_]f32{ 0, 0, 16, 32, 48, 64, 112 };
    const heights = [_]f32{ 48, 72, 128, 200 };
    for (cells) |*cl| {
        cl.solid = r.uintLessThan(u32, 9) == 0;
        cl.floor = floors[r.uintLessThan(usize, floors.len)];
        cl.top = if (r.uintLessThan(u32, 3) == 0) 0 else cl.floor + heights[r.uintLessThan(usize, heights.len)];
        cl.area = 0;
        if (!cl.solid) {
            cl.area = numareas;
            numareas += 1;
        }
    }
    // a world with no room: one
    if (numareas == 1) {
        cells[0].solid = false;
        cells[0].area = 1;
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
    try geo.faces.append(gpa, std.mem.zeroes(c.aas_face_t));
    try geo.edges.append(gpa, std.mem.zeroes(c.aas_edge_t));
    try geo.vertexes.append(gpa, .{ 0, 0, 0 });

    const n_areas: usize = cast(usize, numareas);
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

    // the rooms: their floors and ceilings
    for (0..gy) |j| for (0..gx) |i| {
        const cl = at(cells, gx, i, j);
        if (cl.solid) continue;
        const a: usize = cast(usize, cl.area);
        const x0 = cast(f32, i) * CELL;
        const y0 = cast(f32, j) * CELL;
        const x1 = x0 + CELL;
        const y1 = y0 + CELL;
        const h = cl.floor;
        const top = if (cl.top != 0) cl.top else h + 128;
        areas[a] = .{
            .areanum = cast(c_int, a),
            .mins = .{ x0, y0, h },
            .maxs = .{ x1, y1, top },
            .center = .{ x0 + CELL / 2, y0 + CELL / 2, h + @min(24, (top - h) / 2) },
        };
        const fp = try planes.get(2, h);
        const ground = if (r.uintLessThan(u32, 10) == 0)
            try geo.face(r, fp ^ 1, c.FACE_GROUND, .{ .{ x0, y0, h }, .{ x1, y0, h }, .{ x1, y1, h }, .{ x0, y1, h } }, cast(c_int, a), 0)
        else
            try geo.face(r, fp, c.FACE_GROUND, .{ .{ x0, y0, h }, .{ x0, y1, h }, .{ x1, y1, h }, .{ x1, y0, h } }, cast(c_int, a), 0);
        try lists[a].append(gpa, ground);
        if (cl.top != 0) {
            const tp = try planes.get(2, cl.top);
            const ceil = try geo.face(r, tp ^ 1, c.FACE_SOLID, .{ .{ x0, y0, top }, .{ x1, y0, top }, .{ x1, y1, top }, .{ x0, y1, top } }, cast(c_int, a), 0);
            try lists[a].append(gpa, ceil);
        }
        const s = &settings[a];
        s.presencetype = if (cl.top != 0 and cl.top - h <= 56) c.PRESENCE_CROUCH else if (r.uintLessThan(u32, 20) == 0) c.PRESENCE_NORMAL else c.PRESENCE_NORMAL | c.PRESENCE_CROUCH;
        const k = r.uintLessThan(u32, 50);
        s.contents = if (k < 4) c.AREACONTENTS_WATER else if (k < 6) c.AREACONTENTS_LAVA else if (k < 8) c.AREACONTENTS_SLIME else if (k < 11) c.AREACONTENTS_JUMPPAD else if (k < 13) c.AREACONTENTS_TELEPORTER else if (k < 14) c.AREACONTENTS_DONOTENTER else 0;
        if (s.contents & c.AREACONTENTS_WATER != 0) s.areaflags |= c.AREA_LIQUID;
        if (r.uintLessThan(u32, 5) != 0) s.areaflags |= c.AREA_GROUNDED;
    };
    // the walls between the rooms, and between rooms and solid
    for (0..gy) |j| for (0..gx) |i| for (0..2) |axis| {
        const ni = if (axis == 0) i + 1 else i;
        const nj = if (axis == 1) j + 1 else j;
        if (gx <= ni or gy <= nj) continue;
        const back = at(cells, gx, i, j);
        const front = at(cells, gx, ni, nj);
        if (back.solid and front.solid) continue;
        var zlo: f32 = 1e9;
        var zhi: f32 = -1e9;
        for ([_]*Cell{ back, front }) |cl| {
            if (cl.solid) continue;
            zlo = @min(zlo, cl.floor);
            zhi = @max(zhi, if (cl.top != 0) cl.top else cl.floor + 128);
        }
        const b = cast(f32, if (axis == 0) ni else nj) * CELL;
        const lo = cast(f32, if (axis == 0) j else i) * CELL;
        const hi = lo + CELL;
        const corners: [4][3]f32 = if (axis == 0)
            .{ .{ b, lo, zlo }, .{ b, lo, zhi }, .{ b, hi, zhi }, .{ b, hi, zlo } }
        else
            .{ .{ lo, b, zlo }, .{ hi, b, zlo }, .{ hi, b, zhi }, .{ lo, b, zhi } };
        var flags: c_int = if (back.solid or front.solid) c.FACE_SOLID else 0;
        if (r.uintLessThan(u32, 6) == 0) flags |= c.FACE_LADDER;
        const f = try geo.face(r, try planes.get(axis, b), flags, corners, front.area, back.area);
        if (!front.solid) {
            try lists[cast(usize, front.area)].append(gpa, f);
            if (flags & c.FACE_LADDER != 0) settings[cast(usize, front.area)].areaflags |= c.AREA_LADDER;
        }
        if (!back.solid) {
            try lists[cast(usize, back.area)].append(gpa, -f);
            if (flags & c.FACE_LADDER != 0) settings[cast(usize, back.area)].areaflags |= c.AREA_LADDER;
        }
    };
    var faceindex: std.ArrayList(c.aas_faceindex_t) = .empty;
    for (1..n_areas) |a| {
        areas[a].firstface = cast(c_int, faceindex.items.len);
        areas[a].numfaces = cast(c_int, lists[a].items.len);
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
        strip: bool,
        fn node(self: @This(), planenum: c_int, front: c_int, back: c_int) !c_int {
            const n: c_int = cast(c_int, self.nodes.items.len);
            try self.nodes.append(gpa, .{ .planenum = planenum, .children = .{ front, back } });
            return n;
        }
        fn build(self: @This(), x0: usize, x1: usize, y0: usize, y1: usize) !c_int {
            if (x1 - x0 == 1 and y1 - y0 == 1) {
                const cl = self.cells[y0 * self.gx + x0];
                if (cl.solid) return 0;
                const n: c_int = cast(c_int, self.nodes.items.len);
                try self.nodes.append(gpa, undefined);
                var above: c_int = -cl.area;
                if (cl.top != 0) above = try self.node(try self.planes.get(2, cl.top), 0, -cl.area);
                self.nodes.items[cast(usize, n)] = .{ .planenum = try self.planes.get(2, cl.floor), .children = .{ above, 0 } };
                return n;
            }
            const n: c_int = cast(c_int, self.nodes.items.len);
            try self.nodes.append(gpa, undefined);
            var nd = std.mem.zeroes(c.aas_node_t);
            if (y1 - y0 <= x1 - x0) {
                const mid = if (self.strip) x1 - 1 else (x0 + x1) / 2;
                nd.planenum = try self.planes.get(0, cast(f32, mid) * CELL);
                nd.children[0] = try self.build(mid, x1, y0, y1);
                nd.children[1] = try self.build(x0, mid, y0, y1);
            } else {
                const mid = (y0 + y1) / 2;
                nd.planenum = try self.planes.get(1, cast(f32, mid) * CELL);
                nd.children[0] = try self.build(x0, x1, mid, y1);
                nd.children[1] = try self.build(x0, x1, y0, mid);
            }
            self.nodes.items[cast(usize, n)] = nd;
            return n;
        }
    };
    _ = try (Bsp{ .nodes = &nodes, .planes = &planes, .cells = cells, .gx = gx, .strip = strip }).build(0, gx, 0, gy);

    // clusters of blocks of rooms, portals on their borders
    const bx = r.intRangeAtMost(usize, 2, 5);
    const by = r.intRangeAtMost(usize, 2, 5);
    const nbx = (gx + bx - 1) / bx;
    const nby = (gy + by - 1) / by;
    const numclusters = nbx * nby + 1;
    var portals: std.ArrayList(c.aas_portal_t) = .empty;
    try portals.append(gpa, std.mem.zeroes(c.aas_portal_t));
    for (0..gy) |j| for (0..gx) |i| {
        const cl = at(cells, gx, i, j);
        if (cl.solid) continue;
        const s = &settings[cast(usize, cl.area)];
        s.cluster = cast(c_int, 1 + (j / by) * nbx + i / bx);
        s.numreachableareas = if (r.uintLessThan(u32, 5) == 0) 0 else r.intRangeAtMost(c_int, 1, 3);
        // a portal to the next block over
        if (i + 1 < gx and (i + 1) % bx == 0 and r.uintLessThan(u32, 3) == 0) {
            const other: c_int = cast(c_int, 1 + (j / by) * nbx + (i + 1) / bx);
            try portals.append(gpa, .{ .areanum = cl.area, .frontcluster = s.cluster, .backcluster = other, .clusterareanum = .{ 0, 0 } });
            s.cluster = -cast(c_int, portals.items.len - 1);
            s.contents |= c.AREACONTENTS_CLUSTERPORTAL;
        }
    };
    const clusters = try gpa.alloc(c.aas_cluster_t, numclusters);
    @memset(std.mem.sliceAsBytes(clusters), 0);
    for (1..numclusters) |cn| {
        const cc: c_int = cast(c_int, cn);
        var next: c_int = 0;
        for ([_]bool{ true, false }) |with_reach| {
            for (1..n_areas) |a| {
                const s = &settings[a];
                if ((s.numreachableareas != 0) != with_reach) continue;
                if (s.cluster == cc) {
                    s.clusterareanum = next;
                    next += 1;
                } else if (s.cluster < 0) {
                    const p = &portals.items[cast(usize, -s.cluster)];
                    for (0..2) |side| {
                        if ((if (side == 0) p.frontcluster else p.backcluster) == cc) {
                            p.clusterareanum[side] = next;
                            next += 1;
                        }
                    }
                }
            }
            if (with_reach) clusters[cn].numreachabilityareas = next;
        }
        clusters[cn].numareas = next;
    }

    const sy: Synth = .{
        .areas = areas,
        .settings = settings,
        .nodes = try nodes.toOwnedSlice(gpa),
        .planes = try planes.list.toOwnedSlice(gpa),
        .portals = try portals.toOwnedSlice(gpa),
        .clusters = clusters,
        .faces = try geo.faces.toOwnedSlice(gpa),
        .faceindex = try faceindex.toOwnedSlice(gpa),
        .edges = try geo.edges.toOwnedSlice(gpa),
        .edgeindex = try geo.edgeindex.toOwnedSlice(gpa),
        .vertexes = try geo.vertexes.toOwnedSlice(gpa),
    };
    const aw = w();
    aw.areas = sy.areas.ptr;
    aw.numareas = cast(c_int, sy.areas.len);
    aw.areasettings = sy.settings.ptr;
    aw.numareasettings = cast(c_int, sy.settings.len);
    aw.nodes = sy.nodes.ptr;
    aw.numnodes = cast(c_int, sy.nodes.len);
    aw.planes = sy.planes.ptr;
    aw.numplanes = cast(c_int, sy.planes.len);
    aw.portals = sy.portals.ptr;
    aw.numportals = cast(c_int, sy.portals.len);
    aw.clusters = sy.clusters.ptr;
    aw.numclusters = cast(c_int, sy.clusters.len);
    aw.faces = sy.faces.ptr;
    aw.numfaces = cast(c_int, sy.faces.len);
    aw.faceindex = sy.faceindex.ptr;
    aw.faceindexsize = cast(c_int, sy.faceindex.len);
    aw.edges = sy.edges.ptr;
    aw.numedges = cast(c_int, sy.edges.len);
    aw.edgeindex = sy.edgeindex.ptr;
    aw.edgeindexsize = cast(c_int, sy.edgeindex.len);
    aw.vertexes = sy.vertexes.ptr;
    aw.numvertexes = cast(c_int, sy.vertexes.len);
    aw.loaded = c.qtrue;
    synth_world = sy;
    var world = bounds(name);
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

test "sampling and movement in made-up worlds" {
    u_start();
    stats = .{};
    const n = envNum("BOT_MOVE_WORLDS", 40);
    const ops = envNum("BOT_MOVE_OPS", 2000);
    var prng = std.Random.DefaultPrng.init(envNum("BOT_MOVE_SEED", 1));
    const r = prng.random();
    for (0..n) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "made_up_{d}", .{i}, 0);
        const world = try synthWorld(r, name);
        defer freeSynth();
        runBoth(&world, r.int(u64), ops) catch |e| {
            std.debug.print("{s}: {d} areas, {d} faces, {d} nodes\n", .{ name, w().numareas, w().numfaces, w().numnodes });
            return e;
        };
    }
    report("made-up worlds", n);
}
