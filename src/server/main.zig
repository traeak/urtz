//! The server's main loop, in Zig (port of code/server/sv_main.c): what
//! comes in from the network without a connection (status, info, rcon and
//! the rest), the commands waiting for each client, the master servers, pings
//! and timeouts, and the frame that runs it all.  It also holds the server's
//! state (svs, sv), its game VM and its cvars.
//!
//! SV_SendServerCommand, SV_BroadcastMessageToClient and SV_LogPrintf take
//! printf arguments, so they stay in C (code/server/sv_varargs.c): there they
//! format and call SV_SendServerCommandString and SV_LogPrintString here.
//!
//! The same as the C, which src/server/main_test.zig compares against, with
//! these bugs fixed the same way:
//!  - A saved position was read from its file without an end: what followed
//!    in memory was read as part of the last number.
//!  - With sv_privateClients below 0, getinfo counted players from before
//!    the first client.
//!  - A frame with a timescale past an int's range (or NaN) was left to the
//!    processor.
//!  - An address for rconAllowedSpamIP or the auth server that didn't resolve
//!    was compared without having been set.
//!
//! Known and not fixed (the same in both): the rate limit of rcon is one
//! for everybody, so bad passwords from anyone hold back good ones for 600
//! ms; rconAllowedSpamIP and sv_authServerIP are looked up again for each
//! packet, which with a host name means a DNS lookup per packet; a log line
//! past 999 minutes into a level has its time cut short.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");
const slots = @import("slots.zig");
const pingfloor = @import("pingfloor.zig");
const fairmode = @import("fairmode.zig");
const toInt = @import("num.zig").toInt;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn NET_OutOfBandPrint(sock: c_uint, adr: c.netadr_t, fmt: [*:0]const u8, ...) void;
extern fn NetStats_ServerTick(enabled: c_int) void;
extern fn va(format: [*:0]const u8, ...) [*c]u8;

const use_auth = @hasDecl(c, "USE_AUTH");

// ---- the server's state, its VM and its cvars ---------------------------
pub export var svs: c.serverStatic_t align(16) = std.mem.zeroes(c.serverStatic_t);
pub export var sv: c.server_t align(16) = std.mem.zeroes(c.server_t);
pub export var gvm: ?*c.vm_t = null;

pub export var sv_fps: [*c]c.cvar_t = null;
pub export var sv_netstats: [*c]c.cvar_t = null;
pub export var sv_timeout: [*c]c.cvar_t = null;
pub export var sv_zombietime: [*c]c.cvar_t = null;
pub export var sv_rconPassword: [*c]c.cvar_t = null;
pub export var sv_rconRecoveryPassword: [*c]c.cvar_t = null;
pub export var sv_rconAllowedSpamIP: [*c]c.cvar_t = null;
pub export var sv_privatePassword: [*c]c.cvar_t = null;
pub export var sv_allowDownload: [*c]c.cvar_t = null;
pub export var sv_maxclients: [*c]c.cvar_t = null;
pub export var sv_privateClients: [*c]c.cvar_t = null;
pub export var sv_hostname: [*c]c.cvar_t = null;
pub export var sv_master: [c.MAX_MASTER_SERVERS][*c]c.cvar_t align(16) = @splat(null);
pub export var sv_reconnectlimit: [*c]c.cvar_t = null;
pub export var sv_showloss: [*c]c.cvar_t = null;
pub export var sv_padPackets: [*c]c.cvar_t = null;
pub export var sv_killserver: [*c]c.cvar_t = null;
pub export var sv_mapname: [*c]c.cvar_t = null;
pub export var sv_mapChecksum: [*c]c.cvar_t = null;
pub export var sv_serverid: [*c]c.cvar_t = null;
pub export var sv_minRate: [*c]c.cvar_t = null;
pub export var sv_maxRate: [*c]c.cvar_t = null;
pub export var sv_minPing: [*c]c.cvar_t = null;
pub export var sv_maxPing: [*c]c.cvar_t = null;
pub export var sv_gametype: [*c]c.cvar_t = null;
pub export var sv_pure: [*c]c.cvar_t = null;
pub export var sv_floodProtect: [*c]c.cvar_t = null;
pub export var sv_lanForceRate: [*c]c.cvar_t = null;
pub export var sv_strictAuth: [*c]c.cvar_t = null;
pub export var sv_clientsPerIp: [*c]c.cvar_t = null;
pub export var sv_demoNotice: [*c]c.cvar_t = null;
pub export var sv_tellPrefix: [*c]c.cvar_t = null;
pub export var sv_sayPrefix: [*c]c.cvar_t = null;
pub export var sv_demoFolder: [*c]c.cvar_t = null;
pub export var sv_authServerIP: [*c]c.cvar_t = null;
pub export var sv_auth_engine: [*c]c.cvar_t = null;
pub export var sv_disableRadio: [*c]c.cvar_t = null;
pub export var sv_callvoteWaitTime: [*c]c.cvar_t = null;
pub export var sv_ghostRadius: [*c]c.cvar_t = null;
pub export var sv_hideChatCmd: [*c]c.cvar_t = null;
pub export var sv_autoDemo: [*c]c.cvar_t = null;
pub export var sv_noStamina: [*c]c.cvar_t = null;
pub export var sv_noKnife: [*c]c.cvar_t = null;
pub export var sv_dropSuffix: [*c]c.cvar_t = null;
pub export var sv_dropSignature: [*c]c.cvar_t = null;
pub export var sv_checkClientGuid: [*c]c.cvar_t = null;
pub export var sv_antiWallhack: [*c]c.cvar_t = null;
pub export var sv_antiWallhackLead: [*c]c.cvar_t = null;
pub export var sv_antiWallhackSounds: [*c]c.cvar_t = null;
pub export var sv_antiWallhackLog: [*c]c.cvar_t = null;
pub export var sv_maxRewind: [*c]c.cvar_t = null;
pub export var sv_pingFloor: [*c]c.cvar_t = null;

/// What lasts from one call to the next (static in the C's functions)
var master_adr: [c.MAX_MASTER_SERVERS]c.netadr_t = std.mem.zeroes([c.MAX_MASTER_SERVERS]c.netadr_t);
var rcon_recovery_last: c_uint = 0;
var rcon_last: c_uint = 0;
var drdos_global_log: c_int = 0;
var drdos_specific_log: c_int = 0;

/// For the test: everything as at the start
fn reset() callconv(.c) void {
    master_adr = std.mem.zeroes(@TypeOf(master_adr));
    rcon_recovery_last = 0;
    rcon_last = 0;
    drdos_global_log = 0;
    drdos_specific_log = 0;
}
comptime {
    if (builtin.is_test) @export(&reset, .{ .name = "sv_main_reset" });
}

const outputbuf_length = 1024 - 16;
const heartbeat_msec = 300 * 1000;
const heartbeat_game = "QuakeArena-1";

fn slotOf(client: *const c.client_t) c_int {
    return cast(c_int, client - svs.clients);
}

// ---- the log, saved positions and votes ---------------------------------

/// SV_LogPrintf, after the C has made the line: the time into the level, then
/// the line from the 8th character on (over the end of a longer time, as the
/// C wrote it)
export fn SV_LogPrintString(text: [*:0]const u8) void {
    const logfile = c.Cvar_VariableString("g_log");
    if (logfile[0] == 0) return;
    const mode: c.fsMode_t = if (c.Cvar_VariableIntegerValue("g_logSync") != 0) c.FS_APPEND_SYNC else c.FS_APPEND;
    var file: c.fileHandle_t = 0;
    _ = c.FS_FOpenFileByMode(logfile, &file, mode);
    if (file == 0) return;

    var sec = @divTrunc(sv.time, 1000);
    const min = @divTrunc(sec, 60);
    sec -= min * 60;
    const tens = @divTrunc(sec, 10);
    sec -= tens * 10;

    var buffer: [c.MAX_STRING_CHARS]u8 = undefined;
    _ = c.Com_sprintf(&buffer, buffer.len, "%3i:%i%i ", min, tens, sec);
    const n = @min(std.mem.len(text), buffer.len - 7 - 1);
    @memcpy(buffer[7..][0..n], text[0..n]);
    buffer[7 + n] = 0;

    _ = c.FS_Write(&buffer, cast(c_int, std.mem.len(@as([*:0]u8, @ptrCast(&buffer)))), file);
    c.FS_FCloseFile(file);
}

/// The game's settings for saved positions: jump mode, saved to files
fn positionFiles() bool {
    if (sv_gametype.*.integer != c.GT_JUMP) return false;
    return 0 < c.Cvar_VariableIntegerValue("g_allowPosSaving") and
        0 < c.Cvar_VariableIntegerValue("g_persistentPositions");
}

export fn SV_LoadPositionFromFile(cl: *c.client_t, mapname: [*c]u8) void {
    if (!positionFiles()) return;
    const guid = c.Info_ValueForKey(&cl.userinfo, "cl_guid");
    if (guid == null or guid[0] == 0) return;

    var file: c.fileHandle_t = 0;
    _ = c.FS_FOpenFileByMode(va("positions/%s/%s.pos", mapname, guid), &file, c.FS_READ);
    if (file == 0) return;

    var buffer: [c.MAX_STRING_CHARS]u8 = undefined;
    const len = c.FS_Read(&buffer, buffer.len - 1, file);
    if (0 < len) {
        buffer[cast(usize, len)] = 0;
        _ = c.sscanf(&buffer, "%f,%f,%f,%f,%f,%f", &cl.savedPosition[0], &cl.savedPosition[1], &cl.savedPosition[2], &cl.savedPositionAngle[0], &cl.savedPositionAngle[1], &cl.savedPositionAngle[2]);
    }
    c.FS_FCloseFile(file);
}

export fn SV_SavePositionToFile(cl: *c.client_t, mapname: [*c]u8) void {
    if (!positionFiles()) return;
    const guid = c.Info_ValueForKey(&cl.userinfo, "cl_guid");
    if (guid == null or guid[0] == 0 or
        (cl.savedPosition[0] == 0 and cl.savedPosition[1] == 0 and cl.savedPosition[2] == 0)) return;

    var file: c.fileHandle_t = 0;
    _ = c.FS_FOpenFileByMode(va("positions/%s/%s.pos", mapname, guid), &file, c.FS_WRITE);
    if (file == 0) return;

    var buffer: [c.MAX_STRING_CHARS]u8 = undefined;
    _ = c.Com_sprintf(&buffer, buffer.len, "%f,%f,%f,%f,%f,%f", @as(f64, cl.savedPosition[0]), @as(f64, cl.savedPosition[1]), @as(f64, cl.savedPosition[2]), @as(f64, cl.savedPositionAngle[0]), @as(f64, cl.savedPositionAngle[1]), @as(f64, cl.savedPositionAngle[2]));
    _ = c.FS_Write(&buffer, cast(c_int, std.mem.len(@as([*:0]u8, @ptrCast(&buffer)))), file);
    c.FS_FCloseFile(file);
}

const Callvote = struct { name: [*:0]const u8, flags: c_int, params: c_int };
const callvotes = [_]Callvote{
    .{ .name = "reload", .flags = 1 << 0, .params = 2 },
    .{ .name = "restart", .flags = 1 << 1, .params = 2 },
    .{ .name = "map", .flags = 1 << 2, .params = 3 },
    .{ .name = "nextmap", .flags = 1 << 3, .params = 3 },
    .{ .name = "kick", .flags = 1 << 4, .params = 3 },
    .{ .name = "clientkick", .flags = 1 << 4, .params = 3 },
    .{ .name = "swapteams", .flags = 1 << 5, .params = 2 },
    .{ .name = "shuffleteams", .flags = 1 << 6, .params = 2 },
    .{ .name = "g_friendlyfire", .flags = 1 << 7, .params = 3 },
    .{ .name = "g_followstrict", .flags = 1 << 8, .params = 3 },
    .{ .name = "g_gametype", .flags = 1 << 9, .params = 3 },
    .{ .name = "g_waverespawns", .flags = 1 << 10, .params = 3 },
    .{ .name = "timelimit", .flags = 1 << 11, .params = 3 },
    .{ .name = "fraglimit", .flags = 1 << 12, .params = 3 },
    .{ .name = "capturelimit", .flags = 1 << 13, .params = 3 },
    .{ .name = "g_respawndelay", .flags = 1 << 14, .params = 3 },
    .{ .name = "g_redwave", .flags = 1 << 15, .params = 3 },
    .{ .name = "g_bluewave", .flags = 1 << 16, .params = 3 },
    .{ .name = "g_bombexplodetime", .flags = 1 << 17, .params = 3 },
    .{ .name = "g_bombdefusetime", .flags = 1 << 18, .params = 3 },
    .{ .name = "g_roundtime", .flags = 1 << 19, .params = 3 },
    .{ .name = "g_cahtime", .flags = 1 << 20, .params = 3 },
    .{ .name = "g_warmup", .flags = 1 << 21, .params = 3 },
    .{ .name = "g_matchmode", .flags = 1 << 22, .params = 3 },
    .{ .name = "g_timeouts", .flags = 1 << 23, .params = 3 },
    .{ .name = "g_timeoutlength", .flags = 1 << 24, .params = 3 },
    .{ .name = "exec", .flags = 1 << 25, .params = 3 },
    .{ .name = "g_swaproles", .flags = 1 << 26, .params = 3 },
    .{ .name = "g_maxrounds", .flags = 1 << 27, .params = 3 },
    .{ .name = "g_gear", .flags = 1 << 28, .params = 3 },
    .{ .name = "cyclemap", .flags = 1 << 29, .params = 2 },
};

export fn SV_CallvoteEnabled(text: [*c]u8) c.qboolean {
    const val = c.Cvar_VariableIntegerValue("g_allowvote");
    for (callvotes) |p| {
        if (c.Q_stricmp(text, p.name) == 0) return @intFromBool(val & p.flags != 0);
    }
    return c.qfalse;
}

export fn SV_CheckCallvoteArgs() c.qboolean {
    for (callvotes) |p| {
        if (c.Q_stricmp(c.Cmd_Argv(1), p.name) == 0) {
            if (c.Cmd_Argc() < p.params) return c.qfalse;
            break;
        }
    }

    if (c.Q_stricmp(c.Cmd_Argv(1), "map") == 0 or c.Q_stricmp(c.Cmd_Argv(1), "nextmap") == 0) {
        var mapname: [c.MAX_QPATH]u8 = undefined;
        c.SV_GetMapSoundingLike(&mapname, c.Cmd_Argv(2), mapname.len);
        if (mapname[0] == 0) return c.qfalse;
    } else if (c.Q_stricmp(c.Cmd_Argv(1), "kick") == 0 or c.Q_stricmp(c.Cmd_Argv(1), "clientkick") == 0) {
        if (c.SV_GetPlayerByParam(c.Cmd_Argv(2)) == null) return c.qfalse;
    } else if (c.Q_stricmp(c.Cmd_Argv(1), "g_gametype") == 0) {
        const val = c.atoi(c.Cmd_Argv(2));
        if (val < c.GT_FFA or val == c.GT_SINGLE_PLAYER or c.GT_FREEZE < val) return c.qfalse;
    }
    return c.qtrue;
}

export fn SV_GetClientTeam(slot: c_int) c_int {
    return c.SV_GameClientNum(slot).*.persistant[c.PERS_TEAM];
}

export fn SV_GetMatchState() c_int {
    return c.atoi(sv.configstrings[1005]);
}

export fn SV_IsClientGhost(cl: *c.client_t) c.qboolean {
    if (sv_gametype.*.integer != c.GT_JUMP) return c.qfalse;
    return @intFromBool(0 < c.atoi(c.Info_ValueForKey(&cl.userinfo, "cg_ghost")));
}

// ---- commands to the clients ---------------------------------------------

var expanded: [1024]u8 = undefined;

/// Newlines as "\n", so a line prints as one
export fn SV_ExpandNewlines(in: [*c]u8) [*c]u8 {
    var l: usize = 0;
    var p = in;
    while (p[0] != 0 and l < expanded.len - 3) : (p += 1) {
        if (p[0] == '\n') {
            expanded[l] = '\\';
            expanded[l + 1] = 'n';
            l += 2;
        } else {
            expanded[l] = p[0];
            l += 1;
        }
    }
    expanded[l] = 0;
    return &expanded;
}

/// The command goes to the client, before any snapshot after it.  A client
/// that would lose one it hasn't acknowledged yet is dropped (at exactly one
/// too many, so the news of its leaving doesn't drop it again).
export fn SV_AddServerCommand(client: *c.client_t, cmd: [*c]const u8) void {
    if (client.state < c.CS_PRIMED) return;
    client.reliableSequence +%= 1;
    if (client.reliableSequence -% client.reliableAcknowledge == c.MAX_RELIABLE_COMMANDS + 1) {
        Com_Printf("===== pending server commands =====\n");
        var i = client.reliableAcknowledge +% 1;
        while (i <= client.reliableSequence) : (i +%= 1) {
            Com_Printf("cmd %5d: %s\n", i, &client.reliableCommands[cast(usize, i & (c.MAX_RELIABLE_COMMANDS - 1))]);
        }
        Com_Printf("cmd %5d: %s\n", i, cmd);
        c.SV_DropClient(client, "Server command overflow");
        return;
    }
    const index: usize = cast(usize, client.reliableSequence & (c.MAX_RELIABLE_COMMANDS - 1));
    c.Q_strncpyz(&client.reliableCommands[index], cmd, @sizeOf(@TypeOf(client.reliableCommands[index])));
}

/// SV_SendServerCommand, after the C has made the command: to one client, or
/// with none to all of them (and a "print" to the console of a dedicated
/// server)
export fn SV_SendServerCommandString(cl: ?*c.client_t, message: [*c]const u8) void {
    // longer ones break the clients (q3msgboom)
    if (1022 < c.strlen(message)) return;
    if (cl) |client| {
        SV_AddServerCommand(client, message);
        return;
    }
    if (c.com_dedicated.*.integer != 0 and c.strncmp(message, "print", 5) == 0) {
        Com_Printf("broadcast: %s\n", SV_ExpandNewlines(@constCast(message)));
    }
    for (slots.all()) |*client| SV_AddServerCommand(client, message);
}

// ---- master servers ------------------------------------------------------

/// A heartbeat to the masters every few minutes, only from "dedicated 2"
export fn SV_MasterHeartbeat() void {
    if (c.com_dedicated == null or c.com_dedicated.*.integer != 2) return;
    if (svs.time < svs.nextHeartbeatTime) return;
    svs.nextHeartbeatTime = svs.time +% heartbeat_msec;

    if (use_auth and gvm != null) _ = c.VM_Call(gvm, c.GAME_AUTHSERVER_HEARTBEAT);

    for (&sv_master, &master_adr) |master, *adr| {
        if (master.*.string[0] == 0) continue;

        // resolved again only when the name changes
        if (master.*.modified != 0) {
            master.*.modified = c.qfalse;
            Com_Printf("Resolving %s\n", master.*.string);
            if (c.NET_StringToAdr(master.*.string, adr) == 0) {
                Com_Printf("Couldn't resolve address: %s\n", master.*.string);
                c.Cvar_Set(master.*.name, "");
                master.*.modified = c.qfalse;
                continue;
            }
            if (c.strchr(master.*.string, ':') == null) {
                adr.port = @bitCast(c.BigShort(c.PORT_MASTER));
            }
            Com_Printf("%s resolved to %i.%i.%i.%i:%i\n", master.*.string, @as(c_int, adr.ip[0]), @as(c_int, adr.ip[1]), @as(c_int, adr.ip[2]), @as(c_int, adr.ip[3]), @as(c_int, c.BigShort(@as(c_short, @bitCast(adr.port)))));
        }
        Com_Printf("Sending heartbeat to %s\n", master.*.string);
        NET_OutOfBandPrint(c.NS_SERVER, adr.*, "heartbeat %s\n", heartbeat_game);
    }
}

/// Two heartbeats at once, which the masters will poll and find nobody at.
/// There is no game to tell if the server ends between two maps, as when the
/// next one can't be loaded; calling it all the same was an error within that
/// error, which ended the program.
export fn SV_MasterShutdown() void {
    svs.nextHeartbeatTime = -9999;
    SV_MasterHeartbeat();
    svs.nextHeartbeatTime = -9999;
    SV_MasterHeartbeat();
    if (use_auth and gvm != null) _ = c.VM_Call(gvm, c.GAME_AUTHSERVER_SHUTDOWN);
}

// ---- packets without a connection ----------------------------------------

fn singlePlayer() bool {
    return c.Cvar_VariableValue("g_gametype") == cast(f32, c.GT_SINGLE_PLAYER);
}

/// getstatus: the serverinfo and the players, with the asker's challenge
export fn SVC_Status(from: c.netadr_t) void {
    if (singlePlayer()) return;

    var infostring: [c.MAX_INFO_STRING]u8 = undefined;
    c.Q_strncpyz(&infostring, c.Cvar_InfoString(c.CVAR_SERVERINFO), infostring.len);
    // so masters can tell a reply to them from a spoofed one
    _ = c.Info_SetValueForKey(&infostring, "challenge", c.Cmd_Argv(1));

    var status: [c.MAX_MSGLEN]u8 = undefined;
    status[0] = 0;
    var length: usize = 0;
    for (slots.all(), 0..) |*cl, i| {
        if (cl.state < c.CS_CONNECTED) continue;
        const ps = c.SV_GameClientNum(cast(c_int, i));
        var player: [1024]u8 = undefined;
        _ = c.Com_sprintf(&player, player.len, "%i %i \"%s\"\n", ps.*.persistant[c.PERS_SCORE], cl.ping, &cl.name);
        const n = c.strlen(&player);
        if (status.len <= length + n) break; // no room for more
        @memcpy(status[length..][0 .. n + 1], player[0 .. n + 1]);
        length += n;
    }
    NET_OutOfBandPrint(c.NS_SERVER, from, "statusResponse\n%s\n%s", &infostring, &status);
}

/// getinfo: a short summary, enough to decide on a getstatus
export fn SVC_Info(from: c.netadr_t) void {
    if (singlePlayer() or c.Cvar_VariableValue("ui_singlePlayerActive") != 0) return;
    // a challenge longer than this broke the infostring (Luigi Auriemma)
    if (128 < c.strlen(c.Cmd_Argv(1))) return;

    // the reserved slots don't count
    var count: c_int = 0;
    var bots: c_int = 0;
    const all = slots.all();
    const first: usize = cast(usize, std.math.clamp(sv_privateClients.*.integer, 0, cast(c_int, all.len)));
    for (all[first..]) |*cl| {
        if (cl.state < c.CS_CONNECTED) continue;
        count += 1;
        if (cl.netchan.remoteAddress.type == c.NA_BOT) bots += 1;
    }

    var infostring: [c.MAX_INFO_STRING]u8 = undefined;
    infostring[0] = 0;
    const s = &infostring;
    _ = c.Info_SetValueForKey(s, "challenge", c.Cmd_Argv(1));
    _ = c.Info_SetValueForKey(s, "protocol", va("%i", @as(c_int, c.PROTOCOL_VERSION)));
    _ = c.Info_SetValueForKey(s, "hostname", sv_hostname.*.string);
    _ = c.Info_SetValueForKey(s, "mapname", sv_mapname.*.string);
    _ = c.Info_SetValueForKey(s, "clients", va("%i", count));
    _ = c.Info_SetValueForKey(s, "bots", va("%i", bots));
    _ = c.Info_SetValueForKey(s, "sv_maxclients", va("%i", svs.numClients -% sv_privateClients.*.integer));
    _ = c.Info_SetValueForKey(s, "gametype", va("%i", sv_gametype.*.integer));
    _ = c.Info_SetValueForKey(s, "pure", va("%i", sv_pure.*.integer));
    if (use_auth) _ = c.Info_SetValueForKey(s, "auth", c.Cvar_VariableString("auth"));
    if (c.Cvar_VariableValue("g_needpass") == 1) _ = c.Info_SetValueForKey(s, "password", va("%i", @as(c_int, 1)));
    if (sv_minPing.*.integer != 0) _ = c.Info_SetValueForKey(s, "minPing", va("%i", sv_minPing.*.integer));
    if (sv_maxPing.*.integer != 0) _ = c.Info_SetValueForKey(s, "maxPing", va("%i", sv_maxPing.*.integer));
    const gamedir = c.Cvar_VariableString("fs_game");
    if (gamedir[0] != 0) _ = c.Info_SetValueForKey(s, "game", gamedir);
    _ = c.Info_SetValueForKey(s, "modversion", c.Cvar_VariableString("g_modversion"));
    NET_OutOfBandPrint(c.NS_SERVER, from, "infoResponse\n%s", s);
}

/// What an rcon printed, back to whoever sent it
export fn SV_FlushRedirect(outputbuf: [*c]u8) void {
    NET_OutOfBandPrint(c.NS_SERVER, svs.redirectAddress, "print\n%s", outputbuf);
}

/// An rcon command for the game: "veto" also ends the wait for the next vote
export fn SV_ParseGameRemoteCommand(text: [*c]u8) void {
    c.Cmd_TokenizeString(text);
    if (c.Cmd_Argc() == 0) return;
    if (c.Q_stricmp(c.Cmd_Argv(0), "veto") == 0) {
        sv.lastVoteTime = svs.time -% sv_callvoteWaitTime.*.integer *% 1000;
    }
}

/// rconrecovery <recovery password>: the rcon password, to whoever knows
/// the other one.  A bad password at most every 600 ms, a good one every 180.
export fn SVC_RconRecoveryRemoteCommand(from: c.netadr_t, msg: ?*c.msg_t) void {
    _ = msg;
    const time: c_uint = @bitCast(c.Com_Milliseconds());
    const pass = sv_rconRecoveryPassword.*.string;
    const valid = c.strlen(pass) != 0 and c.strcmp(c.Cmd_Argv(1), pass) == 0;
    if (!valid) {
        // a bad one right after another: not even into the log
        if (time -% rcon_recovery_last < 600) return;
        Com_Printf("Bad rcon recovery from %s:\n%s\n", c.NET_AdrToString(from), c.Cmd_Argv(2));
    } else {
        if (time -% rcon_recovery_last < 180) return;
        Com_Printf("Rcon recovery from %s:\n%s\n", c.NET_AdrToString(from), c.Cmd_Argv(2));
    }
    rcon_recovery_last = time;

    var outputbuf: [outputbuf_length]u8 = undefined;
    svs.redirectAddress = from;
    c.Com_BeginRedirect(&outputbuf, outputbuf_length, &SV_FlushRedirect);
    if (c.strlen(sv_rconPassword.*.string) == 0) {
        Com_Printf("No rcon recovery password set on the server.\n");
    } else if (!valid) {
        Com_Printf("Bad rcon recovery password.\n");
    } else {
        Com_Printf("rconpassword: %s\n", sv_rconPassword.*.string);
    }
    c.Com_EndRedirect();
}

/// rcon <password> <command>: the command runs, and what it prints goes back.
/// A bad password at most every 600 ms, a good one every 180, except from
/// this machine and rconAllowedSpamIP.
export fn SVC_RemoteCommand(from: c.netadr_t, msg: ?*c.msg_t) void {
    _ = msg;
    const time: c_uint = @bitCast(c.Com_Milliseconds());

    var spam_adr = std.mem.zeroes(c.netadr_t);
    _ = c.NET_StringToAdr(sv_rconAllowedSpamIP.*.string, &spam_adr);
    const limited = (c.strlen(sv_rconAllowedSpamIP.*.string) == 0 or c.NET_CompareBaseAdr(from, spam_adr) == 0) and
        c.NET_IsLocalAddress(from) == 0;

    const pass = sv_rconPassword.*.string;
    const valid = c.strlen(pass) != 0 and c.strcmp(c.Cmd_Argv(1), pass) == 0;
    if (!valid) {
        // a bad one right after another: not even into the log
        if (limited and time -% rcon_last < 600) return;
        Com_Printf("Bad rcon from %s:\n%s\n", c.NET_AdrToString(from), c.Cmd_Argv(2));
    } else {
        if (limited and time -% rcon_last < 180) return;
        Com_Printf("Rcon from %s:\n%s\n", c.NET_AdrToString(from), c.Cmd_Argv(2));
    }
    rcon_last = time;

    var outputbuf: [outputbuf_length]u8 = undefined;
    svs.redirectAddress = from;
    c.Com_BeginRedirect(&outputbuf, outputbuf_length, &SV_FlushRedirect);
    if (c.strlen(pass) == 0) {
        Com_Printf("No rconpassword set on the server.\n");
    } else if (!valid) {
        Com_Printf("Bad rconpassword.\n");
    } else {
        // the command as it came, past "rcon" and the password: quotes and
        // spaces as they were
        var p: [*c]u8 = c.Cmd_Cmd() + 4;
        while (p[0] == ' ') p += 1;
        while (p[0] != 0 and p[0] != ' ') p += 1;
        while (p[0] == ' ') p += 1;
        var remaining: [1024]u8 = undefined;
        remaining[0] = 0;
        c.Q_strcat(&remaining, remaining.len, p);
        SV_ParseGameRemoteCommand(&remaining);
        c.Cmd_ExecuteString(&remaining);
    }
    c.Com_EndRedirect();
}

/// Whether to ignore a getinfo or getstatus, so the server can't be used to
/// flood somebody else's address with replies: no more than 3 to the same
/// /24 network in 2 seconds, and MAX_INFO_RECEIPTS in all.  Anything but IPv4
/// (and LAN addresses) is ignored.
export fn SV_CheckDRDoS(from_: c.netadr_t) c.qboolean {
    var from = from_;
    if (c.Sys_IsLANAddress(from) != 0) return c.qfalse;

    const exact = from;
    if (from.type != c.NA_IP) return c.qtrue;
    from.ip[3] = 0;

    var global: c_int = 0;
    var specific: c_int = 0;
    var oldest: usize = 0;
    var oldest_time: c_int = 0x7fffffff;
    for (&svs.infoReceipts, 0..) |*receipt, i| {
        if (svs.time < receipt.time +% 2000) {
            // a receipt from the first moments of the server has time 0, so
            // the masters aren't ignored then
            if (receipt.time != 0) global += 1;
            if (c.NET_CompareBaseAdr(from, receipt.adr) != 0) specific += 1;
        }
        if (receipt.time < oldest_time) {
            oldest_time = receipt.time;
            oldest = i;
        }
    }

    if (global == c.MAX_INFO_RECEIPTS) {
        if (drdos_global_log +% 1000 <= svs.time) {
            Com_Printf("Detected flood of getinfo/getstatus connectionless packets.\n");
            drdos_global_log = svs.time;
        }
        return c.qtrue;
    }
    if (3 <= specific) {
        if (drdos_specific_log +% 1000 <= svs.time) {
            Com_DPrintf("Possible DRDoS attack to address %i.%i.%i.%i, ignoring getinfo/getstatus connectionless packet\n", @as(c_int, exact.ip[0]), @as(c_int, exact.ip[1]), @as(c_int, exact.ip[2]), @as(c_int, exact.ip[3]));
            drdos_specific_log = svs.time;
        }
        return c.qtrue;
    }

    svs.infoReceipts[oldest].adr = from;
    svs.infoReceipts[oldest].time = svs.time;
    return c.qfalse;
}

/// A packet that starts with four 0xff, from anyone: clients in the game
/// send them too
export fn SV_ConnectionlessPacket(from: c.netadr_t, msg: *c.msg_t) void {
    c.MSG_BeginReadingOOB(msg);
    _ = c.MSG_ReadLong(msg); // the -1

    if (c.Q_strncmp("connect", @ptrCast(msg.data + 4), 7) == 0) c.Huff_Decompress(msg, 12);

    const s = c.MSG_ReadStringLine(msg);
    c.Cmd_TokenizeString(s);
    const cmd = c.Cmd_Argv(0);
    Com_DPrintf("SV packet %s : %s\n", c.NET_AdrToString(from), cmd);

    if (c.Q_stricmp(cmd, "getstatus") == 0) {
        if (SV_CheckDRDoS(from) != 0) return;
        SVC_Status(from);
    } else if (c.Q_stricmp(cmd, "getinfo") == 0) {
        if (SV_CheckDRDoS(from) != 0) return;
        SVC_Info(from);
    } else if (c.Q_stricmp(cmd, "getchallenge") == 0) {
        c.SV_GetChallenge(from);
    } else if (c.Q_stricmp(cmd, "connect") == 0) {
        c.SV_DirectConnect(from);
    } else if (c.Q_stricmp(cmd, "ipauthorize") == 0) {
        c.SV_AuthorizeIpPacket(from);
    } else if (use_auth and c.Q_stricmp(cmd, "AUTH:SV") == 0) {
        var auth = std.mem.zeroes(c.netadr_t);
        _ = c.NET_StringToAdr(sv_authServerIP.*.string, &auth);
        if (c.NET_CompareBaseAdr(from, auth) == 0) {
            Com_Printf("AUTH not from the Auth Server\n");
            return;
        }
        _ = c.VM_Call(gvm, c.GAME_AUTHSERVER_PACKET);
    } else if (c.Q_stricmp(cmd, "rcon") == 0) {
        SVC_RemoteCommand(from, msg);
    } else if (c.Q_stricmp(cmd, "rconrecovery") == 0) {
        SVC_RconRecoveryRemoteCommand(from, msg);
    } else if (c.Q_stricmp(cmd, "disconnect") == 0) {
        // a client that started a server of its own may still get the old
        // server's last messages: nothing to do
    } else {
        Com_DPrintf("bad connectionless packet from %s:\n%s\n", c.NET_AdrToString(from), s);
    }
}

/// A packet: without a connection, or to the client it comes from (by
/// address and qport, since routers change the port), or else a "disconnect"
/// back to the sender
export fn SV_PacketEvent(from: c.netadr_t, msg: *c.msg_t) void {
    if (4 <= msg.cursize and @as(*align(1) const c_int, @ptrCast(msg.data)).* == -1) {
        SV_ConnectionlessPacket(from, msg);
        return;
    }

    c.MSG_BeginReadingOOB(msg);
    _ = c.MSG_ReadLong(msg);
    const qport = c.MSG_ReadShort(msg) & 0xffff;

    for (slots.all()) |*cl| {
        if (cl.state == c.CS_FREE) continue;
        if (c.NET_CompareBaseAdr(from, cl.netchan.remoteAddress) == 0) continue;
        // more than one client from one address: the qport tells them apart
        if (cl.netchan.qport != qport) continue;
        if (cl.netchan.remoteAddress.port != from.port) {
            Com_Printf("SV_PacketEvent: fixing up a translated port\n");
            cl.netchan.remoteAddress.port = from.port;
        }
        if (c.SV_Netchan_Process(cl, msg) != 0) {
            // a zombie only has its last reliable message to acknowledge
            if (cl.state != c.CS_ZOMBIE) {
                cl.lastPacketTime = svs.time;
                c.SV_ExecuteClientMessage(cl, msg);
            }
        }
        return;
    }
    NET_OutOfBandPrint(c.NS_SERVER, from, "disconnect");
}

// ---- the frame -------------------------------------------------------------

/// Each client's ping: the average time to acknowledge its snapshots
export fn SV_CalcPings() void {
    for (slots.all(), 0..) |*cl, i| {
        if (cl.state != c.CS_ACTIVE or cl.gentity == null) {
            cl.ping = 999;
            continue;
        }
        if (cl.gentity.*.r.svFlags & c.SVF_BOT != 0) {
            cl.ping = 0;
            continue;
        }
        var total: c_int = 0;
        var count: c_int = 0;
        for (&cl.frames) |*frame| {
            if (frame.messageAcked <= 0) continue;
            count += 1;
            total +%= frame.messageAcked -% frame.messageSent;
        }
        if (count == 0) {
            cl.ping = 999;
        } else {
            cl.ping = @min(@divTrunc(total, count), 999);
        }
        if (pingfloor.ping(cl)) |ms| cl.ping = ms;
        // for the game too
        c.SV_GameClientNum(cast(c_int, i)).*.ping = cl.ping;
    }
}

/// Clients the server hasn't heard from in sv_timeout seconds are dropped
/// (after several frames, for debuggers); zombies are freed after
/// sv_zombietime.  Server time, not real time, so a debugger doesn't drop the
/// local client.
export fn SV_CheckTimeouts() void {
    const droppoint = svs.time -% 1000 *% sv_timeout.*.integer;
    const zombiepoint = svs.time -% 1000 *% sv_zombietime.*.integer;

    for (slots.all(), 0..) |*cl, i| {
        // times can be off after a map change
        if (svs.time < cl.lastPacketTime) cl.lastPacketTime = svs.time;

        if (cl.state == c.CS_ZOMBIE and cl.lastPacketTime < zombiepoint) {
            // by number: the name is gone by now
            Com_DPrintf("Going from CS_ZOMBIE to CS_FREE for client %d\n", cast(c_int, i));
            cl.state = c.CS_FREE;
            continue;
        }
        if (c.CS_CONNECTED <= cl.state and cl.lastPacketTime < droppoint) {
            cl.timeoutCount +%= 1;
            if (5 < cl.timeoutCount) {
                c.SV_DropClient(cl, "timed out");
                cl.state = c.CS_FREE; // no zombie
            }
        } else {
            cl.timeoutCount = 0;
        }
    }
}

/// Paused, which a listen server is only with one player (not counting bots)
export fn SV_CheckPaused() c.qboolean {
    if (c.cl_paused.*.integer == 0) return c.qfalse;

    var count: c_int = 0;
    for (slots.all()) |*cl| {
        if (c.CS_CONNECTED <= cl.state and cl.netchan.remoteAddress.type != c.NA_BOT) count += 1;
    }
    if (1 < count) {
        if (c.sv_paused.*.integer != 0) c.Cvar_Set("sv_paused", "0");
        return c.qfalse;
    }
    if (c.sv_paused.*.integer == 0) c.Cvar_Set("sv_paused", "1");
    return c.qtrue;
}

/// With sv_autoDemo, a server demo of each player once the match is on and
/// both teams are ready
export fn SV_CheckDemoRecording() void {
    if (sv_autoDemo.*.integer <= 0) return;
    // a match is for teams
    const gt = sv_gametype.*.integer;
    if ((gt < c.GT_TEAM and gt != c.GT_FREEZE) or gt == c.GT_JUMP) return;

    const state = SV_GetMatchState();
    if (state & c.MATCH_ON == 0 or state & c.MATCH_RR == 0 or state & c.MATCH_BR == 0) return;

    for (slots.all()) |*cl| {
        if (cl.state != c.CS_ACTIVE or cl.netchan.remoteAddress.type == c.NA_BOT or cl.demo_recording != 0) continue;
        c.Cbuf_ExecuteText(c.EXEC_NOW, va("startserverdemo %d", slotOf(cl)));
    }
}

/// msec more of real time: as many game frames as fit (a dedicated server
/// sleeps until one does), then timeouts, messages to the clients, a
/// heartbeat and demos
export fn SV_Frame(msec: c_int) void {
    // the menu kills the server with this
    if (sv_killserver.*.integer != 0) {
        c.SV_Shutdown(@constCast("Server was killed"));
        c.Cvar_Set("sv_killserver", "0");
        return;
    }
    if (c.com_sv_running.*.integer == 0) {
        // nothing to do until something is typed on the console
        if (c.com_dedicated.*.integer != 0) c.NET_Sleep(-1);
        return;
    }
    if (SV_CheckPaused() != 0) return;

    if (sv_fps.*.integer < 1) c.Cvar_Set("sv_fps", "10");
    var frame_msec = toInt(cast(f32, @divTrunc(1000, sv_fps.*.integer)) * c.com_timescale.*.value);
    // never under 1 ms
    if (frame_msec < 1) {
        c.Cvar_Set("timescale", va("%f", @as(f64, cast(f32, sv_fps.*.integer) / 1000.0)));
        frame_msec = 1;
    }

    sv.timeResidual +%= msec;
    if (c.com_dedicated.*.integer == 0) c.SV_BotFrame(sv.time +% sv.timeResidual);
    if (c.com_dedicated.*.integer != 0 and sv.timeResidual < frame_msec) {
        // until a packet comes, or it is time for a frame
        c.NET_Sleep(frame_msec -% sv.timeResidual);
        return;
    }

    NetStats_ServerTick(sv_netstats.*.integer);

    // the time would reach the 32nd bit (after 23 days): a new start, rather
    // than checks for negative times everywhere
    if (0x70000000 < svs.time) {
        c.SV_Shutdown(@constCast("Restarting server due to time wrapping"));
        c.Cbuf_AddText(va("map %s\n", c.Cvar_VariableString("mapname")));
        return;
    }
    // sooner with many players on one map
    if (0x7FFFFFFE -% svs.numSnapshotEntities <= svs.nextSnapshotEntities) {
        c.SV_Shutdown(@constCast("Restarting server due to numSnapshotEntities wrapping"));
        c.Cbuf_AddText(va("map %s\n", c.Cvar_VariableString("mapname")));
        return;
    }
    if (sv.restartTime != 0 and sv.restartTime <= sv.time) {
        sv.restartTime = 0;
        c.Cbuf_AddText("map_restart 0\n");
        return;
    }

    // infostrings that changed
    if (c.cvar_modifiedFlags & c.CVAR_SERVERINFO != 0) {
        c.SV_SetConfigstring(c.CS_SERVERINFO, c.Cvar_InfoString(c.CVAR_SERVERINFO));
        c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_SERVERINFO);
    }
    if (c.cvar_modifiedFlags & c.CVAR_SYSTEMINFO != 0) {
        c.SV_SetConfigstring(c.CS_SYSTEMINFO, c.Cvar_InfoString_Big(c.CVAR_SYSTEMINFO));
        c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_SYSTEMINFO);
    }

    const start_time = if (c.com_speeds.*.integer != 0) milliseconds() else 0;

    SV_CalcPings();
    if (c.com_dedicated.*.integer != 0) c.SV_BotFrame(sv.time);

    // the game in frames of frame_msec
    while (frame_msec <= sv.timeResidual) {
        fairmode.run();
        sv.timeResidual -= frame_msec;
        svs.time +%= frame_msec;
        sv.time +%= frame_msec;
        _ = c.VM_Call(gvm, c.GAME_RUN_FRAME, sv.time);
    }

    fairmode.frame();
    if (c.com_speeds.*.integer != 0) c.time_game = milliseconds() -% start_time;

    SV_CheckTimeouts();
    c.SV_CheckClientUserinfoTimer();
    c.SV_SendClientMessages();
    SV_MasterHeartbeat();
    SV_CheckDemoRecording();
}

/// Sys_Milliseconds: a function, but on Windows a pointer to one
pub const milliseconds = if (builtin.os.tag == .windows) struct {
    extern var Sys_Milliseconds: ?*const fn () callconv(.c) c_int;
    fn get() c_int {
        return Sys_Milliseconds.?();
    }
}.get else c.Sys_Milliseconds;
