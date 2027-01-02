//! The game's side of the server: Zig replacement for code/server/sv_game.c.
//! Loads the game VM (SV_InitGameProgs), restarts and ends it, and answers its
//! system calls (SV_GameSystemCalls): the engine calls it makes through the
//! server, the entities and clients it shares with it, and the bot library,
//! which it reaches through botlib_export's table (sv_bot.c fills it in).
//! The server's state (sv, svs) comes from code/server/server.h, translated by
//! build.zig.
//!
//! The same as the C, which src/server/game_test.zig compares against
//! (code/server/sv_game.c with these bugs fixed the same way):
//!  - SV_inPVS and SV_inPVSIgnorePortals read the byte before the visibility
//!    when the second point was in solid, which has no cluster (-1).  Such a
//!    point can't be seen.
//!  - BOTLIB_GET_SNAPSHOT_ENTITY, BOTLIB_GET_CONSOLE_MESSAGE and the BOTLIB_EA_*
//!    calls took any number from the game for a client's, read svs.clients or
//!    wrote the bot library's inputs with it.  It has to be a client's now.
//!  - A call to the bot library crashed the server when there was none.  It
//!    is an error now.
//!  - A map_restart that couldn't read the game's .qvm again called the emptied
//!    game to end it, which crashed the server.
//!
//! Known and not fixed (the same in both): a game passing 0 for a pointer that
//! is read or written here or where it is handed on crashes the server, as
//! VM_ArgBlock hands 0 back as NULL; and a buffer length below 1 where
//! Q_strncpyz copies is its ERR_FATAL.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const bans = @import("bans.zig");
const botaid = @import("botaid.zig");
const botroutes = @import("botroutes.zig");
const lagcap = @import("lagcap.zig");
const fairmode = @import("fairmode.zig");
const slots = @import("slots.zig");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn SV_SendServerCommand(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;
extern fn sscanf(s: [*c]const u8, fmt: [*:0]const u8, ...) c_int;
extern fn sin(x: f64) f64;
extern fn cos(x: f64) f64;
extern fn atan2(y: f64, x: f64) f64;
extern var bot_enable: c_int; // sv_bot.c

const ERR_DROP = c.ERR_DROP;
const use_auth = @hasDecl(c, "USE_AUTH");

/// the bot library (sv_bot.c); cgame and ui use its script parser
export var botlib_export: ?*c.botlib_export_t = null;

/// the game's bot inventory, int[MAX_ITEMS]: botlib's fuzzy weights index it
/// below MAX_WEIGHT_INVENTORY
const bot_inventory = 256;

// ---- a system call's arguments ----------------------------------------------
// As the client's (src/client/syscall.zig): the VM's pointers are checked
// against its memory (src/vm/args.zig).

const Args = [*c]isize;

fn int(a: Args, n: usize) c_int {
    return @truncate(a[n]);
}
fn uint(a: Args, n: usize) c_uint {
    return @bitCast(int(a, n));
}
fn long(a: Args, n: usize) c_long {
    return @truncate(a[n]);
}
fn ulong(a: Args, n: usize) c_ulong {
    return @bitCast(long(a, n));
}
/// VMF: a float's bits in the low half of the argument
fn flt(a: Args, n: usize) f32 {
    return @bitCast(int(a, n));
}
/// A VM pointer for C: UrT's QVMs pass unaligned ones, and C takes them.
fn ptr(comptime T: type, p: ?*anyopaque) [*c]T {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(p));
}
/// VMB: len bytes
fn block(a: Args, n: usize, len: isize) ?*anyopaque {
    return c.VM_ArgBlock(a[0], a[n], len);
}
fn chars(a: Args, n: usize, len: isize) [*c]u8 {
    return ptr(u8, block(a, n, len));
}
/// VMT: one T
fn typed(comptime T: type, a: Args, n: usize) [*c]T {
    return ptr(T, block(a, n, @sizeOf(T)));
}
/// VMV: a vec3_t
fn vec(a: Args, n: usize) [*c]f32 {
    return ptr(f32, block(a, n, @sizeOf(c.vec3_t)));
}
/// VMN: count Ts
fn array(comptime T: type, a: Args, n: usize, count: isize) [*c]T {
    return ptr(T, c.VM_ArgArray(a[0], a[n], count, @sizeOf(T)));
}
/// VMS: a string
fn str(a: Args, n: usize) [*c]u8 {
    return c.VM_ArgString(a[0], a[n]);
}
/// FloatAsInt: a float's bits as the call's result
fn floatAsInt(f: f32) isize {
    return @as(c_int, @bitCast(f));
}
/// A qboolean as the call's result, as C converts it
fn ret(v: c.qboolean) isize {
    return if (@bitSizeOf(isize) == 32) @bitCast(v) else v;
}

// ---- entities and clients -----------------------------------------------------
// The game allocates its entities and clients with private data after the part
// it shares, so they are found by the sizes it gave (G_LOCATE_GAME_DATA).

fn nth(base: usize, size: c_int, num: c_int) usize {
    return base +% @as(usize, @bitCast(@as(isize, size *% num)));
}

/// SV_NumForGentity
export fn SV_NumForGentity(ent: *c.sharedEntity_t) c_int {
    const off: isize = @bitCast(@intFromPtr(ent) -% @intFromPtr(c.sv.gentities));
    return @truncate(@divTrunc(off, c.sv.gentitySize));
}

/// SV_GentityNum
export fn SV_GentityNum(num: c_int) [*c]c.sharedEntity_t {
    @setRuntimeSafety(false);
    return @ptrFromInt(nth(@intFromPtr(c.sv.gentities), c.sv.gentitySize, num));
}

/// SV_GameClientNum
export fn SV_GameClientNum(num: c_int) [*c]c.playerState_t {
    @setRuntimeSafety(false);
    return @ptrFromInt(nth(@intFromPtr(c.sv.gameClients), c.sv.gameClientSize, num));
}

/// SV_SvEntityForGentity: what the server keeps about an entity
export fn SV_SvEntityForGentity(ent: [*c]c.sharedEntity_t) *c.svEntity_t {
    if (ent == null or ent.*.s.number < 0 or c.MAX_GENTITIES <= ent.*.s.number) Com_Error(ERR_DROP, "SV_SvEntityForGentity: bad gEnt");
    return &c.sv.svEntities[cast(usize, ent.*.s.number)];
}

/// SV_GEntityForSvEntity
export fn SV_GEntityForSvEntity(sv_ent: *c.svEntity_t) [*c]c.sharedEntity_t {
    return SV_GentityNum(cast(c_int, (@intFromPtr(sv_ent) - @intFromPtr(&c.sv.svEntities)) / @sizeOf(c.svEntity_t)));
}

/// A client by the number the game gave, or null
fn clientNum(num: c_int) ?*c.client_t {
    return slots.get(num);
}

fn slotOf(client: *const c.client_t) c_int {
    return cast(c_int, (@intFromPtr(client) - @intFromPtr(c.svs.clients)) / @sizeOf(c.client_t));
}

// ---- what the game asks of the server --------------------------------------------

/// "ccprint %i name %i", which tells everyone who became or stopped being a
/// team's captain: the server keeps it too.
fn noteCaptain(text: [*c]const u8) void {
    var cmd: [c.MAX_NAME_LENGTH]u8 = undefined;
    var name: [c.MAX_NAME_LENGTH]u8 = undefined;
    var what: c_int = undefined;
    var other: c_int = undefined;
    if (sscanf(text, "%31s %i %31s %i", &cmd, &what, &name, &other) != 4) return;
    if (c.Q_stricmp("ccprint", &cmd) != 0 or (what != c.MATCH_CAP and what != c.MATCH_UNCAP)) return;
    const captain: *c.client_t = c.SV_GetPlayerByParam(&name) orelse return;
    // nobody else in the team is it
    for (slots.all(), 0..) |*cl, i| {
        if (cl.state != c.CS_ACTIVE) continue;
        if (c.SV_GetClientTeam(slotOf(captain)) != c.SV_GetClientTeam(cast(c_int, i))) continue;
        cl.captain = c.qfalse;
    }
    if (what == c.MATCH_CAP) captain.captain = c.qtrue;
}

/// "scoress", a player's row of the scores: whether they are ready, and their
/// auth name
fn noteScore(text: [*c]const u8) void {
    var cmd: [c.MAX_NAME_LENGTH]u8 = undefined;
    var auth: [c.MAX_NAME_LENGTH]u8 = undefined;
    var v: [10]c_int = undefined;
    if (sscanf(text, "%31s %i %i %i %i %i %i %i %i %i %i %31s", &cmd, &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6], &v[7], &v[8], &v[9], &auth) != 12) return;
    if (c.Q_stricmp("scoress", &cmd) != 0) return;
    const cl = clientNum(v[0]) orelse return;
    cl.ready = @bitCast(v[6]);
    if (use_auth) {
        if (c.Q_stricmp("---", &auth) != 0 and c.Q_stricmp(&cl.auth, &auth) != 0) c.Q_strncpyz(&cl.auth, &auth, c.MAX_NAME_LENGTH);
    }
}

/// SV_GameSendServerCommand: to one client, or to all (-1)
fn sendServerCommand(num: c_int, text: [*c]const u8) void {
    if (num == -1) {
        noteCaptain(text);
        SV_SendServerCommand(null, "%s", text);
        return;
    }
    const cl = clientNum(num) orelse return;
    noteScore(text);
    SV_SendServerCommand(cl, "%s", text);
}

/// SV_SetBrushModel: an entity with a model of the map's, "*n", and its bounds
fn setBrushModel(ent: [*c]c.sharedEntity_t, name: [*c]const u8) void {
    if (name == null) Com_Error(ERR_DROP, "SV_SetBrushModel: NULL");
    if (name[0] != '*') Com_Error(ERR_DROP, "SV_SetBrushModel: %s isn't a brush model", name);
    ent.*.s.modelindex = c.atoi(name + 1);

    const h = c.CM_InlineModel(ent.*.s.modelindex);
    var mins: c.vec3_t = undefined;
    var maxs: c.vec3_t = undefined;
    c.CM_ModelBounds(h, &mins, &maxs);
    ent.*.r.mins = mins;
    ent.*.r.maxs = maxs;
    ent.*.r.bmodel = c.qtrue;
    ent.*.r.contents = -1; // we don't know exactly what is in the brushes
    c.SV_LinkEntity(ent);
}

/// Whether a cluster's bit is set in another's visibility.  (A point in solid
/// has no cluster, -1: it can't be seen from anywhere.)
fn visible(mask: [*c]const u8, cluster: c_int) bool {
    if (mask == null) return true;
    if (cluster < 0) return false;
    const n: usize = cast(usize, cluster);
    return mask[n >> 3] & @as(u8, 1) << @intCast(n & 7) != 0;
}

/// SV_inPVS: whether p2 can be seen from p1, closed doors blocking sight
export fn SV_inPVS(p1: [*c]const f32, p2: [*c]const f32) c.qboolean {
    const leaf1 = c.CM_PointLeafnum(p1);
    const cluster1 = c.CM_LeafCluster(leaf1);
    const area1 = c.CM_LeafArea(leaf1);
    const mask = c.CM_ClusterPVS(cluster1);

    const leaf2 = c.CM_PointLeafnum(p2);
    const cluster2 = c.CM_LeafCluster(leaf2);
    const area2 = c.CM_LeafArea(leaf2);
    if (!visible(mask, cluster2)) return c.qfalse;
    return @intFromBool(c.CM_AreasConnected(area1, area2) != 0);
}

/// SV_inPVSIgnorePortals: the same, through closed doors
fn inPVSIgnorePortals(p1: [*c]const f32, p2: [*c]const f32) bool {
    const mask = c.CM_ClusterPVS(c.CM_LeafCluster(c.CM_PointLeafnum(p1)));
    return visible(mask, c.CM_LeafCluster(c.CM_PointLeafnum(p2)));
}

/// SV_AdjustAreaPortalState: a door between two areas opens or closes
fn adjustAreaPortalState(ent: [*c]c.sharedEntity_t, open: c.qboolean) void {
    const e = SV_SvEntityForGentity(ent);
    if (e.areanum2 == -1) return;
    c.CM_AdjustAreaPortalState(e.areanum, e.areanum2, open);
}

/// SV_EntityContact: whether a box touches an entity
fn entityContact(mins: [*c]f32, maxs: [*c]f32, ent: [*c]const c.sharedEntity_t, capsule: c_int) isize {
    var trace: c.trace_t = undefined;
    const ch = c.SV_ClipHandleForEntity(ent);
    c.CM_TransformedBoxTrace(&trace, &c.vec3_origin, &c.vec3_origin, mins, maxs, ch, -1, &ent.*.r.currentOrigin, &ent.*.r.currentAngles, capsule);
    return ret(trace.startsolid);
}

fn getServerinfo(buffer: [*c]u8, size: c_int) void {
    if (size < 1) Com_Error(ERR_DROP, "SV_GetServerinfo: bufferSize == %i", size);
    c.Q_strncpyz(buffer, c.Cvar_InfoString(c.CVAR_SERVERINFO), size);
}

/// G_LOCATE_GAME_DATA: where the entities and clients are.  The server reaches
/// any entity below MAX_GENTITIES, any client below MAX_CLIENTS.
fn locateGameData(a: Args) void {
    if (a[2] < 0 or c.MAX_GENTITIES < a[2] or a[3] < @sizeOf(c.sharedEntity_t) or a[5] < @sizeOf(c.playerState_t) or a[1] == 0 or a[4] == 0) {
        Com_Error(ERR_DROP, "G_LOCATE_GAME_DATA: bad entities (%d of %d bytes) or clients (%d bytes)", int(a, 2), int(a, 3), int(a, 5));
    }
    const ents = c.VM_ArgArray(a[0], a[1], c.MAX_GENTITIES, a[3]);
    const players = c.VM_ArgArray(a[0], a[4], c.MAX_CLIENTS, a[5]);
    c.sv.gentities = ptr(c.sharedEntity_t, ents);
    c.sv.gentitySize = int(a, 3);
    c.sv.num_entities = int(a, 2);
    c.sv.gameClients = ptr(c.playerState_t, players);
    c.sv.gameClientSize = int(a, 5);
}

fn getUsercmd(num: c_int, cmd: [*c]c.usercmd_t) void {
    const cl = clientNum(num) orelse Com_Error(ERR_DROP, "SV_GetUsercmd: bad clientNum:%i", num);
    cmd.* = cl.lastUsercmd;
}

/// G_GET_ENTITY_TOKEN: the next token of the map's entities; 0 at their end
fn getEntityToken(a: Args) isize {
    const s = c.COM_Parse(&c.sv.entityParsePoint);
    c.Q_strncpyz(chars(a, 1, a[2]), s, int(a, 2));
    return @intFromBool(c.sv.entityParsePoint != null or s[0] != 0);
}

/// SV_PC_SourceFileAndLine: it writes a name of unknown length: here, to be
/// copied out checked.
fn sourceFileAndLine(a: Args) isize {
    var name: [1024]u8 = undefined;
    var line: c_int = undefined;
    if (botlib_export.?.PC_SourceFileAndLine.?(int(a, 1), &name, &line) == 0) return 0;
    _ = c.strcpy(chars(a, 2, cast(isize, c.strlen(&name) + 1)), &name);
    typed(c_int, a, 3).* = line;
    return 1;
}

/// SV_CheckBotClient: the calls that take a client's number first and use it as
/// an index, in sv_bot.c and in the bot library
fn checkBotClient(a: Args) void {
    switch (a[0]) {
        c.BOTLIB_GET_SNAPSHOT_ENTITY, c.BOTLIB_GET_CONSOLE_MESSAGE, c.BOTLIB_USER_COMMAND, c.BOTLIB_EA_SAY...c.BOTLIB_EA_RESET_INPUT => {},
        else => return,
    }
    if (clientNum(int(a, 1)) == null) Com_Error(ERR_DROP, "Game system call %d: bad clientNum %d", int(a, 0), int(a, 1));
}

/// SV_CheckBotLibrary: the calls from BOTLIB_LIBVAR_SET on go to the bot
/// library, but for three that are the server's
fn checkBotLibrary(a: Args) void {
    if (botlib_export != null or a[0] < c.BOTLIB_LIBVAR_SET or c.G_NET_STRINGTOADR <= a[0]) return;
    if (a[0] == c.BOTLIB_GET_SNAPSHOT_ENTITY or a[0] == c.BOTLIB_GET_CONSOLE_MESSAGE or a[0] == c.BOTLIB_USER_COMMAND) return;
    Com_Error(ERR_DROP, "Game system call %d: no bot library", int(a, 0));
}

/// Sys_Milliseconds: a function, but on Windows a pointer to one, which
/// translate-c would define rather than refer to
const milliseconds = if (@import("builtin").os.tag == .windows) struct {
    extern var Sys_Milliseconds: ?*const fn () callconv(.c) c_int;
    fn get() c_int {
        return Sys_Milliseconds.?();
    }
}.get else c.Sys_Milliseconds;

// ---- the system calls ---------------------------------------------------------

/// In place of the game's own function (bans.zig)
fn expireBans(a: Args) void {
    if (!bans.due(c.sv.time)) return;
    var now = std.mem.zeroes(c.qtime_t);
    _ = c.Com_RealTime(&now);
    const list: [*]align(1) bans.Ban = @ptrCast(c.VM_ArgArray(a[0], bans.at, bans.count, @sizeOf(bans.Ban)) orelse return);
    bans.expire(list[0..bans.count], bans.minute(&now));
}

/// SV_GameSystemCalls: the game module is making a system call
export fn SV_GameSystemCalls(a: Args) callconv(.c) isize {
    lagcap.restore();
    checkBotClient(a);
    checkBotLibrary(a);
    switch (a[0]) {
        c.G_PRINT => Com_Printf("%s", str(a, 1)),
        c.G_ERROR => Com_Error(ERR_DROP, "%s", str(a, 1)),
        c.G_MILLISECONDS => return milliseconds(),
        c.G_CVAR_REGISTER => c.Cvar_Register(typed(c.vmCvar_t, a, 1), str(a, 2), str(a, 3), int(a, 4)),
        c.G_CVAR_UPDATE => c.Cvar_Update(typed(c.vmCvar_t, a, 1)),
        c.G_CVAR_SET => {
            // (two the server's operator keeps from the game)
            if (c.Q_stricmp(str(a, 1), "sv_fps") == 0 or c.Q_stricmp(str(a, 1), "g_failedvotetime") == 0) return 0;
            c.Cvar_Set(str(a, 1), str(a, 2));
        },
        c.G_CVAR_VARIABLE_INTEGER_VALUE => return c.Cvar_VariableIntegerValue(str(a, 1)),
        c.G_CVAR_VARIABLE_STRING_BUFFER => c.Cvar_VariableStringBuffer(str(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.G_ARGC => return c.Cmd_Argc(),
        c.G_ARGV => c.Cmd_ArgvBuffer(int(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.G_SEND_CONSOLE_COMMAND => c.Cbuf_ExecuteText(int(a, 1), str(a, 2)),

        c.G_FS_FOPEN_FILE => return c.FS_FOpenFileByMode(str(a, 1), typed(c.fileHandle_t, a, 2), uint(a, 3)),
        // (no file, nothing read: the game reads -1 bytes from a failed open)
        c.G_FS_READ => _ = c.FS_Read2(if (a[3] != 0) block(a, 1, a[2]) else null, int(a, 2), int(a, 3)),
        c.G_FS_WRITE => _ = c.FS_Write(if (a[3] != 0) block(a, 1, a[2]) else null, int(a, 2), int(a, 3)),
        c.G_FS_FCLOSE_FILE => c.FS_FCloseFile(int(a, 1)),
        c.G_FS_GETFILELIST => return c.FS_GetFileList(str(a, 1), str(a, 2), chars(a, 3, a[4]), int(a, 4)),
        c.G_FS_SEEK => return c.FS_Seek(int(a, 1), long(a, 2), int(a, 3)),

        c.G_LOCATE_GAME_DATA => locateGameData(a),
        c.G_DROP_CLIENT => {
            const reason = str(a, 2);
            if (clientNum(int(a, 1))) |cl| c.SV_DropClient(cl, reason);
        },
        c.G_SEND_SERVER_COMMAND => sendServerCommand(int(a, 1), str(a, 2)),
        c.G_LINKENTITY => c.SV_LinkEntity(typed(c.sharedEntity_t, a, 1)),
        c.G_UNLINKENTITY => {
            const ent = typed(c.sharedEntity_t, a, 1);
            c.SV_UnlinkEntity(ent);
            lagcap.unlinked(ent);
        },
        c.G_ENTITIES_IN_BOX => return c.SV_AreaEntities(vec(a, 1), vec(a, 2), array(c_int, a, 3, a[4]), int(a, 4)),
        c.G_ENTITY_CONTACT => return entityContact(vec(a, 1), vec(a, 2), typed(c.sharedEntity_t, a, 3), 0),
        c.G_ENTITY_CONTACTCAPSULE => return entityContact(vec(a, 1), vec(a, 2), typed(c.sharedEntity_t, a, 3), 1),
        c.G_TRACE => c.SV_Trace(typed(c.trace_t, a, 1), vec(a, 2), vec(a, 3), vec(a, 4), vec(a, 5), int(a, 6), int(a, 7), 0),
        c.G_TRACECAPSULE => c.SV_Trace(typed(c.trace_t, a, 1), vec(a, 2), vec(a, 3), vec(a, 4), vec(a, 5), int(a, 6), int(a, 7), 1),
        c.G_POINT_CONTENTS => return c.SV_PointContents(vec(a, 1), int(a, 2)),
        c.G_SET_BRUSH_MODEL => setBrushModel(typed(c.sharedEntity_t, a, 1), str(a, 2)),
        c.G_IN_PVS => return ret(SV_inPVS(vec(a, 1), vec(a, 2))),
        c.G_IN_PVS_IGNORE_PORTALS => return @intFromBool(inPVSIgnorePortals(vec(a, 1), vec(a, 2))),

        c.G_SET_CONFIGSTRING => c.SV_SetConfigstring(int(a, 1), str(a, 2)),
        c.G_GET_CONFIGSTRING => c.SV_GetConfigstring(int(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.G_SET_USERINFO => c.SV_SetUserinfo(int(a, 1), str(a, 2)),
        c.G_GET_USERINFO => c.SV_GetUserinfo(int(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.G_GET_SERVERINFO => getServerinfo(chars(a, 1, a[2]), int(a, 2)),
        c.G_ADJUST_AREA_PORTAL_STATE => adjustAreaPortalState(typed(c.sharedEntity_t, a, 1), uint(a, 2)),
        c.G_AREAS_CONNECTED => return ret(c.CM_AreasConnected(int(a, 1), int(a, 2))),

        c.G_BOT_ALLOCATE_CLIENT => return c.SV_BotAllocateClient(),
        c.G_BOT_FREE_CLIENT => c.SV_BotFreeClient(int(a, 1)),
        c.G_GET_USERCMD => getUsercmd(int(a, 1), typed(c.usercmd_t, a, 2)),
        c.G_GET_ENTITY_TOKEN => return getEntityToken(a),
        c.G_DEBUG_POLYGON_CREATE => return c.BotImport_DebugPolygonCreate(int(a, 1), int(a, 2), array(c.vec3_t, a, 3, a[2])),
        c.G_DEBUG_POLYGON_DELETE => c.BotImport_DebugPolygonDelete(int(a, 1)),
        c.G_REAL_TIME => return c.Com_RealTime(typed(c.qtime_t, a, 1)),
        c.G_SNAPVECTOR => c.Sys_SnapVector(vec(a, 1)),

        c.TRAP_MEMSET => _ = c.memset(block(a, 1, a[3]), int(a, 2), @bitCast(a[3])),
        c.TRAP_MEMCPY => _ = c.memcpy(block(a, 1, a[3]), block(a, 2, a[3]), @bitCast(a[3])),
        c.TRAP_STRNCPY => {
            _ = c.strncpy(chars(a, 1, a[3]), c.VM_ArgStringN(a[0], a[2], a[3]), @bitCast(a[3]));
            return a[1];
        },
        c.TRAP_SIN => return floatAsInt(cast(f32, sin(flt(a, 1)))),
        c.TRAP_COS => return floatAsInt(cast(f32, cos(flt(a, 1)))),
        c.TRAP_ATAN2 => return floatAsInt(cast(f32, atan2(flt(a, 1), flt(a, 2)))),
        c.TRAP_SQRT => return floatAsInt(@sqrt(flt(a, 1))),
        c.TRAP_FLOOR => return floatAsInt(@floor(flt(a, 1))),
        c.TRAP_CEIL => return floatAsInt(@ceil(flt(a, 1))),
        c.TRAP_MATRIXMULTIPLY => c.MatrixMultiply(ptr([3]f32, block(a, 1, 36)), ptr([3]f32, block(a, 2, 36)), ptr([3]f32, block(a, 3, 36))),
        c.TRAP_ANGLEVECTORS => c.AngleVectors(vec(a, 1), vec(a, 2), vec(a, 3), vec(a, 4)),
        c.TRAP_PERPENDICULARVECTOR => c.PerpendicularVector(vec(a, 1), vec(a, 2)),

        c.BOTLIB_SETUP => return c.SV_BotLibSetup(),
        c.BOTLIB_SHUTDOWN => return c.SV_BotLibShutdown(),
        c.BOTLIB_GET_SNAPSHOT_ENTITY => return c.SV_BotGetSnapshotEntity(int(a, 1), int(a, 2)),
        c.BOTLIB_GET_CONSOLE_MESSAGE => return c.SV_BotGetConsoleMessage(int(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.BOTLIB_USER_COMMAND => {
            const client = clientNum(int(a, 1)).?;
            if (botaid.helpsMoves()) {
                // (a copy: the game's own stays as it is)
                var cmd = typed(c.usercmd_t, a, 2).*;
                botaid.think(int(a, 1), &cmd);
                c.SV_ClientThink(client, &cmd);
            } else c.SV_ClientThink(client, typed(c.usercmd_t, a, 2));
        },

        else => {
            if (use_auth) switch (a[0]) {
                c.G_AUTH_DROP_CLIENT => {
                    const reason = str(a, 2);
                    const message = str(a, 3);
                    if (clientNum(int(a, 1))) |cl| c.SV_Auth_DropClient(cl, reason, message);
                    return 0;
                },
                c.G_NET_STRINGTOADR => return ret(c.NET_StringToAdr(str(a, 1), typed(c.netadr_t, a, 2))),
                c.G_NET_SENDPACKET => {
                    c.NET_VMSendPacket(a);
                    return 0;
                },
                else => {},
            };
            if (bans.is(a[0])) {
                expireBans(a);
                return 0;
            }
            return botlibCall(a);
        },
    }
    return 0;
}

/// The bot library's calls, handed on through its table.
fn botlibCall(a: Args) isize {
    const bl = botlib_export orelse Com_Error(ERR_DROP, "Bad game system trap: %ld", long(a, 0));
    switch (a[0]) {
        c.BOTLIB_LIBVAR_SET => return bl.BotLibVarSet.?(str(a, 1), str(a, 2)),
        c.BOTLIB_LIBVAR_GET => return bl.BotLibVarGet.?(str(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.BOTLIB_PC_ADD_GLOBAL_DEFINE => return bl.PC_AddGlobalDefine.?(str(a, 1)),
        c.BOTLIB_PC_LOAD_SOURCE => return bl.PC_LoadSourceHandle.?(str(a, 1)),
        c.BOTLIB_PC_FREE_SOURCE => return bl.PC_FreeSourceHandle.?(int(a, 1)),
        c.BOTLIB_PC_READ_TOKEN => return bl.PC_ReadTokenHandle.?(int(a, 1), typed(c.pc_token_t, a, 2)),
        c.BOTLIB_START_FRAME => return bl.BotLibStartFrame.?(flt(a, 1)),
        c.BOTLIB_LOAD_MAP => {
            botaid.forget();
            const map = str(a, 1);
            const routes = botroutes.forMap(map);
            const err = bl.BotLibLoadMap.?(routes);
            // one that isn't for this map, or broken
            return if (err != 0 and routes != map) bl.BotLibLoadMap.?(map) else err;
        },
        c.BOTLIB_UPDATENTITY => return bl.BotLibUpdateEntity.?(int(a, 1), typed(c.bot_entitystate_t, a, 2)),
        c.BOTLIB_TEST => return bl.Test.?(int(a, 1), str(a, 2), vec(a, 3), vec(a, 4)),
        c.BOTLIB_AAS_BBOX_AREAS => return bl.aas.AAS_BBoxAreas.?(vec(a, 1), vec(a, 2), array(c_int, a, 3, a[4]), int(a, 4)),
        c.BOTLIB_AAS_AREA_INFO => return bl.aas.AAS_AreaInfo.?(int(a, 1), typed(c.aas_areainfo_t, a, 2)),
        c.BOTLIB_AAS_ALTERNATIVE_ROUTE_GOAL => return bl.aas.AAS_AlternativeRouteGoals.?(vec(a, 1), int(a, 2), vec(a, 3), int(a, 4), int(a, 5), array(c.aas_altroutegoal_t, a, 6, a[7]), int(a, 7), int(a, 8)),
        c.BOTLIB_AAS_ENTITY_INFO => bl.aas.AAS_EntityInfo.?(int(a, 1), typed(c.aas_entityinfo_t, a, 2)),
        c.BOTLIB_AAS_INITIALIZED => return bl.aas.AAS_Initialized.?(),
        c.BOTLIB_AAS_PRESENCE_TYPE_BOUNDING_BOX => bl.aas.AAS_PresenceTypeBoundingBox.?(int(a, 1), vec(a, 2), vec(a, 3)),
        c.BOTLIB_AAS_TIME => return floatAsInt(bl.aas.AAS_Time.?()),
        c.BOTLIB_AAS_POINT_AREA_NUM => return bl.aas.AAS_PointAreaNum.?(vec(a, 1)),
        c.BOTLIB_AAS_POINT_REACHABILITY_AREA_INDEX => return bl.aas.AAS_PointReachabilityAreaIndex.?(vec(a, 1)),
        c.BOTLIB_AAS_TRACE_AREAS => return bl.aas.AAS_TraceAreas.?(vec(a, 1), vec(a, 2), array(c_int, a, 3, a[5]), array(c.vec3_t, a, 4, a[5]), int(a, 5)),
        c.BOTLIB_AAS_POINT_CONTENTS => return bl.aas.AAS_PointContents.?(vec(a, 1)),
        c.BOTLIB_AAS_NEXT_BSP_ENTITY => return bl.aas.AAS_NextBSPEntity.?(int(a, 1)),
        c.BOTLIB_AAS_VALUE_FOR_BSP_EPAIR_KEY => return bl.aas.AAS_ValueForBSPEpairKey.?(int(a, 1), str(a, 2), chars(a, 3, a[4]), int(a, 4)),
        c.BOTLIB_AAS_VECTOR_FOR_BSP_EPAIR_KEY => return bl.aas.AAS_VectorForBSPEpairKey.?(int(a, 1), str(a, 2), vec(a, 3)),
        c.BOTLIB_AAS_FLOAT_FOR_BSP_EPAIR_KEY => return bl.aas.AAS_FloatForBSPEpairKey.?(int(a, 1), str(a, 2), typed(f32, a, 3)),
        c.BOTLIB_AAS_INT_FOR_BSP_EPAIR_KEY => return bl.aas.AAS_IntForBSPEpairKey.?(int(a, 1), str(a, 2), typed(c_int, a, 3)),
        c.BOTLIB_AAS_AREA_REACHABILITY => return bl.aas.AAS_AreaReachability.?(int(a, 1)),
        c.BOTLIB_AAS_AREA_TRAVEL_TIME_TO_GOAL_AREA => return bl.aas.AAS_AreaTravelTimeToGoalArea.?(int(a, 1), vec(a, 2), int(a, 3), int(a, 4)),
        c.BOTLIB_AAS_ENABLE_ROUTING_AREA => {
            botaid.enabled(int(a, 1), int(a, 2));
            return bl.aas.AAS_EnableRoutingArea.?(int(a, 1), int(a, 2));
        },
        c.BOTLIB_AAS_PREDICT_ROUTE => return bl.aas.AAS_PredictRoute.?(typed(c.aas_predictroute_t, a, 1), int(a, 2), vec(a, 3), int(a, 4), int(a, 5), int(a, 6), int(a, 7), int(a, 8), int(a, 9), int(a, 10), int(a, 11)),
        c.BOTLIB_AAS_SWIMMING => return bl.aas.AAS_Swimming.?(vec(a, 1)),
        c.BOTLIB_AAS_PREDICT_CLIENT_MOVEMENT => return bl.aas.AAS_PredictClientMovement.?(typed(c.aas_clientmove_t, a, 1), int(a, 2), vec(a, 3), int(a, 4), int(a, 5), vec(a, 6), vec(a, 7), int(a, 8), int(a, 9), flt(a, 10), int(a, 11), int(a, 12), int(a, 13)),
        c.BOTLIB_EA_SAY => bl.ea.EA_Say.?(int(a, 1), str(a, 2)),
        c.BOTLIB_EA_SAY_TEAM => bl.ea.EA_SayTeam.?(int(a, 1), str(a, 2)),
        c.BOTLIB_EA_COMMAND => bl.ea.EA_Command.?(int(a, 1), str(a, 2)),
        c.BOTLIB_EA_ACTION => {
            bl.ea.EA_Action.?(int(a, 1), int(a, 2));
            return -1; // (not 0: the C's case breaks out of the switch)
        },
        c.BOTLIB_EA_GESTURE => bl.ea.EA_Gesture.?(int(a, 1)),
        c.BOTLIB_EA_TALK => bl.ea.EA_Talk.?(int(a, 1)),
        c.BOTLIB_EA_ATTACK => bl.ea.EA_Attack.?(int(a, 1)),
        c.BOTLIB_EA_USE => bl.ea.EA_Use.?(int(a, 1)),
        c.BOTLIB_EA_RESPAWN => bl.ea.EA_Respawn.?(int(a, 1)),
        c.BOTLIB_EA_CROUCH => bl.ea.EA_Crouch.?(int(a, 1)),
        c.BOTLIB_EA_MOVE_UP => bl.ea.EA_MoveUp.?(int(a, 1)),
        c.BOTLIB_EA_MOVE_DOWN => bl.ea.EA_MoveDown.?(int(a, 1)),
        c.BOTLIB_EA_MOVE_FORWARD => bl.ea.EA_MoveForward.?(int(a, 1)),
        c.BOTLIB_EA_MOVE_BACK => bl.ea.EA_MoveBack.?(int(a, 1)),
        c.BOTLIB_EA_MOVE_LEFT => bl.ea.EA_MoveLeft.?(int(a, 1)),
        c.BOTLIB_EA_MOVE_RIGHT => bl.ea.EA_MoveRight.?(int(a, 1)),
        c.BOTLIB_EA_SELECT_WEAPON => bl.ea.EA_SelectWeapon.?(int(a, 1), int(a, 2)),
        c.BOTLIB_EA_JUMP => bl.ea.EA_Jump.?(int(a, 1)),
        c.BOTLIB_EA_DELAYED_JUMP => bl.ea.EA_DelayedJump.?(int(a, 1)),
        c.BOTLIB_EA_MOVE => bl.ea.EA_Move.?(int(a, 1), vec(a, 2), flt(a, 3)),
        c.BOTLIB_EA_VIEW => bl.ea.EA_View.?(int(a, 1), vec(a, 2)),
        c.BOTLIB_EA_END_REGULAR => bl.ea.EA_EndRegular.?(int(a, 1), flt(a, 2)),
        c.BOTLIB_EA_GET_INPUT => bl.ea.EA_GetInput.?(int(a, 1), flt(a, 2), typed(c.bot_input_t, a, 3)),
        c.BOTLIB_EA_RESET_INPUT => bl.ea.EA_ResetInput.?(int(a, 1)),
        c.BOTLIB_AI_LOAD_CHARACTER => return bl.ai.BotLoadCharacter.?(str(a, 1), flt(a, 2)),
        c.BOTLIB_AI_FREE_CHARACTER => bl.ai.BotFreeCharacter.?(int(a, 1)),
        c.BOTLIB_AI_CHARACTERISTIC_FLOAT => return floatAsInt(bl.ai.Characteristic_Float.?(int(a, 1), int(a, 2))),
        c.BOTLIB_AI_CHARACTERISTIC_BFLOAT => return floatAsInt(bl.ai.Characteristic_BFloat.?(int(a, 1), int(a, 2), flt(a, 3), flt(a, 4))),
        c.BOTLIB_AI_CHARACTERISTIC_INTEGER => return bl.ai.Characteristic_Integer.?(int(a, 1), int(a, 2)),
        c.BOTLIB_AI_CHARACTERISTIC_BINTEGER => return bl.ai.Characteristic_BInteger.?(int(a, 1), int(a, 2), int(a, 3), int(a, 4)),
        c.BOTLIB_AI_CHARACTERISTIC_STRING => bl.ai.Characteristic_String.?(int(a, 1), int(a, 2), chars(a, 3, a[4]), int(a, 4)),
        c.BOTLIB_AI_ALLOC_CHAT_STATE => return bl.ai.BotAllocChatState.?(),
        c.BOTLIB_AI_FREE_CHAT_STATE => bl.ai.BotFreeChatState.?(int(a, 1)),
        c.BOTLIB_AI_QUEUE_CONSOLE_MESSAGE => bl.ai.BotQueueConsoleMessage.?(int(a, 1), int(a, 2), str(a, 3)),
        c.BOTLIB_AI_REMOVE_CONSOLE_MESSAGE => bl.ai.BotRemoveConsoleMessage.?(int(a, 1), int(a, 2)),
        c.BOTLIB_AI_NEXT_CONSOLE_MESSAGE => return bl.ai.BotNextConsoleMessage.?(int(a, 1), ptr(c.bot_consolemessage_t, block(a, 2, @offsetOf(c.bot_consolemessage_t, "prev")))),
        c.BOTLIB_AI_NUM_CONSOLE_MESSAGE => return bl.ai.BotNumConsoleMessages.?(int(a, 1)),
        c.BOTLIB_AI_INITIAL_CHAT => bl.ai.BotInitialChat.?(int(a, 1), str(a, 2), int(a, 3), str(a, 4), str(a, 5), str(a, 6), str(a, 7), str(a, 8), str(a, 9), str(a, 10), str(a, 11)),
        c.BOTLIB_AI_NUM_INITIAL_CHATS => return bl.ai.BotNumInitialChats.?(int(a, 1), str(a, 2)),
        c.BOTLIB_AI_REPLY_CHAT => return bl.ai.BotReplyChat.?(int(a, 1), str(a, 2), int(a, 3), int(a, 4), str(a, 5), str(a, 6), str(a, 7), str(a, 8), str(a, 9), str(a, 10), str(a, 11), str(a, 12)),
        c.BOTLIB_AI_CHAT_LENGTH => return bl.ai.BotChatLength.?(int(a, 1)),
        c.BOTLIB_AI_ENTER_CHAT => bl.ai.BotEnterChat.?(int(a, 1), int(a, 2), int(a, 3)),
        c.BOTLIB_AI_GET_CHAT_MESSAGE => bl.ai.BotGetChatMessage.?(int(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.BOTLIB_AI_STRING_CONTAINS => return bl.ai.StringContains.?(str(a, 1), str(a, 2), int(a, 3)),
        c.BOTLIB_AI_FIND_MATCH => return bl.ai.BotFindMatch.?(str(a, 1), typed(c.bot_match_t, a, 2), ulong(a, 3)),
        c.BOTLIB_AI_MATCH_VARIABLE => bl.ai.BotMatchVariable.?(typed(c.bot_match_t, a, 1), int(a, 2), chars(a, 3, a[4]), int(a, 4)),
        c.BOTLIB_AI_UNIFY_WHITE_SPACES => bl.ai.UnifyWhiteSpaces.?(str(a, 1)),
        c.BOTLIB_AI_REPLACE_SYNONYMS => bl.ai.BotReplaceSynonyms.?(str(a, 1), c.VM_ArgRoom(a[0], a[1]), ulong(a, 2)),
        c.BOTLIB_AI_LOAD_CHAT_FILE => return bl.ai.BotLoadChatFile.?(int(a, 1), str(a, 2), str(a, 3)),
        c.BOTLIB_AI_SET_CHAT_GENDER => bl.ai.BotSetChatGender.?(int(a, 1), int(a, 2)),
        c.BOTLIB_AI_SET_CHAT_NAME => bl.ai.BotSetChatName.?(int(a, 1), str(a, 2), int(a, 3)),
        c.BOTLIB_AI_RESET_GOAL_STATE => bl.ai.BotResetGoalState.?(int(a, 1)),
        c.BOTLIB_AI_RESET_AVOID_GOALS => bl.ai.BotResetAvoidGoals.?(int(a, 1)),
        c.BOTLIB_AI_REMOVE_FROM_AVOID_GOALS => bl.ai.BotRemoveFromAvoidGoals.?(int(a, 1), int(a, 2)),
        c.BOTLIB_AI_PUSH_GOAL => bl.ai.BotPushGoal.?(int(a, 1), typed(c.bot_goal_t, a, 2)),
        c.BOTLIB_AI_POP_GOAL => bl.ai.BotPopGoal.?(int(a, 1)),
        c.BOTLIB_AI_EMPTY_GOAL_STACK => bl.ai.BotEmptyGoalStack.?(int(a, 1)),
        c.BOTLIB_AI_DUMP_AVOID_GOALS => bl.ai.BotDumpAvoidGoals.?(int(a, 1)),
        c.BOTLIB_AI_DUMP_GOAL_STACK => bl.ai.BotDumpGoalStack.?(int(a, 1)),
        c.BOTLIB_AI_GOAL_NAME => bl.ai.BotGoalName.?(int(a, 1), chars(a, 2, a[3]), int(a, 3)),
        c.BOTLIB_AI_GET_TOP_GOAL => return bl.ai.BotGetTopGoal.?(int(a, 1), typed(c.bot_goal_t, a, 2)),
        c.BOTLIB_AI_GET_SECOND_GOAL => return bl.ai.BotGetSecondGoal.?(int(a, 1), typed(c.bot_goal_t, a, 2)),
        c.BOTLIB_AI_CHOOSE_LTG_ITEM => return bl.ai.BotChooseLTGItem.?(int(a, 1), vec(a, 2), array(c_int, a, 3, bot_inventory), int(a, 4)),
        c.BOTLIB_AI_CHOOSE_NBG_ITEM => {
            const from = vec(a, 2);
            const has = array(c_int, a, 3, bot_inventory);
            if (botaid.hurries(has)) return 0;
            return bl.ai.BotChooseNBGItem.?(int(a, 1), from, has, int(a, 4), typed(c.bot_goal_t, a, 5), flt(a, 6));
        },
        c.BOTLIB_AI_TOUCHING_GOAL => return bl.ai.BotTouchingGoal.?(vec(a, 1), typed(c.bot_goal_t, a, 2)),
        c.BOTLIB_AI_ITEM_GOAL_IN_VIS_BUT_NOT_VISIBLE => return bl.ai.BotItemGoalInVisButNotVisible.?(int(a, 1), vec(a, 2), vec(a, 3), typed(c.bot_goal_t, a, 4)),
        c.BOTLIB_AI_GET_LEVEL_ITEM_GOAL => return bl.ai.BotGetLevelItemGoal.?(int(a, 1), str(a, 2), typed(c.bot_goal_t, a, 3)),
        c.BOTLIB_AI_GET_NEXT_CAMP_SPOT_GOAL => return bl.ai.BotGetNextCampSpotGoal.?(int(a, 1), typed(c.bot_goal_t, a, 2)),
        c.BOTLIB_AI_GET_MAP_LOCATION_GOAL => return bl.ai.BotGetMapLocationGoal.?(str(a, 1), typed(c.bot_goal_t, a, 2)),
        c.BOTLIB_AI_AVOID_GOAL_TIME => return floatAsInt(bl.ai.BotAvoidGoalTime.?(int(a, 1), int(a, 2))),
        c.BOTLIB_AI_SET_AVOID_GOAL_TIME => bl.ai.BotSetAvoidGoalTime.?(int(a, 1), int(a, 2), flt(a, 3)),
        c.BOTLIB_AI_INIT_LEVEL_ITEMS => bl.ai.BotInitLevelItems.?(),
        c.BOTLIB_AI_UPDATE_ENTITY_ITEMS => bl.ai.BotUpdateEntityItems.?(),
        c.BOTLIB_AI_LOAD_ITEM_WEIGHTS => return bl.ai.BotLoadItemWeights.?(int(a, 1), str(a, 2)),
        c.BOTLIB_AI_FREE_ITEM_WEIGHTS => bl.ai.BotFreeItemWeights.?(int(a, 1)),
        c.BOTLIB_AI_INTERBREED_GOAL_FUZZY_LOGIC => bl.ai.BotInterbreedGoalFuzzyLogic.?(int(a, 1), int(a, 2), int(a, 3)),
        c.BOTLIB_AI_SAVE_GOAL_FUZZY_LOGIC => bl.ai.BotSaveGoalFuzzyLogic.?(int(a, 1), str(a, 2)),
        c.BOTLIB_AI_MUTATE_GOAL_FUZZY_LOGIC => bl.ai.BotMutateGoalFuzzyLogic.?(int(a, 1), flt(a, 2)),
        c.BOTLIB_AI_ALLOC_GOAL_STATE => return bl.ai.BotAllocGoalState.?(int(a, 1)),
        c.BOTLIB_AI_FREE_GOAL_STATE => bl.ai.BotFreeGoalState.?(int(a, 1)),
        c.BOTLIB_AI_RESET_MOVE_STATE => bl.ai.BotResetMoveState.?(int(a, 1)),
        c.BOTLIB_AI_ADD_AVOID_SPOT => bl.ai.BotAddAvoidSpot.?(int(a, 1), vec(a, 2), flt(a, 3), int(a, 4)),
        c.BOTLIB_AI_MOVE_TO_GOAL => bl.ai.BotMoveToGoal.?(typed(c.bot_moveresult_t, a, 1), int(a, 2), typed(c.bot_goal_t, a, 3), int(a, 4)),
        c.BOTLIB_AI_MOVE_IN_DIRECTION => return bl.ai.BotMoveInDirection.?(int(a, 1), vec(a, 2), flt(a, 3), int(a, 4)),
        c.BOTLIB_AI_RESET_AVOID_REACH => bl.ai.BotResetAvoidReach.?(int(a, 1)),
        c.BOTLIB_AI_RESET_LAST_AVOID_REACH => bl.ai.BotResetLastAvoidReach.?(int(a, 1)),
        c.BOTLIB_AI_REACHABILITY_AREA => return bl.ai.BotReachabilityArea.?(vec(a, 1), int(a, 2)),
        c.BOTLIB_AI_MOVEMENT_VIEW_TARGET => return bl.ai.BotMovementViewTarget.?(int(a, 1), typed(c.bot_goal_t, a, 2), int(a, 3), flt(a, 4), vec(a, 5)),
        c.BOTLIB_AI_PREDICT_VISIBLE_POSITION => return bl.ai.BotPredictVisiblePosition.?(vec(a, 1), int(a, 2), typed(c.bot_goal_t, a, 3), int(a, 4), vec(a, 5)),
        c.BOTLIB_AI_ALLOC_MOVE_STATE => return bl.ai.BotAllocMoveState.?(),
        c.BOTLIB_AI_FREE_MOVE_STATE => bl.ai.BotFreeMoveState.?(int(a, 1)),
        c.BOTLIB_AI_INIT_MOVE_STATE => bl.ai.BotInitMoveState.?(int(a, 1), typed(c.bot_initmove_t, a, 2)),
        c.BOTLIB_AI_CHOOSE_BEST_FIGHT_WEAPON => return bl.ai.BotChooseBestFightWeapon.?(int(a, 1), array(c_int, a, 2, bot_inventory)),
        c.BOTLIB_AI_GET_WEAPON_INFO => bl.ai.BotGetWeaponInfo.?(int(a, 1), int(a, 2), typed(c.weaponinfo_t, a, 3)),
        c.BOTLIB_AI_LOAD_WEAPON_WEIGHTS => return bl.ai.BotLoadWeaponWeights.?(int(a, 1), str(a, 2)),
        c.BOTLIB_AI_ALLOC_WEAPON_STATE => return bl.ai.BotAllocWeaponState.?(),
        c.BOTLIB_AI_FREE_WEAPON_STATE => bl.ai.BotFreeWeaponState.?(int(a, 1)),
        c.BOTLIB_AI_RESET_WEAPON_STATE => bl.ai.BotResetWeaponState.?(int(a, 1)),
        c.BOTLIB_AI_GENETIC_PARENTS_AND_CHILD_SELECTION => return bl.ai.GeneticParentsAndChildSelection.?(int(a, 1), array(f32, a, 2, a[1]), typed(c_int, a, 3), typed(c_int, a, 4), typed(c_int, a, 5)),
        c.BOTLIB_PC_SOURCE_FILE_AND_LINE => return sourceFileAndLine(a),
        else => Com_Error(ERR_DROP, "Bad game system trap: %ld", long(a, 0)),
    }
    return 0;
}

// ---- loading and ending the game --------------------------------------------------

/// SV_ShutdownGameProgs: every time the map changes
export fn SV_ShutdownGameProgs() void {
    if (c.gvm == null) return;
    _ = c.VM_Call(c.gvm, c.GAME_SHUTDOWN, @as(c_int, c.qfalse));
    c.VM_Free(c.gvm);
    c.gvm = null;
}

/// SV_InitGameVM: a new game's start, or a restarted one's
fn initGameVM(restart: bool) void {
    // the entities are read from their beginning
    c.sv.entityParsePoint = c.CM_EntityString();
    // and nobody has one of the level before
    for (slots.all()) |*cl| cl.gentity = null;
    // (the time is the game's random seed)
    _ = c.VM_Call(c.gvm, c.GAME_INIT, c.sv.time, c.Com_Milliseconds(), @as(c_int, @intFromBool(restart)));
}

/// SV_RestartGameProgs: on a map_restart, but not on a map change
export fn SV_RestartGameProgs() void {
    if (c.gvm == null) return;
    _ = c.VM_Call(c.gvm, c.GAME_SHUTDOWN, @as(c_int, c.qtrue));
    lagcap.reset();
    fairmode.reset();
    bans.restart();
    // if it can't be read again that is an error, and ends the server: the game,
    // which is empty by then, must not be called for that
    const vm = c.gvm;
    c.gvm = null;
    c.gvm = c.VM_Restart(vm);
    if (c.gvm == null) Com_Error(c.ERR_FATAL, "VM_Restart on game failed");
    initGameVM(true);
}

/// C's (unsigned) of a float on x86-64, as clang does it: through a 64-bit
/// cvttss2si, NaN and out of range giving 0.
fn toUint(f: f32) c_uint {
    if (f != f or !(-9223372036854775808.0 <= f and f < 9223372036854775808.0)) return 0;
    const v: i64 = cast(i64, f);
    return @truncate(@as(u64, @bitCast(v)));
}

extern var vm_codeFix: ?*const fn ([*]u8, c_int) callconv(.c) void; // src/vm/vm.zig
fn fixGame(code: [*]u8, len: c_int) callconv(.c) void {
    const all = code[0..cast(usize, len)];
    const crc = std.hash.Crc32.hash(all);
    if (botaid.fixGame(all)) c.Com_Printf("bot_smarter: the bots of the red team will know when they have the flag\n");
    bans.fixGame(all, crc);
}

/// SV_InitGameProgs: on a map change, not on a map_restart
export fn SV_InitGameProgs() void {
    const enable = c.Cvar_Get("bot_enable", "1", c.CVAR_LATCH);
    bot_enable = if (enable != null) enable.*.integer else 0;

    // look the masters up again
    for (&c.sv_master) |master| {
        if (master.*.string[0] != 0) master.*.modified = c.qtrue;
    }

    // load the dll or bytecode
    lagcap.reset();
    fairmode.reset();
    botaid.flags_known = false;
    bans.forget();
    if (!@import("builtin").is_test) vm_codeFix = fixGame;
    c.gvm = c.VM_Create("qagame", SV_GameSystemCalls, toUint(c.Cvar_VariableValue("vm_game")));
    if (!@import("builtin").is_test) vm_codeFix = null;
    if (c.gvm == null) Com_Error(c.ERR_FATAL, "VM_Create on game failed");
    initGameVM(false);
}

/// SV_GameCommand: see if the current console command is claimed by the game
export fn SV_GameCommand() c.qboolean {
    if (c.sv.state != c.SS_GAME) return c.qfalse;
    return @truncate(@as(usize, @bitCast(c.VM_Call(c.gvm, c.GAME_CONSOLE_COMMAND))));
}
