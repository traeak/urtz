//! The bot library's reachability (be_aas_reach.c): how a bot gets from one
//! area to the next (walking, stepping, barrier and water jumps, walking off
//! ledges, jumps, ladders, swimming, teleporters, elevators, bobbing
//! platforms, jump pads, the grapple and weapon jumps), worked out for a map
//! whose AAS file has none, and the questions about areas the rest of the bot
//! library asks (which area is best to stand in, whether one is grounded, a
//! ladder, liquid...).  The rest of the bot library, still C, calls these by
//! their C names.
//!
//! Faults of the C, fixed here and in the C (tested in reach_test.zig):
//!  - the jump pad, grapple and weapon jump reachabilities took the centre of
//!    a face by the area's signed face number, and the bobbing platform's
//!    the face a point is in: a face before the faces when the area is on
//!    the face's back;
//!  - a bobbing platform's reachability was written through the heap's
//!    answer without looking whether it had run out;
//!  - a trigger_multiple or trigger_teleport with no model read the number
//!    after the model's first character, past what was set;
//!  - a jump pad pushing sideways faster than 100 left its areas linked (a
//!    link heap entry each, never given back).
//! Kept as the C does them: a ladder face counts as vertical when its normal's
//! upward part, cut to an int, is 0 (all but flat ones), and so does a shared
//! edge; a step's vertical plane distance is overwritten by the height found
//! for the edge before; an elevator's box grows for each spot around it; the
//! jump and walk off ledge travel time adds the second falling damage only
//! when the first doesn't apply, so only with phys_falldelta10 set below
//! phys_falldelta5 (never with the defaults); the jump pad's air control search
//! starts where its straight prediction ended.

const std = @import("std");
const c = @import("botlib_c");

const Vec = [*c]f32;
const V3 = [3]f32;
const Trace = c.aas_trace_t;
const Move = c.aas_clientmove_t;
const Link = c.aas_link_t;
const LinkP = [*c]Link;
const Key = [MAX_EPAIRKEY]u8;

const MAX_EPAIRKEY = 128;
/// reachability links of the heap
const AAS_MAX_REACHABILITYSIZE = 65536;
/// units reachability points are put inside the areas
const INSIDEUNITS: f32 = 2;
const INSIDEUNITS_WALKEND: f32 = 5;
const INSIDEUNITS_WALKSTART: f64 = 0.1;
const INSIDEUNITS_WATERJUMP: f32 = 15;
/// area flag: a valid area to weapon jump to
const AREA_WEAPONJUMP = 8192;

/// A reachability link while they're worked out
pub const LReach = extern struct {
    areanum: c_int,
    facenum: c_int,
    edgenum: c_int,
    start: V3,
    end: V3,
    traveltype: c_int,
    traveltime: c_ushort,
    next: ?*LReach,
};

// the reachabilities of each type made
export var reach_swim: c_int = 0;
export var reach_equalfloor: c_int = 0;
export var reach_step: c_int = 0;
export var reach_walk: c_int = 0;
export var reach_barrier: c_int = 0;
export var reach_waterjump: c_int = 0;
export var reach_walkoffledge: c_int = 0;
export var reach_jump: c_int = 0;
export var reach_ladder: c_int = 0;
export var reach_teleport: c_int = 0;
export var reach_elevator: c_int = 0;
export var reach_funcbob: c_int = 0;
export var reach_grapple: c_int = 0;
export var reach_doublejump: c_int = 0;
export var reach_rampjump: c_int = 0;
export var reach_strafejump: c_int = 0;
export var reach_rocketjump: c_int = 0;
export var reach_bfgjump: c_int = 0;
export var reach_jumppad: c_int = 0;
/// grapple reachabilities worked out too
export var calcgrapplereach: c_int = 0;
/// the heap of links, its next free one, each area's links
export var reachabilityheap: ?[*]LReach = null;
export var nextreachability: ?*LReach = null;
export var areareachability: ?[*]?*LReach = null;
export var numlreachabilities: c_int = 0;

// AAS_ContinueInitReachability's statics
var framereachability: f32 = 0;
var reachability_delay: f32 = 0;
var lastpercentage: c_int = 0;

// ---- aasworld's arrays, with their lengths ------------------------------

fn idx(i: anytype) usize {
    return @intCast(i);
}

fn w() *c.aas_t {
    return &c.aasworld;
}

fn phys() *c.aas_settings_t {
    return &c.aassettings;
}

fn settings(n: c_int) *c.aas_areasettings_t {
    return &w().areasettings[0..idx(w().numareasettings)][idx(n)];
}

fn area(n: c_int) *c.aas_area_t {
    return &w().areas[0..idx(w().numareas)][idx(n)];
}

fn face(n: c_int) *c.aas_face_t {
    return &w().faces[0..idx(w().numfaces)][idx(n)];
}

fn faceIndex(n: c_int) c_int {
    return w().faceindex[0..idx(w().faceindexsize)][idx(n)];
}

fn edge(n: c_int) *c.aas_edge_t {
    return &w().edges[0..idx(w().numedges)][idx(n)];
}

fn edgeIndex(n: c_int) c_int {
    return w().edgeindex[0..idx(w().edgeindexsize)][idx(n)];
}

fn vertex(n: c_int) V3 {
    return w().vertexes[0..idx(w().numvertexes)][idx(n)];
}

fn plane(n: c_int) *c.aas_plane_t {
    return &w().planes[0..idx(w().numplanes)][idx(n)];
}

/// the links of an area
fn areaLinks(n: c_int) *?*LReach {
    return &areareachability.?[0..idx(w().numareas)][idx(n)];
}

/// puts a link first in an area's
fn link(areanum: c_int, lreach: *LReach) void {
    lreach.next = areaLinks(areanum).*;
    areaLinks(areanum).* = lreach;
}

// ---- C's arithmetic --------------------------------------------------------

/// abs() of an int, as C's (INT_MIN stays)
fn iabs(i: c_int) c_int {
    return if (i < 0) -%i else i;
}

/// (int) of a float as x86's cvttss2si: past an int (or NaN) it is INT_MIN
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return @intFromFloat(f);
    return std.math.minInt(c_int);
}

/// (int) of a double, as cvttsd2si
fn toIntD(f: f64) c_int {
    if (-2147483649.0 < f and f < 2147483648.0) return @intFromFloat(f);
    return std.math.minInt(c_int);
}

/// a float or double as an unsigned short (through an int, as x86 does)
fn ushort(f: anytype) c_ushort {
    const i = if (@TypeOf(f) == f64) toIntD(f) else toInt(f);
    return @truncate(@as(c_uint, @bitCast(i)));
}

/// traveltime += a float
fn addTime(t: c_ushort, f: f32) c_ushort {
    return ushort(@as(f32, @floatFromInt(t)) + f);
}

/// abs() of a float, which C cuts to an int first, below a limit
fn absLess(f: f32, limit: f64) bool {
    return @as(f64, @floatFromInt(iabs(toInt(f)))) < limit;
}

fn fl(i: c_int) f32 {
    return @floatFromInt(i);
}

fn dot(a: anytype, b: anytype) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// q_shared.h's VectorLength (a float's sum, sqrt in double)
fn length(v: V3) f32 {
    const sum = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    return @floatCast(@sqrt(@as(f64, sum)));
}

fn get(v: anytype) V3 {
    return .{ v[0], v[1], v[2] };
}

fn copy(from: anytype, to: anytype) void {
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
}

fn add(a: anytype, b: anytype) V3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: anytype, b: anytype) V3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn cross(a: anytype, b: anytype) V3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// VectorMA by a float
fn ma(v: anytype, s: f32, b: anytype) V3 {
    return .{ v[0] + b[0] * s, v[1] + b[1] * s, v[2] + b[2] * s };
}

/// VectorMA by a double
fn maD(v: anytype, s: f64, b: anytype) V3 {
    var o: V3 = undefined;
    for (0..3) |i| o[i] = @floatCast(@as(f64, v[i]) + @as(f64, b[i]) * s);
    return o;
}

/// VectorScale by a float
fn scale(v: V3, s: f32) V3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// VectorScale by 0.5, a double
fn half(v: V3) V3 {
    return maD(V3{ 0, 0, 0 }, 0.5, v);
}

/// a float plus a double
fn plusD(f: f32, d: f64) f32 {
    return @floatCast(@as(f64, f) + d);
}

fn normalize(v: *V3) f32 {
    return c.VectorNormalize(v);
}

fn distance(a: V3, b: V3) f32 {
    return length(sub(b, a));
}

fn print(kind: c_int, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.botimport.Print.?, .{ kind, @as([*c]u8, @constCast(fmt.ptr)) } ++ args);
}

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

/// C's strcmp() == 0 of a key's value
fn eql(buf: *const Key, comptime s: []const u8) bool {
    return std.mem.eql(u8, std.mem.sliceTo(buf, 0), s);
}

fn same(a: *const Key, b: *const Key) bool {
    return std.mem.eql(u8, std.mem.sliceTo(a, 0), std.mem.sliceTo(b, 0));
}

/// atoi() as glibc's: (int) strtol(), the long kept in range
fn atoi(s: []const u8) c_int {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or (9 <= s[i] and s[i] <= 13))) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        neg = s[i] == '-';
        i += 1;
    }
    var v: i128 = 0;
    while (i < s.len and '0' <= s[i] and s[i] <= '9') : (i += 1) {
        v = v * 10 + (s[i] - '0');
        if (@as(i128, std.math.maxInt(i64)) + 1 < v) v = @as(i128, std.math.maxInt(i64)) + 1;
    }
    if (neg) v = -v;
    const l: i64 = @intCast(std.math.clamp(v, std.math.minInt(i64), std.math.maxInt(i64)));
    return @truncate(l);
}

fn value(ent: c_int, comptime key: []const u8, buf: *Key) bool {
    return c.AAS_ValueForBSPEpairKey(ent, str(key), buf, MAX_EPAIRKEY) != 0;
}

/// the model's number after its '*' (nothing set: 0)
fn modelNum(model: *const Key) c_int {
    if (model[0] == 0) return 0;
    return atoi(std.mem.sliceTo(model[1..], 0));
}

fn pointArea(p: anytype) c_int {
    var v = get(p);
    return c.AAS_PointAreaNum(&v);
}

fn traceBox(start: V3, end: V3, presencetype: c_int) Trace {
    var s = start;
    var e = end;
    return c.AAS_TraceClientBBox(&s, &e, presencetype, -1);
}

// ---- faces and areas ---------------------------------------------------------

pub export fn AAS_FaceArea(f: *c.aas_face_t) f32 {
    var edgenum = edgeIndex(f.firstedge);
    var side: usize = @intFromBool(edgenum < 0);
    var e = edge(iabs(edgenum));
    const v = vertex(e.v[side]);
    var total: f32 = 0;
    var i: c_int = 1;
    while (i < f.numedges - 1) : (i += 1) {
        edgenum = edgeIndex(f.firstedge + i);
        side = @intFromBool(edgenum < 0);
        e = edge(iabs(edgenum));
        const d1 = sub(vertex(e.v[side]), v);
        const d2 = sub(vertex(e.v[1 - side]), v);
        total = plusD(total, 0.5 * @as(f64, length(cross(d1, d2))));
    }
    return total;
}

pub export fn AAS_AreaVolume(areanum: c_int) f32 {
    const a = area(areanum);
    var facenum = faceIndex(a.firstface);
    var f = face(iabs(facenum));
    const e = edge(iabs(edgeIndex(f.firstedge)));
    const corner = vertex(e.v[0]);
    // tetrahedrons to all the faces
    var volume: f32 = 0;
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        facenum = iabs(faceIndex(a.firstface + i));
        f = face(facenum);
        const side: c_int = @intFromBool(f.backarea != areanum);
        const p = plane(f.planenum ^ side);
        const d = -(dot(corner, p.normal) - p.dist);
        volume += d * AAS_FaceArea(f);
    }
    volume /= 3;
    return volume;
}

pub export fn AAS_BestReachableLinkArea(areas: LinkP) c_int {
    var l = areas;
    while (l != null) : (l = l.*.next_area) {
        if (AAS_AreaGrounded(l.*.areanum) != 0 or AAS_AreaSwim(l.*.areanum) != 0) return l.*.areanum;
    }
    l = areas;
    while (l != null) : (l = l.*.next_area) {
        if (l.*.areanum != 0) return l.*.areanum;
        // a bad idea when the reachability isn't worked out yet when the
        // level's items are loaded
        if (AAS_AreaReachability(l.*.areanum) != 0) return l.*.areanum;
    }
    return 0;
}

pub export fn AAS_GetJumpPadInfo(ent: c_int, areastart: Vec, absmins: Vec, absmaxs: Vec, velocity: Vec) c_int {
    var speed: f32 = undefined;
    _ = c.AAS_FloatForBSPEpairKey(ent, str("speed"), &speed);
    if (speed == 0) speed = 1000;
    var angles: V3 = .{ 0, 0, 0 };
    // the model's mins, maxs and origin
    var model: Key = undefined;
    _ = value(ent, "model", &model);
    const modelnum = modelNum(&model);
    var origin: V3 = undefined;
    c.AAS_BSPModelMinsMaxsOrigin(modelnum, &angles, absmins, absmaxs, &origin);
    copy(add(origin, absmins), absmins);
    copy(add(origin, absmaxs), absmaxs);
    origin = half(add(absmins, absmaxs));
    // the start areas
    var teststart = origin;
    teststart[2] += 64;
    const trace = traceBox(teststart, origin, c.PRESENCE_CROUCH);
    if (trace.startsolid != 0) {
        print(c.PRT_MESSAGE, "trigger_push start solid\n", .{});
        copy(origin, areastart);
    } else {
        copy(trace.endpos, areastart);
    }
    areastart[2] = plusD(areastart[2], 0.125);
    // the target entity
    var target: Key = undefined;
    var targetname: Key = undefined;
    _ = value(ent, "target", &target);
    var ent2 = c.AAS_NextBSPEntity(0);
    while (ent2 != 0) : (ent2 = c.AAS_NextBSPEntity(ent2)) {
        if (!value(ent2, "targetname", &targetname)) continue;
        if (same(&targetname, &target)) break;
    }
    if (ent2 == 0) {
        print(c.PRT_MESSAGE, "trigger_push without target entity %s\n", .{@as([*c]u8, &target)});
        return c.qfalse;
    }
    var ent2origin: V3 = undefined;
    _ = c.AAS_VectorForBSPEpairKey(ent2, str("origin"), &ent2origin);
    const height = ent2origin[2] - origin[2];
    const gravity = phys().phys_gravity;
    const time: f32 = @floatCast(@sqrt(@as(f64, height) / (0.5 * @as(f64, gravity))));
    if (time == 0) {
        print(c.PRT_MESSAGE, "trigger_push without time\n", .{});
        return c.qfalse;
    }
    // the push velocity
    var vel = sub(ent2origin, origin);
    const dist = normalize(&vel);
    var forward = dist / time;
    forward *= 1.1;
    vel = scale(vel, forward);
    vel[2] = time * gravity;
    copy(vel, velocity);
    return c.qtrue;
}

pub export fn AAS_BestReachableFromJumpPadArea(origin: Vec, mins: Vec, maxs: Vec) c_int {
    const bot_visualizejumppads = toInt(c.LibVarValue(str("bot_visualizejumppads"), str("0")));
    var bboxmins = add(origin, mins);
    var bboxmaxs = add(origin, maxs);
    var classname: Key = undefined;
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (!value(ent, "classname", &classname)) continue;
        if (!eql(&classname, "trigger_push")) continue;
        var areastart: V3 = undefined;
        var absmins: V3 = undefined;
        var absmaxs: V3 = undefined;
        var velocity: V3 = undefined;
        if (AAS_GetJumpPadInfo(ent, &areastart, &absmins, &absmaxs, &velocity) == 0) continue;
        // the areas the jump pad's brush is in
        const areas = c.AAS_LinkEntityClientBBox(&absmins, &absmaxs, -1, c.PRESENCE_CROUCH);
        var l = areas;
        while (l != null) : (l = l.*.next_area) {
            if (AAS_AreaJumpPad(l.*.areanum) != 0) break;
        }
        if (l == null) {
            print(c.PRT_MESSAGE, "trigger_push not in any jump pad area\n", .{});
            c.AAS_UnlinkFromAreas(areas);
            continue;
        }
        var cmdmove: V3 = .{ 0, 0, 0 };
        var move = std.mem.zeroes(Move);
        _ = c.AAS_ClientMovementHitBBox(&move, -1, &areastart, c.PRESENCE_NORMAL, c.qfalse, &velocity, &cmdmove, 0, 30, 0.1, &bboxmins, &bboxmaxs, bot_visualizejumppads);
        if (move.frames < 30) {
            var bestareanum: c_int = 0;
            var bestareavolume: f32 = 0;
            l = areas;
            while (l != null) : (l = l.*.next_area) {
                if (AAS_AreaJumpPad(l.*.areanum) == 0) continue;
                const volume = AAS_AreaVolume(l.*.areanum);
                if (bestareavolume <= volume) {
                    bestareanum = l.*.areanum;
                    bestareavolume = volume;
                }
            }
            c.AAS_UnlinkFromAreas(areas);
            return bestareanum;
        }
        c.AAS_UnlinkFromAreas(areas);
    }
    return 0;
}

pub export fn AAS_BestReachableArea(origin: Vec, mins: Vec, maxs: Vec, goalorigin: Vec) c_int {
    if (w().loaded == 0) {
        print(c.PRT_ERROR, "AAS_BestReachableArea: aas not loaded\n", .{});
        return 0;
    }
    // a point in an area
    var start = get(origin);
    var areanum = pointArea(start);
    // none: fudge around a little
    var i: c_int = 0;
    while (i < 5 and areanum == 0) : (i += 1) {
        var j: c_int = 0;
        while (j < 5 and areanum == 0) : (j += 1) {
            var k: c_int = -1;
            while (k <= 1 and areanum == 0) : (k += 1) {
                var l: c_int = -1;
                while (l <= 1 and areanum == 0) : (l += 1) {
                    start = get(origin);
                    start[0] += fl(j) * 4 * fl(k);
                    start[1] += fl(j) * 4 * fl(l);
                    start[2] += fl(i) * 4;
                    areanum = pointArea(start);
                }
            }
        }
    }
    if (areanum != 0) {
        // the client's box dropped down
        var end = start;
        start[2] = plusD(start[2], 0.25);
        end[2] -= 50;
        const trace = traceBox(start, end, c.PRESENCE_CROUCH);
        if (trace.startsolid == 0) {
            areanum = pointArea(trace.endpos);
            copy(trace.endpos, goalorigin);
            if (areanum != 0) return areanum;
        } else {
            // a point in an area can start a box trace in solid
            copy(start, goalorigin);
            return areanum;
        }
    }
    // the goal doesn't have to be in the goal area
    copy(origin, goalorigin);
    var absmins = add(origin, mins);
    var absmaxs = add(origin, maxs);
    // an invalid (-1) entity linked
    const areas = c.AAS_LinkEntityClientBBox(&absmins, &absmaxs, -1, c.PRESENCE_CROUCH);
    areanum = AAS_BestReachableLinkArea(areas);
    c.AAS_UnlinkFromAreas(areas);
    return areanum;
}

// ---- the heap of links -------------------------------------------------------

pub export fn AAS_SetupReachabilityHeap() void {
    const heap: [*]LReach = @ptrCast(@alignCast(c.GetClearedMemory(AAS_MAX_REACHABILITYSIZE * @sizeOf(LReach))));
    for (0..AAS_MAX_REACHABILITYSIZE - 1) |i| heap[i].next = &heap[i + 1];
    heap[AAS_MAX_REACHABILITYSIZE - 1].next = null;
    reachabilityheap = heap;
    nextreachability = &heap[0];
    numlreachabilities = 0;
}

pub export fn AAS_ShutDownReachabilityHeap() void {
    c.FreeMemory(reachabilityheap);
    numlreachabilities = 0;
}

pub export fn AAS_AllocReachability() ?*LReach {
    const r = nextreachability orelse return null;
    // the message only once
    if (r.next == null) c.AAS_Error(str("AAS_MAX_REACHABILITYSIZE"));
    nextreachability = r.next;
    numlreachabilities += 1;
    return r;
}

pub export fn AAS_FreeReachability(lreach: *LReach) void {
    @memset(std.mem.asBytes(lreach), 0);
    lreach.next = nextreachability;
    nextreachability = lreach;
    numlreachabilities -= 1;
}

pub export fn AAS_AreaReachability(areanum: c_int) c_int {
    if (areanum < 0 or w().numareas <= areanum) {
        c.AAS_Error(str("AAS_AreaReachability: areanum %d out of range"), areanum);
        return 0;
    }
    return settings(areanum).numreachableareas;
}

pub export fn AAS_AreaGroundFaceArea(areanum: c_int) f32 {
    var total: f32 = 0;
    const a = area(areanum);
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        const f = face(iabs(faceIndex(a.firstface + i)));
        if (f.faceflags & c.FACE_GROUND == 0) continue;
        total += AAS_FaceArea(f);
    }
    return total;
}

pub export fn AAS_FaceCenter(facenum: c_int, center: Vec) void {
    const f = face(facenum);
    var cen: V3 = .{ 0, 0, 0 };
    var i: c_int = 0;
    while (i < f.numedges) : (i += 1) {
        const e = edge(iabs(edgeIndex(f.firstedge + i)));
        cen = add(cen, vertex(e.v[0]));
        cen = add(cen, vertex(e.v[1]));
    }
    const s: f32 = @floatCast(0.5 / @as(f64, @floatFromInt(f.numedges)));
    copy(scale(cen, s), center);
}

fn faceCenter(facenum: c_int) V3 {
    var cen: V3 = undefined;
    AAS_FaceCenter(facenum, &cen);
    return cen;
}

// ---- jumps and falls -----------------------------------------------------------

/// the most a player falls before being hurt (damage = dv * dv * 0.0001)
pub export fn AAS_FallDamageDistance() c_int {
    const maxzvelocity: f32 = @floatCast(@sqrt(@as(f64, 30 * 10000)));
    const gravity = phys().phys_gravity;
    const t = maxzvelocity / gravity;
    return toIntD(0.5 * @as(f64, gravity) * @as(f64, t) * @as(f64, t));
}

pub export fn AAS_FallDelta(distance_: f32) f32 {
    const gravity = phys().phys_gravity;
    const t: f32 = @floatCast(@sqrt(@abs(@as(f64, distance_)) * 2 / @as(f64, gravity)));
    const delta = t * gravity;
    return @floatCast(@as(f64, delta * delta) * 0.0001);
}

pub export fn AAS_MaxJumpHeight(phys_jumpvel: f32) f32 {
    const g = phys().phys_gravity;
    // the most a player jumps with the z velocity
    return @floatCast(0.5 * @as(f64, g) * @as(f64, phys_jumpvel / g) * @as(f64, phys_jumpvel / g));
}

pub export fn AAS_MaxJumpDistance(phys_jumpvel: f32) f32 {
    const g = phys().phys_gravity;
    const maxvelocity = phys().phys_maxvelocity;
    // the time to fall the height
    const t: f32 = @floatCast(@sqrt(@as(f64, phys().rs_maxjumpfallheight) / (0.5 * @as(f64, g))));
    return maxvelocity * (t + phys_jumpvel / g);
}

// ---- what areas are ------------------------------------------------------------

pub export fn AAS_AreaCrouch(areanum: c_int) c_int {
    return @intFromBool(settings(areanum).presencetype & c.PRESENCE_NORMAL == 0);
}

pub export fn AAS_AreaSwim(areanum: c_int) c_int {
    return @intFromBool(settings(areanum).areaflags & c.AREA_LIQUID != 0);
}

pub export fn AAS_AreaLiquid(areanum: c_int) c_int {
    return @intFromBool(settings(areanum).areaflags & c.AREA_LIQUID != 0);
}

pub export fn AAS_AreaLava(areanum: c_int) c_int {
    return settings(areanum).contents & c.AREACONTENTS_LAVA;
}

pub export fn AAS_AreaSlime(areanum: c_int) c_int {
    return settings(areanum).contents & c.AREACONTENTS_SLIME;
}

pub export fn AAS_AreaGrounded(areanum: c_int) c_int {
    return settings(areanum).areaflags & c.AREA_GROUNDED;
}

pub export fn AAS_AreaLadder(areanum: c_int) c_int {
    return settings(areanum).areaflags & c.AREA_LADDER;
}

pub export fn AAS_AreaJumpPad(areanum: c_int) c_int {
    return settings(areanum).contents & c.AREACONTENTS_JUMPPAD;
}

pub export fn AAS_AreaTeleporter(areanum: c_int) c_int {
    return settings(areanum).contents & c.AREACONTENTS_TELEPORTER;
}

pub export fn AAS_AreaClusterPortal(areanum: c_int) c_int {
    return settings(areanum).contents & c.AREACONTENTS_CLUSTERPORTAL;
}

pub export fn AAS_AreaDoNotEnter(areanum: c_int) c_int {
    return settings(areanum).contents & c.AREACONTENTS_DONOTENTER;
}

pub export fn AAS_BarrierJumpTravelTime() c_ushort {
    return ushort(@as(f64, phys().phys_jumpvel) / (@as(f64, phys().phys_gravity) * 0.1));
}

pub export fn AAS_ReachabilityExists(area1num: c_int, area2num: c_int) c.qboolean {
    var r = areaLinks(area1num).*;
    while (r) |x| : (r = x.next) {
        if (x.areanum == area2num) return c.qtrue;
    }
    return c.qfalse;
}

/// solid or a gap just past the end, going from start to end
pub export fn AAS_NearbySolidOrGap(start: Vec, end: Vec) c_int {
    var dir = sub(end, start);
    dir[2] = 0;
    _ = normalize(&dir);
    var testpoint = ma(end, 48, dir);
    var areanum = pointArea(testpoint);
    if (areanum == 0) {
        testpoint[2] += 16;
        areanum = pointArea(testpoint);
        if (areanum == 0) return c.qtrue;
    }
    testpoint = ma(end, 64, dir);
    areanum = pointArea(testpoint);
    if (areanum != 0) {
        if (AAS_AreaSwim(areanum) == 0 and AAS_AreaGrounded(areanum) == 0) return c.qtrue;
    }
    return c.qfalse;
}

// ---- reachabilities between areas next to each other ---------------------------

fn newLink(area2num: c_int, facenum: c_int, edgenum: c_int, start: V3, end: V3, traveltype: c_int, traveltime: c_ushort) ?*LReach {
    const r = AAS_AllocReachability() orelse return null;
    r.areanum = area2num;
    r.facenum = facenum;
    r.edgenum = edgenum;
    r.start = start;
    r.end = end;
    r.traveltype = traveltype;
    r.traveltime = traveltime;
    return r;
}

/// the areas apart by more than the margin on the first n axes
fn apart(area1: *const c.aas_area_t, area2: *const c.aas_area_t, n: usize, margin: f32) bool {
    for (0..n) |i| {
        if (area2.maxs[i] + margin < area1.mins[i]) return true;
        if (area1.maxs[i] < area2.mins[i] - margin) return true;
    }
    return false;
}

pub export fn AAS_Reachability_Swim(area1num: c_int, area2num: c_int) c_int {
    if (AAS_AreaSwim(area1num) == 0 or AAS_AreaSwim(area2num) == 0) return c.qfalse;
    // the second area crouch only
    if (settings(area2num).presencetype & c.PRESENCE_NORMAL == 0) return c.qfalse;
    const area1 = area(area1num);
    const area2 = area(area2num);
    if (apart(area1, area2, 3, 10)) return c.qfalse;
    // a shared face
    var i: c_int = 0;
    while (i < area1.numfaces) : (i += 1) {
        var face1num = faceIndex(area1.firstface + i);
        const side1: c_int = @intFromBool(face1num < 0);
        face1num = iabs(face1num);
        var j: c_int = 0;
        while (j < area2.numfaces) : (j += 1) {
            const face2num = iabs(faceIndex(area2.firstface + j));
            if (face1num != face2num) continue;
            var start = faceCenter(face1num);
            if (c.AAS_PointContents(&start) & (c.CONTENTS_LAVA | c.CONTENTS_SLIME | c.CONTENTS_WATER) != 0) {
                const face1 = face(face1num);
                const p = plane(face1.planenum ^ side1);
                const lreach = newLink(area2num, face1num, 0, start, ma(start, -INSIDEUNITS, p.normal), c.TRAVEL_SWIM, 1) orelse return c.qfalse;
                // a rather small area
                if (AAS_AreaVolume(area2num) < 800) lreach.traveltime +%= 200;
                link(area1num, lreach);
                reach_swim += 1;
                return c.qtrue;
            }
        }
    }
    return c.qfalse;
}

pub export fn AAS_Reachability_EqualFloorHeight(area1num: c_int, area2num: c_int) c_int {
    if (AAS_AreaGrounded(area1num) == 0 or AAS_AreaGrounded(area2num) == 0) return c.qfalse;
    const area1 = area(area1num);
    const area2 = area(area2num);
    if (apart(area1, area2, 2, 10)) return c.qfalse;
    // area 2 too high above area 1
    if (area1.maxs[2] < area2.mins[2]) return c.qfalse;
    // the gravity's direction {0, 0, -1} turned round
    const invgravity: V3 = .{ -0.0, -0.0, 1 };
    var bestheight: f32 = 99999;
    var bestlength: f32 = 0;
    var foundreach = false;
    var lr = std.mem.zeroes(LReach);
    // ground faces with a shared edge: the lowest edge
    var i: c_int = 0;
    while (i < area1.numfaces) : (i += 1) {
        const face1 = face(iabs(faceIndex(area1.firstface + i)));
        if (face1.faceflags & c.FACE_GROUND == 0) continue;
        var j: c_int = 0;
        while (j < area2.numfaces) : (j += 1) {
            const face2 = face(iabs(faceIndex(area2.firstface + j)));
            if (face2.faceflags & c.FACE_GROUND == 0) continue;
            var edgenum1: c_int = 0;
            while (edgenum1 < face1.numedges) : (edgenum1 += 1) {
                var edgenum2: c_int = 0;
                while (edgenum2 < face2.numedges) : (edgenum2 += 1) {
                    if (iabs(edgeIndex(face1.firstedge + edgenum1)) != iabs(edgeIndex(face2.firstedge + edgenum2))) continue;
                    const edgenum = edgeIndex(face1.firstedge + edgenum1);
                    const side: usize = @intFromBool(edgenum < 0);
                    const e = edge(iabs(edgenum));
                    const len = length(sub(vertex(e.v[1]), vertex(e.v[0])));
                    var start = half(add(vertex(e.v[0]), vertex(e.v[1])));
                    var end = start;
                    // the end several units into area 2, the start into area 1
                    // (the normal points into area 2: the face's edges are
                    // stored counter clockwise)
                    const edgevec = sub(vertex(e.v[side]), vertex(e.v[1 - side]));
                    var normal = cross(edgevec, plane(face2.planenum).normal);
                    _ = normalize(&normal);
                    end = ma(end, INSIDEUNITS_WALKEND, normal);
                    start = maD(start, INSIDEUNITS_WALKSTART, normal);
                    end[2] = plusD(end[2], 0.125);
                    const height = dot(invgravity, start);
                    // the longest lowest edge
                    if (height < bestheight or (height < bestheight + 1 and bestlength < len)) {
                        bestheight = height;
                        bestlength = len;
                        lr = .{ .areanum = area2num, .facenum = 0, .edgenum = edgenum, .start = start, .end = end, .traveltype = c.TRAVEL_WALK, .traveltime = 1, .next = null };
                        foundreach = true;
                    }
                }
            }
        }
    }
    if (!foundreach) return c.qfalse;
    const lreach = newLink(lr.areanum, lr.facenum, lr.edgenum, lr.start, lr.end, lr.traveltype, lr.traveltime) orelse return c.qfalse;
    link(area1num, lreach);
    // into a crouch area
    if (AAS_AreaCrouch(area1num) == 0 and AAS_AreaCrouch(area2num) != 0) {
        lreach.traveltime = addTime(lreach.traveltime, phys().rs_startcrouch);
    }
    reach_equalfloor += 1;
    return c.qtrue;
}

/// The best way up or down an edge so far (in ground faces or water)
const Best = struct {
    found: bool = false,
    dist: f32 = 99999,
    length: f32 = 0,
    edgenum: c_int = 0,
    start: V3 = .{ 0, 0, 0 },
    end: V3 = .{ 0, 0, 0 },
    normal: V3 = .{ 0, 0, 0 },

    fn take(b: *Best, dist: f32, len: f32, edgenum: c_int, start: V3, end: V3, normal: V3) void {
        // a smaller vertical distance, or about the same and a longer overlap
        if (dist < b.dist or (dist < b.dist + 1 and b.length < len)) {
            b.* = .{ .found = true, .dist = dist, .length = len, .edgenum = edgenum, .start = start, .end = end, .normal = normal };
        }
    }
};

/// a - d < b, in double
fn subLess(a: f32, d: f64, b: f32) bool {
    return @as(f64, a) - d < @as(f64, b);
}

/// a < b + d, in double
fn lessAdd(a: f32, b: f32, d: f64) bool {
    return @as(f64, a) < @as(f64, b) + d;
}

pub export fn AAS_Reachability_Step_Barrier_WaterJump_WalkOffLedge(area1num: c_int, area2num: c_int) c_int {
    // walk or swim in both areas
    if (AAS_AreaGrounded(area1num) == 0 and AAS_AreaSwim(area1num) == 0) return c.qfalse;
    if (AAS_AreaGrounded(area2num) == 0 and AAS_AreaSwim(area2num) == 0) return c.qfalse;
    const area1 = area(area1num);
    const area2 = area(area2num);
    const area1swim = AAS_AreaSwim(area1num) != 0;
    if (apart(area1, area2, 2, 10)) return c.qfalse;
    var ground: Best = .{};
    var water: Best = .{};
    const invgravity: V3 = .{ 0, 0, 1 };
    // the vertical plane's distance, and then each edge's height (as the C)
    var dist: f32 = undefined;
    var i: c_int = 0;
    while (i < area1.numfaces) : (i += 1) {
        const groundface1num = faceIndex(area1.firstface + i);
        const faceside1: c_int = @intFromBool(groundface1num < 0);
        const groundface1 = face(iabs(groundface1num));
        const isground = groundface1.faceflags & c.FACE_GROUND != 0;
        if (!isground) {
            // swimming in the first area: a face more or less horizontal
            if (!area1swim) continue;
            const p = plane(groundface1.planenum ^ (1 - faceside1));
            if (@as(f64, dot(p.normal, invgravity)) < 0.7) continue;
        }
        var k: c_int = 0;
        while (k < groundface1.numedges) : (k += 1) {
            var edge1num = edgeIndex(groundface1.firstedge + k);
            var side1: c_int = @intFromBool(edge1num < 0);
            // a water face is shared and needn't be the right way round
            if (!isground) side1 = @intFromBool(side1 == faceside1);
            edge1num = iabs(edge1num);
            const edge1 = edge(edge1num);
            var v1 = vertex(edge1.v[idx(1 - side1)]);
            var v2 = vertex(edge1.v[idx(side1)]);
            // a vertical plane through the edge, its normal into area 2
            const edgevec = sub(v2, v1);
            var normal = cross(edgevec, invgravity);
            _ = normalize(&normal);
            dist = dot(normal, v1);
            var j: c_int = 0;
            while (j < area2.numfaces) : (j += 1) {
                const groundface2 = face(iabs(faceIndex(area2.firstface + j)));
                if (groundface2.faceflags & c.FACE_GROUND == 0) continue;
                var l: c_int = 0;
                while (l < groundface2.numedges) : (l += 1) {
                    const edge2 = edge(iabs(edgeIndex(groundface2.firstedge + l)));
                    var v3 = vertex(edge2.v[0]);
                    var v4 = vertex(edge2.v[1]);
                    // both points in the vertical plane through area 1's edge
                    var diff = dot(normal, v3) - dist;
                    if (@as(f64, diff) < -0.1 or 0.1 < @as(f64, diff)) continue;
                    diff = dot(normal, v4) - dist;
                    if (@as(f64, diff) < -0.1 or 0.1 < @as(f64, diff)) continue;
                    // the edges projected into the plane of the step, for
                    // the shortest distance between them where they overlap
                    const ort = cross(invgravity, normal);
                    const ortdot = dot(ort, ort);
                    var y1 = v1[2];
                    var y2 = v2[2];
                    var y3 = v3[2];
                    var y4 = v4[2];
                    var x1 = dot(v1, ort) / ortdot;
                    var x2 = dot(v2, ort) / ortdot;
                    var x3 = dot(v3, ort) / ortdot;
                    var x4 = dot(v4, ort) / ortdot;
                    if (x2 < x1) {
                        std.mem.swap(f32, &x1, &x2);
                        std.mem.swap(f32, &y1, &y2);
                        std.mem.swap(V3, &v1, &v2);
                    }
                    if (x4 < x3) {
                        std.mem.swap(f32, &x3, &x4);
                        std.mem.swap(f32, &y3, &y4);
                        std.mem.swap(V3, &v3, &v4);
                    }
                    // no overlap
                    if (x2 <= x3 or x4 <= x1) continue;
                    var dist1: f32 = undefined;
                    var dist2: f32 = undefined;
                    var p1area1: V3 = undefined;
                    var p2area1: V3 = undefined;
                    var p1area2: V3 = undefined;
                    var p2area2: V3 = undefined;
                    if ((subLess(x1, 0.5, x3) and lessAdd(x4, x2, 0.5)) and (subLess(x3, 0.5, x1) and lessAdd(x2, x4, 0.5))) {
                        // the lines overlap fully
                        dist1 = y3 - y1;
                        dist2 = y4 - y2;
                        p1area1 = v1;
                        p2area1 = v2;
                        p1area2 = v3;
                        p2area2 = v4;
                    } else {
                        if (subLess(x3, 0.1, x1) and lessAdd(x1, x3, 0.1)) {
                            // the points about the same
                            dist1 = y3 - y1;
                            p1area1 = v1;
                            p1area2 = v3;
                        } else if (x1 < x3) {
                            const y = y1 + (x3 - x1) * (y2 - y1) / (x2 - x1);
                            dist1 = y3 - y;
                            p1area1 = v3;
                            p1area1[2] = y;
                            p1area2 = v3;
                        } else {
                            const y = y3 + (x1 - x3) * (y4 - y3) / (x4 - x3);
                            dist1 = y - y1;
                            p1area1 = v1;
                            p1area2 = v1;
                            p1area2[2] = y;
                        }
                        if (subLess(x4, 0.1, x2) and lessAdd(x2, x4, 0.1)) {
                            dist2 = y4 - y2;
                            p2area1 = v2;
                            p2area2 = v4;
                        } else if (x2 < x4) {
                            const y = y3 + (x2 - x3) * (y4 - y3) / (x4 - x3);
                            dist2 = y - y2;
                            p2area1 = v2;
                            p2area2 = v2;
                            p2area2[2] = y;
                        } else {
                            const y = y1 + (x4 - x1) * (y2 - y1) / (x2 - x1);
                            dist2 = y4 - y;
                            p2area1 = v4;
                            p2area1[2] = y;
                            p2area2 = v4;
                        }
                    }
                    var start: V3 = undefined;
                    var end: V3 = undefined;
                    if (dist2 - 1 < dist1 and dist1 < dist2 + 1) {
                        // about the same: the middle of the points
                        dist = dist1;
                        start = half(add(p1area1, p2area1));
                        end = half(add(p1area2, p2area2));
                    } else if (dist1 < dist2) {
                        dist = dist1;
                        start = p1area1;
                        end = p1area2;
                    } else {
                        dist = dist2;
                        start = p2area1;
                        end = p2area2;
                    }
                    // the length of the part of the edges that overlaps
                    const len = length(sub(p2area2, p1area2));
                    if (isground) ground.take(dist, len, edge1num, start, end, normal) else water.take(dist, len, edge1num, start, end, normal);
                }
            }
        }
    }
    // swimming is already filtered out
    //
    // a step: higher but lower than a step (or equal floors), the water
    // low or up to the step
    if (ground.found and 0 <= ground.dist and ground.dist < phys().phys_maxstep) {
        const lreach = newLink(area2num, 0, ground.edgenum, maD(ground.start, INSIDEUNITS_WALKSTART, ground.normal), ma(ground.end, INSIDEUNITS_WALKEND, ground.normal), c.TRAVEL_WALK, 0) orelse return c.qfalse;
        // into a crouch area
        if (AAS_AreaCrouch(area1num) == 0 and AAS_AreaCrouch(area2num) != 0) {
            lreach.traveltime = addTime(lreach.traveltime, phys().rs_startcrouch);
        }
        link(area1num, lreach);
        reach_step += 1;
        return c.qtrue;
    }
    // a water jump: higher than a step and the water up to a water jump
    if (water.found) {
        // a point a little towards area 1, the most a water jump goes down
        var testpoint = ma(water.end, -INSIDEUNITS, water.normal);
        testpoint[2] -= phys().phys_maxwaterjump;
        // water that far below
        if (settings(pointArea(testpoint)).areaflags & c.AREA_LIQUID != 0) {
            // not from very far under the water's surface
            if (water.dist < phys().phys_maxwaterjump + 24) {
                // not from or to a crouch only area
                if (settings(area1num).presencetype & c.PRESENCE_NORMAL != 0 and settings(area2num).presencetype & c.PRESENCE_NORMAL != 0) {
                    const lreach = newLink(area2num, 0, water.edgenum, water.start, ma(water.end, INSIDEUNITS_WATERJUMP, water.normal), c.TRAVEL_WATERJUMP, ushort(phys().rs_waterjump)) orelse return c.qfalse;
                    link(area1num, lreach);
                    reach_waterjump += 1;
                    return c.qtrue;
                }
            }
        }
    }
    // a barrier jump: higher than a step but lower than a barrier, no water
    // or a thin layer of it
    if (ground.found and 0 < ground.dist and ground.dist < phys().phys_maxbarrier) {
        if (!water.found or ground.dist - water.dist < 16) {
            // not towards or from a crouch area
            if (AAS_AreaCrouch(area1num) == 0 and AAS_AreaCrouch(area2num) == 0) {
                const lreach = newLink(area2num, 0, ground.edgenum, maD(ground.start, INSIDEUNITS_WALKSTART, ground.normal), ma(ground.end, INSIDEUNITS_WALKEND, ground.normal), c.TRAVEL_BARRIERJUMP, ushort(phys().rs_barrierjump)) orelse return c.qfalse;
                link(area1num, lreach);
                reach_barrier += 1;
                return c.qtrue;
            }
        }
    }
    // a walk (stepping back is possible) or a walk off a ledge
    if (ground.found and ground.dist < 0) {
        if (-phys().phys_maxstep < ground.dist) {
            const lreach = newLink(area2num, 0, ground.edgenum, maD(ground.start, INSIDEUNITS_WALKSTART, ground.normal), ma(ground.end, INSIDEUNITS_WALKEND, ground.normal), c.TRAVEL_WALK, 1) orelse return c.qfalse;
            link(area1num, lreach);
            reach_walk += 1;
            return c.qtrue;
        }
        // no most fall height set, or less than it
        if (phys().rs_maxfallheight == 0 or @abs(ground.dist) < phys().rs_maxfallheight) {
            // a box traced up for solids
            ground.end = ma(ground.end, INSIDEUNITS, ground.normal);
            var start = ground.end;
            start[2] = ground.start[2];
            var end = ground.end;
            end[2] += 4;
            var trace = traceBox(start, end, c.PRESENCE_NORMAL);
            if (trace.startsolid == 0 and 1.0 <= trace.fraction) {
                // the trace's end in the goal area
                trace.endpos[2] += 1;
                if (pointArea(trace.endpos) == area2num) {
                    // not through a cluster portal
                    var areas: [10]c_int = undefined;
                    const numareas = c.AAS_TraceAreas(&start, &end, &areas, null, areas.len);
                    var n: c_int = 0;
                    while (n < numareas) : (n += 1) {
                        if (AAS_AreaClusterPortal(areas[idx(n)]) != 0) break;
                    }
                    if (numareas <= n) {
                        const t = @as(f64, phys().rs_startwalkoffledge) + @abs(@as(f64, ground.dist)) * 50 / @as(f64, phys().phys_gravity);
                        const lreach = newLink(area2num, 0, ground.edgenum, ground.start, ground.end, c.TRAVEL_WALKOFFLEDGE, ushort(t)) orelse return c.qfalse;
                        // falling too far, and not into water
                        if (AAS_AreaSwim(area2num) == 0 and AAS_AreaJumpPad(area2num) == 0) {
                            if (phys().phys_falldelta5 < AAS_FallDelta(ground.dist)) {
                                lreach.traveltime = addTime(lreach.traveltime, phys().rs_falldamage5);
                            }
                            if (phys().phys_falldelta10 < AAS_FallDelta(ground.dist)) {
                                lreach.traveltime = addTime(lreach.traveltime, phys().rs_falldamage10);
                            }
                        }
                        link(area1num, lreach);
                        reach_walkoffledge += 1;
                        // no weapon jump here: it gets in the way of the
                        // others, the ladder's
                        return c.qtrue;
                    }
                }
            }
        }
    }
    return c.qfalse;
}

pub export fn VectorDistance(v1: Vec, v2: Vec) f32 {
    return distance(get(v1), get(v2));
}

/// whether the first vector is between the other two
pub export fn VectorBetweenVectors(v: Vec, v1: Vec, v2: Vec) c_int {
    return @intFromBool(between(get(v), get(v1), get(v2)));
}

fn between(v: V3, v1: V3, v2: V3) bool {
    return dot(sub(v, v1), sub(v, v2)) <= 0;
}

pub export fn VectorMiddle(v1: Vec, v2: Vec, middle: Vec) void {
    copy(half(add(v1, v2)), middle);
}

/// a point nearer than the best, or as near (within half a unit): then the
/// range of points the best are kept the widest
fn nearer(s: V3, e: V3, dist: f32, bestdist: *f32, bs1: *V3, be1: *V3, bs2: *V3, be2: *V3) void {
    if (subLess(bestdist.*, 0.5, dist) and lessAdd(dist, bestdist.*, 0.5)) {
        var dist1 = distance(bs1.*, s);
        var dist2 = distance(bs2.*, s);
        if (dist2 < dist1) {
            if (distance(bs1.*, bs2.*) < dist1) bs2.* = s;
        } else {
            if (distance(bs1.*, bs2.*) < dist2) bs1.* = s;
        }
        dist1 = distance(be1.*, e);
        dist2 = distance(be2.*, e);
        if (dist2 < dist1) {
            if (distance(be1.*, be2.*) < dist1) be2.* = e;
        } else {
            if (distance(be1.*, be2.*) < dist2) be1.* = e;
        }
    } else if (dist < bestdist.*) {
        bestdist.* = dist;
        bs1.* = s;
        bs2.* = s;
        be1.* = e;
        be2.* = e;
    }
}

/// The ranges of points on two edges nearest each other (from beststart1 to
/// beststart2 on v1-v2, bestend1 to bestend2 on v3-v4), if nearer than
/// bestdist; the edges' points' heights on the ground planes
fn closestEdgePoints(v1: V3, v2: V3, v3: V3, v4: V3, plane1: *const c.aas_plane_t, plane2: *const c.aas_plane_t, bs1: *V3, be1: *V3, bs2: *V3, be2: *V3, bestdist_in: f32) f32 {
    var bestdist = bestdist_in;
    var dir1 = sub(v2, v1);
    var dir2 = sub(v4, v3);
    // the horizontal directions
    dir1[2] = 0;
    dir2[2] = 0;
    // p1, p2: the points on area 2's edge nearest v1, v2; p3, p4: on area
    // 1's nearest v3, v4
    var p1: V3 = undefined;
    var p2: V3 = undefined;
    var p3: V3 = undefined;
    var p4: V3 = undefined;
    if (dir2[0] != 0) {
        const a2 = dir2[1] / dir2[0];
        const b2 = v3[1] - a2 * v3[0];
        p1[0] = (dot(v1, dir2) - (a2 * dir2[0] + b2 * dir2[1])) / dir2[0];
        p1[1] = a2 * p1[0] + b2;
        p2[0] = (dot(v2, dir2) - (a2 * dir2[0] + b2 * dir2[1])) / dir2[0];
        p2[1] = a2 * p2[0] + b2;
    } else {
        p1[0] = v3[0];
        p1[1] = v1[1];
        p2[0] = v3[0];
        p2[1] = v2[1];
    }
    if (dir1[0] != 0) {
        const a1 = dir1[1] / dir1[0];
        const b1 = v1[1] - a1 * v1[0];
        p3[0] = (dot(v3, dir1) - (a1 * dir1[0] + b1 * dir1[1])) / dir1[0];
        p3[1] = a1 * p3[0] + b1;
        p4[0] = (dot(v4, dir1) - (a1 * dir1[0] + b1 * dir1[1])) / dir1[0];
        p4[1] = a1 * p4[0] + b1;
    } else {
        p3[0] = v1[0];
        p3[1] = v3[1];
        p4[0] = v1[0];
        p4[1] = v4[1];
    }
    // the heights from the ground planes
    p1[2] = 0;
    p2[2] = 0;
    p3[2] = 0;
    p4[2] = 0;
    p1[2] = (plane2.dist - dot(plane2.normal, p1)) / plane2.normal[2];
    p2[2] = (plane2.dist - dot(plane2.normal, p2)) / plane2.normal[2];
    p3[2] = (plane1.dist - dot(plane1.normal, p3)) / plane1.normal[2];
    p4[2] = (plane1.dist - dot(plane1.normal, p4)) / plane1.normal[2];
    var founddist = false;
    if (between(p1, v3, v4)) {
        nearer(v1, p1, distance(v1, p1), &bestdist, bs1, be1, bs2, be2);
        founddist = true;
    }
    if (between(p2, v3, v4)) {
        nearer(v2, p2, distance(v2, p2), &bestdist, bs1, be1, bs2, be2);
        founddist = true;
    }
    if (between(p3, v1, v2)) {
        nearer(p3, v3, distance(v3, p3), &bestdist, bs1, be1, bs2, be2);
        founddist = true;
    }
    if (between(p4, v1, v2)) {
        nearer(p4, v4, distance(v4, p4), &bestdist, bs1, be1, bs2, be2);
        founddist = true;
    }
    // none: the nearest of the edges' ends
    if (!founddist) {
        const pairs = [4][2]V3{ .{ v1, v3 }, .{ v1, v4 }, .{ v2, v3 }, .{ v2, v4 } };
        for (pairs) |pr| {
            const dist = distance(pr[0], pr[1]);
            if (dist < bestdist) {
                bestdist = dist;
                bs1.* = pr[0];
                bs2.* = pr[0];
                be1.* = pr[1];
                be2.* = pr[1];
            }
        }
    }
    return bestdist;
}

pub export fn AAS_ClosestEdgePoints(v1: Vec, v2: Vec, v3: Vec, v4: Vec, plane1: *c.aas_plane_t, plane2: *c.aas_plane_t, beststart1: Vec, bestend1: Vec, beststart2: Vec, bestend2: Vec, bestdist: f32) f32 {
    var bs1 = get(beststart1);
    var be1 = get(bestend1);
    var bs2 = get(beststart2);
    var be2 = get(bestend2);
    const d = closestEdgePoints(get(v1), get(v2), get(v3), get(v4), plane1, plane2, &bs1, &be1, &bs2, &be2, bestdist);
    copy(bs1, beststart1);
    copy(be1, bestend1);
    copy(bs2, beststart2);
    copy(be2, bestend2);
    return d;
}

/// a fall onto ground a bot can stand on, without lava or slime, no deeper
/// than a barrier: walking does it (no jump)
fn standsBelow(teststart: V3) ?bool {
    var testend = teststart;
    testend[2] -= 100;
    var trace = traceBox(teststart, testend, c.PRESENCE_NORMAL);
    if (trace.startsolid != 0) return null;
    if (trace.fraction < 1) {
        const p = plane(trace.planenum);
        if (0.7 <= @as(f64, dot(p.normal, V3{ 0, 0, 1 }))) {
            if (c.AAS_PointContents(&trace.endpos) & (c.CONTENTS_LAVA | c.CONTENTS_SLIME) == 0) {
                if (teststart[2] - trace.endpos[2] <= phys().phys_maxbarrier) return true;
            }
        }
    }
    return false;
}

/// The two nearest points of the areas' ground (on an edge of a ground face
/// of each, the middle of a range of them), with gaps between: a jump is
/// predicted
pub export fn AAS_Reachability_Jump(area1num: c_int, area2num: c_int) c_int {
    if (AAS_AreaGrounded(area1num) == 0 or AAS_AreaGrounded(area2num) == 0) return c.qfalse;
    // not from or to a crouch area
    if (AAS_AreaCrouch(area1num) != 0 or AAS_AreaCrouch(area2num) != 0) return c.qfalse;
    const area1 = area(area1num);
    const area2 = area(area2num);
    const phys_jumpvel = phys().phys_jumpvel;
    const maxjumpdistance = 2 * AAS_MaxJumpDistance(phys_jumpvel);
    const maxjumpheight = AAS_MaxJumpHeight(phys_jumpvel);
    if (apart(area1, area2, 2, maxjumpdistance)) return c.qfalse;
    // area 2 too high to jump up to
    if (area1.maxs[2] + maxjumpheight < area2.mins[2]) return c.qfalse;
    var bestdist: f32 = 999999;
    // (never set in the C when no edges are near: not used then)
    var beststart: V3 = .{ 0, 0, 0 };
    var beststart2: V3 = .{ 0, 0, 0 };
    var bestend: V3 = .{ 0, 0, 0 };
    var bestend2: V3 = .{ 0, 0, 0 };
    var i: c_int = 0;
    while (i < area1.numfaces) : (i += 1) {
        const face1 = face(iabs(faceIndex(area1.firstface + i)));
        if (face1.faceflags & c.FACE_GROUND == 0) continue;
        var j: c_int = 0;
        while (j < area2.numfaces) : (j += 1) {
            const face2 = face(iabs(faceIndex(area2.firstface + j)));
            if (face2.faceflags & c.FACE_GROUND == 0) continue;
            var k: c_int = 0;
            while (k < face1.numedges) : (k += 1) {
                const edge1 = edge(iabs(edgeIndex(face1.firstedge + k)));
                var l: c_int = 0;
                while (l < face2.numedges) : (l += 1) {
                    const edge2 = edge(iabs(edgeIndex(face2.firstedge + l)));
                    bestdist = closestEdgePoints(vertex(edge1.v[0]), vertex(edge1.v[1]), vertex(edge2.v[0]), vertex(edge2.v[1]), plane(face1.planenum), plane(face2.planenum), &beststart, &bestend, &beststart2, &bestend2, bestdist);
                }
            }
        }
    }
    beststart = half(add(beststart, beststart2));
    bestend = half(add(bestend, bestend2));
    if (!(4 < bestdist and bestdist < maxjumpdistance)) return c.qfalse;
    var speed: f32 = undefined;
    var traveltype: c_int = undefined;
    if (bestdist <= 48 and @abs(@as(f64, beststart[2] - bestend[2])) < 8) {
        // very near and about as high: walking does
        speed = 400;
        traveltype = c.TRAVEL_WALKOFFLEDGE;
    } else if (c.AAS_HorizontalVelocityForJump(0, &beststart, &bestend, &speed) != 0) {
        speed *= 1.2;
        traveltype = c.TRAVEL_WALKOFFLEDGE;
    } else {
        // the horizontal speed of the jump: none, no jump
        if (c.AAS_HorizontalVelocityForJump(phys_jumpvel, &beststart, &bestend, &speed) == 0) return c.qfalse;
        speed *= 1.05;
        traveltype = c.TRAVEL_JUMP;
        // not too short a horizontal distance
        var dir = sub(bestend, beststart);
        dir[2] = 0;
        if (length(dir) < 10) return c.qfalse;
    }
    var dir = sub(bestend, beststart);
    _ = normalize(&dir);
    if (standsBelow(ma(beststart, 1, dir)) orelse return c.qfalse) return c.qfalse;
    if (standsBelow(ma(bestend, -1, dir)) orelse return c.qfalse) return c.qfalse;
    // the command's movement
    var cmdmove: V3 = .{ 0, 0, 0 };
    cmdmove[2] = if (traveltype & c.TRAVELTYPE_MASK == c.TRAVEL_JUMP) phys().phys_jumpvel else 0;
    dir = sub(bestend, beststart);
    dir[2] = 0;
    _ = normalize(&dir);
    const sidewards = cross(dir, V3{ 0, 0, 1 });
    var stopevent: c_int = c.SE_HITGROUND | c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE;
    if (AAS_AreaClusterPortal(area1num) == 0 and AAS_AreaClusterPortal(area2num) == 0) stopevent |= c.SE_TOUCHCLUSTERPORTAL;
    var testend: V3 = undefined;
    var move = std.mem.zeroes(Move);
    var n: c_int = 0;
    while (n < 3) : (n += 1) {
        if (n == 1) {
            testend = add(testend, sidewards);
        } else if (n == 2) {
            testend = sub(bestend, sidewards);
        } else {
            testend = bestend;
        }
        dir = sub(testend, beststart);
        dir[2] = 0;
        _ = normalize(&dir);
        var velocity = scale(dir, speed);
        _ = c.AAS_PredictClientMovement(&move, -1, &beststart, c.PRESENCE_NORMAL, c.qtrue, &velocity, &cmdmove, 3, 30, 0.1, stopevent, 0, c.qfalse);
        // not long enough to predict all of it
        if (30 <= move.frames) return c.qfalse;
        // not into slime or lava, nor through a cluster portal
        if (move.stopevent & (c.SE_ENTERSLIME | c.SE_ENTERLAVA) != 0) return c.qfalse;
        if (move.stopevent & c.SE_TOUCHCLUSTERPORTAL != 0) return c.qfalse;
        // the end in area 2, a little back too (it may have rushed through)
        var teststart = ma(move.endpos, -64, dir);
        teststart[2] += 1;
        var areas: [10]c_int = undefined;
        const numareas = c.AAS_TraceAreas(&move.endpos, &teststart, &areas, null, areas.len);
        var j: c_int = 0;
        while (j < numareas) : (j += 1) {
            if (areas[idx(j)] == area2num) break;
        }
        if (j < numareas) break;
    }
    if (3 <= n) return c.qfalse;
    const lreach = newLink(area2num, 0, 0, beststart, bestend, traveltype, 0) orelse return c.qfalse;
    dir = sub(bestend, beststart);
    const height = dir[2];
    dir[2] = 0;
    if (traveltype & c.TRAVELTYPE_MASK == c.TRAVEL_WALKOFFLEDGE and length(dir) < height) {
        lreach.traveltime = ushort(phys().rs_startwalkoffledge + height * 50 / phys().phys_gravity);
    } else {
        lreach.traveltime = ushort(phys().rs_startjump + distance(bestend, beststart) * 240 / phys().phys_maxwalkvelocity);
    }
    if (AAS_AreaJumpPad(area2num) == 0) {
        if (phys().phys_falldelta5 < AAS_FallDelta(beststart[2] - bestend[2])) {
            lreach.traveltime = addTime(lreach.traveltime, phys().rs_falldamage5);
        } else if (phys().phys_falldelta10 < AAS_FallDelta(beststart[2] - bestend[2])) {
            lreach.traveltime = addTime(lreach.traveltime, phys().rs_falldamage10);
        }
    }
    link(area1num, lreach);
    if (traveltype & c.TRAVELTYPE_MASK == c.TRAVEL_JUMP) reach_jump += 1 else reach_walkoffledge += 1;
    return c.qfalse;
}

/// a ladder face's normal, or an edge, counted vertical (cut to an int, as C)
fn vertical(f: f32) bool {
    return absLess(f, 0.1);
}

pub export fn AAS_Reachability_Ladder(area1num: c_int, area2num_in: c_int) c_int {
    var area2num = area2num_in;
    if (AAS_AreaLadder(area1num) == 0 or AAS_AreaLadder(area2num) == 0) return c.qfalse;
    const up: V3 = .{ 0, 0, 1 };
    // the most a player jumps with the jump's z velocity
    const maxjumpheight = AAS_MaxJumpHeight(phys().phys_jumpvel);
    const area1 = area(area1num);
    var area2 = area(area2num);
    var sharededgenum: c_int = 0;
    var ladderface1num: c_int = 0;
    var ladderface2num: c_int = 0;
    var bestface1area: f32 = -9999;
    var bestface2area: f32 = -9999;
    var ladderface1: ?*c.aas_face_t = null;
    var ladderface2: ?*c.aas_face_t = null;
    var i: c_int = 0;
    while (i < area1.numfaces) : (i += 1) {
        const face1num = faceIndex(area1.firstface + i);
        const face1 = face(iabs(face1num));
        if (face1.faceflags & c.FACE_LADDER == 0) continue;
        var j: c_int = 0;
        while (j < area2.numfaces) : (j += 1) {
            const face2num = faceIndex(area2.firstface + j);
            const face2 = face(iabs(face2num));
            if (face2.faceflags & c.FACE_LADDER == 0) continue;
            // faces sharing an edge
            var k: c_int = 0;
            while (k < face1.numedges) : (k += 1) {
                const edge1num = edgeIndex(face1.firstedge + k);
                var l: c_int = 0;
                while (l < face2.numedges) : (l += 1) {
                    const edge2num = edgeIndex(face2.firstedge + l);
                    if (iabs(edge1num) == iabs(edge2num)) {
                        // the faces with the largest area
                        const face1area = AAS_FaceArea(face1);
                        const face2area = AAS_FaceArea(face2);
                        if (bestface1area < face1area and bestface2area < face2area) {
                            bestface1area = face1area;
                            bestface2area = face2area;
                            ladderface1 = face1;
                            ladderface2 = face2;
                            ladderface1num = face1num;
                            ladderface2num = face2num;
                            sharededgenum = edge1num;
                        }
                        break;
                    }
                }
                if (l != face2.numedges) break;
            }
        }
    }
    const lf1 = ladderface1 orelse return c.qfalse;
    const lf2 = ladderface2 orelse return c.qfalse;
    // the middle of the shared edge
    const sharededge = edge(iabs(sharededgenum));
    const firstv: usize = @intFromBool(sharededgenum < 0);
    var v1 = vertex(sharededge.v[firstv]);
    var v2 = vertex(sharededge.v[1 - firstv]);
    var area1point = half(add(v1, v2));
    var area2point = area1point;
    var plane1 = plane(lf1.planenum ^ @as(c_int, @intFromBool(ladderface1num < 0)));
    const plane2 = plane(lf2.planenum ^ @as(c_int, @intFromBool(ladderface2num < 0)));
    // the points really into the areas
    const sharededgevec = sub(v2, v1);
    var dir = cross(plane1.normal, sharededgevec);
    _ = normalize(&dir);
    // 32: more than 16 (the bot's box)
    area1point = ma(area1point, -32, dir);
    area2point = ma(area2point, 32, dir);
    const ladderface1vertical = vertical(dot(plane1.normal, up));
    const ladderface2vertical = vertical(dot(plane2.normal, up));
    // only between vertical ladder faces
    if (!ladderface1vertical and !ladderface2vertical) return c.qfalse;
    // both vertical, not a sharp corner, the shared edge not too vertical
    if (ladderface1vertical and ladderface2vertical and 0.7 < @as(f64, dot(plane1.normal, plane2.normal)) and absLess(dot(sharededgevec, up), 0.7)) {
        const r1 = newLink(area2num, ladderface1num, iabs(sharededgenum), area1point, ma(area2point, -3, plane1.normal), c.TRAVEL_LADDER, 10) orelse return c.qfalse;
        link(area1num, r1);
        reach_ladder += 1;
        const r2 = newLink(area1num, ladderface2num, iabs(sharededgenum), area2point, ma(area1point, -3, plane1.normal), c.TRAVEL_LADDER, 10) orelse return c.qfalse;
        link(area2num, r2);
        reach_ladder += 1;
        return c.qtrue;
    }
    // the second ladder face a ground face too: the ladder's end, and a walk
    // off the ladder
    if (ladderface1vertical and lf2.faceflags & c.FACE_GROUND != 0) {
        var end = area2point;
        end[2] += 16;
        end = ma(end, -15, plane1.normal);
        const r1 = newLink(area2num, ladderface1num, iabs(sharededgenum), area1point, end, c.TRAVEL_LADDER, 10) orelse return c.qfalse;
        link(area1num, r1);
        reach_ladder += 1;
        const r2 = newLink(area1num, ladderface2num, iabs(sharededgenum), area2point, area1point, c.TRAVEL_WALKOFFLEDGE, 10) orelse return c.qfalse;
        link(area2num, r2);
        reach_walkoffledge += 1;
        return c.qtrue;
    }
    if (!ladderface1vertical) return c.qfalse;
    // the ladder face's lowest edge
    var lowestpoint: V3 = .{ 0, 0, 99999 };
    var lowestedgenum: c_int = 0;
    i = 0;
    while (i < lf1.numedges) : (i += 1) {
        const edge1num = iabs(edgeIndex(lf1.firstedge + i));
        const edge1 = edge(edge1num);
        v1 = vertex(edge1.v[0]);
        v2 = vertex(edge1.v[1]);
        const mid = half(add(v1, v2));
        if (mid[2] < lowestpoint[2]) {
            lowestpoint = mid;
            lowestedgenum = edge1num;
        }
    }
    plane1 = plane(lf1.planenum);
    // a trace down from the middle of that edge, no entities
    var start = ma(lowestpoint, 5, plane1.normal);
    var end = start;
    start[2] += 5;
    end[2] -= 100;
    var trace = traceBox(start, end, c.PRESENCE_NORMAL);
    trace.endpos[2] += 1;
    area2num = pointArea(trace.endpos);
    area2 = area(area2num);
    i = 0;
    while (i < area2.numfaces) : (i += 1) {
        const face2 = face(iabs(faceIndex(area2.firstface + i)));
        if (face2.faceflags & c.FACE_LADDER != 0) {
            if (vertical(dot(plane(face2.planenum).normal, up))) break;
        }
    }
    // from another area with no vertical ladder faces, the reachabilities
    // not there already
    if (area2.numfaces <= i and area2num != area1num and AAS_ReachabilityExists(area1num, area2num) == 0 and AAS_ReachabilityExists(area2num, area1num) == 0) {
        // a height that can be jumped
        if (start[2] - trace.endpos[2] < maxjumpheight) {
            const r1 = newLink(area2num, ladderface1num, lowestedgenum, lowestpoint, trace.endpos, c.TRAVEL_LADDER, 10) orelse return c.qfalse;
            link(area1num, r1);
            reach_ladder += 1;
            // the end a little into the ladder, and a little higher
            var lend = ma(lowestpoint, -5, plane1.normal);
            lend[2] += 10;
            const r2 = newLink(area1num, ladderface1num, lowestedgenum, trace.endpos, lend, c.TRAVEL_JUMP, 10) orelse return c.qfalse;
            link(area2num, r2);
            reach_jump += 1;
            return c.qtrue;
        }
    }
    return c.qfalse;
}

pub export fn AAS_TravelFlagsForTeam(ent: c_int) c_int {
    var notteam: c_int = undefined;
    if (c.AAS_IntForBSPEpairKey(ent, str("bot_notteam"), &notteam) == 0) return 0;
    if (notteam == 1) return c.TRAVELFLAG_NOTTEAM1;
    if (notteam == 2) return c.TRAVELFLAG_NOTTEAM2;
    return 0;
}

/// the first entity of a class (or any, for null) whose targetname is the
/// target
fn targeted(comptime classname: ?[]const u8, target: *const Key) c_int {
    var buf: Key = undefined;
    var dest = c.AAS_NextBSPEntity(0);
    while (dest != 0) : (dest = c.AAS_NextBSPEntity(dest)) {
        if (classname) |cn| {
            if (!value(dest, "classname", &buf)) continue;
            if (!eql(&buf, cn)) continue;
        }
        if (!value(dest, "targetname", &buf)) continue;
        if (same(&buf, target)) return dest;
    }
    return 0;
}

/// Teleporters: a trigger_multiple whose target is a target_teleporter's
/// targetname (whose target is the destination's), or a trigger_teleport
/// whose target is the destination's targetname
pub export fn AAS_Reachability_Teleport() void {
    var target: Key = undefined;
    var classname: Key = undefined;
    var model: Key = undefined;
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (!value(ent, "classname", &classname)) continue;
        const multiple = eql(&classname, "trigger_multiple");
        if (!multiple and !eql(&classname, "trigger_teleport")) continue;
        _ = value(ent, "model", &model);
        if (multiple) {
            print(c.PRT_MESSAGE, "trigger_multiple model = \"%s\"\n", .{@as([*c]u8, &model)});
        } else {
            print(c.PRT_MESSAGE, "trigger_teleport model = \"%s\"\n", .{@as([*c]u8, &model)});
        }
        var angles: V3 = .{ 0, 0, 0 };
        var mins: V3 = undefined;
        var maxs: V3 = undefined;
        var origin: V3 = undefined;
        c.AAS_BSPModelMinsMaxsOrigin(modelNum(&model), &angles, &mins, &maxs, &origin);
        if (!value(ent, "target", &target)) {
            if (multiple) {
                print(c.PRT_ERROR, "trigger_multiple at %1.0f %1.0f %1.0f without target\n", .{ @as(f64, origin[0]), @as(f64, origin[1]), @as(f64, origin[2]) });
            } else {
                print(c.PRT_ERROR, "trigger_teleport at %1.0f %1.0f %1.0f without target\n", .{ @as(f64, origin[0]), @as(f64, origin[1]), @as(f64, origin[2]) });
            }
            continue;
        }
        if (multiple) {
            const tele = targeted("target_teleporter", &target);
            if (tele == 0) continue;
            if (!value(tele, "target", &target)) {
                print(c.PRT_ERROR, "target_teleporter without target\n", .{});
                continue;
            }
        }
        // misc_teleporter_dest, though target_position and any other do
        const dest = targeted(null, &target);
        if (dest == 0) {
            print(c.PRT_ERROR, "teleporter without misc_teleporter_dest (%s)\n", .{@as([*c]u8, &target)});
            continue;
        }
        var destorigin: V3 = undefined;
        if (c.AAS_VectorForBSPEpairKey(dest, str("origin"), &destorigin) == 0) {
            print(c.PRT_ERROR, "teleporter destination (%s) without origin\n", .{@as([*c]u8, &target)});
            continue;
        }
        var area2num = pointArea(destorigin);
        // not into a teleporter or a jump pad
        if (AAS_AreaTeleporter(area2num) == 0 and AAS_AreaJumpPad(area2num) == 0) {
            var end = destorigin;
            end[2] -= 64;
            const trace = traceBox(destorigin, end, c.PRESENCE_CROUCH);
            if (trace.startsolid != 0) {
                print(c.PRT_ERROR, "teleporter destination (%s) in solid\n", .{@as([*c]u8, &target)});
                continue;
            }
            area2num = pointArea(trace.endpos);
            // where it ends up
            var angle: f32 = undefined;
            _ = c.AAS_FloatForBSPEpairKey(dest, str("angle"), &angle);
            var velocity: V3 = .{ 0, 0, 0 };
            if (angle != 0) {
                angles = .{ 0, angle, 0 };
                c.AngleVectors(&angles, &velocity, null, null);
                velocity = scale(velocity, 400);
            }
            var cmdmove: V3 = .{ 0, 0, 0 };
            var move = std.mem.zeroes(Move);
            _ = c.AAS_PredictClientMovement(&move, -1, &destorigin, c.PRESENCE_NORMAL, c.qfalse, &velocity, &cmdmove, 0, 30, 0.1, c.SE_HITGROUND | c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_TOUCHJUMPPAD | c.SE_TOUCHTELEPORTER, 0, c.qfalse);
            area2num = pointArea(move.endpos);
            if (move.stopevent & (c.SE_ENTERSLIME | c.SE_ENTERLAVA) != 0) {
                print(c.PRT_WARNING, "teleported into slime or lava at dest %s\n", .{@as([*c]u8, &target)});
            }
            destorigin = move.endpos;
        }
        mins = add(origin, mins);
        maxs = add(origin, maxs);
        const mid = half(add(mins, maxs));
        // an invalid (-1) entity linked
        const areas = c.AAS_LinkEntityClientBBox(&mins, &maxs, -1, c.PRESENCE_CROUCH);
        if (areas == null) print(c.PRT_MESSAGE, "trigger_multiple not in any area\n", .{});
        var l = areas;
        while (l != null) : (l = l.*.next_area) {
            if (AAS_AreaTeleporter(l.*.areanum) == 0) continue;
            const lreach = newLink(area2num, 0, 0, mid, destorigin, c.TRAVEL_TELEPORT, ushort(phys().rs_teleport)) orelse break;
            lreach.traveltype |= AAS_TravelFlagsForTeam(ent);
            link(l.*.areanum, lreach);
            reach_teleport += 1;
        }
        c.AAS_UnlinkFromAreas(areas);
    }
}

/// a grounded or swim area, going up 4 units at a time from the point
fn groundedNear(p: *V3) ?c_int {
    var areanum = pointArea(p.*);
    var k: c_int = 0;
    while (k < 16) : (k += 1) {
        if (areanum != 0) {
            if (AAS_AreaGrounded(areanum) != 0 or AAS_AreaSwim(areanum) != 0) return areanum;
        }
        p[2] += 4;
        areanum = pointArea(p.*);
    }
    return null;
}

/// the sides' middles and the corners of a box
fn around(mins: V3, mids: V3, maxs: V3) [2][8]f32 {
    return .{
        .{ mins[0], mids[0], maxs[0], mids[0], mins[0], maxs[0], maxs[0], mins[0] },
        .{ mids[1], maxs[1], mids[1], mins[1], maxs[1], maxs[1], mins[1], mins[1] },
    };
}

/// Elevators (func_plat)
pub export fn AAS_Reachability_Elevator() void {
    var model: Key = undefined;
    var classname: Key = undefined;
    var angles: V3 = .{ 0, 0, 0 };
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (!value(ent, "classname", &classname)) continue;
        if (!eql(&classname, "func_plat")) continue;
        if (!value(ent, "model", &model)) {
            print(c.PRT_ERROR, "func_plat without model\n", .{});
            continue;
        }
        // the model's number, past the '*'
        const modelnum = atoi(std.mem.sliceTo(model[1..], 0));
        if (modelnum <= 0) {
            print(c.PRT_ERROR, "func_plat with invalid model number\n", .{});
            continue;
        }
        // the origin usually (0, 0, 0), the mins and maxs absolute
        var mins: V3 = undefined;
        var maxs: V3 = undefined;
        var origin: V3 = undefined;
        c.AAS_BSPModelMinsMaxsOrigin(modelnum, &angles, &mins, &maxs, &origin);
        _ = c.AAS_VectorForBSPEpairKey(ent, str("origin"), &origin);
        // pos1 the top, pos2 the bottom
        const pos1 = origin;
        var pos2 = origin;
        var lip: f32 = undefined;
        _ = c.AAS_FloatForBSPEpairKey(ent, str("lip"), &lip);
        if (lip == 0) lip = 8;
        var height: f32 = undefined;
        _ = c.AAS_FloatForBSPEpairKey(ent, str("height"), &height);
        if (height == 0) height = (maxs[2] - mins[2]) - lip;
        var speed: f32 = undefined;
        _ = c.AAS_FloatForBSPEpairKey(ent, str("speed"), &speed);
        if (speed == 0) speed = 200;
        pos2[2] -= height;
        // just above the plat at the bottom, and at the top
        var mids = add(mins, maxs);
        var platbottom = maD(pos2, 0.5, mids);
        platbottom[2] = maxs[2] - (pos1[2] - pos2[2]) + 2;
        var plattop = maD(pos2, 0.5, mids);
        plattop[2] = maxs[2] + 2;
        // the box a little larger
        for (0..3) |k| {
            mins[k] -= 1;
            maxs[k] += 1;
        }
        mids = half(add(mins, maxs));
        const vals = around(mins, mids, maxs);
        // areas around the plat at the bottom
        var i: c_int = 0;
        while (i < 9) : (i += 1) {
            var area1num: c_int = undefined;
            var bottomorg: V3 = undefined;
            if (i < 8) {
                // at the plat's sides
                bottomorg = .{ origin[0] + vals[0][idx(i)], origin[1] + vals[1][idx(i)], platbottom[2] + 16 };
                area1num = groundedNear(&bottomorg) orelse continue;
            } else {
                // in the plat's middle
                bottomorg = plattop;
                bottomorg[2] += 24;
                area1num = pointArea(bottomorg);
                if (area1num == 0) continue;
                bottomorg = platbottom;
                bottomorg[2] += 24;
            }
            // areas around the plat at the top, a little further out each time
            var n: c_int = 0;
            while (n < 3) : (n += 1) {
                for (0..3) |k| {
                    mins[k] -= 4;
                    maxs[k] += 4;
                }
                const top = around(mins, mids, maxs);
                for (0..8) |j| {
                    var toporg: V3 = .{ origin[0] + top[0][j], origin[1] + top[1][j], plattop[2] + 16 };
                    // a grounded or swim area near the plat at the top
                    var area2num = pointArea(toporg);
                    var l: c_int = 0;
                    while (l < 16) : (l += 1) {
                        if (area2num != 0) {
                            if (AAS_AreaGrounded(area2num) != 0 or AAS_AreaSwim(area2num) != 0) {
                                var start = plattop;
                                start[2] += 32;
                                var end = toporg;
                                end[2] += 1;
                                const trace = traceBox(start, end, c.PRESENCE_CROUCH);
                                if (1 <= trace.fraction) break;
                            }
                        }
                        toporg[2] += 4;
                        area2num = pointArea(toporg);
                    }
                    // in solid
                    if (16 <= l) continue;
                    // not into the same area, an area not grounded, or one
                    // there already is a reachability to
                    if (area2num == area1num) continue;
                    if (AAS_AreaGrounded(area2num) == 0) continue;
                    if (AAS_ReachabilityExists(area1num, area2num) != 0) continue;
                    // the start within the elevator's box
                    var dir = sub(bottomorg, platbottom);
                    _ = normalize(&dir);
                    dir[0] = bottomorg[0] + 24 * dir[0];
                    dir[1] = bottomorg[1] + 24 * dir[1];
                    dir[2] = bottomorg[2];
                    var p: usize = 0;
                    while (p < 3) : (p += 1) {
                        if (dir[p] < origin[p] + mins[p] or origin[p] + maxs[p] < dir[p]) break;
                    }
                    if (3 <= p) continue;
                    // the face number the model's, the edge number the height
                    const lreach = newLink(area2num, modelnum, toInt(height), dir, toporg, c.TRAVEL_ELEVATOR, ushort(phys().rs_startelevator + height * 100 / speed)) orelse continue;
                    lreach.traveltype |= AAS_TravelFlagsForTeam(ent);
                    link(area1num, lreach);
                    // no further out
                    n = 9999;
                    reach_elevator += 1;
                }
            }
        }
    }
}

/// Links (not in any area's) from the areas whose ground is near enough the
/// edges of a face (a bobbing platform's) to it, or from it to the areas
pub export fn AAS_FindFaceReachabilities(facepoints: [*c]c.vec3_t, numpoints: c_int, p: *c.aas_plane_t, towardsface: c_int) ?*LReach {
    var lreachabilities: ?*LReach = null;
    var bestfacenum: c_int = 0;
    var bestfaceplane: *c.aas_plane_t = undefined;
    var beststart: V3 = .{ 0, 0, 0 };
    var beststart2: V3 = .{ 0, 0, 0 };
    var bestend: V3 = .{ 0, 0, 0 };
    var bestend2: V3 = .{ 0, 0, 0 };
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        const a = area(i);
        // the nearest of the area's ground edges and the face's edges
        var bestdist: f32 = 999999;
        var j: c_int = 0;
        while (j < a.numfaces) : (j += 1) {
            const facenum = faceIndex(a.firstface + j);
            const f = face(iabs(facenum));
            if (f.faceflags & c.FACE_GROUND == 0) continue;
            const faceplane = plane(f.planenum);
            var k: c_int = 0;
            while (k < f.numedges) : (k += 1) {
                const e = edge(iabs(edgeIndex(f.firstedge + k)));
                var l: c_int = 0;
                while (l < numpoints) : (l += 1) {
                    const v3 = get(facepoints[idx(l)]);
                    const v4 = get(facepoints[idx(@rem(l + 1, numpoints))]);
                    const dist = closestEdgePoints(vertex(e.v[0]), vertex(e.v[1]), v3, v4, faceplane, p, &beststart, &bestend, &beststart2, &bestend2, bestdist);
                    if (dist < bestdist) {
                        bestfacenum = facenum;
                        bestfaceplane = faceplane;
                        bestdist = dist;
                    }
                }
            }
        }
        if (192 < bestdist) continue;
        beststart = half(add(beststart, beststart2));
        bestend = half(add(bestend, bestend2));
        if (towardsface == 0) std.mem.swap(V3, &beststart, &bestend);
        var hordir = sub(bestend, beststart);
        hordir[2] = 0;
        const hordist = length(hordir);
        if (2 * AAS_MaxJumpDistance(phys().phys_jumpvel) < hordist) continue;
        // the end not much higher than the start, nor too far down
        if (beststart[2] < bestend[2] - 32) continue;
        if (bestend[2] < beststart[2] - 128) continue;
        // not too far: a walk off a ledge
        if (32 < hordist) {
            var speed: f32 = undefined;
            if (c.AAS_HorizontalVelocityForJump(0, &beststart, &bestend, &speed) == 0) continue;
        }
        beststart[2] += 1;
        bestend[2] += 1;
        var testpoint = if (towardsface != 0) bestend else beststart;
        testpoint[2] = 0;
        testpoint[2] = (bestfaceplane.dist - dot(bestfaceplane.normal, testpoint)) / bestfaceplane.normal[2];
        if (c.AAS_PointInsideFace(iabs(bestfacenum), &testpoint, 0.1) == 0) {
            // not overlapping: only down
            if (beststart[2] < bestend[2] - 16) continue;
        }
        const lreach = newLink(i, 0, 0, beststart, bestend, 0, 0) orelse return lreachabilities;
        lreach.next = lreachabilities;
        lreachabilities = lreach;
        c.AAS_PermanentLine(&lreach.start, &lreach.end, if (towardsface != 0) 1 else 2);
    }
    return lreachabilities;
}

/// a face of the bobbing platform's 4 edge points
fn bobFace(move: V3, mins: V3, mid: V3, maxs: V3) [4]V3 {
    var v: [4]V3 = undefined;
    for (&v) |*p| {
        p.* = move;
        p[2] += maxs[2] - mid[2];
        p[2] += 24;
    }
    v[0][0] += maxs[0] - mid[0];
    v[0][1] += maxs[1] - mid[1];
    v[1][0] += maxs[0] - mid[0];
    v[1][1] += mins[1] - mid[1];
    v[2][0] += mins[0] - mid[0];
    v[2][1] += mins[1] - mid[1];
    v[3][0] += mins[0] - mid[0];
    v[3][1] += maxs[1] - mid[1];
    return v;
}

/// (a << 16) | b of ints, two's complement
fn high16(a: c_int, b: c_int) c_int {
    return @bitCast((@as(c_uint, @bitCast(a)) << 16) | @as(c_uint, @bitCast(b)));
}

/// Bobbing platforms (func_bobbing)
pub export fn AAS_Reachability_FuncBobbing() void {
    var classname: Key = undefined;
    var model: Key = undefined;
    var angles: V3 = .{ 0, 0, 0 };
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (!value(ent, "classname", &classname)) continue;
        if (!eql(&classname, "func_bobbing")) continue;
        var height: f32 = undefined;
        _ = c.AAS_FloatForBSPEpairKey(ent, str("height"), &height);
        if (height == 0) height = 32;
        if (!value(ent, "model", &model)) {
            print(c.PRT_ERROR, "func_bobbing without model\n", .{});
            continue;
        }
        const modelnum = atoi(std.mem.sliceTo(model[1..], 0));
        if (modelnum <= 0) {
            print(c.PRT_ERROR, "func_bobbing with invalid model number\n", .{});
            continue;
        }
        // the entity's origin, if it has one
        var origin: V3 = undefined;
        if (c.AAS_VectorForBSPEpairKey(ent, str("origin"), &origin) == 0) origin = .{ 0, 0, 0 };
        var mins: V3 = undefined;
        var maxs: V3 = undefined;
        c.AAS_BSPModelMinsMaxsOrigin(modelnum, &angles, &mins, &maxs, null);
        mins = add(mins, origin);
        maxs = add(maxs, origin);
        const mid = half(add(mins, maxs));
        origin = mid;
        var move_end = origin;
        var move_start = origin;
        var spawnflags: c_int = undefined;
        _ = c.AAS_IntForBSPEpairKey(ent, str("spawnflags"), &spawnflags);
        // the axis it bobs on
        const axis: usize = if (spawnflags & 1 != 0) 0 else if (spawnflags & 2 != 0) 1 else 2;
        move_start[axis] -= height;
        move_end[axis] += height;
        c.Log_Write(str("funcbob model %d, start = {%1.1f, %1.1f, %1.1f} end = {%1.1f, %1.1f, %1.1f}\n"), modelnum, @as(f64, move_start[0]), @as(f64, move_start[1]), @as(f64, move_start[2]), @as(f64, move_end[0]), @as(f64, move_end[1]), @as(f64, move_end[2]));
        var start_edgeverts = bobFace(move_start, mins, mid, maxs);
        var start_plane = std.mem.zeroes(c.aas_plane_t);
        start_plane.dist = start_edgeverts[0][2];
        start_plane.normal = .{ 0, 0, 1 };
        var end_edgeverts = bobFace(move_end, mins, mid, maxs);
        var end_plane = std.mem.zeroes(c.aas_plane_t);
        end_plane.dist = end_edgeverts[0][2];
        end_plane.normal = .{ 0, 0, 1 };
        var move_start_top = move_start;
        move_start_top[2] += maxs[2] - mid[2] + 24;
        var move_end_top = move_end;
        move_end_top[2] += maxs[2] - mid[2] + 24;
        if (pointArea(move_start_top) == 0) continue;
        if (pointArea(move_end_top) == 0) continue;
        var i: c_int = 0;
        while (i < 2) : (i += 1) {
            const firststartreach = if (i == 0) AAS_FindFaceReachabilities(&start_edgeverts, 4, &start_plane, c.qtrue) else AAS_FindFaceReachabilities(&end_edgeverts, 4, &end_plane, c.qtrue);
            const firstendreach = if (i == 0) AAS_FindFaceReachabilities(&end_edgeverts, 4, &end_plane, c.qfalse) else AAS_FindFaceReachabilities(&start_edgeverts, 4, &start_plane, c.qfalse);
            // from the start to the end
            var startreach = firststartreach;
            while (startreach) |sr| : (startreach = sr.next) {
                var endreach = firstendreach;
                while (endreach) |er| : (endreach = er.next) {
                    c.Log_Write(str("funcbob reach from area %d to %d\n"), sr.areanum, er.areanum);
                    const org = if (i == 0) move_start_top else move_end_top;
                    var dir = sub(sr.start, org);
                    dir[2] = 0;
                    _ = normalize(&dir);
                    var start = ma(sr.start, 1, dir);
                    start[2] += 1;
                    var end = ma(sr.start, 16, dir);
                    end[2] += 1;
                    var areas: [10]c_int = undefined;
                    var points: [10]c.vec3_t = undefined;
                    const numareas = c.AAS_TraceAreas(&start, &end, &areas, &points, 10);
                    if (numareas <= 0) continue;
                    if (1 < numareas) sr.start = points[1] else sr.start = end;
                    if (pointArea(sr.start) == 0) continue;
                    if (pointArea(er.end) == 0) continue;
                    const edgenum = if (i == 0)
                        high16(toInt(move_start[axis]), toInt(move_end[axis]) & 0x0000ffff)
                    else
                        high16(toInt(move_end[axis]), toInt(move_start[axis]) & 0x0000ffff);
                    // (the C wrote through a heap out of links)
                    const lreach = newLink(er.areanum, high16(spawnflags, 0) | modelnum, edgenum, sr.start, er.end, c.TRAVEL_FUNCBOB, ushort(phys().rs_funcbob)) orelse continue;
                    lreach.traveltype |= AAS_TravelFlagsForTeam(ent);
                    reach_funcbob += 1;
                    link(sr.areanum, lreach);
                }
            }
            startreach = firststartreach;
            while (startreach) |sr| {
                startreach = sr.next;
                AAS_FreeReachability(sr);
            }
            var endreach = firstendreach;
            while (endreach) |er| {
                endreach = er.next;
                AAS_FreeReachability(er);
            }
            // only up with the ones that go up and down
            if (spawnflags & 1 == 0 and spawnflags & 2 == 0) break;
        }
    }
}

/// Jump pads (trigger_push): where the push takes a bot, and where air
/// control gets it to from there
pub export fn AAS_Reachability_JumpPad() void {
    const bot_visualizejumppads = toInt(c.LibVarValue(str("bot_visualizejumppads"), str("0")));
    var classname: Key = undefined;
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (!value(ent, "classname", &classname)) continue;
        if (!eql(&classname, "trigger_push")) continue;
        var areastart: V3 = undefined;
        var absmins: V3 = undefined;
        var absmaxs: V3 = undefined;
        var velocity: V3 = undefined;
        if (AAS_GetJumpPadInfo(ent, &areastart, &absmins, &absmaxs, &velocity) == 0) continue;
        // the areas the jump pad's brush is in
        const areas = c.AAS_LinkEntityClientBBox(&absmins, &absmaxs, -1, c.PRESENCE_CROUCH);
        var l = areas;
        while (l != null) : (l = l.*.next_area) {
            if (AAS_AreaJumpPad(l.*.areanum) != 0) break;
        }
        if (l == null) {
            print(c.PRT_MESSAGE, "trigger_push not in any jump pad area\n", .{});
            c.AAS_UnlinkFromAreas(areas);
            continue;
        }
        print(c.PRT_MESSAGE, "found a trigger_push with velocity %f %f %f\n", .{ @as(f64, velocity[0]), @as(f64, velocity[1]), @as(f64, velocity[2]) });
        var move = std.mem.zeroes(Move);
        var cmdmove: V3 = .{ 0, 0, 0 };
        // a horizontal velocity: a reachability without air control
        if (velocity[0] != 0 or velocity[1] != 0) {
            var area2num: c_int = 0;
            var i: c_int = 0;
            while (i < 20) : (i += 1) {
                _ = c.AAS_PredictClientMovement(&move, -1, &areastart, c.PRESENCE_NORMAL, c.qfalse, &velocity, &cmdmove, 0, 30, 0.1, c.SE_HITGROUND | c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_TOUCHJUMPPAD | c.SE_TOUCHTELEPORTER, 0, bot_visualizejumppads);
                area2num = move.endarea;
                l = areas;
                while (l != null) : (l = l.*.next_area) {
                    if (AAS_AreaJumpPad(l.*.areanum) == 0) continue;
                    if (l.*.areanum == area2num) break;
                }
                if (l == null) break;
                areastart = move.endpos;
                velocity = move.velocity;
            }
            if (area2num != 0 and i < 20) {
                l = areas;
                while (l != null) : (l = l.*.next_area) {
                    if (AAS_AreaJumpPad(l.*.areanum) == 0) continue;
                    if (AAS_ReachabilityExists(l.*.areanum, area2num) != 0) continue;
                    // the face number the z velocity, the edge number the
                    // horizontal one
                    const hor = @sqrt(@as(f64, velocity[0] * velocity[0] + velocity[1] * velocity[1]));
                    const lreach = newLink(area2num, toInt(velocity[2]), toIntD(hor), areastart, move.endpos, c.TRAVEL_JUMPPAD, ushort(phys().rs_jumppad)) orelse {
                        c.AAS_UnlinkFromAreas(areas);
                        return;
                    };
                    lreach.traveltype |= AAS_TravelFlagsForTeam(ent);
                    link(l.*.areanum, lreach);
                    reach_jumppad += 1;
                }
            }
        }
        if (100 < @abs(velocity[0]) or 100 < @abs(velocity[1])) {
            c.AAS_UnlinkFromAreas(areas);
            continue;
        }
        // areas reached with air control
        var area2num: c_int = 1;
        while (area2num < w().numareas) : (area2num += 1) {
            const visualize = c.qfalse;
            // never back to one of the jump pad's areas, nor where there
            // are reachabilities already
            l = areas;
            while (l != null) : (l = l.*.next_area) {
                if (AAS_ReachabilityExists(l.*.areanum, area2num) != 0) break;
                if (AAS_AreaJumpPad(l.*.areanum) != 0) {
                    if (l.*.areanum == area2num) break;
                }
            }
            if (l != null) continue;
            const area2 = area(area2num);
            var i: c_int = 0;
            while (i < area2.numfaces) : (i += 1) {
                const face2num = faceIndex(area2.firstface + i);
                const face2 = face(iabs(face2num));
                if (face2.faceflags & c.FACE_GROUND == 0) continue;
                // (the C took the face by its signed number)
                var facecenter = faceCenter(iabs(face2num));
                // only higher up
                if (facecenter[2] < areastart[2]) continue;
                // the jump pad's z velocity, the horizontal speed for it
                const zvel = velocity[2];
                var speed: f32 = undefined;
                const ret = c.AAS_HorizontalVelocityForJump(zvel, &areastart, &facecenter, &speed);
                if (ret != 0 and speed < 150) {
                    // towards the face's centre
                    var dir = sub(facecenter, areastart);
                    dir[2] = 0;
                    _ = normalize(&dir);
                    cmdmove = scale(dir, speed);
                    _ = c.AAS_PredictClientMovement(&move, -1, &areastart, c.PRESENCE_NORMAL, c.qfalse, &velocity, &cmdmove, 30, 30, 0.1, c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_TOUCHJUMPPAD | c.SE_TOUCHTELEPORTER | c.SE_HITGROUNDAREA, area2num, visualize);
                    // predicted in time, not into slime or lava, not falling
                    // too far
                    if (move.frames < 30 and move.stopevent & (c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE) == 0 and move.stopevent & (c.SE_HITGROUNDAREA | c.SE_TOUCHJUMPPAD | c.SE_TOUCHTELEPORTER) != 0) {
                        // never back to the same jump pad
                        l = areas;
                        while (l != null) : (l = l.*.next_area) {
                            if (l.*.areanum == move.endarea) break;
                        }
                        if (l == null) {
                            l = areas;
                            while (l != null) : (l = l.*.next_area) {
                                if (AAS_AreaJumpPad(l.*.areanum) == 0) continue;
                                if (AAS_ReachabilityExists(l.*.areanum, area2num) != 0) continue;
                                const hor = @sqrt(@as(f64, cmdmove[0] * cmdmove[0] + cmdmove[1] * cmdmove[1]));
                                const lreach = newLink(move.endarea, toInt(velocity[2]), toIntD(hor), areastart, facecenter, c.TRAVEL_JUMPPAD, ushort(phys().rs_aircontrolledjumppad)) orelse {
                                    c.AAS_UnlinkFromAreas(areas);
                                    return;
                                };
                                lreach.traveltype |= AAS_TravelFlagsForTeam(ent);
                                link(l.*.areanum, lreach);
                                reach_jumppad += 1;
                            }
                        }
                    }
                }
            }
        }
        c.AAS_UnlinkFromAreas(areas);
    }
}

/// a trace down from an area's centre (none from in solid)
fn dropFromCenter(area1num: c_int) ?V3 {
    const start = area(area1num).center;
    if (pointArea(start) == 0) {
        c.Log_Write(str("area %d center %f %f %f in solid?\r\n"), area1num, @as(f64, start[0]), @as(f64, start[1]), @as(f64, start[2]));
    }
    var end = start;
    end[2] -= 1000;
    const trace = traceBox(start, end, c.PRESENCE_CROUCH);
    if (trace.startsolid != 0) return null;
    return trace.endpos;
}

/// The grapple: never at ground faces, always to a higher area pretty far
pub export fn AAS_Reachability_Grapple(area1num: c_int, area2num: c_int) c_int {
    // on the ground or swimming
    if (AAS_AreaGrounded(area1num) == 0 and AAS_AreaSwim(area1num) == 0) return c.qfalse;
    // not from a crouch area
    if (c.AAS_AreaPresenceType(area1num) & c.PRESENCE_NORMAL == 0) return c.qfalse;
    // not from swimming: it doesn't work right
    if (AAS_AreaSwim(area1num) != 0) return c.qfalse;
    const area1 = area(area1num);
    const area2 = area(area2num);
    // not towards much lower areas
    if (area2.maxs[2] < area1.mins[2]) return c.qfalse;
    const areastart = dropFromCenter(area1num) orelse return c.qfalse;
    const down: V3 = .{ 0, 0, -1 };
    var i: c_int = 0;
    while (i < area2.numfaces) : (i += 1) {
        const face2num = faceIndex(area2.firstface + i);
        const face2 = face(iabs(face2num));
        // a solid face
        if (face2.faceflags & c.FACE_SOLID == 0) continue;
        // towards the face's first vertex: not a face facing away
        const v = vertex(edge(iabs(edgeIndex(face2.firstedge))).v[0]);
        var dir = sub(v, areastart);
        const normal = plane(face2.planenum).normal;
        if (0 < dot(normal, dir)) continue;
        // (the C took the face by its signed number)
        const facecenter = faceCenter(iabs(face2num));
        // only higher up
        if (facecenter[2] < areastart[2] + 64) continue;
        // only vertical faces, or ones facing down
        if (dot(normal, down) < 0) continue;
        // towards the face's centre
        dir = sub(facecenter, areastart);
        const z = dir[2];
        dir[2] = 0;
        const hordist = length(dir);
        if (hordist == 0) continue;
        if (2000 < hordist) continue;
        // the movement's least angle
        const mingrappleangle: f32 = 15;
        if (@as(f64, z / hordist) < @tan(2 * std.math.pi * @as(f64, mingrappleangle) / 360)) continue;
        var start = facecenter;
        var end = ma(facecenter, -500, normal);
        const bsptrace = c.AAS_Trace(&start, null, null, &end, 0, c.CONTENTS_SOLID);
        // not on the sky, the hook's point near the AAS wall
        if (bsptrace.surface.flags & c.SURF_SKY != 0 or 32 < bsptrace.fraction * 500) continue;
        // a full box from the area's centre on the ground to the face's
        dir = sub(facecenter, areastart);
        _ = normalize(&dir);
        start = ma(areastart, 4, dir);
        end = bsptrace.endpos;
        var trace = traceBox(start, end, c.PRESENCE_NORMAL);
        if (24 < length(sub(trace.endpos, facecenter))) continue;
        start = trace.endpos;
        end = trace.endpos;
        end[2] -= @as(f32, @floatFromInt(AAS_FallDamageDistance()));
        trace = traceBox(start, end, c.PRESENCE_NORMAL);
        if (1 <= trace.fraction) continue;
        // the area it ends in: not lava or slime, not the source, no
        // reachability there already, one to stand in
        const areanum = pointArea(trace.endpos);
        if (settings(areanum).contents & (c.AREACONTENTS_SLIME | c.AREACONTENTS_LAVA) != 0) continue;
        if (areanum == area1num) continue;
        if (AAS_ReachabilityExists(area1num, areanum) != 0) continue;
        if (AAS_AreaGrounded(areanum) == 0) continue;
        // never through cluster portals
        var areas: [20]c_int = undefined;
        var astart = areastart;
        var aend = bsptrace.endpos;
        const numareas = c.AAS_TraceAreas(&astart, &aend, &areas, null, 20);
        if (20 <= numareas) continue;
        var j: c_int = 0;
        while (j < numareas) : (j += 1) {
            if (settings(areas[idx(j)]).contents & c.AREACONTENTS_CLUSTERPORTAL != 0) break;
        }
        if (j < numareas) continue;
        const lreach = newLink(areanum, face2num, 0, areastart, bsptrace.endpos, c.TRAVEL_GRAPPLEHOOK, 0) orelse return c.qfalse;
        lreach.traveltime = ushort(@as(f64, phys().rs_startgrapple) + @as(f64, length(sub(lreach.end, lreach.start))) * 0.25);
        link(area1num, lreach);
        reach_grapple += 1;
    }
    return c.qfalse;
}

/// The areas weapon jumps go to: those of the good items, the jump pads'
pub export fn AAS_SetWeaponJumpAreaFlags() void {
    var mins: V3 = .{ -15, -15, -15 };
    var maxs: V3 = .{ 15, 15, 15 };
    const items = [_][]const u8{ "item_armor_body", "item_armor_combat", "item_health_mega", "weapon_grenadelauncher", "weapon_rocketlauncher", "weapon_lightning", "weapon_plasmagun", "weapon_railgun", "weapon_bfg", "item_quad", "item_regen", "item_invulnerability" };
    var classname: Key = undefined;
    var weaponjumpareas: c_int = 0;
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (!value(ent, "classname", &classname)) continue;
        const name = std.mem.sliceTo(&classname, 0);
        for (items) |it| {
            if (std.mem.eql(u8, name, it)) break;
        } else continue;
        var origin: V3 = undefined;
        if (c.AAS_VectorForBSPEpairKey(ent, str("origin"), &origin) == 0) continue;
        var spawnflags: c_int = 0;
        _ = c.AAS_IntForBSPEpairKey(ent, str("spawnflags"), &spawnflags);
        // not a stationary item
        if (spawnflags & 1 == 0) {
            if (c.AAS_DropToFloor(&origin, &mins, &maxs) == 0) {
                print(c.PRT_MESSAGE, "%s in solid at (%1.1f %1.1f %1.1f)\n", .{ @as([*c]u8, &classname), @as(f64, origin[0]), @as(f64, origin[1]), @as(f64, origin[2]) });
            }
        }
        const areanum = AAS_BestReachableArea(&origin, &mins, &maxs, &origin);
        // a bot may rocket jump to it
        settings(areanum).areaflags |= AREA_WEAPONJUMP;
        weaponjumpareas += 1;
    }
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (settings(i).contents & c.AREACONTENTS_JUMPPAD != 0) {
            settings(i).areaflags |= AREA_WEAPONJUMP;
            weaponjumpareas += 1;
        }
    }
    print(c.PRT_MESSAGE, "%d weapon jump areas\n", .{weaponjumpareas});
}

/// A weapon jump to a higher area with a good item in it
pub export fn AAS_Reachability_WeaponJump(area1num: c_int, area2num: c_int) c_int {
    const visualize = c.qfalse;
    if (AAS_AreaGrounded(area1num) == 0 or AAS_AreaSwim(area1num) != 0) return c.qfalse;
    if (AAS_AreaGrounded(area2num) == 0) return c.qfalse;
    // only towards areas with a good item in them
    if (settings(area2num).areaflags & AREA_WEAPONJUMP == 0) return c.qfalse;
    const area1 = area(area1num);
    const area2 = area(area2num);
    // not towards much lower areas
    if (area2.maxs[2] < area1.mins[2]) return c.qfalse;
    var areastart = dropFromCenter(area1num) orelse return c.qfalse;
    var i: c_int = 0;
    while (i < area2.numfaces) : (i += 1) {
        const face2num = faceIndex(area2.firstface + i);
        const face2 = face(iabs(face2num));
        if (face2.faceflags & c.FACE_GROUND == 0) continue;
        // (the C took the face by its signed number)
        var facecenter = faceCenter(iabs(face2num));
        // only higher up
        if (facecenter[2] < areastart[2] + 64) continue;
        // (2 rounds would make BFG jumps too)
        // the rocket jump's z velocity, the horizontal speed for it
        const zvel = c.AAS_RocketJumpZVelocity(&areastart);
        var speed: f32 = undefined;
        const ret = c.AAS_HorizontalVelocityForJump(zvel, &areastart, &facecenter, &speed);
        if (ret != 0 and speed < 300) {
            // towards the face's centre
            var dir = sub(facecenter, areastart);
            dir[2] = 0;
            _ = normalize(&dir);
            var cmdmove = scale(dir, speed);
            var velocity: V3 = .{ 0, 0, zvel };
            var move = std.mem.zeroes(Move);
            _ = c.AAS_PredictClientMovement(&move, -1, &areastart, c.PRESENCE_NORMAL, c.qtrue, &velocity, &cmdmove, 30, 30, 0.1, c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_TOUCHJUMPPAD | c.SE_HITGROUND | c.SE_HITGROUNDAREA, area2num, visualize);
            // predicted in time, not into slime or lava, not falling too far
            if (move.frames < 30 and move.stopevent & (c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE) == 0 and move.stopevent & (c.SE_HITGROUNDAREA | c.SE_TOUCHJUMPPAD) != 0) {
                const lreach = newLink(area2num, 0, 0, areastart, facecenter, c.TRAVEL_ROCKETJUMP, ushort(phys().rs_rocketjump)) orelse return c.qfalse;
                link(area1num, lreach);
                reach_rocketjump += 1;
                return c.qtrue;
            }
        }
    }
    return c.qfalse;
}

/// More walk off ledge reachabilities from an area: over its ground faces'
/// edges that other faces share
pub export fn AAS_Reachability_WalkOffLedge(areanum: c_int) void {
    if (AAS_AreaGrounded(areanum) == 0 or AAS_AreaSwim(areanum) != 0) return;
    const a = area(areanum);
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        const face1 = face(iabs(faceIndex(a.firstface + i)));
        // a ground face
        if (face1.faceflags & c.FACE_GROUND == 0) continue;
        var k: c_int = 0;
        while (k < face1.numedges) : (k += 1) {
            const edge1num = edgeIndex(face1.firstedge + k);
            // a face, not ground, with the same edge
            var j: c_int = 0;
            while (j < a.numfaces) : (j += 1) {
                const face2num = faceIndex(a.firstface + j);
                const face2 = face(iabs(face2num));
                if (face2.faceflags & c.FACE_GROUND != 0) continue;
                var l: c_int = 0;
                edges: while (l < face2.numedges) : (l += 1) {
                    const edge2num = edgeIndex(face2.firstedge + l);
                    if (iabs(edge1num) != iabs(edge2num)) continue;
                    // the area on the face's other side
                    const otherareanum = if (face2.frontarea == areanum) face2.backarea else face2.frontarea;
                    const area2 = area(otherareanum);
                    // grounded: a gap there?
                    if (settings(otherareanum).areaflags & c.AREA_GROUNDED != 0) {
                        var gap = false;
                        var n: c_int = 0;
                        while (n < area2.numfaces) : (n += 1) {
                            const face3num = faceIndex(area2.firstface + n);
                            // not the face the two areas share
                            if (iabs(face3num) == iabs(face2num)) continue;
                            const face3 = face(iabs(face3num));
                            // the edge in all three faces
                            var m: c_int = 0;
                            while (m < face3.numedges) : (m += 1) {
                                const edge3num = edgeIndex(face3.firstedge + m);
                                if (iabs(edge3num) == iabs(edge1num)) {
                                    if (face3.faceflags & c.FACE_SOLID == 0) {
                                        gap = true;
                                    } else if (face3.faceflags & c.FACE_GROUND != 0) {
                                        gap = false;
                                    } else {
                                        // more situations to be handled
                                        gap = true;
                                    }
                                    break;
                                }
                            }
                            if (m < face3.numedges) break;
                        }
                        if (!gap) break :edges;
                    }
                    // a walk off the ledge
                    const e = edge(iabs(edge1num));
                    const side: usize = @intFromBool(edge1num < 0);
                    const v1 = vertex(e.v[side]);
                    const v2 = vertex(e.v[1 - side]);
                    // the points really into the areas
                    var dir = cross(plane(face1.planenum).normal, sub(v2, v1));
                    _ = normalize(&dir);
                    var mid = half(add(v1, v2));
                    mid = ma(mid, 8, dir);
                    var testend = mid;
                    testend[2] -= 1000;
                    const trace = traceBox(mid, testend, c.PRESENCE_CROUCH);
                    if (trace.startsolid != 0) break :edges;
                    const reachareanum = pointArea(trace.endpos);
                    if (reachareanum == areanum) break :edges;
                    if (AAS_ReachabilityExists(areanum, reachareanum) != 0) break :edges;
                    if (AAS_AreaGrounded(reachareanum) == 0 and AAS_AreaSwim(reachareanum) == 0) break :edges;
                    if (settings(reachareanum).contents & (c.AREACONTENTS_SLIME | c.AREACONTENTS_LAVA) != 0) break :edges;
                    // not through a cluster portal
                    var areas: [10]c_int = undefined;
                    const numareas = c.AAS_TraceAreas(&mid, &testend, &areas, null, areas.len);
                    var p: c_int = 0;
                    while (p < numareas) : (p += 1) {
                        if (AAS_AreaClusterPortal(areas[idx(p)]) != 0) break;
                    }
                    if (p < numareas) break :edges;
                    // a most fall height set, and falling further
                    if (phys().rs_maxfallheight != 0 and phys().rs_maxfallheight < @abs(mid[2] - trace.endpos[2])) break :edges;
                    const t = @as(f64, phys().rs_startwalkoffledge) + @abs(@as(f64, mid[2] - trace.endpos[2])) * 50 / @as(f64, phys().phys_gravity);
                    const lreach = newLink(reachareanum, 0, edge1num, mid, trace.endpos, c.TRAVEL_WALKOFFLEDGE, ushort(t)) orelse break :edges;
                    if (AAS_AreaSwim(reachareanum) == 0 and AAS_AreaJumpPad(reachareanum) == 0) {
                        if (phys().phys_falldelta5 < AAS_FallDelta(mid[2] - trace.endpos[2])) {
                            lreach.traveltime = addTime(lreach.traveltime, phys().rs_falldamage5);
                        } else if (phys().phys_falldelta10 < AAS_FallDelta(mid[2] - trace.endpos[2])) {
                            lreach.traveltime = addTime(lreach.traveltime, phys().rs_falldamage10);
                        }
                    }
                    link(areanum, lreach);
                    reach_walkoffledge += 1;
                }
            }
        }
    }
}

/// The links into aasworld's reachabilities, each area's in a row
pub export fn AAS_StoreReachability() void {
    if (w().reachability != null) c.FreeMemory(w().reachability);
    const count: usize = idx(numlreachabilities + 10);
    w().reachability = @ptrCast(@alignCast(c.GetClearedMemory(@intCast(count * @sizeOf(c.aas_reachability_t)))));
    const reach = w().reachability[0..count];
    w().reachabilitysize = 1;
    var i: c_int = 0;
    while (i < w().numareas) : (i += 1) {
        const as = settings(i);
        as.firstreachablearea = w().reachabilitysize;
        as.numreachableareas = 0;
        var lr = areaLinks(i).*;
        while (lr) |x| : (lr = x.next) {
            const r = &reach[idx(as.firstreachablearea + as.numreachableareas)];
            r.areanum = x.areanum;
            r.facenum = x.facenum;
            r.edgenum = x.edgenum;
            r.start = x.start;
            r.end = x.end;
            r.traveltype = x.traveltype;
            r.traveltime = x.traveltime;
            as.numreachableareas += 1;
        }
        w().reachabilitysize += as.numreachableareas;
    }
}

/// The reachabilities of the next areas, for a while: true while not done.
/// (walk: equal floors and steps; crouch, barrier jumps, ladders (falling
/// off and jumping up to them too), swimming, water jumps, teleporters,
/// elevators, the grapple, jump pads and bobbing platforms all; jumps 80%,
/// walking off ledges 90%; rocket jumps only to areas with items; no
/// double, ramp, strafe or BFG jumps)
pub export fn AAS_ContinueInitReachability(time: f32) c_int {
    _ = time;
    if (w().loaded == 0) return c.qfalse;
    // all the areas done
    if (w().numareas + 2 <= w().numreachabilityareas) return c.qfalse;
    // starting with area 1 (area 0 is a dummy)
    if (w().numreachabilityareas == 1) {
        print(c.PRT_MESSAGE, "calculating reachability...\n", .{});
        lastpercentage = 0;
        framereachability = 2000;
        reachability_delay = 1000;
    }
    // the areas to do this time
    const todo = w().numreachabilityareas +% toInt(framereachability);
    const start_time = c.Sys_MilliSeconds();
    const tele_pad = c.AREACONTENTS_TELEPORTER | c.AREACONTENTS_JUMPPAD;
    var i = w().numreachabilityareas;
    while (i < w().numareas and i < todo) : (i += 1) {
        w().numreachabilityareas += 1;
        // jump pad reachabilities only from jump pad areas
        if (settings(i).contents & c.AREACONTENTS_JUMPPAD != 0) continue;
        var j: c_int = 1;
        while (j < w().numareas) : (j += 1) {
            if (i == j) continue;
            // never from teleporter or jump pad areas to others
            if (settings(i).contents & tele_pad != 0) {
                if (settings(j).contents & tele_pad == 0) continue;
            }
            if (AAS_ReachabilityExists(i, j) != 0) continue;
            if (AAS_Reachability_Swim(i, j) != 0) continue;
            if (AAS_Reachability_EqualFloorHeight(i, j) != 0) continue;
            if (AAS_Reachability_Step_Barrier_WaterJump_WalkOffLedge(i, j) != 0) continue;
            if (AAS_Reachability_Ladder(i, j) != 0) continue;
            if (AAS_Reachability_Jump(i, j) != 0) continue;
        }
        // never these from teleporter or jump pad areas
        if (settings(i).contents & tele_pad != 0) continue;
        j = 1;
        while (j < w().numareas) : (j += 1) {
            if (i == j) continue;
            if (AAS_ReachabilityExists(i, j) != 0) continue;
            if (calcgrapplereach != 0) _ = AAS_Reachability_Grapple(i, j);
            _ = AAS_Reachability_WeaponJump(i, j);
        }
        // longer than the most a time takes
        if (toInt(reachability_delay) < c.Sys_MilliSeconds() -% start_time) break;
        if (lastpercentage < @divTrunc(w().numreachabilityareas *% 1000, w().numareas)) break;
    }
    if (w().numreachabilityareas == w().numareas) {
        print(c.PRT_MESSAGE, "\r%6.1f%%", .{@as(f64, 100.0)});
        print(c.PRT_MESSAGE, "\nplease wait while storing reachability...\n", .{});
        w().numreachabilityareas += 1;
    } else if (w().numreachabilityareas == w().numareas + 1) {
        // the last step: more walk off ledge reachabilities from each area
        i = 1;
        while (i < w().numareas) : (i += 1) {
            // jump pad reachabilities only from jump pad areas
            if (settings(i).contents & c.AREACONTENTS_JUMPPAD != 0) continue;
            AAS_Reachability_WalkOffLedge(i);
        }
        AAS_Reachability_JumpPad();
        AAS_Reachability_Teleport();
        AAS_Reachability_Elevator();
        AAS_Reachability_FuncBobbing();
        AAS_StoreReachability();
        AAS_ShutDownReachabilityHeap();
        c.FreeMemory(@ptrCast(areareachability));
        w().numreachabilityareas += 1;
        print(c.PRT_MESSAGE, "calculating clusters...\n", .{});
    } else {
        lastpercentage = @divTrunc(w().numreachabilityareas *% 1000, w().numareas);
        print(c.PRT_MESSAGE, "\r%6.1f%%", .{@as(f64, @as(f32, @floatFromInt(lastpercentage)) / 10)});
    }
    // not done yet
    return c.qtrue;
}

pub export fn AAS_InitReachability() void {
    if (w().loaded == 0) return;
    if (w().reachabilitysize != 0) {
        if (toInt(c.LibVarGetValue(str("forcereachability"))) == 0) {
            w().numreachabilityareas = w().numareas + 2;
            return;
        }
    }
    calcgrapplereach = toInt(c.LibVarGetValue(str("grapplereach")));
    w().savefile = c.qtrue;
    // area 0 is a dummy
    w().numreachabilityareas = 1;
    AAS_SetupReachabilityHeap();
    // each area's links
    areareachability = @ptrCast(@alignCast(c.GetClearedMemory(@intCast(idx(w().numareas) * @sizeOf(?*LReach)))));
    AAS_SetWeaponJumpAreaFlags();
}
