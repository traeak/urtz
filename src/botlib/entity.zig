//! The bot library's entities (be_aas_entity.c): the game's entity states
//! kept for the bots, linked into the AAS areas they touch, and asked for
//! by number.
//! Kept as the C does them: AAS_NearestEntity's 40-unit test is on the
//! distance's int (abs of a float made an int).

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const ET_MOVER = 4;

fn w() *c.aas_t {
    return &c.aasworld;
}

/// a C array of aasworld's as a Zig one (its items not allowzero)
fn many(p: anytype) [*]@typeInfo(@TypeOf(p)).pointer.child {
    return @ptrCast(p);
}

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn copy(from: anytype, to: anytype) void {
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
}

fn same(a: anytype, b: anytype) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
}

/// (int) of a float as x86's cvttss2si: past an int (or NaN) it is INT_MIN
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

/// abs() of an int as x86 has it: INT_MIN stays INT_MIN
fn iabs(x: c_int) c_int {
    return if (x < 0) 0 -% x else x;
}

fn ent(entnum: c_int) *c.aas_entity_t {
    return &many(w().entities)[cast(usize, entnum)];
}

fn outOfRange(entnum: c_int) bool {
    return entnum < 0 or w().maxentities <= entnum;
}

export fn AAS_UpdateEntity(entnum: c_int, state: ?*c.bot_entitystate_t) c_int {
    if (w().loaded == 0) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("AAS_UpdateEntity: not loaded\n"));
        return c.BLERR_NOAASFILE;
    }
    const e = ent(entnum);
    const s = state orelse {
        c.AAS_UnlinkFromAreas(e.areas);
        c.AAS_UnlinkFromBSPLeaves(e.leaves);
        e.areas = null;
        e.leaves = null;
        return c.BLERR_NOERROR;
    };
    e.i.update_time = c.AAS_Time() - e.i.ltime;
    e.i.type = s.type;
    e.i.flags = s.flags;
    e.i.ltime = c.AAS_Time();
    copy(e.i.origin, &e.i.lastvisorigin);
    copy(s.old_origin, &e.i.old_origin);
    e.i.solid = s.solid;
    e.i.groundent = s.groundent;
    e.i.modelindex = s.modelindex;
    e.i.modelindex2 = s.modelindex2;
    e.i.frame = s.frame;
    e.i.event = s.event;
    e.i.eventParm = s.eventParm;
    e.i.powerups = s.powerups;
    e.i.weapon = s.weapon;
    e.i.legsAnim = s.legsAnim;
    e.i.torsoAnim = s.torsoAnim;
    e.i.number = entnum;
    e.i.valid = c.qtrue;
    var relink = w().numframes == 1;
    if (e.i.solid == c.SOLID_BSP) {
        if (!same(s.angles, e.i.angles)) {
            copy(s.angles, &e.i.angles);
            relink = true;
        }
        c.AAS_BSPModelMinsMaxsOrigin(e.i.modelindex, &e.i.angles, &e.i.mins, &e.i.maxs, null);
    } else if (e.i.solid == c.SOLID_BBOX) {
        if (!same(s.mins, e.i.mins) or !same(s.maxs, e.i.maxs)) {
            copy(s.mins, &e.i.mins);
            copy(s.maxs, &e.i.maxs);
            relink = true;
        }
        copy(s.angles, &e.i.angles);
    }
    if (!same(s.origin, e.i.origin)) {
        copy(s.origin, &e.i.origin);
        relink = true;
    }
    if (relink and entnum != c.ENTITYNUM_WORLD) {
        var absmins: [3]f32 = undefined;
        var absmaxs: [3]f32 = undefined;
        for (0..3) |i| {
            absmins[i] = e.i.mins[i] + e.i.origin[i];
            absmaxs[i] = e.i.maxs[i] + e.i.origin[i];
        }
        c.AAS_UnlinkFromAreas(e.areas);
        e.areas = c.AAS_LinkEntityClientBBox(&absmins, &absmaxs, entnum, c.PRESENCE_NORMAL);
        c.AAS_UnlinkFromBSPLeaves(e.leaves);
        e.leaves = c.AAS_BSPLinkEntity(&absmins, &absmaxs, entnum, 0);
    }
    return c.BLERR_NOERROR;
}

export fn AAS_EntityInfo(entnum: c_int, info: *c.aas_entityinfo_t) void {
    if (w().initialized == 0) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntityInfo: aasworld not initialized\n"));
        info.* = std.mem.zeroes(c.aas_entityinfo_t);
        return;
    }
    if (outOfRange(entnum)) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntityInfo: entnum %d out of range\n"), entnum);
        info.* = std.mem.zeroes(c.aas_entityinfo_t);
        return;
    }
    info.* = ent(entnum).i;
}

export fn AAS_EntityOrigin(entnum: c_int, origin: [*c]f32) void {
    if (outOfRange(entnum)) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntityOrigin: entnum %d out of range\n"), entnum);
        origin[0] = 0;
        origin[1] = 0;
        origin[2] = 0;
        return;
    }
    copy(ent(entnum).i.origin, origin);
}

export fn AAS_EntityModelindex(entnum: c_int) c_int {
    if (outOfRange(entnum)) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntityModelindex: entnum %d out of range\n"), entnum);
        return 0;
    }
    return ent(entnum).i.modelindex;
}

export fn AAS_EntityType(entnum: c_int) c_int {
    if (w().initialized == 0) return 0;
    if (outOfRange(entnum)) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntityType: entnum %d out of range\n"), entnum);
        return 0;
    }
    return ent(entnum).i.type;
}

export fn AAS_EntityModelNum(entnum: c_int) c_int {
    if (w().initialized == 0) return 0;
    if (outOfRange(entnum)) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntityModelNum: entnum %d out of range\n"), entnum);
        return 0;
    }
    return ent(entnum).i.modelindex;
}

export fn AAS_OriginOfMoverWithModelNum(modelnum: c_int, origin: [*c]f32) c_int {
    var i: c_int = 0;
    while (i < w().maxentities) : (i += 1) {
        const e = ent(i);
        if (e.i.type == ET_MOVER and e.i.modelindex == modelnum) {
            copy(e.i.origin, origin);
            return c.qtrue;
        }
    }
    return c.qfalse;
}

export fn AAS_EntitySize(entnum: c_int, mins: [*c]f32, maxs: [*c]f32) void {
    if (w().initialized == 0) return;
    if (outOfRange(entnum)) {
        c.botimport.Print.?(c.PRT_FATAL, str("AAS_EntitySize: entnum %d out of range\n"), entnum);
        return;
    }
    const e = ent(entnum);
    copy(e.i.mins, mins);
    copy(e.i.maxs, maxs);
}

export fn AAS_EntityBSPData(entnum: c_int, entdata: *c.bsp_entdata_t) void {
    const e = ent(entnum);
    copy(e.i.origin, &entdata.origin);
    copy(e.i.angles, &entdata.angles);
    for (0..3) |i| {
        entdata.absmins[i] = e.i.origin[i] + e.i.mins[i];
        entdata.absmaxs[i] = e.i.origin[i] + e.i.maxs[i];
    }
    entdata.solid = e.i.solid;
    entdata.modelnum = e.i.modelindex -% 1;
}

export fn AAS_ResetEntityLinks() void {
    var i: c_int = 0;
    while (i < w().maxentities) : (i += 1) {
        ent(i).areas = null;
        ent(i).leaves = null;
    }
}

export fn AAS_InvalidateEntities() void {
    var i: c_int = 0;
    while (i < w().maxentities) : (i += 1) {
        ent(i).i.valid = c.qfalse;
        ent(i).i.number = i;
    }
}

export fn AAS_UnlinkInvalidEntities() void {
    var i: c_int = 0;
    while (i < w().maxentities) : (i += 1) {
        const e = ent(i);
        if (e.i.valid != 0) continue;
        c.AAS_UnlinkFromAreas(e.areas);
        e.areas = null;
        c.AAS_UnlinkFromBSPLeaves(e.leaves);
        e.leaves = null;
    }
}

export fn AAS_NearestEntity(origin: [*c]f32, modelindex: c_int) c_int {
    var bestentnum: c_int = 0;
    var bestdist: f32 = 99999;
    var i: c_int = 0;
    while (i < w().maxentities) : (i += 1) {
        const e = ent(i);
        if (e.i.modelindex != modelindex) continue;
        var dir: [3]f32 = undefined;
        for (0..3) |j| dir[j] = e.i.origin[j] - origin[j];
        if (iabs(toInt(dir[0])) < 40 and iabs(toInt(dir[1])) < 40) {
            const sum = dir[0] * dir[0] + dir[1] * dir[1] + dir[2] * dir[2];
            const dist: f32 = cast(f32, @sqrt(@as(f64, sum)));
            if (dist < bestdist) {
                bestdist = dist;
                bestentnum = i;
            }
        }
    }
    return bestentnum;
}

export fn AAS_BestReachableEntityArea(entnum: c_int) c_int {
    return c.AAS_BestReachableLinkArea(ent(entnum).areas);
}

export fn AAS_NextEntity(entnum_in: c_int) c_int {
    if (w().loaded == 0) return 0;
    var entnum = if (entnum_in < 0) -1 else entnum_in;
    while (true) {
        entnum +%= 1;
        if (w().maxentities <= entnum) return 0;
        if (ent(entnum).i.valid != 0) return entnum;
    }
}
