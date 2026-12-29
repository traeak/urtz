//! The bots' side of the server: Zig replacement for code/server/sv_bot.c.
//! A bot is a client without a connection: it gets a slot (SV_BotAllocateClient),
//! moves by usercmds the game sends for it, and reads what it is sent
//! (SV_BotGetConsoleMessage, SV_BotGetSnapshotEntity).  The game's bots think in
//! the bot library (code/botlib, in C), which this file gives what it needs of
//! the engine (botlib_import_t, SV_BotInitBotLib) and the game its functions
//! (botlib_export, src/server/game.zig).  The variadic BotImport_Print stays in
//! C (code/server/sv_varargs.c).
//!
//! The same as the C, which src/server/bot_test.zig compares against
//! (code/server/sv_bot.c with these bugs fixed the same way):
//!  - With more private slots than slots, or less than none, a bot was given a
//!    slot outside svs.clients.
//!  - Debug polygons were shown and deleted by any number, from the game or the
//!    bot library, which deletes all that it could ever have made: with the
//!    default 2, memory past them was written.  Others are ignored.
//!  - bot_maxdebugpolys was believed: below 0, or so many that their size went
//!    past an int, there were fewer than it said.  There are 0 to 4096 now.
//!  - When they couldn't be allocated, the old ones' pointer was kept, to be
//!    freed again.
//!  - With bot_debug, drawing them used client 0's entity when it had none or
//!    the server had ended.
//!  - The bot library's commands went to any client's number, which the game
//!    can give a chat (BOTLIB_AI_SET_CHAT_NAME).  It has to be a client's now.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const slots = @import("slots.zig");
const botaid = @import("botaid.zig");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn BotImport_Print(kind: c_int, fmt: [*c]u8, ...) void; // code/server/sv_varargs.c
extern var botlib_export: ?*c.botlib_export_t; // src/server/game.zig

/// bot_enable, as it was when the game was loaded (src/server/game.zig)
export var bot_enable: c_int = 0;

// ---- the bots' slots -----------------------------------------------------------

/// SV_BotAllocateClient: a free slot for a bot, or -1.  The private ones are
/// for people.
export fn SV_BotAllocateClient() c_int {
    var i = @max(c.sv_privateClients.*.integer, 0);
    const cl = while (slots.get(i)) |cl| : (i += 1) {
        if (cl.state == c.CS_FREE) break cl;
    } else return -1;

    cl.gentity = c.SV_GentityNum(i);
    cl.gentity.*.s.number = i;
    cl.state = c.CS_ACTIVE;
    cl.lastPacketTime = c.svs.time;
    cl.netchan.remoteAddress.type = c.NA_BOT;
    cl.rate = 16384;
    return i;
}

/// SV_BotFreeClient
export fn SV_BotFreeClient(num: c_int) void {
    const cl = slots.get(num) orelse Com_Error(c.ERR_DROP, "SV_BotFreeClient: bad clientNum: %i", num);
    cl.state = c.CS_FREE;
    cl.name[0] = 0;
    if (cl.gentity != null) cl.gentity.*.r.svFlags &= ~@as(c_int, c.SVF_BOT);
}

/// SV_BotGetConsoleMessage: the next command the server sent the bot, if there
/// is one.  (The game's call has checked the client's number.)
export fn SV_BotGetConsoleMessage(client: c_int, buf: [*c]u8, size: c_int) c_int {
    const cl = &c.svs.clients[cast(usize, client)];
    cl.lastPacketTime = c.svs.time;
    if (cl.reliableAcknowledge == cl.reliableSequence) return 0;

    cl.reliableAcknowledge +%= 1;
    const command = &cl.reliableCommands[cast(usize, cl.reliableAcknowledge & (c.MAX_RELIABLE_COMMANDS - 1))];
    if (command[0] == 0) return 0;
    c.Q_strncpyz(buf, command, size);
    return 1;
}

/// SV_BotGetSnapshotEntity: the number of an entity in the bot's snapshot, or -1
export fn SV_BotGetSnapshotEntity(client: c_int, sequence: c_int) c_int {
    const cl = &c.svs.clients[cast(usize, client)];
    const frame = &cl.frames[cast(usize, cl.netchan.outgoingSequence & c.PACKET_MASK)];
    if (sequence < 0 or frame.num_entities <= sequence) return -1;
    return c.svs.snapshotEntities[cast(usize, @rem(frame.first_entity +% sequence, c.svs.numSnapshotEntities))].number;
}

/// SV_BotFrame: the game's bots think
export fn SV_BotFrame(time: c_int) void {
    if (bot_enable == 0) return;
    // NOTE: maybe the game is already shutdown
    if (c.gvm == null) return;
    if (botlib_export) |bl| if (bl.aas.AAS_EnableRoutingArea) |enable| botaid.frame(enable);
    _ = c.VM_Call(c.gvm, c.BOTAI_START_FRAME, time);
}

// ---- debug polygons ------------------------------------------------------------
// What the bot library and the game draw in the world, for r_debugSurface: a
// line is a polygon too.  0 is what they are given for "none".

const DebugPoly = struct {
    in_use: bool,
    color: c_int,
    num_points: c_int,
    points: [128]c.vec3_t,
};

/// 6 MB of the zone's 32
const max_debug_polys = 4096;

/// in the zone, zeroed
var debug_polys: ?[]DebugPoly = null;

fn debugPoly(id: c_int) ?*DebugPoly {
    const polys = debug_polys orelse return null;
    if (id < 0 or polys.len <= cast(usize, id)) return null;
    return &polys[cast(usize, id)];
}

fn allocateDebugPolys() void {
    if (debug_polys) |polys| c.Z_Free(polys.ptr);
    debug_polys = null; // (Z_Malloc may not return)
    const n: usize = cast(usize, std.math.clamp(c.Cvar_VariableIntegerValue("bot_maxdebugpolys"), 0, max_debug_polys));
    const p: [*]DebugPoly = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, n * @sizeOf(DebugPoly))).?));
    debug_polys = p[0..n];
}

fn setDebugPoly(poly: *DebugPoly, color: c_int, num_points: c_int, points: [*c]const c.vec3_t) void {
    const n: usize = cast(usize, num_points);
    poly.in_use = true;
    poly.color = color;
    poly.num_points = num_points;
    _ = c.memcpy(&poly.points, points, n * @sizeOf(c.vec3_t));
}

/// BotImport_DebugPolygonCreate: its number, or 0
export fn BotImport_DebugPolygonCreate(color: c_int, num_points: c_int, points: [*c]c.vec3_t) c_int {
    const polys = debug_polys orelse return 0;
    if (num_points < 0 or polys.len == 0 or polys[0].points.len < cast(usize, num_points)) return 0;
    for (polys[1..], 1..) |*poly, i| {
        if (poly.in_use) continue;
        setDebugPoly(poly, color, num_points, points);
        return cast(c_int, i);
    }
    return 0;
}

/// BotImport_DebugPolygonDelete
export fn BotImport_DebugPolygonDelete(id: c_int) void {
    if (debugPoly(id)) |poly| poly.in_use = false;
}

fn debugLineCreate() callconv(.c) c_int {
    return BotImport_DebugPolygonCreate(0, 0, null);
}

/// BotImport_DebugLineShow: a line as a polygon 4 units wide
fn debugLineShow(line: c_int, start: [*c]f32, end: [*c]f32, color: c_int) callconv(.c) void {
    const up: c.vec3_t = .{ 0, 0, 1 };
    var dir: c.vec3_t = undefined;
    for (&dir, 0..) |*d, i| d.* = end[i] - start[i];
    _ = c.VectorNormalize(&dir);

    // across it, level
    const dot = dir[0] * up[0] + dir[1] * up[1] + dir[2] * up[2];
    var cross: c.vec3_t = .{
        dir[1] * up[2] - dir[2] * up[1],
        dir[2] * up[0] - dir[0] * up[2],
        dir[0] * up[1] - dir[1] * up[0],
    };
    if (0.99 < @as(f64, dot) or @as(f64, dot) < -0.99) cross = .{ 1, 0, 0 };
    _ = c.VectorNormalize(&cross);

    var points: [4]c.vec3_t = undefined;
    for (&points, [4][*c]f32{ start, start, end, end }, [4]f32{ 2, -2, -2, 2 }) |*p, at, side| {
        for (p, 0..) |*v, i| v.* = at[i] + cross[i] * side;
    }
    if (debugPoly(line)) |poly| setDebugPoly(poly, color, points.len, &points);
}

/// A cvar, made when it is first asked for
fn cvar(cv: *[*c]c.cvar_t, name: [*:0]const u8, default: [*:0]const u8) *c.cvar_t {
    if (cv.* == null) cv.* = c.Cvar_Get(name, default, 0);
    return cv.*;
}

var bot_debug: [*c]c.cvar_t = null;
var bot_groundonly: [*c]c.cvar_t = null;
var bot_reachability: [*c]c.cvar_t = null;
var bot_highlightarea: [*c]c.cvar_t = null;

/// What the bot library knows about where the host stands (bot_debug), as
/// polygons
fn debugAreas() void {
    const bl = botlib_export orelse return;
    // (the host may not be in a slot yet, or the server may have ended)
    if (c.svs.clients == null or c.svs.clients[0].gentity == null) return;
    const host = &c.svs.clients[0];

    const reachability = cvar(&bot_reachability, "bot_reachability", "0");
    const groundonly = cvar(&bot_groundonly, "bot_groundonly", "1");
    const highlightarea = cvar(&bot_highlightarea, "bot_highlightarea", "0");
    var what: c_int = 0;
    if (host.lastUsercmd.buttons & c.BUTTON_ATTACK != 0) what |= 1;
    if (reachability.integer != 0) what |= 2; // show reachabilities
    if (groundonly.integer != 0) what |= 4; // show ground faces only
    _ = bl.BotLibVarSet.?(@constCast("bot_highlightarea"), highlightarea.string);
    _ = bl.Test.?(what, null, &host.gentity.*.r.currentOrigin, &host.gentity.*.r.currentAngles);
}

/// BotDrawDebugPolygons: the renderer asks for them (CM_DrawDebugSurface)
export fn BotDrawDebugPolygons(drawPoly: *const fn (c_int, c_int, [*c]f32) callconv(.c) void, value: c_int) void {
    _ = value;
    if (debug_polys == null) return;
    if (cvar(&bot_debug, "bot_debug", "0").integer != 0 and bot_enable != 0) debugAreas();
    for (debug_polys.?) |*poly| {
        if (poly.in_use) drawPoly(poly.color, poly.num_points, &poly.points[0]);
    }
}

// ---- the engine for the bot library ---------------------------------------------

/// A trace as the bot library has it.  (It leaves the surface's name and flags.)
fn copyTrace(to: *c.bsp_trace_t, trace: *const c.trace_t) void {
    to.allsolid = trace.allsolid;
    to.startsolid = trace.startsolid;
    to.fraction = trace.fraction;
    to.endpos = trace.endpos;
    to.plane.dist = trace.plane.dist;
    to.plane.normal = trace.plane.normal;
    to.plane.signbits = trace.plane.signbits;
    to.plane.type = trace.plane.type;
    to.surface.value = trace.surfaceFlags;
    to.ent = trace.entityNum;
    to.exp_dist = 0;
    to.sidenum = 0;
    to.contents = 0;
}

/// BotImport_Trace: a box through the world
fn traceWorld(to: [*c]c.bsp_trace_t, start: [*c]f32, mins: [*c]f32, maxs: [*c]f32, end: [*c]f32, pass_num: c_int, contentmask: c_int) callconv(.c) void {
    var trace: c.trace_t = undefined;
    c.SV_Trace(&trace, start, mins, maxs, end, pass_num, contentmask, 0);
    copyTrace(to, &trace);
}

/// BotImport_EntityTrace: a box against one entity
fn traceEntity(to: [*c]c.bsp_trace_t, start: [*c]f32, mins: [*c]f32, maxs: [*c]f32, end: [*c]f32, entity_num: c_int, contentmask: c_int) callconv(.c) void {
    var trace: c.trace_t = undefined;
    c.SV_ClipToEntity(&trace, start, mins, maxs, end, entity_num, contentmask, 0);
    copyTrace(to, &trace);
}

fn pointContents(point: [*c]f32) callconv(.c) c_int {
    return c.SV_PointContents(point, -1);
}

fn inPVS(p1: [*c]f32, p2: [*c]f32) callconv(.c) c_int {
    return @bitCast(c.SV_inPVS(p1, p2));
}

/// BotImport_BSPModelMinsMaxsOrigin: how far a model of the map's reaches, at
/// any angle if it is turned
fn modelMinsMaxsOrigin(model: c_int, angles: [*c]f32, out_mins: [*c]f32, out_maxs: [*c]f32, origin: [*c]f32) callconv(.c) void {
    var mins: c.vec3_t = undefined;
    var maxs: c.vec3_t = undefined;
    c.CM_ModelBounds(c.CM_InlineModel(model), &mins, &maxs);
    if (angles[0] != 0 or angles[1] != 0 or angles[2] != 0) {
        const radius = c.RadiusFromBounds(&mins, &maxs);
        mins = @splat(-radius);
        maxs = @splat(radius);
    }
    if (out_mins != null) out_mins[0..3].* = mins;
    if (out_maxs != null) out_maxs[0..3].* = maxs;
    if (origin != null) origin[0..3].* = @splat(0);
}

/// BotClientCommand: a command as if the bot had typed it
fn clientCommand(client: c_int, command: [*c]u8) callconv(.c) void {
    // (a chat state keeps any number that the game gives it)
    const cl = slots.get(client) orelse Com_Error(c.ERR_DROP, "BotClientCommand: bad client %d", client);
    c.SV_ExecuteClientCommand(cl, command, c.qtrue);
}

fn getMemory(size: c_int) callconv(.c) ?*anyopaque {
    return c.Z_TagMalloc(size, c.TAG_BOTLIB);
}

fn hunkAlloc(size: c_int) callconv(.c) ?*anyopaque {
    if (c.Hunk_CheckMark() != 0) Com_Error(c.ERR_DROP, "SV_Bot_HunkAlloc: Alloc with marks already set\n");
    return c.Hunk_Alloc(size, c.h_high);
}

// ---- the bot library -------------------------------------------------------------

/// SV_BotLibSetup: the game is ready for it
export fn SV_BotLibSetup() c_int {
    if (bot_enable == 0) return 0;
    const bl = botlib_export orelse {
        Com_Printf("ERROR: SV_BotLibSetup without SV_BotInitBotLib\n");
        return -1;
    };
    return bl.BotLibSetup.?();
}

/// SV_BotLibShutdown: the server ends, or changes to another game directory
export fn SV_BotLibShutdown() c_int {
    const bl = botlib_export orelse return -1;
    botaid.forget();
    return bl.BotLibShutdown.?();
}

const cvars = [_]struct { [*:0]const u8, [*:0]const u8, c_int }{
    .{ "bot_enable", "1", 0 }, // enable the bot
    .{ "bot_developer", "0", c.CVAR_CHEAT }, // bot developer mode
    .{ "bot_debug", "0", c.CVAR_CHEAT }, // enable bot debugging
    .{ "bot_maxdebugpolys", "2", 0 }, // maximum number of debug polys
    .{ "bot_groundonly", "1", 0 }, // only show ground faces of areas
    .{ "bot_reachability", "0", 0 }, // show all reachabilities to other areas
    .{ "bot_visualizejumppads", "0", c.CVAR_CHEAT }, // show jumppads
    .{ "bot_forceclustering", "0", 0 }, // force cluster calculations
    .{ "bot_forcereachability", "0", 0 }, // force reachability calculations
    .{ "bot_forcewrite", "0", 0 }, // force writing aas file
    .{ "bot_aasoptimize", "0", 0 }, // no aas file optimisation
    .{ "bot_saveroutingcache", "0", 0 }, // save routing cache
    .{ "bot_thinktime", "100", c.CVAR_CHEAT }, // msec the bots thinks
    .{ "bot_reloadcharacters", "0", 0 }, // reload the bot characters each time
    .{ "bot_testichat", "0", 0 }, // test ichats
    .{ "bot_testrchat", "0", 0 }, // test rchats
    .{ "bot_testsolid", "0", c.CVAR_CHEAT }, // test for solid areas
    .{ "bot_testclusters", "0", c.CVAR_CHEAT }, // test the AAS clusters
    .{ "bot_fastchat", "0", 0 }, // fast chatting bots
    .{ "bot_nochat", "0", 0 }, // disable chats
    .{ "bot_pause", "0", c.CVAR_CHEAT }, // pause the bots thinking
    .{ "bot_report", "0", c.CVAR_CHEAT }, // get a full report in ctf
    .{ "bot_grapple", "0", 0 }, // enable grapple
    .{ "bot_rocketjump", "1", 0 }, // enable rocket jumping
    .{ "bot_challenge", "0", 0 }, // challenging bot
    .{ "bot_minplayers", "0", 0 }, // minimum players in a team or the game
    .{ "bot_interbreedchar", "", c.CVAR_CHEAT }, // bot character used for interbreeding
    .{ "bot_interbreedbots", "10", c.CVAR_CHEAT }, // number of bots used for interbreeding
    .{ "bot_interbreedcycle", "20", c.CVAR_CHEAT }, // bot interbreeding cycle
    .{ "bot_interbreedwrite", "", c.CVAR_CHEAT }, // write interbreeded bots to this file
};

/// SV_BotInitCvars
export fn SV_BotInitCvars() void {
    for (cvars) |cv| _ = c.Cvar_Get(cv[0], cv[1], cv[2]);
}

/// SV_BotInitBotLib: give the bot library the engine, and the game the library
export fn SV_BotInitBotLib() void {
    allocateDebugPolys();

    var import: c.botlib_import_t = .{
        .Print = BotImport_Print,
        .Trace = traceWorld,
        .EntityTrace = traceEntity,
        .PointContents = pointContents,
        .inPVS = inPVS,
        .BSPEntityData = c.CM_EntityString,
        .BSPModelMinsMaxsOrigin = modelMinsMaxsOrigin,
        .BotClientCommand = clientCommand,

        // memory management
        .GetMemory = getMemory,
        .FreeMemory = c.Z_Free,
        .AvailableMemory = c.Z_AvailableMemory,
        .HunkAlloc = hunkAlloc,

        // file system access
        .FS_FOpenFile = c.FS_FOpenFileByMode,
        .FS_Read = c.FS_Read2,
        .FS_Write = c.FS_Write,
        .FS_FCloseFile = c.FS_FCloseFile,
        .FS_Seek = c.FS_Seek,

        // debug lines
        .DebugLineCreate = debugLineCreate,
        .DebugLineDelete = BotImport_DebugPolygonDelete,
        .DebugLineShow = debugLineShow,

        // debug polygons
        .DebugPolygonCreate = BotImport_DebugPolygonCreate,
        .DebugPolygonDelete = BotImport_DebugPolygonDelete,
    };
    botlib_export = c.GetBotLibAPI(c.BOTLIB_API_VERSION, &import);
    std.debug.assert(botlib_export != null); // somehow we end up with a zero import.
}
