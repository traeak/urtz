//! The bots' movement (be_ai_move.c): for each bot a state (where it is, the
//! reachability it is using, those and the spots to avoid for a while), and
//! from it the next step towards a goal: which reachability to take out of
//! the area the bot is in, and what to press for that kind of travel.
//!
//! Faults of the C, fixed here and in the C (tested in travel_test.zig):
//!  - a brush model numbered MAX_MODELS was taken, and its type written past
//!    the model types; the type of the model under a bot was read from past
//!    them for a model number out of range;
//!  - a move result kept what the caller had in its weapon, direction and
//!    view angles when nothing set them (blocked on a platform, say), and
//!    Quake 3's game looks at the direction when blocked;
//!  - a bobbing platform whose entity isn't there left its origin unset;
//!  - taking back the last avoided reachability looked at the number of
//!    tries one past the last;
//!  - a reachability that leads closer to a spot to avoid was let through:
//!    the distance to its end was reckoned and dropped;
//!  - riding an elevator didn't put off the time to give it up: the bobbing
//!    platform's flag was asked for twice;
//!  - leaving a bobbing platform moved along the platform's way, not to the
//!    reachability's end;
//!  - a BFG jump compared the bot's view with angles not set yet (0), which
//!    it then set to look down, so it hardly ever jumped.
//! Kept as the C does them: how far an elevator is from its end is a whole
//! number; a travel's result replaces the flags set before it.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const toInt = @import("weap.zig").toInt;
const crandom = @import("weight.zig").crandom;

const V3 = [3]f32;
const Vec = [*c]f32;
const Reach = c.aas_reachability_t;
const Result = c.bot_moveresult_t;
const Goal = c.bot_goal_t;

/// how long a reachability used is avoided, and after how many uses
const AVOIDREACH_TIME = 6;
const AVOIDREACH_TRIES = 4;
const SOLID = c.CONTENTS_SOLID | c.CONTENTS_PLAYERCLIP;

/// NOTE: the flags MFL_ONGROUND, MFL_TELEPORTED, MFL_WATERJUMP and
/// MFL_GRAPPLEPULL are set outside the movement code
const MoveState = extern struct {
    // set outside the movement code
    origin: V3,
    velocity: V3,
    viewoffset: V3,
    entitynum: c_int,
    client: c_int,
    thinktime: f32,
    presencetype: c_int,
    viewangles: V3,
    // the state
    areanum: c_int,
    lastareanum: c_int,
    lastgoalareanum: c_int,
    lastreachnum: c_int,
    lastorigin: V3,
    reachareanum: c_int,
    moveflags: c_int,
    /// set when jumped
    jumpreach: c_int,
    grapplevisible_time: f32,
    lastgrappledist: f32,
    /// when to give up the current reachability
    reachability_time: f32,
    avoidreach: [c.MAX_AVOIDREACH]c_int,
    avoidreachtimes: [c.MAX_AVOIDREACH]f32,
    avoidreachtries: [c.MAX_AVOIDREACH]c_int,
    avoidspots: [c.MAX_AVOIDSPOTS]c.bot_avoidspot_t,
    numavoidspots: c_int,

    fn has(ms: *const MoveState, flag: c_int) bool {
        return ms.moveflags & flag != 0;
    }
};

const ModelType = enum { none, plat, bob, door, static };

var vars: struct {
    maxstep: *c.libvar_t,
    maxbarrier: *c.libvar_t,
    gravity: *c.libvar_t,
    rocketlauncher: *c.libvar_t,
    bfg10k: *c.libvar_t,
    grapple: *c.libvar_t,
    missile: *c.libvar_t,
    offhandgrapple: *c.libvar_t,
    grappleoff: *c.libvar_t,
    grappleon: *c.libvar_t,
} = undefined;

var modeltypes: [c.MAX_MODELS]ModelType = @splat(.none);
var botmovestates: [c.MAX_CLIENTS + 1]?*MoveState = @splat(null);

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn print(t: c_int, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.botimport.Print.?, .{ t, str(fmt) } ++ args);
}

// ---- vectors (as the C's macros reckon them) ----

fn vec(v: Vec) V3 {
    return .{ v[0], v[1], v[2] };
}

fn set(out: Vec, v: V3) void {
    out[0] = v[0];
    out[1] = v[1];
    out[2] = v[2];
}

fn sub(a: V3, b: V3) V3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn add(a: V3, b: V3) V3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn ma(a: V3, s: f32, b: V3) V3 {
    return .{ a[0] + b[0] * s, a[1] + b[1] * s, a[2] + b[2] * s };
}

fn dot(a: V3, b: V3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn length(v: V3) f32 {
    return @sqrt(dot(v, v));
}

fn distanceSquared(a: V3, b: V3) f32 {
    const d = sub(b, a);
    return dot(d, d);
}

/// from a to b, level
fn level(a: V3, b: V3) V3 {
    return .{ b[0] - a[0], b[1] - a[1], 0 };
}

/// the length it had
fn normalize(v: *V3) f32 {
    return c.VectorNormalize(v);
}

/// top - (from - per * dist), dist at most max: slower when near
fn slowing(top: f32, from: f32, per: f32, max: f32, dist: f32) f32 {
    const d = if (max < dist) max else dist;
    return top - (from - per * d);
}

/// v[2] or 0, when not swimming
fn unlessSwimming(ms: *const MoveState, v: V3) V3 {
    return if (ms.has(c.MFL_SWIMMING)) v else .{ v[0], v[1], 0 };
}

fn travelType(reach: *const Reach) c_int {
    return reach.traveltype & c.TRAVELTYPE_MASK;
}

fn reachFromNum(num: c_int) Reach {
    var reach: Reach = undefined;
    c.AAS_ReachabilityFromNum(num, &reach);
    return reach;
}

fn move(ms: *const MoveState, dir: V3, speed: f32) void {
    var d = dir;
    c.EA_Move(ms.client, &d, speed);
}

fn clientTrace(start: V3, end: V3, presencetype: c_int, passent: c_int) c.aas_trace_t {
    var s = start;
    var e = end;
    return c.AAS_TraceClientBBox(&s, &e, presencetype, passent);
}

fn trace(start: V3, mins: ?*V3, maxs: ?*V3, end: V3, passent: c_int, mask: c_int) c.bsp_trace_t {
    var s = start;
    var e = end;
    return c.AAS_Trace(&s, if (mins) |m| m else null, if (maxs) |m| m else null, &e, passent, mask);
}

// ---- the states ----

export fn BotAllocMoveState() c_int {
    for (botmovestates[1..], 1..) |*ms, i| {
        if (ms.* != null) continue;
        ms.* = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(MoveState))));
        return cast(c_int, i);
    }
    return 0;
}

export fn BotFreeMoveState(handle: c_int) void {
    c.FreeMemory(stateFromHandle(handle) orelse return);
    botmovestates[cast(usize, handle)] = null;
}

fn stateFromHandle(handle: c_int) ?*MoveState {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        print(c.PRT_FATAL, "move state handle %d out of range\n", .{handle});
        return null;
    }
    return botmovestates[cast(usize, handle)] orelse {
        print(c.PRT_FATAL, "invalid move state %d\n", .{handle});
        return null;
    };
}

export fn BotInitMoveState(handle: c_int, initmove: *const c.bot_initmove_t) void {
    const ms = stateFromHandle(handle) orelse return;
    ms.origin = initmove.origin;
    ms.velocity = initmove.velocity;
    ms.viewoffset = initmove.viewoffset;
    ms.entitynum = initmove.entitynum;
    ms.client = initmove.client;
    ms.thinktime = initmove.thinktime;
    ms.presencetype = initmove.presencetype;
    ms.viewangles = initmove.viewangles;
    const outside = c.MFL_ONGROUND | c.MFL_TELEPORTED | c.MFL_WATERJUMP | c.MFL_WALK | c.MFL_GRAPPLEPULL;
    ms.moveflags = (ms.moveflags & ~@as(c_int, outside)) | (initmove.or_moveflags & outside);
}

export fn BotResetMoveState(movestate: c_int) void {
    const ms = stateFromHandle(movestate) orelse return;
    ms.* = std.mem.zeroes(MoveState);
}

export fn BotResetAvoidReach(movestate: c_int) void {
    const ms = stateFromHandle(movestate) orelse return;
    ms.avoidreach = @splat(0);
    ms.avoidreachtimes = @splat(0);
    ms.avoidreachtries = @splat(0);
}

export fn BotResetLastAvoidReach(movestate: c_int) void {
    const ms = stateFromHandle(movestate) orelse return;
    var latesttime: f32 = 0;
    var latest: usize = 0;
    for (ms.avoidreachtimes, 0..) |t, i| {
        if (latesttime < t) {
            latesttime = t;
            latest = i;
        }
    }
    if (latesttime == 0) return;
    ms.avoidreachtimes[latest] = 0;
    // (the C looked at the tries one past the last)
    if (0 < ms.avoidreachtries[latest]) ms.avoidreachtries[latest] -= 1;
}

export fn BotAddAvoidSpot(movestate: c_int, origin: Vec, radius: f32, kind: c_int) void {
    const ms = stateFromHandle(movestate) orelse return;
    if (kind == c.AVOID_CLEAR) {
        ms.numavoidspots = 0;
        return;
    }
    if (c.MAX_AVOIDSPOTS <= ms.numavoidspots) return;
    ms.avoidspots[cast(usize, ms.numavoidspots)] = .{ .origin = vec(origin), .radius = radius, .type = kind };
    ms.numavoidspots += 1;
}

export fn BotSetupMoveAI() c_int {
    BotSetBrushModelTypes();
    vars = .{
        .maxstep = c.LibVar(str("sv_step"), str("18")),
        .maxbarrier = c.LibVar(str("sv_maxbarrier"), str("32")),
        .gravity = c.LibVar(str("sv_gravity"), str("800")),
        .rocketlauncher = c.LibVar(str("weapindex_rocketlauncher"), str("5")),
        .bfg10k = c.LibVar(str("weapindex_bfg10k"), str("9")),
        .grapple = c.LibVar(str("weapindex_grapple"), str("10")),
        .missile = c.LibVar(str("entitytypemissile"), str("3")),
        .offhandgrapple = c.LibVar(str("offhandgrapple"), str("0")),
        .grappleon = c.LibVar(str("cmd_grappleon"), str("grappleon")),
        .grappleoff = c.LibVar(str("cmd_grappleoff"), str("grappleoff")),
    };
    return c.BLERR_NOERROR;
}

export fn BotShutdownMoveAI() void {
    for (botmovestates[1..]) |*ms| {
        if (ms.*) |m| c.FreeMemory(m);
        ms.* = null;
    }
}

// ---- areas and movers ----

export fn BotFuzzyPointReachabilityArea(origin: Vec) c_int {
    var firstareanum: c_int = 0;
    const areanum = c.AAS_PointAreaNum(origin);
    if (areanum != 0) {
        firstareanum = areanum;
        if (c.AAS_AreaReachability(areanum) != 0) return areanum;
    }
    var areas: [10]c_int = undefined;
    var points: [10]c.vec3_t = undefined;
    var end = vec(origin);
    end[2] += 4;
    const above = c.AAS_TraceAreas(origin, &end, &areas, &points, 10);
    for (areas[0..cast(usize, above)]) |a| if (c.AAS_AreaReachability(a) != 0) return a;
    // around the point: the closest area with reachabilities
    var bestdist: f32 = 999999;
    var bestareanum: c_int = 0;
    for ([_]f32{ 1, 0, -1 }) |z| {
        for ([_]f32{ 1, 0, -1 }) |x| {
            for ([_]f32{ 1, 0, -1 }) |y| {
                end = add(vec(origin), .{ x * 8, y * 8, z * 12 });
                const n = c.AAS_TraceAreas(origin, &end, &areas, &points, 10);
                for (areas[0..cast(usize, n)], points[0..cast(usize, n)]) |a, p| {
                    if (c.AAS_AreaReachability(a) != 0) {
                        const dist = length(sub(p, vec(origin)));
                        if (dist < bestdist) {
                            bestareanum = a;
                            bestdist = dist;
                        }
                    }
                    if (firstareanum == 0) firstareanum = a;
                }
            }
        }
        if (bestareanum != 0) return bestareanum;
    }
    return firstareanum;
}

fn modelType(modelnum: c_int) ModelType {
    // (the C read past the types)
    if (modelnum < 0 or c.MAX_MODELS <= modelnum) return .none;
    return modeltypes[cast(usize, modelnum)];
}

export fn BotReachabilityArea(origin: Vec, client: c_int) c_int {
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    // is the bot standing on something
    c.AAS_PresenceTypeBoundingBox(c.PRESENCE_CROUCH, &mins, &maxs);
    const at = vec(origin);
    const under = trace(at, &mins, &maxs, ma(at, -3, .{ 0, 0, 1 }), client, SOLID);
    if (under.startsolid != 0 or !(under.fraction < 1) or under.ent == c.ENTITYNUM_NONE) return BotFuzzyPointReachabilityArea(origin);
    // on the world it should be in a valid area
    if (under.ent == c.ENTITYNUM_WORLD) return BotFuzzyPointReachabilityArea(origin);
    const modelnum = c.AAS_EntityModelindex(under.ent);
    switch (modelType(modelnum)) {
        // on a platform: the area its reachability leads to
        .plat, .bob => {
            const reachnum = c.AAS_NextModelReachability(0, modelnum);
            if (reachnum != 0) return reachFromNum(reachnum).areanum;
        },
        else => {},
    }
    if (c.AAS_Swimming(origin) != 0) return BotFuzzyPointReachabilityArea(origin);
    const areanum = BotFuzzyPointReachabilityArea(origin);
    if (areanum != 0 and c.AAS_AreaReachability(areanum) != 0) return areanum;
    // on some other entity: down to the ground
    var org = at;
    const down = clientTrace(org, .{ org[0], org[1], org[2] - 800 }, c.PRESENCE_CROUCH, -1);
    if (down.startsolid == 0) org = down.endpos;
    return BotFuzzyPointReachabilityArea(&org);
}

/// the model of a platform, of its reachability
fn moverModel(reach: *const Reach) c_int {
    return reach.facenum & 0x0000FFFF;
}

/// Its box; its origin (as the model has it, then) goes to `origin`, if asked
fn moverBox(modelnum: c_int, mins: *V3, maxs: *V3, origin: ?*V3) void {
    var angles = V3{ 0, 0, 0 };
    c.AAS_BSPModelMinsMaxsOrigin(modelnum, &angles, mins, maxs, if (origin) |o| o else null);
}

fn onMover(ms: *const MoveState, reach: *const Reach) bool {
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    var modelorigin: V3 = undefined;
    const origin = ms.origin;
    const modelnum = moverModel(reach);
    moverBox(modelnum, &mins, &maxs, null);
    if (c.AAS_OriginOfMoverWithModelNum(modelnum, &modelorigin) == 0) {
        print(c.PRT_MESSAGE, "no entity with model %d\n", .{modelnum});
        return false;
    }
    for (0..2) |i| {
        if (modelorigin[i] + maxs[i] + 16 < origin[i]) return false;
        if (origin[i] < modelorigin[i] + mins[i] - 16) return false;
    }
    var boxmins = V3{ -16, -16, -8 };
    var boxmaxs = V3{ 16, 16, 8 };
    const t = trace(.{ origin[0], origin[1], origin[2] + 24 }, &boxmins, &boxmaxs, .{ origin[0], origin[1], origin[2] - 48 }, ms.entitynum, SOLID);
    if (t.startsolid != 0 or t.allsolid != 0) return false;
    return t.ent != c.ENTITYNUM_NONE and c.AAS_EntityModelNum(t.ent) == modelnum;
}

/// Is the top of the plat below where the reachability starts
fn moverDown(reach: *const Reach) bool {
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    var origin: V3 = undefined;
    const modelnum = moverModel(reach);
    moverBox(modelnum, &mins, &maxs, &origin);
    if (c.AAS_OriginOfMoverWithModelNum(modelnum, &origin) == 0) {
        print(c.PRT_MESSAGE, "no entity with model %d\n", .{modelnum});
        return false;
    }
    return origin[2] + maxs[2] < reach.start[2];
}

/// a point just above the plat in its bottom position
fn moverBottomCenter(reach: *const Reach) V3 {
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    var origin: V3 = undefined;
    const modelnum = moverModel(reach);
    moverBox(modelnum, &mins, &maxs, &origin);
    if (c.AAS_OriginOfMoverWithModelNum(modelnum, &origin) == 0) print(c.PRT_MESSAGE, "no entity with model %d\n", .{modelnum});
    const mids = add(mins, maxs);
    return .{
        cast(f32, cast(f64, origin[0]) + cast(f64, mids[0]) * 0.5),
        cast(f32, cast(f64, origin[1]) + cast(f64, mids[1]) * 0.5),
        reach.start[2],
    };
}

const Bob = struct { start: V3, end: V3, origin: V3 };

/// The ends of a bobbing platform's way (in the reachability's edge number,
/// 16 bits each) and where it is
fn bobStartEnd(reach: *const Reach) Bob {
    // (the C left the origin unset if there is no such entity)
    var origin = V3{ 0, 0, 0 };
    const modelnum = moverModel(reach);
    if (c.AAS_OriginOfMoverWithModelNum(modelnum, &origin) == 0) {
        print(c.PRT_MESSAGE, "BotFuncBobStartEnd: no entity with model %d\n", .{modelnum});
        return .{ .start = .{ 0, 0, 0 }, .end = .{ 0, 0, 0 }, .origin = .{ 0, 0, 0 } };
    }
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    moverBox(modelnum, &mins, &maxs, null);
    var mid = add(mins, maxs);
    for (&mid) |*m| m.* *= 0.5;
    const spawnflags = reach.facenum >> 16;
    const axis: usize = if (spawnflags & 1 != 0) 0 else if (spawnflags & 2 != 0) 1 else 2;
    var bob = Bob{ .start = mid, .end = mid, .origin = mid };
    bob.start[axis] = cast(f32, reach.edgenum >> 16);
    bob.end[axis] = cast(f32, @as(i16, @truncate(reach.edgenum)));
    bob.origin[axis] = origin[axis] + mid[axis];
    return bob;
}

export fn BotSetBrushModelTypes() void {
    var classname: [c.MAX_EPAIRKEY]u8 = undefined;
    var model: [c.MAX_EPAIRKEY]u8 = undefined;
    modeltypes = @splat(.none);
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (c.AAS_ValueForBSPEpairKey(ent, str("classname"), &classname, c.MAX_EPAIRKEY) == 0) continue;
        if (c.AAS_ValueForBSPEpairKey(ent, str("model"), &model, c.MAX_EPAIRKEY) == 0) continue;
        const modelnum: c_int = if (model[0] != 0) c.atoi(model[1..]) else 0;
        // (the C took MAX_MODELS too, and wrote past the types)
        if (modelnum < 0 or c.MAX_MODELS <= modelnum) {
            print(c.PRT_MESSAGE, "entity %s model number out of range\n", .{&classname});
            continue;
        }
        const names = [_]struct { [*c]const u8, ModelType }{
            .{ "func_bobbing", .bob }, .{ "func_plat", .plat }, .{ "func_door", .door }, .{ "func_static", .static },
        };
        for (names) |n| {
            if (c.Q_stricmp(&classname, n[0]) == 0) modeltypes[cast(usize, modelnum)] = n[1];
        }
    }
}

/// the entity the bot stands on, if any
fn onTopOfEntity(ms: *const MoveState) ?c_int {
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    c.AAS_PresenceTypeBoundingBox(ms.presencetype, &mins, &maxs);
    const t = trace(ms.origin, &mins, &maxs, ma(ms.origin, -3, .{ 0, 0, 1 }), ms.entitynum, SOLID);
    return hitEntity(&t);
}

/// The entity a trace hit: not the world, nor started in solid
fn hitEntity(t: *const c.bsp_trace_t) ?c_int {
    if (t.startsolid != 0 or t.ent == c.ENTITYNUM_WORLD or t.ent == c.ENTITYNUM_NONE) return null;
    return t.ent;
}

// ---- which reachability to take ----

fn validTravel(reach: *const Reach, travelflags: c_int) bool {
    if (c.AAS_TravelFlagForType(reach.traveltype) & ~travelflags != 0) return false;
    // don't go into areas with bad travel types
    return c.AAS_AreaContentsTravelFlags(reach.areanum) & ~travelflags == 0;
}

fn addToAvoidReach(ms: *MoveState, number: c_int, avoidtime: f32) void {
    for (&ms.avoidreach, &ms.avoidreachtimes, &ms.avoidreachtries) |*reach, *time, *tries| {
        if (reach.* != number) continue;
        if (c.AAS_Time() < time.*) tries.* += 1 else tries.* = 1;
        time.* = c.AAS_Time() + avoidtime;
        return;
    }
    for (&ms.avoidreach, &ms.avoidreachtimes, &ms.avoidreachtries) |*reach, *time, *tries| {
        if (!(time.* < c.AAS_Time())) continue;
        reach.* = number;
        time.* = c.AAS_Time() + avoidtime;
        tries.* = 1;
        return;
    }
}

/// from a point to the line between two (to the closer of them, past it)
fn distanceFromLineSquared(p_: V3, lp1_: V3, lp2_: V3) f32 {
    var p = p_;
    var lp1 = lp1_;
    var lp2 = lp2_;
    var proj: V3 = undefined;
    c.AAS_ProjectPointOntoVector(&p, &lp1, &lp2, &proj);
    for (0..3) |j| {
        if ((lp1[j] < proj[j] and lp2[j] < proj[j]) or (proj[j] < lp1[j] and proj[j] < lp2[j])) {
            return distanceSquared(if (@abs(proj[j] - lp1[j]) < @abs(proj[j] - lp2[j])) lp1 else lp2, p);
        }
    }
    return distanceSquared(proj, p);
}

fn avoidSpots(origin: V3, reach: *const Reach, spots: []const c.bot_avoidspot_t) c_int {
    // is the way from its start to its end one the bot walks
    const checkbetween = switch (travelType(reach)) {
        c.TRAVEL_WALKOFFLEDGE, c.TRAVEL_JUMP, c.TRAVEL_TELEPORT, c.TRAVEL_ELEVATOR, c.TRAVEL_GRAPPLEHOOK, c.TRAVEL_ROCKETJUMP, c.TRAVEL_BFGJUMP, c.TRAVEL_JUMPPAD, c.TRAVEL_FUNCBOB => false,
        else => true,
    };
    var kind: c_int = c.AVOID_CLEAR;
    for (spots) |*spot| {
        const squaredradius = spot.radius * spot.radius;
        var squareddist = distanceFromLineSquared(spot.origin, origin, reach.start);
        // moving towards the spot
        if (squareddist < squaredradius and squareddist < distanceSquared(spot.origin, origin)) {
            kind = spot.type;
        } else {
            // the way of the reachability, or its end, closer to the spot
            // (the C dropped the distance to the end)
            squareddist = if (checkbetween) distanceFromLineSquared(spot.origin, reach.start, reach.end) else distanceSquared(spot.origin, reach.end);
            if (squareddist < squaredradius and squareddist < distanceSquared(spot.origin, reach.start)) kind = spot.type;
        }
        if (kind == c.AVOID_ALWAYS) return kind;
    }
    return kind;
}

export fn BotGetReachabilityToGoal(
    origin: Vec,
    areanum: c_int,
    lastgoalareanum: c_int,
    lastareanum: c_int,
    avoidreach: [*c]const c_int,
    avoidreachtimes: [*c]const f32,
    avoidreachtries: [*c]const c_int,
    goal: *const Goal,
    travelflags_in: c_int,
    movetravelflags_in: c_int,
    avoidspots: [*c]const c.bot_avoidspot_t,
    numavoidspots: c_int,
    flags: ?*c_int,
) c_int {
    var travelflags = travelflags_in;
    var movetravelflags = movetravelflags_in;
    if (areanum == 0) return 0;
    if (c.AAS_AreaDoNotEnter(areanum) != 0 or c.AAS_AreaDoNotEnter(goal.areanum) != 0) {
        travelflags |= c.TFL_DONOTENTER;
        movetravelflags |= c.TFL_DONOTENTER;
    }
    const spots: []const c.bot_avoidspot_t = if (0 < numavoidspots) avoidspots[0..cast(usize, numavoidspots)] else &.{};
    var besttime: c_int = 0;
    var bestreachnum: c_int = 0;
    var reachnum = c.AAS_NextAreaReachability(areanum, 0);
    next: while (reachnum != 0) : (reachnum = c.AAS_NextAreaReachability(areanum, reachnum)) {
        // one to avoid, used too often lately
        for (0..c.MAX_AVOIDREACH) |i| {
            if (avoidreach[i] == reachnum and c.AAS_Time() <= avoidreachtimes[i]) {
                if (AVOIDREACH_TRIES < avoidreachtries[i]) continue :next;
                break;
            }
        }
        var reach = reachFromNum(reachnum);
        // not back to the last area if the goal didn't change
        if (lastgoalareanum == goal.areanum and reach.areanum == lastareanum) continue;
        if (!validTravel(&reach, movetravelflags)) continue;
        var t = c.AAS_AreaTravelTimeToGoalArea(reach.areanum, &reach.end, goal.areanum, travelflags);
        if (t == 0) continue;
        if (avoidSpots(vec(origin), &reach, spots) != c.AVOID_CLEAR) {
            if (flags) |f| f.* |= c.MOVERESULT_BLOCKEDBYAVOIDSPOT;
            continue;
        }
        t += reach.traveltime;
        if (besttime == 0 or t < besttime) {
            besttime = t;
            bestreachnum = reachnum;
        }
    }
    return bestreachnum;
}

/// Goes on from start towards end; true when that is maxdist in all
fn addToTarget(start: V3, end: V3, maxdist: f32, dist: *f32, target: Vec) bool {
    var dir = sub(end, start);
    const curdist = normalize(&dir);
    if (dist.* + curdist < maxdist) {
        set(target, end);
        dist.* += curdist;
        return false;
    }
    set(target, ma(start, maxdist - dist.*, dir));
    dist.* = maxdist;
    return true;
}

export fn BotMovementViewTarget(movestate: c_int, goal_: ?*const Goal, travelflags: c_int, lookahead: f32, target: Vec) c_int {
    const ms = stateFromHandle(movestate) orelse return c.qfalse;
    if (ms.lastreachnum == 0) return c.qfalse;
    const goal = goal_ orelse return c.qfalse;
    var reachnum = ms.lastreachnum;
    var end = ms.origin;
    var lastareanum = ms.lastareanum;
    var dist: f32 = 0;
    while (reachnum != 0 and dist < lookahead) {
        var reach = reachFromNum(reachnum);
        if (addToTarget(end, reach.start, lookahead, &dist, target)) return c.qtrue;
        switch (travelType(&reach)) {
            // never look beyond teleporters or the point of a weapon jump
            c.TRAVEL_TELEPORT, c.TRAVEL_ROCKETJUMP, c.TRAVEL_BFGJUMP => return c.qtrue,
            // these distances don't count
            c.TRAVEL_JUMPPAD, c.TRAVEL_ELEVATOR, c.TRAVEL_FUNCBOB => {},
            else => if (addToTarget(reach.start, reach.end, lookahead, &dist, target)) return c.qtrue,
        }
        reachnum = BotGetReachabilityToGoal(&reach.end, reach.areanum, ms.lastgoalareanum, lastareanum, &ms.avoidreach, &ms.avoidreachtimes, &ms.avoidreachtries, goal, travelflags, travelflags, null, 0, null);
        end = reach.end;
        lastareanum = reach.areanum;
        if (lastareanum == goal.areanum) {
            _ = addToTarget(reach.end, goal.origin, lookahead, &dist, target);
            return c.qtrue;
        }
    }
    return c.qfalse;
}

fn visible(ent: c_int, eye: V3, target: V3) bool {
    return 1 <= trace(eye, null, null, target, ent, SOLID).fraction;
}

export fn BotPredictVisiblePosition(origin: Vec, areanum_in: c_int, goal_: ?*const Goal, travelflags: c_int, target: Vec) c_int {
    const goal = goal_ orelse return c.qfalse;
    var areanum = areanum_in;
    if (areanum == 0 or goal.areanum == 0) return c.qfalse;
    const noreach: [c.MAX_AVOIDREACH]c_int = @splat(0);
    const notimes: [c.MAX_AVOIDREACH]f32 = @splat(0);
    var lastareanum = areanum;
    var end = vec(origin);
    // only 20 hops
    var i: usize = 0;
    while (i < 20 and areanum != goal.areanum) : (i += 1) {
        const reachnum = BotGetReachabilityToGoal(&end, areanum, goal.areanum, lastareanum, &noreach, &notimes, &noreach, goal, travelflags, travelflags, null, 0, null);
        if (reachnum == 0) return c.qfalse;
        const reach = reachFromNum(reachnum);
        if (visible(goal.entitynum, goal.origin, reach.start)) {
            set(target, reach.start);
            return c.qtrue;
        }
        if (visible(goal.entitynum, goal.origin, reach.end) or reach.areanum == goal.areanum) {
            set(target, reach.end);
            return c.qtrue;
        }
        lastareanum = areanum;
        areanum = reach.areanum;
        end = reach.end;
    }
    return c.qfalse;
}

// ---- moving in a direction ----

/// how far ahead there is a gap (0 for none; 1 with no ground below)
export fn BotGapDistance(origin: Vec, hordir: Vec, entnum: c_int) f32 {
    const at = vec(origin);
    // from the ground, to walk down stairs more fluidly
    const ground = clientTrace(at, .{ at[0], at[1], at[2] - 60 }, c.PRESENCE_CROUCH, entnum);
    if (1 <= ground.fraction) return 1;
    var startz = ground.endpos[2] + 1;
    var dist: f32 = 8;
    while (dist <= 100) : (dist += 8) {
        var start = ma(at, dist, vec(hordir));
        start[2] = startz + 24;
        const t = clientTrace(start, .{ start[0], start[1], start[2] - (48 + vars.maxbarrier.value) }, c.PRESENCE_CROUCH, entnum);
        // in solid the bot can't walk on and fall
        if (t.startsolid != 0) continue;
        if (t.endpos[2] < startz - vars.maxstep.value - 8) {
            var below = V3{ t.endpos[0], t.endpos[1], t.endpos[2] - 20 };
            if (c.AAS_PointContents(&below) & c.CONTENTS_WATER != 0) break;
            return dist;
        }
        startz = t.endpos[2];
    }
    return 0;
}

/// Jumps up a barrier in the way, if there is one
fn barrierJump(ms: *MoveState, dir: V3, speed: f32) bool {
    const at = ms.origin;
    // up
    const up = clientTrace(at, .{ at[0], at[1], at[2] + vars.maxbarrier.value }, c.PRESENCE_NORMAL, ms.entitynum);
    if (up.startsolid != 0) return false;
    // too low a ceiling to jump
    if (up.endpos[2] - at[2] < vars.maxstep.value) return false;
    var hordir = V3{ dir[0], dir[1], 0 };
    _ = normalize(&hordir);
    // along (in doubles, as in the C)
    const far = cast(f64, ms.thinktime * speed) * 0.5;
    const along = clientTrace(up.endpos, .{
        cast(f32, cast(f64, at[0]) + cast(f64, hordir[0]) * far),
        cast(f32, cast(f64, at[1]) + cast(f64, hordir[1]) * far),
        up.endpos[2],
    }, c.PRESENCE_NORMAL, ms.entitynum);
    if (along.startsolid != 0) return false;
    // and down
    const down = clientTrace(along.endpos, .{ along.endpos[0], along.endpos[1], at[2] }, c.PRESENCE_NORMAL, ms.entitynum);
    if (down.startsolid != 0) return false;
    // no obstacle, or one to step on
    if (1 <= down.fraction) return false;
    if (down.endpos[2] - at[2] < vars.maxstep.value) return false;
    c.EA_Jump(ms.client);
    move(ms, hordir, speed);
    ms.moveflags |= c.MFL_BARRIERJUMP;
    return true;
}

fn walkInDirection(ms: *MoveState, dir: V3, speed: f32, kind_in: c_int) bool {
    var kind = kind_in;
    if (c.AAS_OnGround(&ms.origin, ms.presencetype, ms.entitynum) != 0) ms.moveflags |= c.MFL_ONGROUND;
    if (!ms.has(c.MFL_ONGROUND)) {
        // near the top of a barrier jump or going down
        if (ms.has(c.MFL_BARRIERJUMP) and ms.velocity[2] < 50) move(ms, dir, speed);
        return true;
    }
    if (barrierJump(ms, dir, speed)) return true;
    ms.moveflags &= ~@as(c_int, c.MFL_BARRIERJUMP);
    const presencetype: c_int = if (kind & c.MOVE_CROUCH != 0 and kind & c.MOVE_JUMP == 0) c.PRESENCE_CROUCH else c.PRESENCE_NORMAL;
    var hordir = V3{ dir[0], dir[1], 0 };
    _ = normalize(&hordir);
    // over a gap, jump
    if (kind & c.MOVE_JUMP == 0 and 0 < BotGapDistance(&ms.origin, &hordir, ms.entitynum)) kind |= c.MOVE_JUMP;
    const jump = kind & c.MOVE_JUMP != 0;
    var cmdmove = V3{ hordir[0] * speed, hordir[1] * speed, if (jump) 400 else hordir[2] * speed };
    var velocity = ms.velocity;
    // (3 seconds of a jump, 0.1 a frame)
    const maxframes: c_int = if (jump) 30 else 2;
    const cmdframes: c_int = if (jump) 1 else 2;
    const hurt = c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE;
    const stopevent: c_int = hurt | c.SE_ENTERWATER | if (jump) c.SE_HITGROUND else 0;
    var origin = ms.origin;
    origin[2] += 0.5;
    var predicted: c.aas_clientmove_t = undefined;
    _ = c.AAS_PredictClientMovement(&predicted, ms.entitynum, &origin, presencetype, c.qtrue, &velocity, &cmdmove, cmdframes, maxframes, 0.1, stopevent, 0, c.qfalse);
    // not down again in time
    if (maxframes <= predicted.frames and jump) return false;
    // not into slime or lava, nor a fall from too high
    if (predicted.stopevent & hurt != 0) return false;
    if (predicted.stopevent & c.SE_HITGROUND != 0) {
        // not next to a gap
        var on: V3 = undefined;
        _ = c.VectorNormalize2(&predicted.velocity, &on);
        if (0 < BotGapDistance(&predicted.endpos, &on, ms.entitynum)) return false;
        if (0 < BotGapDistance(&predicted.endpos, &hordir, ms.entitynum)) return false;
    }
    // blocked by something
    if (cast(f64, length(level(ms.origin, predicted.endpos))) < cast(f64, speed * ms.thinktime) * 0.5) return false;
    if (jump) c.EA_Jump(ms.client);
    if (kind & c.MOVE_CROUCH != 0) c.EA_Crouch(ms.client);
    move(ms, hordir, speed);
    return true;
}

export fn BotMoveInDirection(movestate: c_int, dir: Vec, speed: f32, kind: c_int) c_int {
    const ms = stateFromHandle(movestate) orelse return c.qfalse;
    if (c.AAS_Swimming(&ms.origin) != 0) {
        var normdir = vec(dir);
        _ = normalize(&normdir);
        move(ms, normdir, speed);
        return c.qtrue;
    }
    return @intFromBool(walkInDirection(ms, vec(dir), speed, kind));
}

// ---- the kinds of travel ----

const noresult = std.mem.zeroes(Result);

/// Tells of an entity in the way (or, if asked, under a bot in no area with
/// reachabilities)
fn checkBlocked(ms: *const MoveState, dir: V3, checkbottom: bool, result: *Result) void {
    var mins: V3 = undefined;
    var maxs: V3 = undefined;
    c.AAS_PresenceTypeBoundingBox(ms.presencetype, &mins, &maxs);
    if (@abs(cast(f64, dot(dir, .{ 0, 0, 1 }))) < 0.7) {
        mins[2] += vars.maxstep.value; // what the bot can step on
        maxs[2] -= 10; // a little lower to avoid low ceilings
    }
    const ahead = trace(ms.origin, &mins, &maxs, ma(ms.origin, 3, dir), ms.entitynum, SOLID | c.CONTENTS_BODY);
    if (hitEntity(&ahead)) |ent| {
        result.blocked = c.qtrue;
        result.blockentity = ent;
    } else if (checkbottom and c.AAS_AreaReachability(ms.areanum) == 0) {
        if (onTopOfEntity(ms)) |ent| {
            result.blocked = c.qtrue;
            result.blockentity = ent;
            result.flags |= c.MOVERESULT_ONTOPOFOBSTACLE;
        }
    }
}

fn travelWalk(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    // first to the reachability's start
    var hordir = level(ms.origin, reach.start);
    var dist = normalize(&hordir);
    checkBlocked(ms, hordir, true, &result);
    if (dist < 10) {
        // then to its end
        hordir = level(ms.origin, reach.end);
        dist = normalize(&hordir);
    }
    // close to a crouch area
    if (c.AAS_AreaPresenceType(reach.areanum) & c.PRESENCE_NORMAL == 0 and dist < 20) c.EA_Crouch(ms.client);
    const gap = BotGapDistance(&ms.origin, &hordir, ms.entitynum);
    var speed: f32 = undefined;
    if (ms.has(c.MFL_WALK)) {
        speed = if (0 < gap) 200 - (180 - 1 * gap) else 200;
        c.EA_Walk(ms.client);
    } else {
        speed = if (0 < gap) 400 - (360 - 2 * gap) else 400;
    }
    move(ms, hordir, speed);
    result.movedir = hordir;
    return result;
}

fn travelCrouch(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    var hordir = level(ms.origin, reach.end);
    _ = normalize(&hordir);
    checkBlocked(ms, hordir, true, &result);
    c.EA_Crouch(ms.client);
    move(ms, hordir, 400);
    result.movedir = hordir;
    return result;
}

fn travelBarrierJump(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    var hordir = level(ms.origin, reach.start);
    const dist = normalize(&hordir);
    checkBlocked(ms, hordir, true, &result);
    if (dist < 9) c.EA_Jump(ms.client) else move(ms, hordir, slowing(360, 360, 6, 60, dist));
    result.movedir = hordir;
    return result;
}

fn finishBarrierJump(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    // near the top or going down
    if (!(ms.velocity[2] < 250)) return result;
    var hordir = level(ms.origin, reach.end);
    _ = normalize(&hordir);
    checkBlocked(ms, hordir, true, &result);
    move(ms, hordir, 400);
    result.movedir = hordir;
    return result;
}

fn travelSwim(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    var dir = sub(reach.start, ms.origin);
    _ = normalize(&dir);
    checkBlocked(ms, dir, true, &result);
    move(ms, dir, 400);
    result.movedir = dir;
    c.vectoangles(&dir, &result.ideal_viewangles);
    result.flags |= c.MOVERESULT_SWIMVIEW;
    return result;
}

fn travelWaterJump(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    var dir = sub(reach.end, ms.origin);
    var hordir = V3{ dir[0], dir[1], 0 };
    dir[2] = cast(f32, cast(f64, dir[2]) + (15 + crandom() * 40));
    _ = normalize(&dir);
    const dist = normalize(&hordir);
    c.EA_MoveForward(ms.client);
    // close to where it leaves the water
    if (dist < 40) c.EA_MoveUp(ms.client);
    c.vectoangles(&dir, &result.ideal_viewangles);
    result.flags |= c.MOVERESULT_MOVEMENTVIEW;
    result.movedir = dir;
    return result;
}

fn finishWaterJump(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    if (ms.has(c.MFL_WATERJUMP)) return result;
    // out of the water nothing more, or the bot sometimes keeps jumping
    var pnt = ms.origin;
    pnt[2] -= 32;
    if (c.AAS_PointContents(&pnt) & (c.CONTENTS_LAVA | c.CONTENTS_SLIME | c.CONTENTS_WATER) == 0) return result;
    var dir = sub(reach.end, ms.origin);
    dir[0] = cast(f32, cast(f64, dir[0]) + crandom() * 10);
    dir[1] = cast(f32, cast(f64, dir[1]) + crandom() * 10);
    dir[2] = cast(f32, cast(f64, dir[2]) + (70 + crandom() * 10));
    _ = normalize(&dir);
    move(ms, dir, 400);
    c.vectoangles(&dir, &result.ideal_viewangles);
    result.flags |= c.MOVERESULT_MOVEMENTVIEW;
    result.movedir = dir;
    return result;
}

fn travelWalkOffLedge(ms: *MoveState, reach: *Reach) Result {
    var result = noresult;
    var dir = sub(reach.start, ms.origin);
    _ = normalize(&dir);
    checkBlocked(ms, dir, true, &result);
    // are its start and end about above each other
    const reachhordist = length(level(reach.start, reach.end));
    var hordir = level(ms.origin, reach.start);
    const dist = normalize(&hordir);
    var speed: f32 = 400;
    if (dist < 48) {
        // close to the start: to the end
        hordir = level(ms.origin, reach.end);
        _ = normalize(&hordir);
        if (reachhordist < 20) {
            speed = 100;
        } else if (c.AAS_HorizontalVelocityForJump(0, &reach.start, &reach.end, &speed) == 0) {
            speed = 400;
        }
    } else if (reachhordist < 20) {
        speed = slowing(400, 256, 4, 64, dist);
    }
    checkBlocked(ms, hordir, true, &result);
    move(ms, hordir, speed);
    result.movedir = hordir;
    return result;
}

const Air = struct { dir: V3, speed: f32 };

/// Where to push in the air to come down on the goal, if it can be reached
/// in 50 steps
fn airControl(origin: V3, velocity: V3, goal: V3) ?Air {
    var org = origin;
    var vel: V3 = undefined;
    for (&vel, velocity) |*v, u| v.* = cast(f32, cast(f64, u) * 0.1);
    for (0..50) |_| {
        vel[2] = cast(f32, cast(f64, vel[2]) - cast(f64, vars.gravity.value) * 0.01);
        // going down, and below the goal next
        if (vel[2] < 0 and org[2] + vel[2] < goal[2]) {
            const s = (goal[2] - org[2]) / vel[2];
            for (&vel) |*v| v.* *= s;
            org = add(org, vel);
            var dir = sub(goal, org);
            const dist = normalize(&dir);
            return .{ .dir = dir, .speed = slowing(400, 400, 13, 32, dist) };
        }
        org = add(org, vel);
    }
    return null;
}

fn finishWalkOffLedge(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    const dir = sub(reach.end, ms.origin);
    checkBlocked(ms, dir, true, &result);
    var v = V3{ dir[0], dir[1], 0 };
    const dist = normalize(&v);
    const end = if (16 < dist) ma(reach.end, 16, v) else reach.end;
    const air = airControl(ms.origin, ms.velocity, end) orelse straight: {
        var hordir = V3{ dir[0], dir[1], 0 };
        _ = normalize(&hordir);
        break :straight Air{ .dir = hordir, .speed = 400 };
    };
    move(ms, air.dir, air.speed);
    result.movedir = air.dir;
    return result;
}

fn travelJump(ms: *MoveState, reach: *Reach) Result {
    var result = noresult;
    var runstart: V3 = undefined;
    c.AAS_JumpReachRunStart(reach, &runstart);
    var hordir = level(reach.start, runstart);
    _ = normalize(&hordir);
    const start = V3{ reach.start[0], reach.start[1], reach.start[2] + 1 };
    // the run up: 80 units, or less with a gap there
    var run: f32 = 0;
    while (run < 80) : (run += 10) {
        var end = ma(start, run + 10, hordir);
        end[2] += 1;
        if (c.AAS_PointAreaNum(&end) != ms.reachareanum) break;
    }
    runstart = ma(reach.start, if (run < 80) run else 80, hordir);
    var dir1 = level(reach.start, ms.origin);
    const dist1 = normalize(&dir1);
    var dir2 = level(runstart, ms.origin);
    const dist2 = normalize(&dir2);
    // between where the run starts and the jump, or at the run's start
    if (cast(f64, dot(dir1, dir2)) < -0.8 or dist2 < 5) {
        hordir = level(ms.origin, reach.end);
        _ = normalize(&hordir);
        if (dist1 < 24) c.EA_Jump(ms.client) else if (dist1 < 32) c.EA_DelayedJump(ms.client);
        move(ms, hordir, 600);
        ms.jumpreach = ms.lastreachnum;
    } else {
        hordir = level(ms.origin, runstart);
        _ = normalize(&hordir);
        move(ms, hordir, slowing(400, 400, 5, 80, dist2));
    }
    result.movedir = hordir;
    return result;
}

fn finishJump(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    if (ms.jumpreach == 0) return result;
    var hordir = level(ms.origin, reach.end);
    const dist = normalize(&hordir);
    var hordir2 = level(reach.start, reach.end);
    _ = normalize(&hordir2);
    // past the end
    if (dot(hordir, hordir2) < -0.5 and dist < 24) return result;
    move(ms, hordir, 800);
    result.movedir = hordir;
    return result;
}

fn travelLadder(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    var dir = sub(reach.end, ms.origin);
    _ = normalize(&dir);
    // facing the ladder, up or down
    var viewdir = V3{ dir[0], dir[1], 3 * dir[2] };
    c.vectoangles(&viewdir, &result.ideal_viewangles);
    move(ms, .{ 0, 0, 0 }, 0);
    c.EA_MoveForward(ms.client);
    result.flags |= c.MOVERESULT_MOVEMENTVIEW;
    result.movedir = dir;
    return result;
}

fn travelTeleport(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    if (ms.has(c.MFL_TELEPORTED)) return result;
    var hordir = unlessSwimming(ms, sub(reach.start, ms.origin));
    const dist = normalize(&hordir);
    checkBlocked(ms, hordir, true, &result);
    move(ms, hordir, if (dist < 30) 200 else 400);
    if (ms.has(c.MFL_SWIMMING)) result.flags |= c.MOVERESULT_SWIMVIEW;
    result.movedir = hordir;
    return result;
}

/// An elevator (func_plat) or a bobbing platform (func_bobbing): wait for it,
/// get on, ride it, get off
fn travelPlatform(comptime kind: enum { elevator, bobbing }, ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    const bob = if (kind == .bobbing) bobStartEnd(reach) else {};
    if (onMover(ms, reach)) {
        const atend = switch (kind) {
            // (a whole number, as in the C)
            .elevator => at: {
                const d = toInt(ms.origin[2] - reach.end[2]);
                break :at cast(f32, if (d < 0) -%d else d) < vars.maxbarrier.value;
            },
            .bobbing => length(sub(bob.origin, bob.end)) < 24,
        };
        if (atend) {
            var hordir = level(ms.origin, reach.end);
            _ = normalize(&hordir);
            if (!barrierJump(ms, hordir, 100)) move(ms, hordir, 400);
            result.movedir = hordir;
        } else {
            // to its middle
            var hordir = level(ms.origin, moverBottomCenter(reach));
            const dist = normalize(&hordir);
            if (10 < dist) {
                move(ms, hordir, slowing(400, 400, 4, 100, dist));
                result.movedir = hordir;
            }
        }
        return result;
    }
    const swimming = ms.has(c.MFL_SWIMMING);
    if (swimming) result.flags |= c.MOVERESULT_SWIMVIEW;
    // very near the end
    const toend = sub(reach.end, ms.origin);
    const enddist = length(toend);
    if (enddist < 64) {
        const speed = slowing(360, 360, 6, 60, enddist);
        if (swimming or !barrierJump(ms, toend, 50)) {
            if (5 < speed) move(ms, toend, speed);
        }
        result.movedir = toend;
        // done with this reachability
        ms.reachability_time = 0;
        return result;
    }
    var dir1 = unlessSwimming(ms, sub(reach.start, ms.origin));
    const dist1 = normalize(&dir1);
    const here = switch (kind) {
        .elevator => moverDown(reach),
        .bobbing => !(16 < length(sub(bob.origin, bob.start))),
    };
    if (!here) {
        // wait for it at the start; not a failure
        checkBlocked(ms, dir1, false, &result);
        const speed = slowing(360, 360, 6, 60, dist1);
        if (!swimming and !barrierJump(ms, dir1, 50)) {
            if (5 < speed) move(ms, dir1, speed);
        }
        result.movedir = dir1;
        result.type = if (kind == .elevator) c.RESULTTYPE_ELEVATORUP else c.RESULTTYPE_WAITFORFUNCBOBBING;
        result.flags |= c.MOVERESULT_WAITING;
        return result;
    }
    var dir2 = unlessSwimming(ms, sub(moverBottomCenter(reach), ms.origin));
    const dist2 = normalize(&dir2);
    // to its middle when at the start, past it or closer to the middle
    const tomiddle = dist1 < 20 or dist2 < dist1 or dot(dir1, dir2) < 0;
    const dir = if (tomiddle) dir2 else dir1;
    checkBlocked(ms, dir, false, &result);
    if (!swimming and !barrierJump(ms, dir, 50)) move(ms, dir, slowing(400, 400, 6, 60, if (tomiddle) dist2 else dist1));
    result.movedir = dir;
    return result;
}

fn finishElevator(ms: *MoveState, reach: *const Reach) Result {
    var bottomdir = sub(moverBottomCenter(reach), ms.origin);
    var topdir = sub(reach.end, ms.origin);
    const dir = if (@abs(bottomdir[2]) < @abs(topdir[2])) &bottomdir else &topdir;
    _ = normalize(dir);
    move(ms, dir.*, 300);
    return noresult;
}

fn finishFuncBobbing(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    const bob = bobStartEnd(reach);
    if (length(sub(bob.origin, bob.end)) < 16) {
        // near its end: off it (the C moved along bob.origin - bob.end)
        var hordir = unlessSwimming(ms, sub(reach.end, ms.origin));
        const dist = normalize(&hordir);
        const speed = slowing(360, 360, 6, 60, dist);
        if (5 < speed) move(ms, hordir, speed);
        result.movedir = hordir;
        if (ms.has(c.MFL_SWIMMING)) result.flags |= c.MOVERESULT_SWIMVIEW;
    } else {
        var hordir = unlessSwimming(ms, sub(moverBottomCenter(reach), ms.origin));
        const dist = normalize(&hordir);
        if (5 < dist) {
            move(ms, hordir, slowing(400, 400, 4, 100, dist));
            result.movedir = hordir;
        }
    }
    return result;
}

const Grapple = enum { none, flying, hooked };

fn grappleState(ms: *const MoveState) Grapple {
    if (ms.has(c.MFL_GRAPPLEPULL)) return .hooked;
    var i = c.AAS_NextEntity(0);
    while (i != 0) : (i = c.AAS_NextEntity(i)) {
        if (c.AAS_EntityType(i) != toInt(vars.missile.value)) continue;
        var entinfo: c.aas_entityinfo_t = undefined;
        c.AAS_EntityInfo(i, &entinfo);
        if (entinfo.weapon == toInt(vars.grapple.value)) return .flying;
    }
    return .none;
}

fn grappleOff(ms: *MoveState) void {
    if (vars.offhandgrapple.value != 0) c.EA_Command(ms.client, vars.grappleoff.string);
    ms.moveflags &= ~@as(c_int, c.MFL_ACTIVEGRAPPLE);
}

/// Lets go of the grapple when its reachability isn't used anymore
fn resetGrapple(ms: *MoveState) void {
    const reach = reachFromNum(ms.lastreachnum);
    if (travelType(&reach) == c.TRAVEL_GRAPPLEHOOK) return;
    if (ms.has(c.MFL_ACTIVEGRAPPLE) or ms.grapplevisible_time != 0) {
        grappleOff(ms);
        ms.grapplevisible_time = 0;
    }
}

fn angleDiff(ang1: f32, ang2: f32) f32 {
    const diff = ang1 - ang2;
    if (ang2 < ang1) {
        if (180 < diff) return diff - 360;
    } else if (diff < -180) return diff + 360;
    return diff;
}

/// Does the bot look (up and down, and around) within `most` degrees of it
fn looksAt(ms: *const MoveState, angles: V3, most: f32) bool {
    return @abs(angleDiff(angles[0], ms.viewangles[0])) < most and @abs(angleDiff(angles[1], ms.viewangles[1])) < most;
}

fn travelGrapple(ms: *MoveState, reach: *Reach) Result {
    var result = noresult;
    if (ms.has(c.MFL_GRAPPLERESET)) {
        grappleOff(ms);
        return result;
    }
    // (a whole number here, as in the C: 0.5 is none)
    const inhand = toInt(vars.offhandgrapple.value) == 0;
    if (inhand) {
        result.weapon = toInt(vars.grapple.value);
        result.flags |= c.MOVERESULT_MOVEMENTWEAPON;
    }
    if (ms.has(c.MFL_ACTIVEGRAPPLE)) {
        const state = grappleState(ms);
        const dist = length(level(ms.origin, reach.end));
        // at its end and not getting closer, or not hooked or stuck for a while
        const done = if (state != .none and dist < 48)
            ms.lastgrappledist - dist < 1
        else if (state == .none or (state == .hooked and ms.lastgrappledist - 2 < dist))
            cast(f64, ms.grapplevisible_time) < cast(f64, c.AAS_Time()) - 0.4
        else seen: {
            ms.grapplevisible_time = c.AAS_Time();
            break :seen false;
        };
        if (done) {
            grappleOff(ms);
            ms.moveflags |= c.MFL_GRAPPLERESET;
            ms.reachability_time = 0;
            return result;
        }
        if (inhand) c.EA_Attack(ms.client);
        ms.lastgrappledist = dist;
        return result;
    }
    ms.grapplevisible_time = c.AAS_Time();
    var dir = unlessSwimming(ms, sub(reach.start, ms.origin));
    const eye = add(ms.origin, ms.viewoffset);
    var viewdir = sub(reach.end, eye);
    const dist = normalize(&dir);
    c.vectoangles(&viewdir, &result.ideal_viewangles);
    result.flags |= c.MOVERESULT_MOVEMENTVIEW;
    if (dist < 5 and looksAt(ms, result.ideal_viewangles, 2)) {
        // is the way of the grapple clear
        const t = trace(eye, null, null, reach.end, ms.entitynum, c.CONTENTS_SOLID);
        if (16 < length(sub(reach.end, t.endpos))) {
            result.failure = c.qtrue;
            return result;
        }
        if (vars.offhandgrapple.value != 0) c.EA_Command(ms.client, vars.grappleon.string) else c.EA_Attack(ms.client);
        ms.moveflags |= c.MFL_ACTIVEGRAPPLE;
        ms.lastgrappledist = 999999;
    } else {
        const speed: f32 = if (dist < 70) 300 - (300 - 4 * dist) else 400;
        checkBlocked(ms, dir, true, &result);
        move(ms, dir, speed);
        result.movedir = dir;
    }
    // in another area before grappling
    const areanum = c.AAS_PointAreaNum(&ms.origin);
    if (areanum != 0 and areanum != ms.reachareanum) ms.reachability_time = 0;
    return result;
}

/// With the rocket launcher or the BFG, looking straight down
fn travelWeaponJump(ms: *MoveState, reach: *const Reach, weapon: *const c.libvar_t) Result {
    var result = noresult;
    var hordir = level(ms.origin, reach.start);
    const dist = normalize(&hordir);
    // (the C didn't set these for the BFG)
    c.vectoangles(&hordir, &result.ideal_viewangles);
    result.ideal_viewangles[c.PITCH] = 90;
    if (dist < 5 and looksAt(ms, result.ideal_viewangles, 5)) {
        hordir = level(ms.origin, reach.end);
        _ = normalize(&hordir);
        c.EA_Jump(ms.client);
        c.EA_Attack(ms.client);
        move(ms, hordir, 800);
        ms.jumpreach = ms.lastreachnum;
    } else {
        move(ms, hordir, slowing(400, 400, 5, 80, dist));
    }
    c.vectoangles(&hordir, &result.ideal_viewangles);
    result.ideal_viewangles[c.PITCH] = 90;
    c.EA_View(ms.client, &result.ideal_viewangles);
    result.flags |= c.MOVERESULT_MOVEMENTVIEWSET;
    c.EA_SelectWeapon(ms.client, toInt(weapon.value));
    result.weapon = toInt(weapon.value);
    result.flags |= c.MOVERESULT_MOVEMENTWEAPON;
    result.movedir = hordir;
    return result;
}

/// through the air to the end
fn airTo(ms: *const MoveState, reach: *const Reach) Air {
    return airControl(ms.origin, ms.velocity, reach.end) orelse {
        var hordir = level(ms.origin, reach.end);
        _ = normalize(&hordir);
        return .{ .dir = hordir, .speed = 400 };
    };
}

fn finishWeaponJump(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    if (ms.jumpreach == 0) return result;
    const air = airTo(ms, reach);
    move(ms, air.dir, air.speed);
    result.movedir = air.dir;
    return result;
}

fn travelJumpPad(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    var hordir = level(ms.origin, reach.start);
    _ = normalize(&hordir);
    checkBlocked(ms, hordir, true, &result);
    move(ms, hordir, 400);
    result.movedir = hordir;
    return result;
}

fn finishJumpPad(ms: *MoveState, reach: *const Reach) Result {
    var result = noresult;
    const air = airTo(ms, reach);
    checkBlocked(ms, air.dir, true, &result);
    move(ms, air.dir, air.speed);
    result.movedir = air.dir;
    return result;
}

/// how long before a reachability is given up
fn reachabilityTime(reach: *const Reach) f32 {
    return switch (travelType(reach)) {
        c.TRAVEL_WALK, c.TRAVEL_CROUCH, c.TRAVEL_BARRIERJUMP, c.TRAVEL_WALKOFFLEDGE, c.TRAVEL_JUMP, c.TRAVEL_SWIM, c.TRAVEL_WATERJUMP, c.TRAVEL_TELEPORT => 5,
        c.TRAVEL_LADDER, c.TRAVEL_ROCKETJUMP, c.TRAVEL_BFGJUMP => 6,
        c.TRAVEL_GRAPPLEHOOK => 8,
        c.TRAVEL_ELEVATOR, c.TRAVEL_JUMPPAD, c.TRAVEL_FUNCBOB => 10,
        else => unknown: {
            print(c.PRT_ERROR, "travel type %d not implemented yet\n", .{reach.traveltype});
            break :unknown 8;
        },
    };
}

fn moveInGoalArea(ms: *MoveState, goal: *const Goal) Result {
    var result = noresult;
    const swimming = ms.has(c.MFL_SWIMMING);
    result.traveltype = if (swimming) c.TRAVEL_SWIM else c.TRAVEL_WALK;
    var dir = unlessSwimming(ms, sub(goal.origin, ms.origin));
    const dist = normalize(&dir);
    var speed = slowing(400, 400, 4, 100, dist);
    if (speed < 10) speed = 0;
    checkBlocked(ms, dir, true, &result);
    move(ms, dir, speed);
    result.movedir = dir;
    if (swimming) {
        c.vectoangles(&dir, &result.ideal_viewangles);
        result.flags |= c.MOVERESULT_SWIMVIEW;
    }
    ms.lastreachnum = 0;
    ms.lastareanum = 0;
    ms.lastgoalareanum = goal.areanum;
    ms.lastorigin = ms.origin;
    return result;
}

// ---- moving to a goal ----

/// On top of an entity: onto its reachability if it is a platform the bot
/// ended up on, else blocked by it.  False when there is nothing more to do.
fn onEntity(ms: *MoveState, ent: c_int, result: *Result) bool {
    const modelnum = c.AAS_EntityModelindex(ent);
    if (modelnum < 0 or c.MAX_MODELS <= modelnum) return true;
    const kind = modelType(modelnum);
    switch (kind) {
        .plat, .bob => {
            const reach = reachFromNum(ms.lastreachnum);
            const travel: c_int = if (kind == .plat) c.TRAVEL_ELEVATOR else c.TRAVEL_FUNCBOB;
            if (travelType(&reach) == travel and moverModel(&reach) == modelnum) {
                result.flags |= if (kind == .plat) c.MOVERESULT_ONTOPOF_ELEVATOR else c.MOVERESULT_ONTOPOF_FUNCBOB;
                return true;
            }
            // not using it
            const reachnum = c.AAS_NextModelReachability(0, modelnum);
            if (reachnum != 0) {
                ms.lastreachnum = reachnum;
                ms.reachability_time = c.AAS_Time() + reachabilityTime(&reachFromNum(reachnum));
                result.flags |= if (kind == .plat) c.MOVERESULT_ONTOPOF_ELEVATOR else c.MOVERESULT_ONTOPOF_FUNCBOB;
                return true;
            }
            if (c.bot_developer != 0) {
                if (kind == .plat)
                    print(c.PRT_MESSAGE, "client %d: on func_plat without reachability\n", .{ms.client})
                else
                    print(c.PRT_MESSAGE, "client %d: on func_bobbing without reachability\n", .{ms.client});
            }
        },
        .static, .door => {
            // a door for a bridge?
            ms.areanum = BotFuzzyPointReachabilityArea(&ms.origin);
            if (c.AAS_AreaReachability(ms.areanum) != 0) return true;
        },
        .none => {},
    }
    result.blocked = c.qtrue;
    result.blockentity = ent;
    result.flags |= c.MOVERESULT_ONTOPOFOBSTACLE;
    return false;
}

/// Can the reachability used last be used on
fn stillValid(ms: *MoveState, reachnum: c_int, goal: *const Goal, travelflags: c_int, result: *const Result) bool {
    const reach = reachFromNum(reachnum);
    if (c.AAS_TravelFlagForType(reach.traveltype) & travelflags == 0) return false;
    switch (travelType(&reach)) {
        c.TRAVEL_GRAPPLEHOOK => return !(ms.reachability_time < c.AAS_Time() or ms.has(c.MFL_GRAPPLERESET)),
        c.TRAVEL_ELEVATOR, c.TRAVEL_FUNCBOB => {
            // (the C asked for the bobbing platform twice)
            if (result.flags & (c.MOVERESULT_ONTOPOF_ELEVATOR | c.MOVERESULT_ONTOPOF_FUNCBOB) != 0) ms.reachability_time = c.AAS_Time() + 5;
            // at the area it leads to, or timed out
            return !(ms.areanum == reach.areanum or ms.reachability_time < c.AAS_Time());
        },
        else => return !(ms.lastgoalareanum != goal.areanum or ms.reachability_time < c.AAS_Time() or ms.lastareanum != ms.areanum),
    }
}

/// The next step of the reachability taken
fn travelOn(ms: *MoveState, reach: *Reach, result: *Result) void {
    result.* = switch (travelType(reach)) {
        c.TRAVEL_WALK => travelWalk(ms, reach),
        c.TRAVEL_CROUCH => travelCrouch(ms, reach),
        c.TRAVEL_BARRIERJUMP => travelBarrierJump(ms, reach),
        c.TRAVEL_LADDER => travelLadder(ms, reach),
        c.TRAVEL_WALKOFFLEDGE => travelWalkOffLedge(ms, reach),
        c.TRAVEL_JUMP => travelJump(ms, reach),
        c.TRAVEL_SWIM => travelSwim(ms, reach),
        c.TRAVEL_WATERJUMP => travelWaterJump(ms, reach),
        c.TRAVEL_TELEPORT => travelTeleport(ms, reach),
        c.TRAVEL_ELEVATOR => travelPlatform(.elevator, ms, reach),
        c.TRAVEL_GRAPPLEHOOK => travelGrapple(ms, reach),
        c.TRAVEL_ROCKETJUMP => travelWeaponJump(ms, reach, vars.rocketlauncher),
        c.TRAVEL_BFGJUMP => travelWeaponJump(ms, reach, vars.bfg10k),
        c.TRAVEL_JUMPPAD => travelJumpPad(ms, reach),
        c.TRAVEL_FUNCBOB => travelPlatform(.bobbing, ms, reach),
        else => |t| {
            print(c.PRT_FATAL, "travel type %d not implemented yet\n", .{t});
            return;
        },
    };
}

/// The rest of it, when in the air
fn travelFinish(ms: *MoveState, reach: *Reach, result: *Result) void {
    result.* = switch (travelType(reach)) {
        c.TRAVEL_WALK => travelWalk(ms, reach),
        c.TRAVEL_CROUCH, c.TRAVEL_TELEPORT => return,
        c.TRAVEL_BARRIERJUMP => finishBarrierJump(ms, reach),
        c.TRAVEL_LADDER => travelLadder(ms, reach),
        c.TRAVEL_WALKOFFLEDGE => finishWalkOffLedge(ms, reach),
        c.TRAVEL_JUMP => finishJump(ms, reach),
        c.TRAVEL_SWIM => travelSwim(ms, reach),
        c.TRAVEL_WATERJUMP => finishWaterJump(ms, reach),
        c.TRAVEL_ELEVATOR => finishElevator(ms, reach),
        c.TRAVEL_GRAPPLEHOOK => travelGrapple(ms, reach),
        c.TRAVEL_ROCKETJUMP, c.TRAVEL_BFGJUMP => finishWeaponJump(ms, reach),
        c.TRAVEL_JUMPPAD => finishJumpPad(ms, reach),
        c.TRAVEL_FUNCBOB => finishFuncBobbing(ms, reach),
        else => |t| {
            print(c.PRT_FATAL, "(last) travel type %d not implemented yet\n", .{t});
            return;
        },
    };
}

/// In the air: was it a jump pad, used without knowing?  Then its
/// reachability is the last one.
fn findJumpPad(ms: *MoveState, goal: *const Goal, travelflags: c_int) void {
    var found = false;
    var areas: [16]c_int = undefined;
    var end = ma(ms.origin, -2 * ms.thinktime, ms.velocity);
    var i = cast(usize, c.AAS_TraceAreas(&ms.origin, &end, &areas, null, areas.len));
    search: while (0 < i) {
        i -= 1;
        const area = areas[i];
        if (c.AAS_AreaJumpPad(area) == 0) continue;
        found = true;
        var reachnum = BotGetReachabilityToGoal(&end, area, ms.lastgoalareanum, ms.lastareanum, &ms.avoidreach, &ms.avoidreachtimes, &ms.avoidreachtries, goal, travelflags, c.TFL_JUMPPAD, &ms.avoidspots, ms.numavoidspots, null);
        if (reachnum == 0) {
            // any jump pad's
            reachnum = c.AAS_NextAreaReachability(area, 0);
            while (reachnum != 0) : (reachnum = c.AAS_NextAreaReachability(area, reachnum)) {
                if (travelType(&reachFromNum(reachnum)) == c.TRAVEL_JUMPPAD) break;
            }
        }
        if (reachnum != 0) {
            ms.lastreachnum = reachnum;
            ms.lastareanum = area;
            break :search;
        }
    }
    if (c.bot_developer != 0 and found and ms.lastreachnum == 0) {
        print(c.PRT_MESSAGE, "client %d didn't find jumppad reachability\n", .{ms.client});
    }
}

export fn BotMoveToGoal(result: *Result, movestate: c_int, goal_: ?*const Goal, travelflags: c_int) void {
    // (the C left the weapon, direction and view angles as they were)
    result.* = noresult;
    const ms = stateFromHandle(movestate) orelse return;
    // before looking at the goal: a bot stuck to a wall can lose all its goals
    resetGrapple(ms);
    const goal = goal_ orelse {
        result.failure = c.qtrue;
        return;
    };
    ms.moveflags &= ~@as(c_int, c.MFL_SWIMMING | c.MFL_AGAINSTLADDER);
    // NOTE: MFL_ONGROUND is set in the higher AI as well
    if (c.AAS_OnGround(&ms.origin, ms.presencetype, ms.entitynum) != 0) ms.moveflags |= c.MFL_ONGROUND;
    if (ms.has(c.MFL_ONGROUND)) {
        if (onTopOfEntity(ms)) |ent| {
            // (-1 is none as well)
            if (ent != -1 and !onEntity(ms, ent, result)) return;
        }
    }
    if (c.AAS_Swimming(&ms.origin) != 0) ms.moveflags |= c.MFL_SWIMMING;
    if (c.AAS_AgainstLadder(&ms.origin) != 0) ms.moveflags |= c.MFL_AGAINSTLADDER;
    if (ms.has(c.MFL_ONGROUND | c.MFL_SWIMMING | c.MFL_AGAINSTLADDER)) {
        ms.areanum = BotFuzzyPointReachabilityArea(&ms.origin);
        if (ms.areanum == 0) {
            result.failure = c.qtrue;
            result.blocked = c.qtrue;
            result.blockentity = 0;
            result.type = c.RESULTTYPE_INSOLIDAREA;
            return;
        }
        if (ms.areanum == goal.areanum) {
            result.* = moveInGoalArea(ms, goal);
            return;
        }
        // the reachability used last, if it can be used on
        var reachnum = ms.lastreachnum;
        if (reachnum != 0 and !stillValid(ms, reachnum, goal, travelflags, result)) reachnum = 0;
        var resultflags: c_int = 0;
        if (reachnum == 0) {
            // a new one, towards the goal
            reachnum = BotGetReachabilityToGoal(&ms.origin, ms.areanum, ms.lastgoalareanum, ms.lastareanum, &ms.avoidreach, &ms.avoidreachtimes, &ms.avoidreachtries, goal, travelflags, travelflags, &ms.avoidspots, ms.numavoidspots, &resultflags);
            ms.reachareanum = ms.areanum;
            ms.jumpreach = 0;
            ms.moveflags &= ~@as(c_int, c.MFL_GRAPPLERESET);
            if (reachnum != 0) {
                ms.reachability_time = c.AAS_Time() + reachabilityTime(&reachFromNum(reachnum));
                addToAvoidReach(ms, reachnum, AVOIDREACH_TIME);
            }
        }
        ms.lastreachnum = reachnum;
        ms.lastgoalareanum = goal.areanum;
        ms.lastareanum = ms.areanum;
        if (reachnum != 0) {
            var reach = reachFromNum(reachnum);
            travelOn(ms, &reach, result);
            result.traveltype = reach.traveltype;
        } else {
            result.failure = c.qtrue;
        }
        result.flags |= resultflags;
    } else {
        findJumpPad(ms, goal, travelflags);
        if (ms.lastreachnum != 0) {
            var reach = reachFromNum(ms.lastreachnum);
            travelFinish(ms, &reach, result);
            result.traveltype = reach.traveltype;
        }
    }
    // blocked: give it up sooner
    if (result.blocked != 0) ms.reachability_time -= 10 * ms.thinktime;
    ms.lastorigin = ms.origin;
}
