//! The bot library's interface (be_interface.c): the table of functions the
//! engine gets for the engine's own (GetBotLibAPI), and through it the
//! library's setup and shutdown, its variables, and a map, a frame and the
//! entities for the AAS.
//!
//! Faults of the C, fixed here and in the C (tested in interface_test.zig):
//!  - an entity's number could be the one past the last, whose entity was
//!    then written.
//!  - after a setup that failed (no weapons.c or items.c) the shutdown did
//!    nothing: what was set up, what the game loaded since, the library's
//!    variables and the open log were left for the next map.  It gives them
//!    back now, and still returns that the library isn't set up.
//!  - a variable asked for into a buffer of no size was ended before it.
//!  - Sys_MilliSeconds reckoned in a long: past an int after 36 minutes on
//!    Windows (by reading the code).
//! Kept as the C does it: a setup of a library that is set up already
//! doesn't give back what the first one made.
//!
//! Not ported: ValidClientNumber, which nothing calls, and what the table's
//! Test showed, which was compiled out (DEBUG): it returns 0.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const toInt = @import("weap.zig").toInt;

export var botlibglobals: c.botlib_globals_t = std.mem.zeroes(c.botlib_globals_t);
export var botimport: c.botlib_import_t = std.mem.zeroes(c.botlib_import_t);
export var bot_developer: c_int = 0;

var table: c.botlib_export_t = std.mem.zeroes(c.botlib_export_t);
/// a setup was begun, and there was no shutdown since
var started = false;

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

export fn Sys_MilliSeconds() c_int {
    return @truncate(@divTrunc(cast(i64, c.clock()) * 1000, c.CLOCKS_PER_SEC));
}

fn isSetup(name: [*c]u8) bool {
    if (botlibglobals.botlibsetup != 0) return true;
    botimport.Print.?(c.PRT_ERROR, str("%s: bot library used before being setup\n"), name);
    return false;
}

fn validEntityNumber(num: c_int, name: [*c]u8) bool {
    if (0 <= num and num < botlibglobals.maxentities) return true;
    botimport.Print.?(c.PRT_ERROR, str("%s: invalid entity number %d, [0, %d]\n"), name, num, botlibglobals.maxentities);
    return false;
}

/// botlib.log, in the game's folder of the home directory
fn openLog() void {
    var name: [c.MAX_OSPATH]u8 = undefined;
    const size: c_int = name.len;
    const sep: c_int = c.PATH_SEP;
    const homedir = c.LibVarGetString(str("homedir"));
    const gamedir = c.LibVarGetString(str("gamedir"));
    if (homedir[0] == 0) {
        _ = c.Com_sprintf(&name, size, str("botlib.log"));
    } else {
        const game: [*c]const u8 = if (gamedir[0] != 0) gamedir else c.BASEGAME;
        _ = c.Com_sprintf(&name, size, str("%s%c%s%cbotlib.log"), homedir, sep, game, sep);
    }
    c.Log_Open(&name);
}

fn setup() callconv(.c) c_int {
    bot_developer = toInt(c.LibVarGetValue(str("bot_developer")));
    botlibglobals = std.mem.zeroes(c.botlib_globals_t);
    started = true;
    openLog();
    botimport.Print.?(c.PRT_MESSAGE, str("------- BotLib Initialization -------\n"));
    botlibglobals.maxclients = toInt(c.LibVarValue(str("maxclients"), str("128")));
    botlibglobals.maxentities = toInt(c.LibVarValue(str("maxentities"), str("1024")));
    for ([_]*const fn () callconv(.c) c_int{
        c.AAS_Setup, c.EA_Setup, c.BotSetupWeaponAI, c.BotSetupGoalAI, c.BotSetupChatAI, c.BotSetupMoveAI,
    }) |part| {
        const errnum = part();
        if (errnum != c.BLERR_NOERROR) return errnum;
    }
    botlibglobals.botlibsetup = c.qtrue;
    return c.BLERR_NOERROR;
}

fn giveBack() void {
    c.BotShutdownChatAI();
    c.BotShutdownMoveAI();
    c.BotShutdownGoalAI();
    c.BotShutdownWeaponAI();
    c.BotShutdownWeights();
    c.BotShutdownCharacters();
    c.AAS_Shutdown();
    c.EA_Shutdown();
    c.LibVarDeAllocAll();
    c.PC_RemoveAllGlobalDefines();
    c.Log_Shutdown();
    botlibglobals.botlibsetup = c.qfalse;
    started = false;
    // print any files still open
    c.PC_CheckOpenSourceHandles();
}

fn shutdown() callconv(.c) c_int {
    const done = isSetup(str("BotLibShutdown"));
    if (done or started) giveBack();
    return if (done) c.BLERR_NOERROR else c.BLERR_LIBRARYNOTSETUP;
}

fn varSet(name: [*c]u8, value: [*c]u8) callconv(.c) c_int {
    c.LibVarSet(name, value);
    return c.BLERR_NOERROR;
}

fn varGet(name: [*c]u8, value: [*c]u8, size: c_int) callconv(.c) c_int {
    if (size <= 0) return c.BLERR_NOERROR;
    const n = cast(usize, size) - 1;
    _ = c.strncpy(value, c.LibVarGetString(name), n);
    value[n] = 0;
    return c.BLERR_NOERROR;
}

fn startFrame(time: f32) callconv(.c) c_int {
    if (!isSetup(str("BotStartFrame"))) return c.BLERR_LIBRARYNOTSETUP;
    return c.AAS_StartFrame(time);
}

fn loadMap(mapname: [*c]const u8) callconv(.c) c_int {
    if (!isSetup(str("BotLoadMap"))) return c.BLERR_LIBRARYNOTSETUP;
    botimport.Print.?(c.PRT_MESSAGE, str("------------ Map Loading ------------\n"));
    const errnum = c.AAS_LoadMap(mapname);
    if (errnum != c.BLERR_NOERROR) return errnum;
    c.BotInitLevelItems();
    c.BotSetBrushModelTypes();
    botimport.Print.?(c.PRT_MESSAGE, str("-------------------------------------\n"));
    return c.BLERR_NOERROR;
}

fn updateEntity(ent: c_int, state: [*c]c.bot_entitystate_t) callconv(.c) c_int {
    if (!isSetup(str("BotUpdateEntity"))) return c.BLERR_LIBRARYNOTSETUP;
    if (!validEntityNumber(ent, str("BotUpdateEntity"))) return c.BLERR_INVALIDENTITYNUMBER;
    return c.AAS_UpdateEntity(ent, state);
}

fn nothing(_: c_int, _: [*c]u8, _: [*c]f32, _: [*c]f32) callconv(.c) c_int {
    return 0;
}

/// each member of the table is the function of its name
fn fill(part: anytype) void {
    inline for (comptime std.meta.fieldNames(@TypeOf(part.*))) |name| @field(part, name) = @field(c, name);
}

export fn GetBotLibAPI(apiVersion: c_int, import: *c.botlib_import_t) ?*c.botlib_export_t {
    botimport = import.*;
    table = std.mem.zeroes(c.botlib_export_t);
    if (apiVersion != c.BOTLIB_API_VERSION) {
        botimport.Print.?(c.PRT_ERROR, str("Mismatched BOTLIB_API_VERSION: expected %i, got %i\n"), @as(c_int, c.BOTLIB_API_VERSION), apiVersion);
        return null;
    }
    fill(&table.aas);
    fill(&table.ea);
    fill(&table.ai);
    table.BotLibSetup = setup;
    table.BotLibShutdown = shutdown;
    table.BotLibVarSet = varSet;
    table.BotLibVarGet = varGet;
    table.PC_AddGlobalDefine = c.PC_AddGlobalDefine;
    table.PC_LoadSourceHandle = c.PC_LoadSourceHandle;
    table.PC_FreeSourceHandle = c.PC_FreeSourceHandle;
    table.PC_ReadTokenHandle = c.PC_ReadTokenHandle;
    table.PC_SourceFileAndLine = c.PC_SourceFileAndLine;
    table.BotLibStartFrame = startFrame;
    table.BotLibLoadMap = loadMap;
    table.BotLibUpdateEntity = updateEntity;
    table.Test = nothing;
    return &table;
}
