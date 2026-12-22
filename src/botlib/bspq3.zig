//! The bot library's view of the BSP (be_aas_bspq3.c): the engine's traces,
//! contents, entity collisions, PVS and models passed on, and the map's
//! entities parsed from the BSP's entity string into key/value pairs for
//! the reachability and goal code to look up.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

extern fn sscanf(s: [*c]const u8, fmt: [*c]const u8, ...) c_int;
extern fn atof(s: [*c]const u8) f64;
extern fn atoi(s: [*c]const u8) c_int;

const MAX_BSPENTITIES = 2048;

const Epair = extern struct {
    key: [*c]u8,
    value: [*c]u8,
    next: ?*Epair,
};

const Bsp = struct {
    loaded: c_int = 0,
    entdatasize: c_int = 0,
    dentdata: ?[*]u8 = null,
    numentities: c_int = 0,
    entities: [MAX_BSPENTITIES]?*Epair = @splat(null),
};

var bspworld: Bsp = .{};

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

export fn AAS_Trace(start: [*c]f32, mins: [*c]f32, maxs: [*c]f32, end: [*c]f32, passent: c_int, contentmask: c_int) c.bsp_trace_t {
    var bsptrace: c.bsp_trace_t = undefined;
    c.botimport.Trace.?(&bsptrace, start, mins, maxs, end, passent, contentmask);
    return bsptrace;
}

export fn AAS_PointContents(point: [*c]f32) c_int {
    return c.botimport.PointContents.?(point);
}

export fn AAS_EntityCollision(entnum: c_int, start: [*c]f32, boxmins: [*c]f32, boxmaxs: [*c]f32, end: [*c]f32, contentmask: c_int, trace: *c.bsp_trace_t) c.qboolean {
    var enttrace: c.bsp_trace_t = undefined;
    c.botimport.EntityTrace.?(&enttrace, start, boxmins, boxmaxs, end, entnum, contentmask);
    if (enttrace.fraction < trace.fraction) {
        trace.* = enttrace;
        return c.qtrue;
    }
    return c.qfalse;
}

export fn AAS_inPVS(p1: [*c]f32, p2: [*c]f32) c.qboolean {
    return @bitCast(c.botimport.inPVS.?(p1, p2));
}

export fn AAS_inPHS(p1: [*c]f32, p2: [*c]f32) c.qboolean {
    _ = p1;
    _ = p2;
    return c.qtrue;
}

export fn AAS_BSPModelMinsMaxsOrigin(modelnum: c_int, angles: [*c]f32, mins: [*c]f32, maxs: [*c]f32, origin: [*c]f32) void {
    c.botimport.BSPModelMinsMaxsOrigin.?(modelnum, angles, mins, maxs, origin);
}

export fn AAS_UnlinkFromBSPLeaves(leaves: ?*c.bsp_link_t) void {
    _ = leaves;
}

export fn AAS_BSPLinkEntity(absmins: [*c]f32, absmaxs: [*c]f32, entnum: c_int, modelnum: c_int) ?*c.bsp_link_t {
    _ = absmins;
    _ = absmaxs;
    _ = entnum;
    _ = modelnum;
    return null;
}

export fn AAS_BoxEntities(absmins: [*c]f32, absmaxs: [*c]f32, list: [*c]c_int, maxcount: c_int) c_int {
    _ = absmins;
    _ = absmaxs;
    _ = list;
    _ = maxcount;
    return 0;
}

export fn AAS_NextBSPEntity(ent: c_int) c_int {
    const next = ent +% 1;
    if (1 <= next and next < bspworld.numentities) return next;
    return 0;
}

export fn AAS_BSPEntityInRange(ent: c_int) c_int {
    if (ent <= 0 or bspworld.numentities <= ent) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("bsp entity out of range\n"));
        return c.qfalse;
    }
    return c.qtrue;
}

export fn AAS_ValueForBSPEpairKey(ent: c_int, key: [*c]const u8, value: [*c]u8, size: c_int) c_int {
    value[0] = 0;
    if (AAS_BSPEntityInRange(ent) == 0) return c.qfalse;
    var epair = bspworld.entities[cast(usize, ent)];
    while (epair) |e| : (epair = e.next) {
        if (!std.mem.eql(u8, std.mem.span(e.key), std.mem.span(key))) continue;
        if (size <= 0) return c.qtrue;
        // strncpy to size - 1 (the rest zeros), then the end
        const room: usize = cast(usize, size - 1);
        const v = std.mem.span(e.value);
        const n = @min(v.len, room);
        @memcpy(value[0..n], v[0..n]);
        @memset(value[n..room], 0);
        value[room] = 0;
        return c.qtrue;
    }
    return c.qfalse;
}

export fn AAS_VectorForBSPEpairKey(ent: c_int, key: [*c]const u8, v: [*c]f32) c_int {
    var buf: [c.MAX_EPAIRKEY]u8 = undefined;
    v[0] = 0;
    v[1] = 0;
    v[2] = 0;
    if (AAS_ValueForBSPEpairKey(ent, key, &buf, c.MAX_EPAIRKEY) == 0) return c.qfalse;
    var v1: f64 = 0;
    var v2: f64 = 0;
    var v3: f64 = 0;
    _ = sscanf(&buf, "%lf %lf %lf", &v1, &v2, &v3);
    v[0] = cast(f32, v1);
    v[1] = cast(f32, v2);
    v[2] = cast(f32, v3);
    return c.qtrue;
}

export fn AAS_FloatForBSPEpairKey(ent: c_int, key: [*c]const u8, value: *f32) c_int {
    var buf: [c.MAX_EPAIRKEY]u8 = undefined;
    value.* = 0;
    if (AAS_ValueForBSPEpairKey(ent, key, &buf, c.MAX_EPAIRKEY) == 0) return c.qfalse;
    value.* = cast(f32, atof(&buf));
    return c.qtrue;
}

export fn AAS_IntForBSPEpairKey(ent: c_int, key: [*c]const u8, value: *c_int) c_int {
    var buf: [c.MAX_EPAIRKEY]u8 = undefined;
    value.* = 0;
    if (AAS_ValueForBSPEpairKey(ent, key, &buf, c.MAX_EPAIRKEY) == 0) return c.qfalse;
    value.* = atoi(&buf);
    return c.qtrue;
}

export fn AAS_FreeBSPEntities() void {
    var i: c_int = 1;
    while (i < bspworld.numentities) : (i += 1) {
        var epair = bspworld.entities[cast(usize, i)];
        while (epair) |e| {
            epair = e.next;
            if (e.key != null) c.FreeMemory(e.key);
            if (e.value != null) c.FreeMemory(e.value);
            c.FreeMemory(e);
        }
    }
    bspworld.numentities = 0;
}

/// A copy of the token's text (its quotes taken off) in hunk memory
fn tokenCopy(token: *c.token_t) [*c]u8 {
    c.StripDoubleQuotes(&token.string);
    const s = std.mem.sliceTo(&token.string, 0);
    const copy: [*]u8 = @ptrCast(c.GetHunkMemory(cast(c_ulong, s.len + 1)));
    @memcpy(copy[0..s.len], s);
    copy[s.len] = 0;
    return copy;
}

fn tokenIs(token: *const c.token_t, comptime s: []const u8) bool {
    return std.mem.eql(u8, std.mem.sliceTo(&token.string, 0), s);
}

fn parseFailed(script: *c.script_t) void {
    AAS_FreeBSPEntities();
    c.FreeScript(script);
}

export fn AAS_ParseBSPEntities() void {
    var token: c.token_t = undefined;
    const script: *c.script_t = c.LoadScriptMemory(@ptrCast(bspworld.dentdata), bspworld.entdatasize, str("entdata"));
    c.SetScriptFlags(script, c.SCFL_NOSTRINGWHITESPACES | c.SCFL_NOSTRINGESCAPECHARS);
    bspworld.numentities = 1;
    while (c.PS_ReadToken(script, &token) != 0) {
        if (!tokenIs(&token, "{")) {
            c.ScriptError(script, str("invalid %s\n"), @as([*c]u8, &token.string));
            return parseFailed(script);
        }
        if (MAX_BSPENTITIES <= bspworld.numentities) {
            c.botimport.Print.?(c.PRT_MESSAGE, str("too many entities in BSP file\n"));
            break;
        }
        const ent = &bspworld.entities[cast(usize, bspworld.numentities)];
        bspworld.numentities += 1;
        ent.* = null;
        while (c.PS_ReadToken(script, &token) != 0) {
            if (tokenIs(&token, "}")) break;
            const epair: *Epair = @ptrCast(@alignCast(c.GetClearedHunkMemory(@sizeOf(Epair))));
            epair.next = ent.*;
            ent.* = epair;
            if (token.type != c.TT_STRING) {
                c.ScriptError(script, str("invalid %s\n"), @as([*c]u8, &token.string));
                return parseFailed(script);
            }
            epair.key = tokenCopy(&token);
            if (c.PS_ExpectTokenType(script, c.TT_STRING, 0, &token) == 0) return parseFailed(script);
            epair.value = tokenCopy(&token);
        }
        if (!tokenIs(&token, "}")) {
            c.ScriptError(script, str("missing }\n"));
            return parseFailed(script);
        }
    }
    c.FreeScript(script);
}

export fn AAS_BSPTraceLight(start: [*c]f32, end: [*c]f32, endpos: [*c]f32, red: [*c]c_int, green: [*c]c_int, blue: [*c]c_int) c_int {
    _ = start;
    _ = end;
    _ = endpos;
    _ = red;
    _ = green;
    _ = blue;
    return 0;
}

export fn AAS_DumpBSPData() void {
    AAS_FreeBSPEntities();
    if (bspworld.dentdata) |d| c.FreeMemory(d);
    bspworld = .{};
}

export fn AAS_LoadBSPFile() c_int {
    AAS_DumpBSPData();
    const data = c.botimport.BSPEntityData.?();
    const len = std.mem.len(data) + 1;
    bspworld.entdatasize = cast(c_int, len);
    const d: [*]u8 = @ptrCast(c.GetClearedHunkMemory(cast(c_ulong, len)));
    @memcpy(d[0..len], c.botimport.BSPEntityData.?()[0..len]);
    bspworld.dentdata = d;
    AAS_ParseBSPEntities();
    bspworld.loaded = c.qtrue;
    return c.BLERR_NOERROR;
}
