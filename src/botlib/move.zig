//! The bot library's AAS movement (be_aas_move.c): the physics settings,
//! whether a bot is on the ground, swimming or against a ladder, and the
//! prediction of a client's movement frame by frame until an event stops it.
//! The rest of the bot library, still C, calls these by their C names.
//!
//! Faults of the C, fixed here and in the C (tested in move_test.zig):
//!  - AAS_PredictClientMovement gave the prediction a bounding box from its
//!    stack, never set, which stopping on hitting a bounding box reads: that
//!    stop event is dropped there now (AAS_ClientMovementHitBBox has a box).
//! Kept as the C does them: on the ground the water friction is used and in
//! water the ground friction; the BFG jump uses the rocket's damage; the
//! velocity of a stop on falling damage is per frame, not per second; air
//! control does nothing.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const sample = @import("sample.zig");

const Vec = [*c]f32;
const Trace = c.aas_trace_t;
const Move = c.aas_clientmove_t;

export var aassettings: c.aas_settings_t = std.mem.zeroes(c.aas_settings_t);

fn w() *c.aas_t {
    return &c.aasworld;
}

fn settings(n: c_int) *c.aas_areasettings_t {
    const s = w().areasettings[0..cast(usize, w().numareasettings)];
    return &s[cast(usize, n)];
}

fn print(kind: c_int, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.botimport.Print.?, .{ kind, @as([*c]u8, @constCast(fmt.ptr)) } ++ args);
}

fn dot(a: anytype, b: anytype) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn copy(from: anytype, to: anytype) void {
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
}

/// q_shared.h's VectorLength (a float's sum, sqrt in double)
fn length(v: [3]f32) f32 {
    const sum = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    return cast(f32, @sqrt(@as(f64, sum)));
}

/// VectorScale by a float
fn scale(v: *[3]f32, s: f32) void {
    for (v) |*x| x.* *= s;
}

/// VectorMA(v, s, b, v) where s is worked out again for each component, as
/// the macro does with -DotProduct(v, b): the later ones see the earlier
fn projectOut(v: *[3]f32, b: anytype) void {
    for (0..3) |i| v[i] = v[i] + b[i] * -dot(v.*, b);
}

/// a float minus gravity * 0.1 * frametime, in double as the C
fn lessGravity(f: f32, gravity: f32, frametime: f32) f64 {
    return @as(f64, f) - @as(f64, gravity) * 0.1 * @as(f64, frametime);
}

/// (int) of a float as x86's cvttss2si: past an int (or NaN) it is INT_MIN
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

export fn AAS_DropToFloor(origin: Vec, mins: Vec, maxs: Vec) c_int {
    var end: [3]f32 = undefined;
    copy(origin, &end);
    end[2] -= 100;
    const trace = c.AAS_Trace(origin, mins, maxs, &end, 0, c.CONTENTS_SOLID);
    if (trace.startsolid != 0) return c.qfalse;
    copy(trace.endpos, origin);
    return c.qtrue;
}

fn libVar(comptime name: []const u8, comptime value: []const u8) f32 {
    return c.LibVarValue(@constCast(name.ptr), @constCast(value.ptr));
}

export fn AAS_InitSettings() void {
    const s = &aassettings;
    s.phys_gravitydirection = .{ 0, 0, -1 };
    s.phys_friction = libVar("phys_friction", "6");
    s.phys_stopspeed = libVar("phys_stopspeed", "100");
    s.phys_gravity = libVar("phys_gravity", "800");
    s.phys_waterfriction = libVar("phys_waterfriction", "1");
    s.phys_watergravity = libVar("phys_watergravity", "400");
    s.phys_maxvelocity = libVar("phys_maxvelocity", "320");
    s.phys_maxwalkvelocity = libVar("phys_maxwalkvelocity", "320");
    s.phys_maxcrouchvelocity = libVar("phys_maxcrouchvelocity", "100");
    s.phys_maxswimvelocity = libVar("phys_maxswimvelocity", "150");
    s.phys_walkaccelerate = libVar("phys_walkaccelerate", "10");
    s.phys_airaccelerate = libVar("phys_airaccelerate", "1");
    s.phys_swimaccelerate = libVar("phys_swimaccelerate", "4");
    s.phys_maxstep = libVar("phys_maxstep", "19");
    s.phys_maxsteepness = libVar("phys_maxsteepness", "0.7");
    s.phys_maxwaterjump = libVar("phys_maxwaterjump", "18");
    s.phys_maxbarrier = libVar("phys_maxbarrier", "33");
    s.phys_jumpvel = libVar("phys_jumpvel", "270");
    s.phys_falldelta5 = libVar("phys_falldelta5", "40");
    s.phys_falldelta10 = libVar("phys_falldelta10", "60");
    s.rs_waterjump = libVar("rs_waterjump", "400");
    s.rs_teleport = libVar("rs_teleport", "50");
    s.rs_barrierjump = libVar("rs_barrierjump", "100");
    s.rs_startcrouch = libVar("rs_startcrouch", "300");
    s.rs_startgrapple = libVar("rs_startgrapple", "500");
    s.rs_startwalkoffledge = libVar("rs_startwalkoffledge", "70");
    s.rs_startjump = libVar("rs_startjump", "300");
    s.rs_rocketjump = libVar("rs_rocketjump", "500");
    s.rs_bfgjump = libVar("rs_bfgjump", "500");
    s.rs_jumppad = libVar("rs_jumppad", "250");
    s.rs_aircontrolledjumppad = libVar("rs_aircontrolledjumppad", "300");
    s.rs_funcbob = libVar("rs_funcbob", "300");
    s.rs_startelevator = libVar("rs_startelevator", "50");
    s.rs_falldamage5 = libVar("rs_falldamage5", "300");
    s.rs_falldamage10 = libVar("rs_falldamage10", "500");
    s.rs_maxfallheight = libVar("rs_maxfallheight", "0");
    s.rs_maxjumpfallheight = libVar("rs_maxjumpfallheight", "450");
}

export fn AAS_AgainstLadder(origin: Vec) c_int {
    var org: [3]f32 = undefined;
    copy(origin, &org);
    var areanum = sample.AAS_PointAreaNum(&org);
    if (areanum == 0) {
        org[0] += 1;
        areanum = sample.AAS_PointAreaNum(&org);
        if (areanum == 0) {
            org[1] += 1;
            areanum = sample.AAS_PointAreaNum(&org);
            if (areanum == 0) {
                org[0] -= 2;
                areanum = sample.AAS_PointAreaNum(&org);
                if (areanum == 0) {
                    org[1] -= 2;
                    areanum = sample.AAS_PointAreaNum(&org);
                }
            }
        }
    }
    // in solid... shouldn't happen
    if (areanum == 0) return c.qfalse;
    const s = settings(areanum);
    // not a ladder area, or a crouch only one
    if (s.areaflags & c.AREA_LADDER == 0) return c.qfalse;
    if (s.presencetype & c.PRESENCE_NORMAL == 0) return c.qfalse;
    const a = &w().areas[0..cast(usize, w().numareas)][cast(usize, areanum)];
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        const facenum = w().faceindex[0..cast(usize, w().faceindexsize)][cast(usize, a.firstface + i)];
        const side: c_int = @intFromBool(facenum < 0);
        const absnum = if (facenum < 0) -%facenum else facenum;
        const f = &w().faces[0..cast(usize, w().numfaces)][cast(usize, absnum)];
        // not a ladder face
        if (f.faceflags & c.FACE_LADDER == 0) continue;
        const p = &w().planes[0..cast(usize, w().numplanes)][cast(usize, f.planenum ^ side)];
        // the origin pretty close to the plane (abs() of an int, as the C)
        const d = toInt(dot(p.normal, origin) - p.dist);
        const ad = if (d < 0) -%d else d;
        if (ad < 3) {
            if (sample.AAS_PointInsideFace(absnum, origin, 0.1) != 0) return c.qtrue;
        }
    }
    return c.qfalse;
}

export fn AAS_OnGround(origin: Vec, presencetype: c_int, passent: c_int) c_int {
    var end: [3]f32 = undefined;
    copy(origin, &end);
    end[2] -= 10;
    const trace = sample.AAS_TraceClientBBox(origin, &end, presencetype, passent);
    // in solid
    if (trace.startsolid != 0) return c.qfalse;
    // nothing hit at all
    if (1.0 <= trace.fraction) return c.qfalse;
    // too far from the hit plane
    if (10 < origin[2] - trace.endpos[2]) return c.qfalse;
    // the plane too steep
    const p = sample.AAS_PlaneFromNum(trace.planenum);
    if (dot(p.*.normal, [3]f32{ 0, 0, 1 }) < aassettings.phys_maxsteepness) return c.qfalse;
    return c.qtrue;
}

export fn AAS_Swimming(origin: Vec) c_int {
    var testorg: [3]f32 = undefined;
    copy(origin, &testorg);
    testorg[2] -= 2;
    if (c.AAS_PointContents(&testorg) & (c.CONTENTS_LAVA | c.CONTENTS_SLIME | c.CONTENTS_WATER) != 0) return c.qtrue;
    return c.qfalse;
}

export fn AAS_SetMovedir(angles: Vec, movedir: Vec) void {
    if (angles[0] == 0 and angles[1] == -1 and angles[2] == 0) {
        copy([3]f32{ 0, 0, 1 }, movedir);
    } else if (angles[0] == 0 and angles[1] == -2 and angles[2] == 0) {
        copy([3]f32{ 0, 0, -1 }, movedir);
    } else {
        c.AngleVectors(angles, movedir, null, null);
    }
}

export fn AAS_JumpReachRunStart(reach: *c.aas_reachability_t, runstart: Vec) void {
    var hordir = [3]f32{ reach.start[0] - reach.end[0], reach.start[1] - reach.end[1], 0 };
    _ = c.VectorNormalize(&hordir);
    var start: [3]f32 = reach.start;
    start[2] += 1;
    var cmdmove = hordir;
    scale(&cmdmove, 400);
    var move: Move = undefined;
    _ = AAS_PredictClientMovement(&move, -1, &start, c.PRESENCE_NORMAL, c.qtrue, &c.vec3_origin, &cmdmove, 1, 2, 0.1, c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_GAP, 0, c.qfalse);
    copy(move.endpos, runstart);
    // don't enter slime or lava and don't fall from too high
    if (move.stopevent & (c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE) != 0) copy(start, runstart);
}

export fn AAS_WeaponJumpZVelocity(origin: Vec, radiusdamage: f32) f32 {
    const rocketoffset = [3]f32{ 8, 8, -8 };
    const botmins = [3]f32{ -16, -16, -24 };
    const botmaxs = [3]f32{ 16, 16, 32 };
    // look down (90 degrees)
    var viewangles = [3]f32{ 90, 0, 0 };
    // the start point shooting from
    var start: [3]f32 = undefined;
    copy(origin, &start);
    start[2] += 8; // view offset Z
    var forward: [3]f32 = undefined;
    var right: [3]f32 = undefined;
    c.AngleVectors(&viewangles, &forward, &right, null);
    start[0] += forward[0] * rocketoffset[0] + right[0] * rocketoffset[1];
    start[1] += forward[1] * rocketoffset[0] + right[1] * rocketoffset[1];
    start[2] += forward[2] * rocketoffset[0] + right[2] * rocketoffset[1] + rocketoffset[2];
    // the end point of the trace
    var end: [3]f32 = undefined;
    for (0..3) |i| end[i] = start[i] + forward[i] * 500;
    // a line to get the impact point
    const bsptrace = c.AAS_Trace(&start, null, null, &end, 1, c.CONTENTS_SOLID);
    // the damage the bot gets from the rocket impact
    var v: [3]f32 = undefined;
    for (0..3) |i| v[i] = botmins[i] + botmaxs[i];
    for (0..3) |i| v[i] = cast(f32, @as(f64, origin[i]) + @as(f64, v[i]) * 0.5);
    for (0..3) |i| v[i] = bsptrace.endpos[i] - v[i];
    var points: f32 = cast(f32, @as(f64, radiusdamage) - 0.5 * @as(f64, length(v)));
    if (points < 0) points = 0;
    // the owner of the rocket gets half the damage
    points = cast(f32, @as(f64, points) * 0.5);
    // mass of the bot (p_client.c: PutClientInServer)
    const mass: f32 = 200;
    // knockback is the same as the damage points
    const knockback = points;
    // direction of the damage (from trace.endpos to bot origin)
    var dir: [3]f32 = undefined;
    for (0..3) |i| dir[i] = origin[i] - bsptrace.endpos[i];
    _ = c.VectorNormalize(&dir);
    // damage velocity (the rocket jump hack)
    const s: f64 = 1600.0 * @as(f64, knockback) / @as(f64, mass);
    const kvel2: f32 = cast(f32, @as(f64, dir[2]) * s);
    // rocket impact velocity + jump velocity
    return kvel2 + aassettings.phys_jumpvel;
}

export fn AAS_RocketJumpZVelocity(origin: Vec) f32 {
    // rocket radius damage is 120 (p_weapon.c: Weapon_RocketLauncher_Fire)
    return AAS_WeaponJumpZVelocity(origin, 120);
}

export fn AAS_BFGJumpZVelocity(origin: Vec) f32 {
    // the BFG's radius damage is 1000 (p_weapon.c), but the C has 120
    return AAS_WeaponJumpZVelocity(origin, 120);
}

export fn AAS_Accelerate(velocity: Vec, frametime: f32, wishdir: Vec, wishspeed: f32, accel: f32) void {
    // q2 style
    const currentspeed = dot(velocity, wishdir);
    const addspeed = wishspeed - currentspeed;
    if (addspeed <= 0) return;
    var accelspeed = accel * frametime * wishspeed;
    if (addspeed < accelspeed) accelspeed = addspeed;
    for (0..3) |i| velocity[i] += accelspeed * wishdir[i];
}

export fn AAS_AirControl(start: Vec, end: Vec, velocity: Vec, cmdmove: Vec) void {
    _ = start;
    _ = end;
    _ = velocity;
    _ = cmdmove;
}

export fn AAS_ApplyFriction(vel: Vec, friction: f32, stopspeed: f32, frametime: f32) void {
    // horizontal speed
    const speed: f32 = cast(f32, @sqrt(@as(f64, vel[0] * vel[0] + vel[1] * vel[1])));
    if (speed != 0) {
        const control = if (speed < stopspeed) stopspeed else speed;
        var newspeed = speed - frametime * control * friction;
        if (newspeed < 0) newspeed = 0;
        newspeed /= speed;
        vel[0] *= newspeed;
        vel[1] *= newspeed;
    }
}

export fn AAS_ClipToBBox(trace: *Trace, start: Vec, end: Vec, presencetype: c_int, mins: Vec, maxs: Vec) c_int {
    var bboxmins: [3]f32 = undefined;
    var bboxmaxs: [3]f32 = undefined;
    sample.AAS_PresenceTypeBoundingBox(presencetype, &bboxmins, &bboxmaxs);
    var absmins: [3]f32 = undefined;
    var absmaxs: [3]f32 = undefined;
    for (0..3) |i| absmins[i] = mins[i] - bboxmaxs[i];
    for (0..3) |i| absmaxs[i] = maxs[i] - bboxmins[i];
    copy(end, &trace.endpos);
    trace.fraction = 1;
    for (0..3) |i| {
        if (start[i] < absmins[i] and end[i] < absmins[i]) return c.qfalse;
        if (absmaxs[i] < start[i] and absmaxs[i] < end[i]) return c.qfalse;
    }
    // bounding box collision
    var dir: [3]f32 = undefined;
    for (0..3) |i| dir[i] = end[i] - start[i];
    var frac: f32 = 1;
    var mid: [3]f32 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        // the plane to test for the current axis direction
        const planedist = if (0 < dir[i]) absmins[i] else absmaxs[i];
        // the collision fraction
        const front = start[i] - planedist;
        const back = end[i] - planedist;
        frac = front / (front - back);
        // between the bounding planes of the next axis
        var side = (i + 1) % 3;
        mid[side] = start[side] + dir[side] * frac;
        if (absmins[side] < mid[side] and mid[side] < absmaxs[side]) {
            // and of the one after
            side = (side + 1) % 3;
            mid[side] = start[side] + dir[side] * frac;
            if (absmins[side] < mid[side] and mid[side] < absmaxs[side]) {
                mid[i] = planedist;
                break;
            }
        }
    }
    // no collision
    if (i == 3) return c.qfalse;
    trace.startsolid = c.qfalse;
    trace.fraction = frac;
    trace.ent = 0;
    trace.planenum = 0;
    trace.area = 0;
    trace.lastarea = 0;
    for (0..3) |j| trace.endpos[j] = start[j] + dir[j] * frac;
    return c.qtrue;
}

/// What a prediction ends with
fn stop(move: *Move, endpos: anytype, endarea: c_int, velocity: [3]f32, trace: ?*const Trace, event: c_int, presencetype: c_int, endcontents: c_int, n: c_int, frametime: f32) c_int {
    copy(endpos, &move.endpos);
    move.endarea = endarea;
    move.velocity = velocity;
    if (trace) |t| move.trace = t.*;
    move.stopevent = event;
    move.presencetype = presencetype;
    move.endcontents = endcontents;
    move.time = cast(f32, n) * frametime;
    move.frames = n;
    return c.qtrue;
}

fn perSecond(v: [3]f32, frametime: f32) [3]f32 {
    var r = v;
    scale(&r, 1 / frametime);
    return r;
}

export fn AAS_ClientMovementPrediction(move: *Move, entnum: c_int, origin: Vec, presencetype_in: c_int, onground_in: c_int, velocity: Vec, cmdmove: Vec, cmdframes: c_int, maxframes: c_int, frametime_in: f32, stopevent: c_int, stopareanum: c_int, mins: Vec, maxs: Vec, visualize: c_int) c_int {
    var presencetype = presencetype_in;
    var onground = onground_in;
    var frametime = frametime_in;
    if (frametime <= 0) frametime = 0.1;
    const s = &aassettings;
    const phys_friction = s.phys_friction;
    const phys_stopspeed = s.phys_stopspeed;
    const phys_gravity = s.phys_gravity;
    const phys_waterfriction = s.phys_waterfriction;
    const phys_watergravity = s.phys_watergravity;
    const phys_maxwalkvelocity = s.phys_maxwalkvelocity;
    const phys_maxcrouchvelocity = s.phys_maxcrouchvelocity;
    const phys_maxswimvelocity = s.phys_maxswimvelocity;
    const phys_walkaccelerate = s.phys_walkaccelerate;
    const phys_airaccelerate = s.phys_airaccelerate;
    const phys_swimaccelerate = s.phys_swimaccelerate;
    const phys_maxstep = s.phys_maxstep;
    const phys_maxsteepness = s.phys_maxsteepness;
    const phys_jumpvel = s.phys_jumpvel * frametime;
    const up = [3]f32{ 0, 0, 1 };

    move.* = std.mem.zeroes(Move);
    var trace = std.mem.zeroes(Trace);
    // start at the current origin
    var org: [3]f32 = undefined;
    copy(origin, &org);
    org[2] = cast(f32, @as(f64, org[2]) + 0.25);
    // velocity to test for the first frame
    var frame_test_vel: [3]f32 = undefined;
    for (0..3) |i| frame_test_vel[i] = velocity[i] * frametime;
    var jump_frame: c_int = -1;
    var areas: [20]c_int = undefined;
    var points: [20]c.vec3_t = undefined;
    var end: [3]f32 = undefined;
    var start: [3]f32 = undefined;
    var n: c_int = 0;
    // predict a maximum of 'maxframes' ahead
    while (n < maxframes) : (n += 1) {
        const swimming = AAS_Swimming(&org) != 0;
        // gravity depending on swimming or not, at the START of the frame
        const gravity = if (swimming) phys_watergravity else phys_gravity;
        frame_test_vel[2] = cast(f32, lessGravity(frame_test_vel[2], gravity, frametime));
        // on the ground or swimming: friction
        if (onground != 0 or swimming) {
            const friction = if (swimming) phys_friction else phys_waterfriction;
            scale(&frame_test_vel, 1 / frametime);
            AAS_ApplyFriction(&frame_test_vel, friction, phys_stopspeed, frametime);
            scale(&frame_test_vel, frametime);
        }
        var crouch = false;
        // the command movement
        if (n < cmdframes) {
            var maxvel = phys_maxwalkvelocity;
            var accelerate = phys_airaccelerate;
            var wishdir: [3]f32 = undefined;
            copy(cmdmove, &wishdir);
            if (onground != 0) {
                if (cmdmove[2] < -300) {
                    crouch = true;
                    maxvel = phys_maxcrouchvelocity;
                }
                // not swimming and upmove positive: jump
                if (!swimming and 1 < cmdmove[2]) {
                    // jump velocity minus the gravity for one frame + 5 for safety
                    frame_test_vel[2] = cast(f32, lessGravity(phys_jumpvel, gravity, frametime) + 5);
                    jump_frame = n;
                    // jumping so air accelerate
                    accelerate = phys_airaccelerate;
                } else {
                    accelerate = phys_walkaccelerate;
                }
            }
            if (swimming) {
                maxvel = phys_maxswimvelocity;
                accelerate = phys_swimaccelerate;
            } else {
                wishdir[2] = 0;
            }
            var wishspeed = c.VectorNormalize(&wishdir);
            if (maxvel < wishspeed) wishspeed = maxvel;
            scale(&frame_test_vel, 1 / frametime);
            AAS_Accelerate(&frame_test_vel, frametime, &wishdir, wishspeed, accelerate);
            scale(&frame_test_vel, frametime);
        }
        if (crouch) {
            presencetype = c.PRESENCE_CROUCH;
        } else if (presencetype == c.PRESENCE_CROUCH) {
            if (sample.AAS_PointPresenceType(&org) & c.PRESENCE_NORMAL != 0) presencetype = c.PRESENCE_NORMAL;
        }
        // the current origin
        const lastorg = org;
        // move linear during one frame
        var left_test_vel = frame_test_vel;
        var j: c_int = 0;
        while (true) {
            for (0..3) |i| end[i] = org[i] + left_test_vel[i];
            // trace a bounding box
            trace = sample.AAS_TraceClientBBox(&org, &end, presencetype, entnum);
            if (visualize != 0) {
                if (trace.startsolid != 0) print(c.PRT_MESSAGE, "PredictMovement: start solid\n", .{});
                c.AAS_DebugLine(&org, &trace.endpos, c.LINECOLOR_RED);
            }
            if (stopevent & (c.SE_ENTERAREA | c.SE_TOUCHJUMPPAD | c.SE_TOUCHTELEPORTER | c.SE_TOUCHCLUSTERPORTAL) != 0) {
                const numareas = sample.AAS_TraceAreas(&org, &trace.endpos, &areas, &points, 20);
                for (0..cast(usize, numareas)) |i| {
                    const contents = settings(areas[i]).contents;
                    const vel = perSecond(frame_test_vel, frametime);
                    if (stopevent & c.SE_ENTERAREA != 0 and areas[i] == stopareanum)
                        return stop(move, points[i], areas[i], vel, &trace, c.SE_ENTERAREA, presencetype, 0, n, frametime);
                    // not on the first frame
                    if (stopevent & c.SE_TOUCHJUMPPAD != 0 and n != 0 and contents & c.AREACONTENTS_JUMPPAD != 0)
                        return stop(move, points[i], areas[i], vel, &trace, c.SE_TOUCHJUMPPAD, presencetype, 0, n, frametime);
                    if (stopevent & c.SE_TOUCHTELEPORTER != 0 and contents & c.AREACONTENTS_TELEPORTER != 0)
                        return stop(move, points[i], areas[i], vel, &trace, c.SE_TOUCHTELEPORTER, presencetype, 0, n, frametime);
                    if (stopevent & c.SE_TOUCHCLUSTERPORTAL != 0 and contents & c.AREACONTENTS_CLUSTERPORTAL != 0)
                        return stop(move, points[i], areas[i], vel, &trace, c.SE_TOUCHCLUSTERPORTAL, presencetype, 0, n, frametime);
                }
            }
            if (stopevent & c.SE_HITBOUNDINGBOX != 0) {
                if (AAS_ClipToBBox(&trace, &org, &trace.endpos, presencetype, mins, maxs) != 0) {
                    const endarea = sample.AAS_PointAreaNum(&trace.endpos);
                    return stop(move, trace.endpos, endarea, perSecond(frame_test_vel, frametime), &trace, c.SE_HITBOUNDINGBOX, presencetype, 0, n, frametime);
                }
            }
            // move to the trace end point
            org = trace.endpos;
            // a collision
            if (trace.fraction < 1.0) {
                // the plane the bounding box collided with
                const p = sample.AAS_PlaneFromNum(trace.planenum);
                const normal = p.*.normal;
                if (stopevent & c.SE_HITGROUNDAREA != 0) {
                    if (phys_maxsteepness < dot(normal, up)) {
                        start = org;
                        start[2] = cast(f32, @as(f64, start[2]) + 0.5);
                        if (sample.AAS_PointAreaNum(&start) == stopareanum)
                            return stop(move, start, stopareanum, perSecond(frame_test_vel, frametime), &trace, c.SE_HITGROUNDAREA, presencetype, 0, n, frametime);
                    }
                }
                // assume there's no step
                var step = false;
                // a vertical plane and the bot didn't jump recently
                if (normal[2] == 0 and (jump_frame < 0 or 2 < n - jump_frame)) {
                    // check for a step
                    for (0..3) |i| start[i] = cast(f32, @as(f64, org[i]) + @as(f64, normal[i]) * -0.25);
                    var stepend = start;
                    start[2] += phys_maxstep;
                    const steptrace = sample.AAS_TraceClientBBox(&start, &stepend, presencetype, entnum);
                    if (steptrace.startsolid == 0) {
                        const p2 = sample.AAS_PlaneFromNum(steptrace.planenum);
                        if (phys_maxsteepness < dot(p2.*.normal, up)) {
                            for (0..3) |i| left_test_vel[i] = end[i] - steptrace.endpos[i];
                            left_test_vel[2] = 0;
                            frame_test_vel[2] = 0;
                            if (visualize != 0) {
                                if (0.125 < steptrace.endpos[2] - org[2]) {
                                    start = org;
                                    start[2] = steptrace.endpos[2];
                                    c.AAS_DebugLine(&org, &start, c.LINECOLOR_BLUE);
                                }
                            }
                            org[2] = steptrace.endpos[2];
                            step = true;
                        }
                    }
                }
                if (!step) {
                    // what's left to test for this frame: its projection into the hit plane
                    projectOut(&left_test_vel, normal);
                    // the old velocity, for the landing check
                    const old_frame_test_vel = frame_test_vel;
                    // and for the next frame
                    projectOut(&frame_test_vel, normal);
                    // a landing on an almost horizontal floor
                    if (phys_maxsteepness < dot(normal, up)) onground = c.qtrue;
                    if (stopevent & c.SE_HITGROUNDDAMAGE != 0) {
                        var delta: f32 = 0;
                        if (old_frame_test_vel[2] < 0 and old_frame_test_vel[2] < frame_test_vel[2] and onground == 0) {
                            delta = old_frame_test_vel[2];
                        } else if (onground != 0) {
                            delta = frame_test_vel[2] - old_frame_test_vel[2];
                        }
                        if (delta != 0) {
                            delta = delta * 10;
                            delta = cast(f32, @as(f64, delta * delta) * 0.0001);
                            if (swimming) delta = 0;
                            if (40 < delta) {
                                const endarea = sample.AAS_PointAreaNum(&org);
                                return stop(move, org, endarea, frame_test_vel, &trace, c.SE_HITGROUNDDAMAGE, presencetype, 0, n, frametime);
                            }
                        }
                    }
                }
            }
            // an extra check to prevent an endless loop
            j += 1;
            if (20 < j) return c.qfalse;
            // while there is a plane hit
            if (!(trace.fraction < 1.0)) break;
        }
        // going down
        if (frame_test_vel[2] <= 10) {
            // a liquid at the feet of the bot
            var feet = org;
            feet[2] -= 22;
            const pc = c.AAS_PointContents(&feet);
            var event: c_int = c.SE_NONE;
            if (pc & c.CONTENTS_LAVA != 0) event |= c.SE_ENTERLAVA;
            if (pc & c.CONTENTS_SLIME != 0) event |= c.SE_ENTERSLIME;
            if (pc & c.CONTENTS_WATER != 0) event |= c.SE_ENTERWATER;
            const areanum = sample.AAS_PointAreaNum(&org);
            const contents = settings(areanum).contents;
            if (contents & c.AREACONTENTS_LAVA != 0) event |= c.SE_ENTERLAVA;
            if (contents & c.AREACONTENTS_SLIME != 0) event |= c.SE_ENTERSLIME;
            if (contents & c.AREACONTENTS_WATER != 0) event |= c.SE_ENTERWATER;
            // in lava or slime
            if (event & stopevent != 0)
                return stop(move, org, areanum, perSecond(frame_test_vel, frametime), null, event & stopevent, presencetype, pc, n, frametime);
        }
        onground = AAS_OnGround(&org, presencetype, entnum);
        // on the ground for at least one whole frame
        if (onground != 0) {
            if (stopevent & c.SE_HITGROUND != 0) {
                const endarea = sample.AAS_PointAreaNum(&org);
                return stop(move, org, endarea, perSecond(frame_test_vel, frametime), &trace, c.SE_HITGROUND, presencetype, 0, n, frametime);
            }
        } else if (stopevent & c.SE_LEAVEGROUND != 0) {
            const endarea = sample.AAS_PointAreaNum(&org);
            return stop(move, org, endarea, perSecond(frame_test_vel, frametime), &trace, c.SE_LEAVEGROUND, presencetype, 0, n, frametime);
        } else if (stopevent & c.SE_GAP != 0) {
            start = org;
            end = start;
            end[2] -= 48 + aassettings.phys_maxbarrier;
            const gaptrace = sample.AAS_TraceClientBBox(&start, &end, c.PRESENCE_CROUCH, -1);
            // solid found: the bot cannot walk any further and will not fall into a gap
            if (gaptrace.startsolid == 0) {
                // a gap (lower than one step height)
                if (gaptrace.endpos[2] < org[2] - aassettings.phys_maxstep - 1) {
                    if (c.AAS_PointContents(&end) & c.CONTENTS_WATER == 0) {
                        var last = lastorg;
                        const endarea = sample.AAS_PointAreaNum(&last);
                        return stop(move, lastorg, endarea, perSecond(frame_test_vel, frametime), &trace, c.SE_GAP, presencetype, 0, n, frametime);
                    }
                }
            }
        }
    }
    const endarea = sample.AAS_PointAreaNum(&org);
    return stop(move, org, endarea, perSecond(frame_test_vel, frametime), null, c.SE_NONE, presencetype, 0, n, frametime);
}

export fn AAS_PredictClientMovement(move: *Move, entnum: c_int, origin: Vec, presencetype: c_int, onground: c_int, velocity: Vec, cmdmove: Vec, cmdframes: c_int, maxframes: c_int, frametime: f32, stopevent: c_int, stopareanum: c_int, visualize: c_int) c_int {
    // no bounding box to hit: the C's was never set, so stopping on one is dropped
    var mins = [3]f32{ 0, 0, 0 };
    var maxs = [3]f32{ 0, 0, 0 };
    return AAS_ClientMovementPrediction(move, entnum, origin, presencetype, onground, velocity, cmdmove, cmdframes, maxframes, frametime, stopevent & ~@as(c_int, c.SE_HITBOUNDINGBOX), stopareanum, &mins, &maxs, visualize);
}

export fn AAS_ClientMovementHitBBox(move: *Move, entnum: c_int, origin: Vec, presencetype: c_int, onground: c_int, velocity: Vec, cmdmove: Vec, cmdframes: c_int, maxframes: c_int, frametime: f32, mins: Vec, maxs: Vec, visualize: c_int) c_int {
    return AAS_ClientMovementPrediction(move, entnum, origin, presencetype, onground, velocity, cmdmove, cmdframes, maxframes, frametime, c.SE_HITBOUNDINGBOX, 0, mins, maxs, visualize);
}

export fn AAS_TestMovementPrediction(entnum: c_int, origin: Vec, dir: Vec) void {
    var velocity = [3]f32{ 0, 0, 0 };
    if (AAS_Swimming(origin) == 0) dir[2] = 0;
    _ = c.VectorNormalize(dir);
    var cmdmove: [3]f32 = undefined;
    for (0..3) |i| cmdmove[i] = dir[i] * 400;
    cmdmove[2] = 224;
    c.AAS_ClearShownDebugLines();
    var move: Move = undefined;
    _ = AAS_PredictClientMovement(&move, entnum, origin, c.PRESENCE_NORMAL, c.qtrue, &velocity, &cmdmove, 13, 13, 0.1, c.SE_HITGROUND, 0, c.qtrue);
    if (move.stopevent & c.SE_LEAVEGROUND != 0) print(c.PRT_MESSAGE, "leave ground\n", .{});
}

export fn AAS_HorizontalVelocityForJump(zvel: f32, start: Vec, end: Vec, velocity: *f32) c_int {
    const phys_gravity = aassettings.phys_gravity;
    const phys_maxvelocity = aassettings.phys_maxvelocity;
    // the most height a player can jump with the given z velocity
    const zg = zvel / phys_gravity;
    const maxjump: f32 = cast(f32, 0.5 * @as(f64, phys_gravity) * @as(f64, zg) * @as(f64, zg));
    // top of the parabolic jump
    const top = start[2] + maxjump;
    // height the bot will fall from the top
    const height2fall = top - end[2];
    // the goal too high to jump to
    if (height2fall < 0) {
        velocity.* = phys_maxvelocity;
        return 0;
    }
    // time a player takes to fall the height
    const t: f32 = cast(f32, @sqrt(@as(f64, height2fall) / (0.5 * @as(f64, phys_gravity))));
    // direction from start to end
    const dir = [3]f32{ end[0] - start[0], end[1] - start[1], end[2] - start[2] };
    if (t + zvel / phys_gravity == 0.0) {
        velocity.* = phys_maxvelocity;
        return 0;
    }
    // horizontal speed
    velocity.* = cast(f32, @sqrt(@as(f64, dir[0] * dir[0] + dir[1] * dir[1])) / @as(f64, t + zvel / phys_gravity));
    // lower than the max speed
    if (phys_maxvelocity < velocity.*) {
        velocity.* = phys_maxvelocity;
        return 0;
    }
    return 1;
}
