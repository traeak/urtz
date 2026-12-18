//! The server's operator commands, in Zig (port of code/server/sv_ccmds.c):
//! kick, map, map_restart, status, say, tell, the server-side demos and the
//! rest that rcon and the console run, and how a player is found by slot or
//! name.
//!
//! The same as the C, which src/server/main_test.zig compares against, with
//! these bugs fixed the same way:
//!  - say and tell copied the prefix and the text into 1024 bytes without a
//!    limit, and a text of a lone quote wrote before its start.
//!  - kick kept its reason in va(), which the drop of a client being
//!    recorded uses again (to stop the demo): "kick all <reason>" with clients
//!    being recorded could give those kicked later "stopserverdemo <slot>"
//!    as the reason.
//!  - An empty client ("kick \"\"") was slot 0, and so was a number past an
//!    int's range ("kick 4294967296").
//!  - Maps matching past the eight shown never said "...and more".
//!  - A demo that couldn't be named or opened was still marked as recording,
//!    to file 0.
//!  - A demo's file name could be left without an end (on Windows) when the
//!    name was given.
//!  - The demo notice was given to printf as the format.
//!  - The last byte of a demo's message was left as whatever was in memory
//!    when the message ended on a byte.
//!
//! Known and not fixed (the same in both): forcecvar reads its arguments
//! again for each client, after the game has run for the one before.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("server_c");
const m = @import("main.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn va(format: [*:0]const u8, ...) [*c]u8;
extern fn SV_BroadcastMessageToClient(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;
extern fn SV_SendServerCommand(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;

const use_auth = @hasDecl(c, "USE_AUTH");
const demo42 = @hasDecl(c, "USE_DEMO_FORMAT_42");

fn running() bool {
    if (c.com_sv_running.*.integer != 0) return true;
    Com_Printf("Server is not running\n");
    return false;
}

fn clients() []c.client_t {
    return m.svs.clients[0..@intCast(@max(m.sv_maxclients.*.integer, 0))];
}

fn slotOf(client: *const c.client_t) c_int {
    return @intCast(client - m.svs.clients);
}

fn argv(n: c_int) [*:0]u8 {
    return c.Cmd_Argv(n);
}

fn is(s: [*:0]const u8, what: [*:0]const u8) bool {
    return c.Q_stricmp(s, what) == 0;
}

fn isBot(client: *const c.client_t) bool {
    return client.netchan.remoteAddress.type == c.NA_BOT;
}

// ---- finding a player ----------------------------------------------------

/// A slot number, or else a name (without its colours) or auth name, whole
/// or a part of one that only one player has
fn findPlayer(s: [*:0]const u8) ?*c.client_t {
    if (s[0] == 0) {
        Com_Printf("No client specified\n");
        return null;
    }
    var i: usize = 0;
    while ('0' <= s[i] and s[i] <= '9') i += 1;

    if (s[i] == 0) {
        // past 9 digits atoi() is out of an int's range
        if (9 < i) {
            Com_Printf("Bad client slot: %s\n", s);
            return null;
        }
        const idnum = c.atoi(s);
        if (idnum < 0 or m.sv_maxclients.*.integer <= idnum) {
            Com_Printf("Bad client slot: %i\n", idnum);
            return null;
        }
        const client = &m.svs.clients[@intCast(idnum)];
        if (client.state == c.CS_FREE) {
            Com_Printf("Client in slot %i is not connected\n", idnum);
            return null;
        }
        return client;
    }

    var matches: [c.MAX_CLIENTS]*c.client_t = undefined;
    var count: usize = 0;
    var name: [c.MAX_NAME_LENGTH]u8 = undefined;
    for (clients()) |*client| {
        if (client.state == c.CS_FREE) continue;
        c.Q_strncpyz(&name, &client.name, name.len);
        _ = c.Q_CleanStr(&name);

        if (c.Q_stricmp(&name, s) == 0 or (use_auth and c.Q_stricmp(&client.auth, s) == 0)) {
            matches[0] = client;
            count = 1;
            break;
        }
        if (c.Q_strisub(&name, s) != 0) {
            matches[count] = client;
            count += 1;
        }
    }

    if (count == 0) {
        Com_Printf("No client found matching %s\n", s);
        return null;
    }
    if (1 < count) {
        Com_Printf("Multiple clients found matching %s:\n", s);
        for (matches[0..count]) |client| {
            c.Q_strncpyz(&name, &client.name, name.len);
            Com_Printf(" %2d: [%s]\n", slotOf(client), &name);
        }
        return null;
    }
    return matches[0];
}

/// SV_GetPlayerByParam
export fn SV_GetPlayerByParam(s: ?[*:0]const u8) ?*c.client_t {
    if (c.com_sv_running.*.integer == 0) return null;
    const str = s orelse {
        Com_Printf("No client specified\n");
        return null;
    };
    return findPlayer(str);
}

/// SV_GetPlayerByHandle: the player Cmd_Argv(1) names
fn playerByHandle() ?*c.client_t {
    if (c.com_sv_running.*.integer == 0) return null;
    if (c.Cmd_Argc() < 2) {
        Com_Printf("No client specified\n");
        return null;
    }
    return findPlayer(argv(1));
}

var maplist: [c.MAX_MAPLIST_STRING]u8 = undefined;

fn mapBefore(_: void, a: [*:0]u8, b: [*:0]u8) bool {
    return c.strcmp(a, b) < 0;
}

/// SV_GetMapSoundingLike: the map named, or the one map whose name holds it
export fn SV_GetMapSoundingLike(dest: [*]u8, s: [*:0]const u8, size: c_int) void {
    var expanded: [c.MAX_QPATH]u8 = undefined;
    Com_sprintf(&expanded, expanded.len, "maps/%s.bsp", s);
    if (0 < c.FS_ReadFile(&expanded, null)) {
        c.Q_strncpyz(dest, s, size);
        return;
    }

    const mapcount = c.FS_GetFileList("maps", ".bsp", &maplist, maplist.len);
    if (mapcount == 0) {
        Com_Printf("ERROR: Could not retrieve maplist!\n");
        dest[0] = 0;
        return;
    }

    var matches: [c.MAX_MAPLIST_SIZE][*:0]u8 = undefined;
    var count: usize = 0;
    var search: [*:0]u8 = @ptrCast(&maplist);
    var i: c_int = 0;
    while (i < mapcount) : (i += 1) {
        const len = std.mem.len(search);
        c.COM_StripExtension(search, search);
        if (c.Q_strisub(search, s) != 0) {
            if (count < matches.len) matches[count] = search;
            count += 1;
        }
        search += len + 1;
    }

    if (count == 0) {
        Com_Printf("Could not find any map matching %s%s%s\n", c.S_COLOR_YELLOW, s, c.S_COLOR_WHITE);
        dest[0] = 0;
        return;
    }
    if (1 < count) {
        Com_Printf("Maps found matching %s%s%s:\n", c.S_COLOR_YELLOW, s, c.S_COLOR_WHITE);
        const shown = matches[0..@min(count, matches.len)];
        std.mem.sort([*:0]u8, shown, {}, mapBefore);
        for (shown, 1..) |map, n| Com_Printf(" %2d: [%s]\n", @as(c_int, @intCast(n)), map);
        if (matches.len < count) Com_Printf("...and more\n");
        dest[0] = 0;
        return;
    }
    c.Q_strncpyz(dest, matches[0], size);
}

// ---- the commands --------------------------------------------------------

/// SV_Map_f: map, devmap, spmap and spdevmap
fn SV_Map_f() callconv(.c) void {
    if (c.Cmd_Argc() < 2) return;

    var mapname: [c.MAX_QPATH]u8 = undefined;
    SV_GetMapSoundingLike(&mapname, argv(1), mapname.len);
    if (mapname[0] == 0) return;

    // force latched values to get set
    _ = c.Cvar_Get("g_gametype", "0", c.CVAR_SERVERINFO | c.CVAR_USERINFO | c.CVAR_LATCH);

    const cmd = argv(0);
    var cheat = false;
    var kill_bots = false;
    if (c.Q_stricmpn(cmd, "sp", 2) == 0) {
        c.Cvar_SetValue("g_gametype", @floatFromInt(c.GT_SINGLE_PLAYER));
        c.Cvar_SetValue("g_doWarmup", 0);
        // may not set sv_maxclients directly, always set latched
        _ = c.Cvar_SetLatched("sv_maxclients", "8");
        kill_bots = true;
    } else {
        if (is(cmd, "devmap") or is(cmd, "spdevmap")) {
            cheat = true;
            kill_bots = true;
        }
        if (m.sv_gametype.*.integer == c.GT_SINGLE_PLAYER) c.Cvar_SetValue("g_gametype", @floatFromInt(c.GT_FFA));
    }

    c.SV_SpawnServer(&mapname, @intFromBool(kill_bots));

    // cheats only on a map started with devmap
    c.Cvar_Set("sv_cheats", if (cheat) "1" else "0");
}

/// SV_MapRestart_f: the level again, without a new gamestate, so all start
/// at once whatever their load times
fn SV_MapRestart_f() callconv(.c) void {
    // not twice in the same frame
    if (c.com_frameTime == m.sv.serverId) return;
    if (!running()) return;
    if (m.sv.restartTime != 0) return;

    const delay: c_int = if (1 < c.Cmd_Argc()) c.atoi(argv(1)) else 5;
    if (delay != 0 and c.Cvar_VariableValue("g_doWarmup") == 0) {
        m.sv.restartTime = m.sv.time +% delay *% 1000;
        c.SV_SetConfigstring(c.CS_WARMUP, va("%i", m.sv.restartTime));
        return;
    }

    // a change of sv_maxclients or the gametype needs the map loaded again
    if (m.sv_maxclients.*.modified != 0 or m.sv_gametype.*.modified != 0) {
        var mapname: [c.MAX_QPATH]u8 = undefined;
        Com_Printf("variable change -- restarting\n");
        c.Q_strncpyz(&mapname, c.Cvar_VariableString("mapname"), mapname.len);
        c.SV_SpawnServer(&mapname, c.qfalse);
        return;
    }

    // clients see a map_restart by this bit
    m.svs.snapFlagServerBit ^= c.SNAPFLAG_SERVERCOUNT;

    // a new serverid, but not restartedServerId, or two map_restarts go wrong
    m.sv.serverId = c.com_frameTime;
    c.Cvar_Set("sv_serverid", va("%i", m.sv.serverId));

    // clients still loading the map get the time to start from
    for (clients()) |*client| {
        if (client.state == c.CS_PRIMED) client.oldServerTime = m.sv.restartTime;
    }

    // the game starts again in place; not SS_LOADING for long, so changed
    // configstrings go out as updates
    m.sv.state = c.SS_LOADING;
    m.sv.restarting = c.qtrue;
    c.SV_RestartGameProgs();

    // a few frames to settle
    for (0..3) |_| {
        _ = c.VM_Call(m.gvm, c.GAME_RUN_FRAME, m.sv.time);
        m.sv.time +%= 100;
        m.svs.time +%= 100;
    }
    m.sv.state = c.SS_GAME;
    m.sv.restarting = c.qfalse;

    // everyone connects and begins again
    for (clients(), 0..) |*client, i| {
        if (client.state < c.CS_CONNECTED) continue;
        const bot: c_int = @intFromBool(isBot(client));
        c.SV_AddServerCommand(client, "map_restart\n");

        // again, but not for the first time
        const denied = c.VM_ExplicitArgString(m.gvm, c.VM_Call(m.gvm, c.GAME_CLIENT_CONNECT, @as(c_int, @intCast(i)), @as(c_int, c.qfalse), bot));
        if (denied != null) {
            // it was connected before, so this shouldn't happen
            c.SV_DropClient(client, denied);
            Com_Printf("SV_MapRestart_f(%d): dropped client %i - denied!\n", delay, @as(c_int, @intCast(i)));
            continue;
        }
        // one still loading starts without the last map's command
        c.SV_ClientEnterWorld(client, if (client.state == c.CS_ACTIVE) &client.lastUsercmd else null);
    }

    // a frame for the game to see everyone
    _ = c.VM_Call(m.gvm, c.GAME_RUN_FRAME, m.sv.time);
    m.sv.time +%= 100;
    m.svs.time +%= 100;
}

/// SV_Kick_f: kick and clientkick
fn SV_Kick_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() < 2 or 3 < c.Cmd_Argc()) {
        Com_Printf("Usage: kick <client> [<reason>]\n" ++
            "       kick all [<reason>] = kick everyone\n" ++
            "       kick allbots = kick all bots\n");
        return;
    }

    // not in va(): dropping a client being recorded uses it again
    var reason: [c.MAX_STRING_CHARS]u8 = undefined;
    if (c.Cmd_Argc() == 3) {
        Com_sprintf(&reason, reason.len, "was kicked: %s", argv(2));
    } else {
        c.Q_strncpyz(&reason, "was kicked", reason.len);
    }

    if (is(argv(1), "all")) {
        for (clients()) |*client| {
            if (client.state == c.CS_FREE) continue;
            if (client.netchan.remoteAddress.type == c.NA_LOOPBACK) continue;
            c.SV_DropClient(client, &reason);
            client.lastPacketTime = m.svs.time;
        }
    } else if (is(argv(1), "allbots")) {
        for (clients()) |*client| {
            if (client.state == c.CS_FREE) continue;
            if (!isBot(client)) continue;
            c.SV_DropClient(client, &reason);
            client.lastPacketTime = m.svs.time;
        }
    } else {
        const client = playerByHandle() orelse return;
        if (client.netchan.remoteAddress.type == c.NA_LOOPBACK) {
            SV_BroadcastMessageToClient(null, "Cannot kick host client");
            return;
        }
        c.SV_DropClient(client, &reason);
        client.lastPacketTime = m.svs.time;
    }
}

/// SV_Teleport_f: a player to another, or to a place (jump mode only)
fn SV_Teleport_f() callconv(.c) void {
    if (!running()) return;
    if (m.sv_gametype.*.integer != c.GT_JUMP) return;
    if (c.Cmd_Argc() != 3 and c.Cmd_Argc() != 5) {
        Com_Printf("Usage: teleport <client> <target>\n" ++
            "       teleport <client> <x> <y> <z>\n");
        return;
    }

    const cl1 = playerByHandle() orelse return;
    // not during a jump run
    if (cl1.ready != 0) return;
    const ps1 = c.SV_GameClientNum(slotOf(cl1));

    var origin: c.vec3_t = undefined;
    var cl2: ?*c.client_t = null;
    if (c.Cmd_Argc() == 3) {
        const target = SV_GetPlayerByParam(argv(2)) orelse return;
        if (target.ready != 0) {
            SV_BroadcastMessageToClient(cl1, "%s is currently doing a jump run", &target.name);
            return;
        }
        origin = c.SV_GameClientNum(slotOf(target)).*.origin;
        cl2 = target;
    } else {
        for (&origin, 2..) |*o, n| o.* = @floatCast(c.atof(argv(@intCast(n))));
    }

    ps1.*.origin = origin;
    ps1.*.velocity = .{ 0, 0, 0 };

    SV_BroadcastMessageToClient(cl1, "You have been successfully teleported");
    // and tell the one teleported to
    if (cl2) |target| SV_BroadcastMessageToClient(target, "%s has been teleported to you", &cl1.name);
}

fn printPosition(slot: c_int) void {
    const ps = c.SV_GameClientNum(slot);
    Com_Printf("%3i - %12f - %12f - %12f\n", slot, @as(f64, ps.*.origin[0]), @as(f64, ps.*.origin[1]), @as(f64, ps.*.origin[2]));
}

/// SV_Position_f: where players are
fn SV_Position_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: position <client-or-all>\n");
        return;
    }
    if (is(argv(1), "all")) {
        for (clients(), 0..) |*client, i| {
            if (client.state == c.CS_FREE) continue;
            printPosition(@intCast(i));
        }
    } else {
        const client = playerByHandle() orelse return;
        printPosition(slotOf(client));
    }
}

/// SV_SendClientCommand_f: a reliable command to a player, or to everyone
fn SV_SendClientCommand_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() < 3 or c.strlen(argv(2)) == 0) {
        Com_Printf("Usage: sendclientcommand <client> <command>\n" ++
            "       sendclientcommand all <command> = send to everyone\n");
        return;
    }
    const cmd = c.Cmd_ArgsFromRaw(2);
    if (is(argv(1), "all")) {
        SV_SendServerCommand(null, "%s", cmd);
    } else {
        const client = playerByHandle() orelse return;
        SV_SendServerCommand(client, "%s", cmd);
    }
}

/// SV_Spoof_f: a command to the game as if a player had sent it
fn SV_Spoof_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() < 3 or c.strlen(argv(2)) == 0) {
        Com_Printf("Usage: spoof <client> <command>\n");
        return;
    }
    const client = playerByHandle() orelse return;
    c.Cmd_TokenizeString(c.Cmd_ArgsFromRaw(2));
    _ = c.VM_Call(m.gvm, c.GAME_CLIENT_COMMAND, slotOf(client));
}

/// SV_ForceCvar_f_helper: Cmd_Argv(2) set to Cmd_Argv(3) in a player's
/// userinfo
fn forceCvar(client: *c.client_t) void {
    if (client.state < c.CS_CONNECTED) return;

    // an empty value takes the key out
    const ret = c.Info_SetValueForKey(&client.userinfo, argv(2), argv(3));
    if (0 < ret) {
        // too long: out again, and the userinfo is as good as before
        _ = c.Info_SetValueForKey(&client.userinfo, argv(2), "");
        return;
    }
    // characters that can't be in one: the operator has been told
    if (ret < 0) return;

    c.SV_UserinfoChanged(client);
    // and the game may change it
    _ = c.VM_Call(m.gvm, c.GAME_CLIENT_USERINFO_CHANGED, slotOf(client));
}

/// SV_ForceCvar_f
fn SV_ForceCvar_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() != 4 or c.strlen(argv(2)) == 0) {
        Com_Printf("Usage: forcecvar <client> <cvar> <value>\n" ++
            "       forcecvar allbots <cvar> <value> = force for all the bots\n" ++
            "       forcecvar all <cvar> <value> = force for everyone\n");
        return;
    }
    if (is(argv(1), "all")) {
        for (clients()) |*client| {
            if (client.state != c.CS_FREE) forceCvar(client);
        }
    } else if (is(argv(1), "allbots")) {
        for (clients()) |*client| {
            if (client.state != c.CS_FREE and isBot(client)) forceCvar(client);
        }
    } else {
        forceCvar(playerByHandle() orelse return);
    }
}

fn pad(width: c_int, len: usize) void {
    var n: c_int = width - @as(c_int, @intCast(@min(len, 1 << 20)));
    while (0 < n) : (n -= 1) Com_Printf(" ");
}

/// SV_Status_f
fn SV_Status_f() callconv(.c) void {
    if (!running()) return;

    Com_Printf("map: %s\n", m.sv_mapname.*.string);
    Com_Printf("num score ping name            lastmsg address               qport rate\n");
    Com_Printf("--- ----- ---- --------------- ------- --------------------- ----- -----\n");

    var name: [c.MAX_NAME_LENGTH]u8 = undefined;
    for (clients(), 0..) |*client, i| {
        if (client.state == c.CS_FREE) continue;
        const slot: c_int = @intCast(i);
        Com_Printf("%3i ", slot);
        Com_Printf("%5i ", c.SV_GameClientNum(slot).*.persistant[c.PERS_SCORE]);

        if (client.state == c.CS_CONNECTED) {
            Com_Printf("CNCT ");
        } else if (client.state == c.CS_ZOMBIE) {
            Com_Printf("ZMBI ");
        } else {
            Com_Printf("%4i ", @min(client.ping, 9999));
        }

        // without colours, which would spoil the columns
        c.Q_strncpyz(&name, &client.name, name.len);
        _ = c.Q_CleanStr(&name);
        Com_Printf("%s", &name);
        Com_Printf("^7");
        pad(16, c.strlen(&name));

        Com_Printf("%7i ", m.svs.time -% client.lastPacketTime);
        const s = c.NET_AdrToString(client.netchan.remoteAddress);
        Com_Printf("%s", s);
        pad(22, c.strlen(s));

        Com_Printf("%5i", @as(c_int, client.netchan.qport));
        Com_Printf(" %5i", client.rate);
        Com_Printf("\n");
    }
    Com_Printf("\n");
}

/// The text of say or tell: without the quotes it may be in, after the prefix
fn chatText(text: *[1024]u8, prefix: [*c]const u8, args: [*c]u8) void {
    var p = args;
    if (p[0] == '"') {
        p += 1;
        const n = c.strlen(p);
        if (n != 0) p[n - 1] = 0;
    }
    c.Q_strncpyz(text, prefix, text.len);
    c.Q_strcat(text, text.len, p);
}

/// SV_ConSay_f: say, from the server to everyone
fn SV_ConSay_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() < 2) return;
    var text: [1024]u8 = undefined;
    chatText(&text, m.sv_sayPrefix.*.string, c.Cmd_Args());
    SV_SendServerCommand(null, "chat \"%s\n\"", &text);
}

/// SV_ConTell_f: tell, from the server to one player
fn SV_ConTell_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() < 3) {
        Com_Printf("Usage: tell <client> <text>\n");
        return;
    }
    const client = playerByHandle() orelse return;
    var text: [1024]u8 = undefined;
    chatText(&text, m.sv_tellPrefix.*.string, c.Cmd_ArgsFrom(2));
    SV_SendServerCommand(client, "chat \"%s\n\"", &text);
}

/// SV_Heartbeat_f: a heartbeat to the masters at the next frame
export fn SV_Heartbeat_f() void {
    m.svs.nextHeartbeatTime = -9999999;
}

/// SV_Serverinfo_f
fn SV_Serverinfo_f() callconv(.c) void {
    Com_Printf("Server info settings:\n");
    c.Info_Print(c.Cvar_InfoString(c.CVAR_SERVERINFO));
}

/// SV_Systeminfo_f
fn SV_Systeminfo_f() callconv(.c) void {
    Com_Printf("System info settings:\n");
    c.Info_Print(c.Cvar_InfoString(c.CVAR_SYSTEMINFO));
}

/// SV_DumpUser_f: a player's userinfo
fn SV_DumpUser_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: dumpuser <client>\n");
        return;
    }
    const client = playerByHandle() orelse return;
    Com_Printf("userinfo\n");
    Com_Printf("--------\n");
    c.Info_Print(&client.userinfo);
}

/// SV_KillServer_f
fn SV_KillServer_f() callconv(.c) void {
    c.SV_Shutdown(@constCast("killserver"));
}

// ---- server-side demos ---------------------------------------------------

fn writeInt(file: c.fileHandle_t, v: c_int) void {
    const le = std.mem.nativeToLittle(c_int, v);
    _ = c.FS_Write(std.mem.asBytes(&le), 4, file);
}

/// A message ends where its last bit is, in a byte the bits after haven't
/// been written to: that byte's rest is set, not left as it was in memory
fn endMessage(msg: *c.msg_t) void {
    if (msg.bit & 7 == 0 and 0 < msg.cursize) msg.data[@intCast(msg.cursize - 1)] = 0;
}

/// SVD_StartDemoFile: the file, with the gamestate in it, as a client's
/// demo starts (as SV_SendClientGameState and CL_Record_f do it)
fn startDemoFile(client: *c.client_t, path: [*:0]const u8) bool {
    Com_DPrintf("SVD_StartDemoFile\n");

    const file = c.FS_FOpenFileWrite(path);
    if (file == 0) {
        Com_Printf("startserverdemo: could not open %s\n", path);
        return false;
    }

    if (demo42) {
        // the mod's version, the demo's, and two zeros
        const s = c.Cvar_VariableString("g_modversion");
        const size: c_int = @intCast(c.strlen(s));
        writeInt(file, size);
        _ = c.FS_Write(s, size, file);
        writeInt(file, c.DEMO_VERSION);
        writeInt(file, 0);
        writeInt(file, 0);
    }

    var buffer: [c.MAX_MSGLEN]u8 = undefined;
    var msg: c.msg_t = undefined;
    c.MSG_Init(&msg, &buffer, buffer.len);
    c.MSG_Bitstream(&msg); // as the client's demos are, not the server's messages
    c.MSG_WriteLong(&msg, client.lastClientCommand);
    c.MSG_WriteByte(&msg, c.svc_gamestate);
    c.MSG_WriteLong(&msg, client.reliableSequence);

    for (m.sv.configstrings, 0..) |cs, i| {
        if (cs[0] != 0) {
            c.MSG_WriteByte(&msg, c.svc_configstring);
            c.MSG_WriteShort(&msg, @intCast(i));
            c.MSG_WriteBigString(&msg, cs);
        }
    }

    var nullstate = std.mem.zeroes(c.entityState_t);
    for (&m.sv.svEntities) |*ent| {
        if (ent.baseline.number == 0) continue;
        c.MSG_WriteByte(&msg, c.svc_baseline);
        c.MSG_WriteDeltaEntity(&msg, &nullstate, &ent.baseline, c.qtrue);
    }

    c.MSG_WriteByte(&msg, c.svc_EOF);
    c.MSG_WriteLong(&msg, slotOf(client));
    c.MSG_WriteLong(&msg, m.sv.checksumFeed);
    c.MSG_WriteByte(&msg, c.svc_EOF); // SV_Netchan_Transmit adds it to the server's
    endMessage(&msg);

    writeInt(file, client.netchan.outgoingSequence -% 1);
    writeInt(file, msg.cursize);
    _ = c.FS_Write(msg.data, msg.cursize, file);
    // and the size after it, to play backwards
    if (demo42) writeInt(file, msg.cursize);
    c.FS_Flush(file);

    client.demo_recording = c.qtrue;
    client.demo_file = file;
    client.demo_waiting = c.qtrue;
    client.demo_backoff = 1;
    client.demo_deltas = 0;
    return true;
}

/// SVD_WriteDemoFile: a message to a client into its demo
export fn SVD_WriteDemoFile(client: *const c.client_t, msg: *const c.msg_t) void {
    const file = client.demo_file;
    if (std.mem.readInt(i32, msg.data[0..4], builtin.cpu.arch.endian()) == -1) {
        Com_DPrintf("Ignored connectionless packet, not written to demo!\n");
        return;
    }

    // a copy, for the svc_EOF that SV_Netchan_Transmit adds
    var cbuf: [c.MAX_MSGLEN]u8 = undefined;
    var cmsg: c.msg_t = undefined;
    c.MSG_Copy(&cmsg, &cbuf, cbuf.len, @constCast(msg));
    c.MSG_WriteByte(&cmsg, c.svc_EOF);
    endMessage(&cmsg);

    writeInt(file, client.netchan.outgoingSequence);
    writeInt(file, cmsg.cursize);
    _ = c.FS_Write(cmsg.data, cmsg.cursize, file);
    if (demo42) writeInt(file, cmsg.cursize);
    c.FS_Flush(file);
}

/// SVD_StopDemoFile: the end of the file, and the client not recorded
fn stopDemoFile(client: *c.client_t) void {
    const file = client.demo_file;
    Com_DPrintf("SVD_StopDemoFile\n");

    writeInt(file, -1);
    writeInt(file, -1);
    c.FS_Flush(file);
    c.FS_FCloseFile(file);

    client.demo_recording = c.qfalse;
    client.demo_file = -1;
    client.demo_waiting = c.qfalse;
    client.demo_backoff = 1;
    client.demo_deltas = 0;
}

/// SVD_CleanPlayerName: a name to be part of a file's: no colours, '%' for
/// what can't be in a path, nothing outside of what's printable
fn cleanPlayerName(name: [*:0]u8) void {
    var src: usize = 0;
    var dst: usize = 0;
    while (name[src] != 0) : (src += 1) {
        const ch = name[src];
        if (ch == c.Q_COLOR_ESCAPE and '0' <= name[src + 1] and name[src + 1] <= '9') {
            src += 1;
        } else if (ch == ':' or ch == '\\' or ch == '/' or ch == '*' or ch == '?') {
            name[dst] = '%';
            dst += 1;
        } else if (' ' < ch and ch < 0x7f) {
            name[dst] = ch;
            dst += 1;
        }
    }
    name[dst] = 0;
    if (dst == 0) _ = c.strcpy(name, "UnnamedPlayer");
}

/// SV_NameServerDemo: the file for a new demo; empty if the name is taken
fn nameServerDemo(filename: [*]u8, length: c_int, client: *const c.client_t, fname: ?[*:0]const u8) void {
    Com_DPrintf("SV_NameServerDemo\n");

    var time: c.qtime_t = undefined;
    _ = c.Com_RealTime(&time);
    var playername: [32]u8 = undefined;
    c.Q_strncpyz(&playername, &client.name, playername.len);
    cleanPlayerName(@ptrCast(&playername));

    const folder = m.sv_demoFolder.*.string;
    const ext = if (demo42) ".urtdemo" else ".dm_" ++ std.fmt.comptimePrint("{d}", .{c.PROTOCOL_VERSION});
    if (fname) |f| {
        var demo_name: [64]u8 = undefined;
        c.Q_strncpyz(&demo_name, f, demo_name.len);
        Com_sprintf(filename, length, "%s/%s" ++ ext, folder, &demo_name);
        if (c.FS_FileExists(filename) != 0) {
            Com_sprintf(filename, length, "%s/%s_%d" ++ ext, folder, &demo_name, m.milliseconds());
        }
    } else {
        Com_sprintf(filename, length, "%s/%.4d-%.2d-%.2d_%.2d-%.2d-%.2d_%s_%d" ++ ext, folder, time.tm_year + 1900, time.tm_mon + 1, time.tm_mday, time.tm_hour, time.tm_min, time.tm_sec, &playername, m.milliseconds());
        if (c.FS_FileExists(filename) != 0) filename[0] = 0;
    }
}

/// SV_StartRecordOne
fn startRecordOne(client: *c.client_t, filename: ?[*:0]const u8) void {
    Com_DPrintf("SV_StartRecordOne\n");
    if (client.demo_recording != 0) {
        Com_Printf("startserverdemo: %s is already being recorded\n", &client.name);
        return;
    }
    if (client.state != c.CS_ACTIVE) {
        Com_Printf("startserverdemo: %s is not active\n", &client.name);
        return;
    }
    if (isBot(client)) {
        Com_Printf("startserverdemo: %s is a bot\n", &client.name);
        return;
    }

    var path: [c.MAX_OSPATH]u8 = undefined;
    nameServerDemo(&path, path.len, client, filename);
    if (path[0] == 0) {
        Com_Printf("startserverdemo: could not name a demo for %s\n", &client.name);
        return;
    }
    if (!startDemoFile(client, @ptrCast(&path))) return;

    if (m.sv_demoNotice.*.string != null) SV_BroadcastMessageToClient(client, "%s", m.sv_demoNotice.*.string);
    Com_Printf("startserverdemo: recording %s to %s\n", &client.name, &path);
}

/// SV_StartRecordAll: everyone not recorded yet
fn startRecordAll() void {
    Com_DPrintf("SV_StartRecordAll\n");
    for (clients()) |*client| {
        // not here, or startRecordOne would say why for each
        if (isBot(client) or client.state != c.CS_ACTIVE or client.demo_recording != 0) continue;
        startRecordOne(client, null);
    }
}

/// SV_StopRecordOne
fn stopRecordOne(client: *c.client_t) void {
    Com_DPrintf("SV_StopRecordOne\n");
    if (client.demo_recording == 0) {
        Com_Printf("stopserverdemo: %s is not being recorded\n", &client.name);
        return;
    }
    // disconnects are handled elsewhere
    if (client.state != c.CS_ACTIVE) {
        Com_Printf("stopserverdemo: %s is not active\n", &client.name);
        return;
    }
    if (isBot(client)) {
        Com_Printf("stopserverdemo: %s is a bot\n", &client.name);
        return;
    }
    stopDemoFile(client);
    Com_Printf("stopserverdemo: stopped recording %s\n", &client.name);
}

/// SV_StopRecordAll
fn stopRecordAll() void {
    Com_DPrintf("SV_StopRecordAll\n");
    for (clients()) |*client| {
        if (isBot(client) or client.state != c.CS_ACTIVE or client.demo_recording == 0) continue;
        stopRecordOne(client);
    }
}

/// SV_StartServerDemo_f: a demo of a player (or all), named for the time
/// and the player unless a name is given; bots are never recorded
fn SV_StartServerDemo_f() callconv(.c) void {
    Com_DPrintf("SV_StartServerDemo_f\n");
    if (c.com_sv_running.*.integer == 0) {
        Com_Printf("startserverdemo: server not running\n");
        return;
    }
    if (c.Cmd_Argc() < 2) {
        Com_Printf("Usage: startserverdemo <client> [<optional-demo-name>]\n" ++
            "       startserverdemo all = start recording all the connected players\n");
        return;
    }
    if (is(argv(1), "all")) {
        startRecordAll();
    } else {
        const client = playerByHandle() orelse return;
        startRecordOne(client, if (2 < c.Cmd_Argc()) c.Cmd_ArgsFrom(2) else null);
    }
}

/// SV_StopServerDemo_f
fn SV_StopServerDemo_f() callconv(.c) void {
    Com_DPrintf("SV_StopServerDemo_f\n");
    if (c.com_sv_running.*.integer == 0) {
        Com_Printf("stopserverdemo: server not running\n");
        return;
    }
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: stopserverdemo <client-or-all>\n");
        return;
    }
    if (is(argv(1), "all")) {
        stopRecordAll();
    } else {
        stopRecordOne(playerByHandle() orelse return);
    }
}

// ---- auth ----------------------------------------------------------------

/// SV_Auth_Whois_f
fn SV_Auth_Whois_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cmd_Argc() < 2) {
        Com_Printf("Usage: auth-whois <client-or-all>\n");
        return;
    }
    if (c.Cvar_VariableValue("auth") == 0) {
        Com_Printf("Auth services are disabled\n");
        return;
    }
    if (is(argv(1), "all")) {
        for (clients()) |*client| {
            if (client.state != c.CS_ACTIVE) continue;
            _ = c.VM_Call(m.gvm, c.GAME_AUTH_WHOIS, slotOf(client));
        }
    } else {
        const client = playerByHandle() orelse return;
        _ = c.VM_Call(m.gvm, c.GAME_AUTH_WHOIS, slotOf(client));
    }
}

/// SV_Auth_Ban_f: a player banned from the server and its group
fn SV_Auth_Ban_f() callconv(.c) void {
    if (!running()) return;
    if (c.Cvar_VariableValue("auth") == 0) {
        Com_Printf("Auth services are disabled\n");
        return;
    }
    if (c.Cmd_Argc() < 5) {
        Com_Printf("Usage: auth-ban <client> <days> <hours> <mins>\n");
        return;
    }
    const client = playerByHandle() orelse return;
    if (client.netchan.remoteAddress.type == c.NA_LOOPBACK) {
        SV_BroadcastMessageToClient(null, "Cannot ban host client");
        return;
    }
    _ = c.VM_Call(m.gvm, c.GAME_AUTH_BAN, slotOf(client), c.atoi(argv(2)), c.atoi(argv(3)), c.atoi(argv(4)));
}

// ---- adding them ---------------------------------------------------------

var commands_added = false;

/// SV_AddOperatorCommands: once
export fn SV_AddOperatorCommands() void {
    if (commands_added) return;
    commands_added = true;

    c.Cmd_AddCommand("heartbeat", &SV_Heartbeat_f);
    c.Cmd_AddCommand("kick", &SV_Kick_f);
    c.Cmd_AddCommand("clientkick", &SV_Kick_f);
    c.Cmd_AddCommand("status", &SV_Status_f);
    c.Cmd_AddCommand("serverinfo", &SV_Serverinfo_f);
    c.Cmd_AddCommand("systeminfo", &SV_Systeminfo_f);
    c.Cmd_AddCommand("dumpuser", &SV_DumpUser_f);
    c.Cmd_AddCommand("map_restart", &SV_MapRestart_f);
    c.Cmd_AddCommand("sectorlist", &c.SV_SectorList_f);
    c.Cmd_AddCommand("map", &SV_Map_f);
    c.Cmd_AddCommand("teleport", &SV_Teleport_f);
    c.Cmd_AddCommand("position", &SV_Position_f);
    c.Cmd_AddCommand("sendclientcommand", &SV_SendClientCommand_f);
    c.Cmd_AddCommand("forcecvar", &SV_ForceCvar_f);
    c.Cmd_AddCommand("spoof", &SV_Spoof_f);
    if (!@hasDecl(c, "PRE_RELEASE_DEMO")) {
        c.Cmd_AddCommand("devmap", &SV_Map_f);
        c.Cmd_AddCommand("spmap", &SV_Map_f);
        c.Cmd_AddCommand("spdevmap", &SV_Map_f);
    }
    c.Cmd_AddCommand("killserver", &SV_KillServer_f);
    if (c.com_dedicated.*.integer != 0) {
        c.Cmd_AddCommand("say", &SV_ConSay_f);
        c.Cmd_AddCommand("tell", &SV_ConTell_f);
        c.Cmd_AddCommand("startserverdemo", &SV_StartServerDemo_f);
        c.Cmd_AddCommand("stopserverdemo", &SV_StopServerDemo_f);
        if (use_auth) {
            c.Cmd_AddCommand("auth-whois", &SV_Auth_Whois_f);
            c.Cmd_AddCommand("auth-ban", &SV_Auth_Ban_f);
        }
    }
}

/// SV_RemoveOperatorCommands: nothing, or the server couldn't start again
export fn SV_RemoveOperatorCommands() void {}

/// For the test: as at the start
fn reset() callconv(.c) void {
    commands_added = false;
}
comptime {
    if (builtin.is_test) @export(&reset, .{ .name = "sv_ccmds_reset" });
}
