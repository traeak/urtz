//! Where the entities are, in Zig (port of code/server/sv_world.c).  The
//! world is divided evenly into a tree of sectors; each entity hangs on the
//! smallest that holds it (SV_LinkEntity), so that finding those in a box
//! (SV_AreaEntities), moving a box through the world (SV_Trace) and asking
//! what is at a point look at few.  Linking also notes the areas and
//! clusters an entity is in, which decide who is sent it (snapshot.zig).
//!
//! The same as the C, which src/server/server_test.zig compares against,
//! with these fixed the same way:
//!  - A trace past an entity that isn't one (-1) read the memory in front of
//!    the game's entities for its owner.  It has none.
//!  - A list with room for fewer than no entities was written past.
//!  - A box that isn't a number was left to the processor.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const toInt = @import("num.zig").toInt;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;

const none = c.ENTITYNUM_NONE;

const Sector = struct {
    /// null: not divided further
    axis: ?u1 = null,
    dist: f32 = 0,
    /// above and below dist
    children: [2]*Sector = undefined,
    entities: [*c]c.svEntity_t = null,
};

const depth_max = 4;
var sectors: [64]Sector = @splat(.{});
var num_sectors: usize = 0;

/// SV_ClipHandleForEntity: its model in the map, or a box or capsule of its
/// size, until the next one
export fn SV_ClipHandleForEntity(ent: *const c.sharedEntity_t) c.clipHandle_t {
    if (ent.r.bmodel != 0) return c.CM_InlineModel(ent.s.modelindex);
    return c.CM_TempBoxModel(&ent.r.mins, &ent.r.maxs, @intFromBool(ent.r.svFlags & c.SVF_CAPSULE != 0));
}

/// Boxes don't rotate.
fn anglesOf(ent: *const c.sharedEntity_t) [*c]const f32 {
    return if (ent.r.bmodel != 0) &ent.r.currentAngles else &c.vec3_origin;
}

/// SV_SectorList_f
export fn SV_SectorList_f() void {
    for (&sectors, 0..) |*sector, i| {
        var count: c_int = 0;
        var ent = sector.entities;
        while (ent != null) : (ent = ent.*.nextEntityInWorldSector) count += 1;
        Com_Printf("sector %i: %i entities\n", cast(c_int, i), count);
    }
}

/// SV_CreateworldSector
fn createSector(depth: u32, mins: [3]f32, maxs: [3]f32) *Sector {
    const sector = &sectors[num_sectors];
    num_sectors += 1;
    if (depth == depth_max) return sector;

    const axis: u1 = if (maxs[1] - mins[1] < maxs[0] - mins[0]) 0 else 1;
    const dist: f32 = cast(f32, 0.5 * @as(f64, maxs[axis] + mins[axis]));
    sector.axis = axis;
    sector.dist = dist;
    var above = mins;
    var below = maxs;
    above[axis] = dist;
    below[axis] = dist;
    sector.children[0] = createSector(depth + 1, above, maxs);
    sector.children[1] = createSector(depth + 1, mins, below);
    return sector;
}

/// SV_ClearWorld: for a new map
export fn SV_ClearWorld() void {
    sectors = @splat(.{});
    num_sectors = 0;
    var mins: [3]f32 = undefined;
    var maxs: [3]f32 = undefined;
    c.CM_ModelBounds(c.CM_InlineModel(0), &mins, &maxs);
    _ = createSector(0, mins, maxs);
}

/// SV_UnlinkEntity
export fn SV_UnlinkEntity(g_ent: *c.sharedEntity_t) void {
    const ent = c.SV_SvEntityForGentity(g_ent);
    g_ent.r.linked = c.qfalse;
    if (ent.*.worldSector == null) return; // not linked in anywhere
    const sector: *Sector = @ptrCast(@alignCast(ent.*.worldSector));
    ent.*.worldSector = null;

    var link: *[*c]c.svEntity_t = &sector.entities;
    while (link.* != null) : (link = &link.*.*.nextEntityInWorldSector) {
        if (link.* == ent) {
            link.* = ent.*.nextEntityInWorldSector;
            return;
        }
    }
    Com_Printf("WARNING: SV_UnlinkEntity: not found in world sector\n");
}

/// The entity's size, packed into its state for the client's prediction.
fn solidOf(r: *const c.entityShared_t) c_int {
    if (r.bmodel != 0) return c.SOLID_BMODEL; // no box has this value
    if (r.contents & (c.CONTENTS_SOLID | c.CONTENTS_BODY) == 0) return 0;
    // x and y are taken to be equal and symmetric; z isn't, and its top can
    // be negative
    const side = toInt(c.Com_Clamp(1, 255, r.maxs[0]));
    const down = toInt(c.Com_Clamp(1, 255, -r.mins[2]));
    const up = toInt(c.Com_Clamp(1, 255, r.maxs[2] + 32));
    return up << 16 | down << 8 | side;
}

/// SV_LinkEntity: after it has moved or changed size
export fn SV_LinkEntity(g_ent: *c.sharedEntity_t) void {
    const ent: *c.svEntity_t = c.SV_SvEntityForGentity(g_ent);
    if (ent.worldSector != null) SV_UnlinkEntity(g_ent);

    const r = &g_ent.r;
    g_ent.s.solid = solidOf(r);

    const origin = r.currentOrigin;
    const angles = r.currentAngles;
    if (r.bmodel != 0 and (angles[0] != 0 or angles[1] != 0 or angles[2] != 0)) {
        // large enough however it's turned
        const radius = c.RadiusFromBounds(&r.mins, &r.maxs);
        for (0..3) |i| {
            r.absmin[i] = origin[i] - radius;
            r.absmax[i] = origin[i] + radius;
        }
    } else for (0..3) |i| {
        r.absmin[i] = origin[i] + r.mins[i];
        r.absmax[i] = origin[i] + r.maxs[i];
    }
    // movement stops a little before an edge, so boxes that don't quite
    // touch have to be checked too
    for (0..3) |i| {
        r.absmin[i] -= 1;
        r.absmax[i] += 1;
    }

    ent.numClusters = 0;
    ent.lastCluster = 0;
    ent.areanum = -1;
    ent.areanum2 = -1;

    var buffer: [128]c_int = undefined;
    var last_leaf: c_int = undefined;
    const count = c.CM_BoxLeafnums(&r.absmin, &r.absmax, &buffer, buffer.len, &last_leaf);
    if (count == 0) return; // outside the map: not linked
    const leafs = buffer[0..cast(usize, count)];

    for (leafs) |leaf| {
        const area = c.CM_LeafArea(leaf);
        if (area == -1) continue;
        // doors may be in two areas, nothing should be in more
        if (ent.areanum == -1 or ent.areanum == area) {
            ent.areanum = area;
            continue;
        }
        if (ent.areanum2 != -1 and ent.areanum2 != area and c.sv.state == c.SS_LOADING) {
            Com_DPrintf("Object %i touching 3 areas at %f %f %f\n", g_ent.s.number, @as(f64, r.absmin[0]), @as(f64, r.absmin[1]), @as(f64, r.absmin[2]));
        }
        ent.areanum2 = area;
    }

    // as many clusters as there is room for, and the last one
    for (leafs) |leaf| {
        const cluster = c.CM_LeafCluster(leaf);
        if (cluster == -1) continue;
        ent.clusternums[cast(usize, ent.numClusters)] = cluster;
        ent.numClusters += 1;
        if (ent.numClusters == c.MAX_ENT_CLUSTERS) {
            ent.lastCluster = c.CM_LeafCluster(last_leaf);
            break;
        }
    }

    r.linkcount +%= 1;

    // the smallest sector that holds it
    var sector = &sectors[0];
    while (sector.axis) |axis| {
        if (sector.dist < r.absmin[axis]) {
            sector = sector.children[0];
        } else if (r.absmax[axis] < sector.dist) {
            sector = sector.children[1];
        } else break;
    }
    ent.worldSector = @ptrCast(sector);
    ent.nextEntityInWorldSector = sector.entities;
    sector.entities = ent;
    r.linked = c.qtrue;
}

const Area = struct {
    mins: [*c]const f32,
    maxs: [*c]const f32,
    list: [*c]c_int,
    count: c_int = 0,
    /// the game's, one every `size` bytes (SV_GentityNum)
    entities: usize,
    size: usize,
    maxcount: c_int,

    /// SV_AreaEntities_r
    fn search(area: *Area, sector: *const Sector) void {
        var check = sector.entities;
        while (check != null) : (check = check.*.nextEntityInWorldSector) {
            const num = cast(usize, check - @as([*c]c.svEntity_t, &c.sv.svEntities));
            const ent: *align(4) const c.sharedEntity_t = @ptrFromInt(area.entities + num * area.size);
            const r = &ent.r;
            // (all at once: which of them is apart can't be foretold)
            var apart = false;
            for (0..3) |i| apart = apart or area.maxs[i] < r.absmin[i] or r.absmax[i] < area.mins[i];
            if (apart) continue;
            if (area.maxcount <= area.count) {
                Com_Printf("SV_AreaEntities: MAXCOUNT\n");
                return;
            }
            area.list[cast(usize, area.count)] = cast(c_int, num);
            area.count += 1;
        }
        const axis = sector.axis orelse return;
        if (sector.dist < area.maxs[axis]) area.search(sector.children[0]);
        if (area.mins[axis] < sector.dist) area.search(sector.children[1]);
    }
};

/// SV_AreaEntities: the entities whose boxes touch this one (a map model
/// itself may not)
export fn SV_AreaEntities(mins: [*c]const f32, maxs: [*c]const f32, list: [*c]c_int, maxcount: c_int) c_int {
    var area: Area = .{ .mins = mins, .maxs = maxs, .list = list, .maxcount = maxcount, .entities = @intFromPtr(c.sv.gentities), .size = cast(usize, c.sv.gentitySize) };
    area.search(&sectors[0]);
    return area.count;
}

/// SV_ClipToEntity: a move against one entity
export fn SV_ClipToEntity(trace: *c.trace_t, start: [*c]const f32, mins: [*c]f32, maxs: [*c]f32, end: [*c]const f32, entity_num: c_int, contentmask: c_int, capsule: c_int) void {
    const touch: *c.sharedEntity_t = c.SV_GentityNum(entity_num);
    trace.* = std.mem.zeroes(c.trace_t);
    if (contentmask & touch.r.contents == 0) {
        trace.fraction = 1;
        return;
    }
    const handle = SV_ClipHandleForEntity(touch);
    c.CM_TransformedBoxTrace(trace, start, end, mins, maxs, handle, contentmask, &touch.r.currentOrigin, anglesOf(touch), capsule);
    if (trace.fraction < 1) trace.entityNum = touch.s.number;
}

/// SV_Trace: moves a box from start to end, through the world and the
/// entities but for pass_num, what it owns and what its owner owns
export fn SV_Trace(results: *c.trace_t, start: [*c]const f32, mins_or_null: [*c]f32, maxs_or_null: [*c]f32, end: [*c]const f32, pass_num: c_int, contentmask: c_int, capsule: c_int) void {
    const mins: [*c]f32 = if (mins_or_null != null) mins_or_null else &c.vec3_origin;
    const maxs: [*c]f32 = if (maxs_or_null != null) maxs_or_null else &c.vec3_origin;

    var best = std.mem.zeroes(c.trace_t);
    c.CM_BoxTrace(&best, start, end, mins, maxs, 0, contentmask, capsule);
    best.entityNum = if (best.fraction != 1) c.ENTITYNUM_WORLD else none;
    // last: the game may hand over the same memory for start or end
    defer results.* = best;
    if (best.fraction == 0) return; // blocked immediately by the world

    // the whole move's box
    var boxmins: [3]f32 = undefined;
    var boxmaxs: [3]f32 = undefined;
    for (0..3) |i| {
        const forward = start[i] < end[i];
        boxmins[i] = (if (forward) start[i] else end[i]) + mins[i] - 1;
        boxmaxs[i] = (if (forward) end[i] else start[i]) + maxs[i] + 1;
    }

    var buffer: [c.MAX_GENTITIES]c_int = undefined;
    const count = SV_AreaEntities(&boxmins, &boxmaxs, &buffer, buffer.len);
    // (-1 for no owner, which isn't no entity)
    var pass_owner: c_int = -1;
    if (0 <= pass_num and pass_num < none) {
        const owner = c.SV_GentityNum(pass_num).*.r.ownerNum;
        if (owner != none) pass_owner = owner;
    }

    for (buffer[0..cast(usize, count)]) |num| {
        if (best.allsolid != 0) return;
        const touch: *c.sharedEntity_t = c.SV_GentityNum(num);
        if (pass_num != none) {
            if (num == pass_num) continue;
            if (touch.r.ownerNum == pass_num) continue; // its own missiles
            if (touch.r.ownerNum == pass_owner) continue; // its owner's other missiles
        }
        if (contentmask & touch.r.contents == 0) continue;

        const handle = SV_ClipHandleForEntity(touch);
        var trace: c.trace_t = undefined;
        c.CM_TransformedBoxTrace(&trace, start, end, mins, maxs, handle, contentmask, &touch.r.currentOrigin, anglesOf(touch), capsule);
        if (trace.allsolid != 0) {
            best.allsolid = c.qtrue;
        } else if (trace.startsolid != 0) {
            best.startsolid = c.qtrue;
        }
        if (trace.fraction < best.fraction) {
            // a startsolid from before stays
            trace.startsolid |= best.startsolid;
            trace.entityNum = touch.s.number;
            best = trace;
        }
    }
}

/// SV_PointContents: the world's and every entity's there, but for pass_num
export fn SV_PointContents(p: [*c]const f32, pass_num: c_int) c_int {
    var contents = c.CM_PointContents(p, 0);
    var buffer: [c.MAX_GENTITIES]c_int = undefined;
    const count = SV_AreaEntities(p, p, &buffer, buffer.len);
    for (buffer[0..cast(usize, count)]) |num| {
        if (num == pass_num) continue;
        const hit: *c.sharedEntity_t = c.SV_GentityNum(num);
        const handle = SV_ClipHandleForEntity(hit);
        contents |= c.CM_TransformedPointContents(p, handle, &hit.r.currentOrigin, anglesOf(hit));
    }
    return contents;
}

/// for the test: which sector an entity hangs on
pub fn sectorIndex(p: ?*const anyopaque) c_int {
    const at = @intFromPtr(p orelse return -1) - @intFromPtr(&sectors);
    return cast(c_int, at / @sizeOf(Sector));
}
