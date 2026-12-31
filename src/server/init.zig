//! Starting and stopping the server, in Zig (port of code/server/sv_init.c):
//! loading a map, the configstrings, the client slots, the list of pk3 files
//! that clients of a pure server may use, and the server's cvars.
//!
//! The same as the C, which src/server/init_test.zig compares against, with
//! these bugs fixed the same way:
//!  - The names of the pk3 files for a pure server's clients were encoded
//!    from a buffer without an end: after a longer list, the rest of that one
//!    followed the shorter.  A list as long as it can be overran the buffer.
//!  - A pk3 with a byte past 127 in its name (any letter that isn't English)
//!    read far outside of a table, which could end the server.  Such a byte
//!    is sent as '~', like the others that don't fit in 6 bits.
//!  - A server that ended, or changed its number of slots, kept the open
//!    downloads of its clients and the messages waiting for them: file
//!    handles and memory, for good.
//!  - After a change of the number of slots the queue of a client's waiting
//!    messages still ended in the old slot's memory (net_chan.zig looked out
//!    for that).
//!  - The number of slots was taken from sv_maxclients, which the menu can
//!    set while a server runs: the next map, or an error in a change of it,
//!    then went past the end of the clients there were.  It is kept with them
//!    now (svs.numClients), and the whole server goes by that (slots.zig).
//!  - What clients had missed of the configstrings was looked up for one
//!    configstring too many, and the last message was taken for a format.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const slots = @import("slots.zig");
const pingfloor = @import("pingfloor.zig");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn va(fmt: [*:0]const u8, ...) [*c]u8;
extern fn SV_BroadcastMessageToClient(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;
extern fn SV_SendServerCommand(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;
extern fn SV_BotInitBotLib() void;
/// Of the dedicated server's binary, or the client's (com_varargs.c)
extern const com_dedicatedBuild: c_int;

// ---------------------------------------------------------------------------
// Configstrings

/// SV_SendConfigstring: in parts, if it doesn't fit in one command
fn sendConfigstring(client: *c.client_t, index: c_int) void {
    const string: [*:0]const u8 = c.sv.configstrings[cast(usize, index)];
    const len = c.strlen(string);
    const max_chunk = c.MAX_STRING_CHARS - 24;
    if (len < max_chunk) {
        SV_SendServerCommand(client, "cs %i \"%s\"\n", index, string);
        return;
    }

    var sent: usize = 0;
    while (sent < len) : (sent += max_chunk - 1) {
        const command: [*:0]const u8 = if (sent == 0) "bcs0" else if (len - sent < max_chunk) "bcs2" else "bcs1";
        var buf: [max_chunk]u8 = undefined;
        c.Q_strncpyz(&buf, string + sent, buf.len);
        SV_SendServerCommand(client, "%s %i \"%s\"\n", command, index, &buf);
    }
}

/// Not everyone is told the server's info.
fn skips(client: *const c.client_t, index: c_int) bool {
    return index == c.CS_SERVERINFO and client.gentity != null and
        client.gentity.*.r.svFlags & c.SVF_NOSERVERINFO != 0;
}

/// SV_UpdateConfigstrings: what has changed while the client went from
/// CS_PRIMED to CS_ACTIVE
export fn SV_UpdateConfigstrings(client: *c.client_t) void {
    var index: c_int = 0;
    while (index < c.MAX_CONFIGSTRINGS) : (index += 1) {
        const updated = &client.csUpdated[cast(usize, index)];
        if (updated.* == 0 or skips(client, index)) continue;
        sendConfigstring(client, index);
        updated.* = c.qfalse;
    }
}

export fn SV_SetConfigstring(index: c_int, val: ?[*:0]const u8) void {
    if (index < 0 or c.MAX_CONFIGSTRINGS <= index) Com_Error(c.ERR_DROP, "SV_SetConfigstring: bad index %i\n", index);
    const value = val orelse "";
    const string = &c.sv.configstrings[cast(usize, index)];
    if (c.strcmp(value, string.*) == 0) return;

    c.Z_Free(string.*);
    string.* = c.CopyString(value);

    // not while a new server starts
    if (c.sv.state != c.SS_GAME and c.sv.restarting == 0) return;
    for (slots.all()) |*client| {
        if (client.state < c.CS_ACTIVE) {
            if (client.state == c.CS_PRIMED) client.csUpdated[cast(usize, index)] = c.qtrue;
            continue;
        }
        if (!skips(client, index)) sendConfigstring(client, index);
    }
}

export fn SV_GetConfigstring(index: c_int, buffer: [*]u8, size: c_int) void {
    if (size < 1) Com_Error(c.ERR_DROP, "SV_GetConfigstring: bufferSize == %i", size);
    if (index < 0 or c.MAX_CONFIGSTRINGS <= index) Com_Error(c.ERR_DROP, "SV_GetConfigstring: bad index %i\n", index);
    const string = c.sv.configstrings[cast(usize, index)];
    if (string == null) {
        buffer[0] = 0;
    } else {
        c.Q_strncpyz(buffer, string, size);
    }
}

// ---------------------------------------------------------------------------
// Userinfo

export fn SV_SetUserinfo(index: c_int, val: ?[*:0]const u8) void {
    if (index < 0 or c.svs.numClients <= index) Com_Error(c.ERR_DROP, "SV_SetUserinfo: bad index %i\n", index);
    const value = val orelse "";
    const client = &c.svs.clients[cast(usize, index)];
    c.Q_strncpyz(&client.userinfo, value, client.userinfo.len);
    c.Q_strncpyz(&client.name, c.Info_ValueForKey(value, "name"), client.name.len);
}

export fn SV_GetUserinfo(index: c_int, buffer: [*]u8, size: c_int) void {
    if (size < 1) Com_Error(c.ERR_DROP, "SV_GetUserinfo: bufferSize == %i", size);
    if (index < 0 or c.svs.numClients <= index) Com_Error(c.ERR_DROP, "SV_GetUserinfo: bad index %i\n", index);
    const client = &c.svs.clients[cast(usize, index)];
    // the game calls this whenever it checks for ghosts, so we keep up here
    if (c.sv_gametype.*.integer == c.GT_JUMP) client.ghost = c.SV_IsClientGhost(client);
    c.Q_strncpyz(buffer, &client.userinfo, size);
}

// ---------------------------------------------------------------------------
// The client slots

/// SV_CreateBaseline: the state of each entity now, so that clients are only
/// sent what differs from it
export fn SV_CreateBaseline() void {
    var num: c_int = 1;
    while (num < c.sv.num_entities) : (num += 1) {
        const ent: *c.sharedEntity_t = c.SV_GentityNum(num);
        if (ent.r.linked == 0) continue;
        ent.s.number = num;
        c.sv.svEntities[cast(usize, num)].baseline = ent.s;
    }
}

/// SV_BoundMaxClients: a new sv_maxclients takes effect, within its limits
export fn SV_BoundMaxClients(minimum: c_int) void {
    _ = c.Cvar_Get("sv_maxclients", "8", 0);
    c.sv_maxclients.*.modified = c.qfalse;
    if (c.sv_maxclients.*.integer < minimum) {
        c.Cvar_Set("sv_maxclients", va("%i", minimum));
    } else if (c.MAX_CLIENTS < c.sv_maxclients.*.integer) {
        c.Cvar_Set("sv_maxclients", va("%i", @as(c_int, c.MAX_CLIENTS)));
    }
}

fn newClients() void {
    const count = c.sv_maxclients.*.integer;
    c.svs.clients = @ptrCast(@alignCast(c.Z_Malloc(@as(c_int, @sizeOf(c.client_t)) * count))); // (cleared)
    c.svs.numClients = count;
}

fn countSnapshotEntities() void {
    // we don't need nearly as many when playing locally
    const frames: c_int = if (c.com_dedicated.*.integer != 0) c.PACKET_BACKUP else 4;
    c.svs.numSnapshotEntities = c.sv_maxclients.*.integer * frames * 64;
}

/// SV_Startup: for the first map; those after it, and map_restart, keep the
/// clients
export fn SV_Startup() void {
    if (c.svs.initialized != 0) Com_Error(c.ERR_FATAL, "SV_Startup: svs.initialized");
    SV_BoundMaxClients(1);
    newClients();
    countSnapshotEntities();
    c.svs.initialized = c.qtrue;

    // sv_killserver is for a server that runs
    if (c.sv_killserver.*.integer != 0) c.Cvar_Set("sv_killserver", "0");
    c.Cvar_Set("sv_running", "1");
}

/// SV_ChangeMaxClients: never fewer slots than the last client in use needs
export fn SV_ChangeMaxClients() void {
    const before = slots.all();
    var count: usize = 1;
    for (before, 1..) |*client, n| {
        if (c.CS_CONNECTED <= client.state) count = n;
    }
    SV_BoundMaxClients(cast(c_int, count));
    if (c.sv_maxclients.*.integer == c.svs.numClients) return;

    // the clients wait on the hunk
    const saved: [*]c.client_t = @ptrCast(@alignCast(c.Hunk_AllocateTempMemory(cast(c_int, count * @sizeOf(c.client_t)))));
    for (saved[0..count], before[0..count]) |*to, *from| {
        if (c.CS_CONNECTED <= from.state) to.* = from.* else @memset(std.mem.asBytes(to), 0);
    }
    // those who left may still hold files and messages
    for (before) |*client| {
        if (client.state < c.CS_CONNECTED) c.SV_ClearClient(client);
    }
    c.Z_Free(c.svs.clients);
    c.svs.clients = null; // if there is no memory for the new ones, the server ends
    c.svs.numClients = 0;
    newClients();
    for (saved[0..count], slots.all()[0..count]) |*from, *to| {
        if (from.state < c.CS_CONNECTED) continue;
        to.* = from.*;
        // an empty queue ends in the client, which moved
        if (to.netchan_start_queue == null) to.netchan_end_queue = &to.netchan_start_queue;
    }
    c.Hunk_FreeTempMemory(saved);
    countSnapshotEntities();
}

/// SV_ClearServer: all there is of a level
export fn SV_ClearServer() void {
    for (c.sv.configstrings) |string| {
        if (string != null) c.Z_Free(string);
    }
    @memset(std.mem.asBytes(&c.sv), 0);
}

// ---------------------------------------------------------------------------
// The pk3 files of a pure server

/// SV_TouchCGame: opened once, so that clients load its pk3 too
export fn SV_TouchCGame() void {
    var file: c.fileHandle_t = undefined;
    _ = c.FS_FOpenFileRead("vm/cgame.qvm", &file, c.qfalse);
    if (file != 0) c.FS_FCloseFile(file);
}

/// What a name is made of, 6 bits each (textDecode6Bit in
/// src/client/parse.zig has the same)
const alphabet = "\x00 !#%&'()+,-.0123456789;=@[]^_`abcdefghijklmnopqrstuvwxyz{}~";
/// And those with a code of their own, from `alphabet.len` on
const pieces = [_][]const u8{ " ut4_", " ut_", "_beta", "jumps" };
comptime {
    std.debug.assert(alphabet.len + pieces.len == 64);
}

fn codeOf(char: u8) ?u8 {
    return if (std.mem.findScalar(u8, alphabet, char)) |i| cast(u8, i) else null;
}

/// The names as they are encoded: after a space, so that the first " ut4_"
/// is found too
var names_lower: [c.BIG_INFO_STRING * 4:0]u8 = @splat(0);

/// TextEncode6Bit: how many bytes of `buf` the names take, with the 0 at their
/// end, or null if they don't fit
fn encode6Bit(names: [*:0]const u8, buf: []u8) ?usize {
    names_lower[0] = ' ';
    const given = std.mem.span(names);
    const text = names_lower[0 .. 1 + @min(given.len, names_lower.len - 2)];
    for (text[1..], given[0 .. text.len - 1]) |*to, from| to.* = std.ascii.toLower(from);

    var at: usize = 0;
    var len: usize = 0;
    while (true) {
        const char: u8 = if (at < text.len) text[at] else 0;
        const code: u8 = for (pieces, alphabet.len..) |piece, code| {
            if (!std.mem.startsWith(u8, text[@min(at, text.len)..], piece)) continue;
            at += piece.len;
            break cast(u8, code);
        } else single: {
            at += 1;
            break :single codeOf(char) orelse {
                Com_Printf("WARNING: invalid character in pk3 file name: '%c'\n", @as(c_int, @as(i8, @bitCast(char))));
                break :single codeOf('~').?;
            };
        };
        buf[len] = code;
        len += 1;
        if (len == buf.len) {
            Com_Printf("ERROR: TextEncode6Bit: target buffer overflow!\n");
            return null;
        }
        if (char == 0) return len;
    }
}

/// Bytes as 7-bit text in the last configstrings: '@' and the next character
/// for those that a string in a command can't have
const PureText = struct {
    text: [1024:0]u8 = undefined,
    len: usize = 0,
    count: c_int = 0,

    fn put(p: *PureText, char: u8) bool {
        p.text[p.len] = char;
        p.len += 1;
        if (p.len < p.text.len) return true;
        if (!p.store()) return false;
        p.count += 1;
        p.len = 0;
        return true;
    }

    fn putBits(p: *PureText, bits: u7) bool {
        const char: u8 = bits;
        return switch (char) {
            0, '"', '%', '@' => p.put('@') and p.put(char + 1),
            else => p.put(char),
        };
    }

    fn store(p: *PureText) bool {
        if (p.count == c.PURE_COMPRESS_NUMCS) {
            Com_Printf("ERROR: Too many pk3 files: compressed data doesn't fit into available space\n");
            return false;
        }
        p.text[p.len] = 0;
        SV_SetConfigstring(c.MAX_CONFIGSTRINGS - c.PURE_COMPRESS_NUMCS + p.count, &p.text);
        return true;
    }
};

/// SV_MakeCompressedPureList: a count, the checksums and the names of the
/// pk3 files, the names Huffman-coded, in the last configstrings (which are
/// empty).  Whether they fit.
fn makePureList() bool {
    var buf: [c.PURE_COMPRESS_BUFFER]u8 = undefined;
    const sums: usize = cast(usize, c.FS_LoadedPakChecksumsBlob(buf[2..].ptr, buf.len - 2));
    if (sums == 0) {
        Com_Printf("ERROR: Too many pk3 files (size of checksums > buffer)\n");
        return false;
    }
    Com_DPrintf("CRC SIZE: %d\n", cast(c_int, sums));
    const files: u16 = cast(u16, sums / 4);
    std.mem.writeInt(u16, buf[0..2], files, .little);

    const names_at = 2 + sums;
    const names_len = encode6Bit(c.FS_LoadedPakNames(), buf[names_at..]) orelse return false;
    var msg = std.mem.zeroes(c.msg_t);
    msg.data = &buf;
    msg.maxsize = buf.len;
    msg.cursize = cast(c_int, names_at + names_len);
    Com_Printf("Pure filelist (%d files) size: %d\n", @as(c_int, files), msg.cursize);
    c.Huff_Compress(&msg, cast(c_int, names_at));
    Com_Printf("Pure filelist compressed size: %d\n", msg.cursize);

    var out: PureText = .{};
    var held: u32 = 0;
    var bits: u5 = 0;
    for (buf[0..cast(usize, msg.cursize)]) |byte| {
        held = held << 8 | byte;
        bits += 8;
        while (7 <= bits) {
            bits -= 7;
            if (!out.putBits(@truncate(held >> bits))) return false;
        }
    }
    // those that are left
    if (0 < bits and !out.putBits(@truncate(held << (7 - bits)))) return false;
    if (0 < out.len and !out.store()) return false;

    const len: c_int = cast(c_int, out.len);
    Com_Printf("Using %d CS to store pure filelist: encoded using %d chars)\n", out.count + @intFromBool(0 < len), len + out.count * 1024);
    return true;
}

/// For callers in C: 0 if they fit
export fn SV_MakeCompressedPureList() c_int {
    return @intFromBool(!makePureList());
}

fn tellPaks() void {
    if (c.sv_pure.*.integer == 0) {
        c.Cvar_Set("sv_paks", "");
        c.Cvar_Set("sv_pakNames", "");
        return;
    }
    if (makePureList()) {
        c.Cvar_Set("sv_paks", "*");
        c.Cvar_Set("sv_pakNames", "*");
    } else {
        var i: c_int = 0;
        while (i < c.PURE_COMPRESS_NUMCS) : (i += 1) SV_SetConfigstring(c.MAX_CONFIGSTRINGS - c.PURE_COMPRESS_NUMCS + i, "");
        // no client can connect, so it takes rcon to fix this
        c.Cvar_Set("sv_paks", "TooManyFiles");
        c.Cvar_Set("sv_pakNames", "TooManyFiles");
        Com_Printf("-------------------------------------------------\n" ++
            "TOO MANY PK3 FILES TO FIT INTO THE PURE FILE LIST\n" ++
            "      REMOVE SOME PK3s AND RELOAD THE SERVER     \n" ++
            "-------------------------------------------------\n");
    }
    // the cgame may be in a pk3 of its own
    if (c.com_dedicated.*.integer != 0) SV_TouchCGame();
}

fn spacesIn(info: [*:0]const u8, key: [*:0]const u8) c_int {
    return cast(c_int, std.mem.countScalar(u8, std.mem.span(@as([*:0]const u8, c.Info_ValueForKey(info, key))), ' '));
}

// ---------------------------------------------------------------------------
// A new map

fn runFrame() void {
    _ = c.VM_Call(c.gvm, c.GAME_RUN_FRAME, c.sv.time);
    c.SV_BotFrame(c.sv.time);
    c.sv.time +%= 100;
    c.svs.time +%= 100;
}

/// Takes a client of the last map along to this one, if the game lets it.
fn bringClient(client: *c.client_t, kill_bots: bool, last_map: [*:0]u8) void {
    const slot: c_int = cast(c_int, client - @as([*]c.client_t, c.svs.clients));
    const bot = client.netchan.remoteAddress.type == c.NA_BOT;
    if (bot and kill_bots) {
        c.SV_DropClient(client, "");
        return;
    }
    const denied = c.VM_ExplicitArgString(c.gvm, c.VM_Call(c.gvm, c.GAME_CLIENT_CONNECT, slot, @as(c_int, c.qfalse), @as(c_int, @intFromBool(bot))));
    if (denied != null) {
        // it was connected before, so this shouldn't happen
        c.SV_DropClient(client, denied);
        return;
    }
    if (!bot) {
        c.SV_SavePositionToFile(client, last_map);
        client.savedPosition = @splat(0);
        c.SV_LoadPositionFromFile(client, c.sv_mapname.*.string);
        // with its next packet it gets the new gamestate
        client.state = c.CS_CONNECTED;
        return;
    }
    client.state = c.CS_ACTIVE;
    const ent = c.SV_GentityNum(slot);
    ent.*.s.number = slot;
    client.gentity = ent;
    client.deltaMessage = -1;
    client.nextSnapshotTime = c.svs.time; // a snapshot at once
    client.captain = c.qfalse;
    _ = c.VM_Call(c.gvm, c.GAME_CLIENT_BEGIN, slot);
}

/// SV_SpawnServer: to another map, with all the clients.  Not for
/// map_restart.
export fn SV_SpawnServer(server: [*:0]u8, kill_bots: c.qboolean) void {
    var last_map: [c.MAX_QPATH]u8 = undefined;
    c.Q_strncpyz(&last_map, c.sv_mapname.*.string, last_map.len);

    pingfloor.letGo();
    c.SV_ShutdownGameProgs();
    Com_Printf("------ Server Initialization ------\n");
    Com_Printf("Server: %s\n", server);

    // our own client, if there is one, connects and lets go of the last map
    c.CL_MapLoading();
    c.CL_ShutdownAll();
    c.Hunk_Clear();
    if (com_dedicatedBuild == 0) c.CL_StartHunkUsers();
    c.CM_ClearMap();

    if (c.Cvar_VariableValue("sv_running") == 0) {
        SV_Startup();
    } else {
        // one that was to end (disconnect, then a map at once) goes on
        if (c.sv_killserver.*.integer != 0) c.Cvar_Set("sv_killserver", "0");
        if (c.sv_maxclients.*.modified != 0) SV_ChangeMaxClients();
    }
    c.FS_ClearPakReferences(0);

    c.svs.snapshotEntities = @ptrCast(@alignCast(c.Hunk_Alloc(@as(c_int, @sizeOf(c.entityState_t)) * c.svs.numSnapshotEntities, c.h_high)));
    c.svs.nextSnapshotEntities = 0;
    // clients see by this that it's another server
    c.svs.snapFlagServerBit ^= c.SNAPFLAG_SERVERCOUNT;
    // the same map again, unless the game or a command says otherwise
    c.Cvar_Set("nextmap", "map_restart 0");

    // since when each has been connected
    for (slots.all()) |*client| {
        if (c.CS_CONNECTED <= client.state) client.oldServerTime = c.sv.time;
    }

    SV_ClearServer();
    for (&c.sv.configstrings) |*string| string.* = c.CopyString("");
    c.Cvar_Set("cl_paused", "0");

    // another checksum feed, and the files with it
    c.srand(@bitCast(c.Com_Milliseconds()));
    const high = @as(c_uint, @bitCast(c.rand())) << 16;
    const random = high ^ @as(c_uint, @bitCast(c.rand()));
    c.sv.checksumFeed = @as(c_int, @bitCast(random)) ^ c.Com_Milliseconds();
    c.FS_Restart(c.sv.checksumFeed);

    var checksum: c_int = undefined;
    c.CM_LoadMap(va("maps/%s.bsp", server), c.qfalse, &checksum);
    c.Cvar_Set("mapname", server);
    c.Cvar_Set("sv_mapChecksum", va("%i", checksum));

    // different each time
    c.sv.serverId = c.com_frameTime;
    c.sv.restartedServerId = c.sv.serverId;
    c.sv.checksumFeedServerId = c.sv.serverId;
    c.Cvar_Set("sv_serverid", va("%i", c.sv.serverId));

    c.SV_ClearWorld();

    // the game names its models and sounds while it loads, so that clients
    // needn't load any while they play
    c.sv.state = c.SS_LOADING;
    c.SV_InitGameProgs();
    c.sv_gametype.*.modified = c.qfalse; // or there would be no map_restart
    for (0..3) |_| runFrame(); // for everything to settle
    SV_CreateBaseline();
    if (c.com_dedicated.*.integer != 0) c.Cbuf_ExecuteText(c.EXEC_NOW, "stopserverdemo all");

    for (slots.all()) |*client| {
        if (c.CS_CONNECTED <= client.state) bringClient(client, kill_bots != 0, @ptrCast(&last_map));
    }
    runFrame(); // for things to see the players

    tellPaks();
    // which of them may be downloaded
    c.Cvar_Set("sv_referencedPaks", c.FS_ReferencedPakChecksums());
    c.Cvar_Set("sv_referencedPakNames", c.FS_ReferencedPakNames());

    var info: [16384]u8 = undefined;
    c.Q_strncpyz(&info, c.Cvar_InfoString_Big(c.CVAR_SYSTEMINFO), info.len);
    const system_info: [*:0]const u8 = @ptrCast(&info);
    const sums = spacesIn(system_info, "sv_paks");
    const names = spacesIn(system_info, "sv_pakNames");
    // (there may be one name without a checksum, at the end)
    if (1 < @abs(sums - names)) {
        Com_Printf("WARNING: pure PAK file list inconsistency: %d checksums, %d file names: players may not be able to connect to server.\n", sums, names);
    }
    c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_SYSTEMINFO);
    SV_SetConfigstring(c.CS_SYSTEMINFO, system_info);
    SV_SetConfigstring(c.CS_SERVERINFO, c.Cvar_InfoString(c.CVAR_SERVERINFO));
    c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_SERVERINFO);

    // from now on the clients are sent what changes
    c.sv.state = c.SS_GAME;
    c.sv.lastVoteTime = c.svs.time;
    c.SV_Heartbeat_f(); // so that the master knows the map
    c.Hunk_SetMark();
    Com_Printf("-----------------------------------\n");
}

// ---------------------------------------------------------------------------
// The start and the end

/// SV_Init: when the program starts, not for each game
export fn SV_Init() void {
    c.SV_AddOperatorCommands();

    const server_info = c.CVAR_SERVERINFO;
    const system_info = c.CVAR_SYSTEMINFO;
    const archive = c.CVAR_ARCHIVE;
    const rom = c.CVAR_ROM;
    const latch = c.CVAR_LATCH;
    const temp = c.CVAR_TEMP;
    const Pointer = ?*[*c]c.cvar_t;
    const cvars = [_]struct { Pointer, [*:0]const u8, [*:0]const u8, c_int }{
        .{ null, "dmflags", "0", server_info },
        .{ null, "fraglimit", "20", server_info },
        .{ null, "timelimit", "0", server_info },
        .{ &c.sv_gametype, "g_gametype", "0", server_info | latch },
        .{ null, "sv_keywords", "", server_info },
        .{ null, "protocol", std.fmt.comptimePrint("{d}", .{c.PROTOCOL_VERSION}), server_info | rom },
        .{ &c.sv_mapname, "mapname", "nomap", server_info | rom },
        .{ &c.sv_privateClients, "sv_privateClients", "0", server_info },
        .{ &c.sv_hostname, "sv_hostname", "noname", server_info | archive },
        .{ &c.sv_maxclients, "sv_maxclients", "8", server_info | latch },

        .{ &c.sv_minRate, "sv_minRate", "0", archive | server_info },
        .{ &c.sv_maxRate, "sv_maxRate", "0", archive | server_info },
        .{ &c.sv_minPing, "sv_minPing", "0", archive | server_info },
        .{ &c.sv_maxPing, "sv_maxPing", "0", archive | server_info },
        .{ &c.sv_floodProtect, "sv_floodProtect", "1", archive | server_info },

        .{ null, "sv_cheats", "1", system_info | rom },
        .{ &c.sv_serverid, "sv_serverid", "0", system_info | rom },
        .{ &c.sv_pure, "sv_pure", "1", system_info },
        .{ null, "sv_paks", "", system_info | rom },
        .{ null, "sv_pakNames", "", system_info | rom },
        .{ null, "sv_referencedPaks", "", system_info | rom },
        .{ null, "sv_referencedPakNames", "", system_info | rom },

        .{ &c.sv_rconPassword, "rconPassword", "", temp },
        .{ &c.sv_rconRecoveryPassword, "rconRecoveryPassword", "", c.CVAR_INIT },
        .{ &c.sv_rconAllowedSpamIP, "rconAllowedSpamIP", "", c.CVAR_INIT },
        .{ &c.sv_privatePassword, "sv_privatePassword", "", temp },
        .{ &c.sv_fps, "sv_fps", "20", temp },
        .{ &c.sv_netstats, "sv_netstats", "0", 0 },
        .{ &c.sv_timeout, "sv_timeout", "200", temp },
        .{ &c.sv_zombietime, "sv_zombietime", "2", temp },
        .{ null, "nextmap", "", temp },

        .{ &c.sv_allowDownload, "sv_allowDownload", "0", server_info },
        .{ null, "sv_dlURL", "", server_info | archive },
        .{ &c.sv_master[0], "sv_master1", c.MASTER_SERVER_NAME, 0 },
        .{ &c.sv_master[1], "sv_master2", "", archive },
        .{ &c.sv_master[2], "sv_master3", "", archive },
        .{ &c.sv_master[3], "sv_master4", "", archive },
        .{ &c.sv_master[4], "sv_master5", "", archive },
        .{ &c.sv_reconnectlimit, "sv_reconnectlimit", "3", 0 },
        .{ &c.sv_showloss, "sv_showloss", "0", 0 },
        .{ &c.sv_padPackets, "sv_padPackets", "0", 0 },
        .{ &c.sv_killserver, "sv_killserver", "0", 0 },
        .{ &c.sv_mapChecksum, "sv_mapChecksum", "", rom },
        .{ &c.sv_lanForceRate, "sv_lanForceRate", "1", archive },
        .{ &c.sv_strictAuth, "sv_strictAuth", "1", archive },
        .{ &c.sv_demoNotice, "sv_demoNotice", "", archive },
        .{ &c.sv_clientsPerIp, "sv_clientsPerIp", "0", archive | server_info },
        .{ &c.sv_sayPrefix, "sv_sayPrefix", "console: ", archive },
        .{ &c.sv_tellPrefix, "sv_tellPrefix", "console_tell: ", archive },
        .{ &c.sv_demoFolder, "sv_demoFolder", "serverdemos", archive },
        .{ &c.sv_authServerIP, "sv_authServerIP", "", temp | rom },
        .{ &c.sv_auth_engine, "sv_auth_engine", "1", rom },

        .{ &c.sv_disableRadio, "sv_disableRadio", "0", archive },
        .{ &c.sv_callvoteWaitTime, "sv_callvoteWaitTime", "300", archive },
        .{ &c.sv_ghostRadius, "sv_ghostRadius", "10.0", archive },
        .{ &c.sv_hideChatCmd, "sv_hideChatCmd", "1", archive },
        .{ &c.sv_autoDemo, "sv_autoDemo", "0", archive },
        .{ &c.sv_noStamina, "sv_noStamina", "0", archive },
        .{ &c.sv_noKnife, "sv_noKnife", "0", archive },
        .{ &c.sv_dropSuffix, "sv_dropSuffix", "", archive },
        .{ &c.sv_dropSignature, "sv_dropSignature", "", archive },
        .{ &c.sv_checkClientGuid, "sv_checkClientGuid", "1", archive },
        .{ &c.sv_antiWallhack, "sv_antiWallhack", "1", archive },
        .{ &c.sv_antiWallhackLead, "sv_antiWallhackLead", "50", archive },
        .{ &c.sv_antiWallhackSounds, "sv_antiWallhackSounds", "0", archive },
        .{ &c.sv_antiWallhackLog, "sv_antiWallhackLog", "0", archive },
        .{ &c.sv_maxRewind, "sv_maxRewind", "200", archive },
        .{ &c.sv_pingFloor, "sv_pingFloor", "0", archive },
    };
    for (cvars) |cvar| {
        const found = c.Cvar_Get(cvar[1], cvar[2], cvar[3]);
        if (cvar[0]) |pointer| pointer.* = found;
    }
    // whether players may use cl_soundHint (src/client/hints.zig); not in the
    // tests against the C, which doesn't have it
    if (!@import("builtin").is_test) _ = c.Cvar_Get("sv_soundHints", "1", archive | server_info);
    if (!@import("builtin").is_test) @import("view.zig").cvar = c.Cvar_Get("sv_antiWallhackView", "0", c.CVAR_CHEAT);
    if (!@import("builtin").is_test) @import("botaid.zig").cvar = c.Cvar_Get("bot_smarter", "7", archive);
    if (!@import("builtin").is_test) {
        const fairmode = @import("fairmode.zig");
        fairmode.cvar = c.Cvar_Get("sv_fairMode", "0", archive);
        fairmode.limit_cvar = c.Cvar_Get("sv_fairModeLimit", "200", archive);
    }

    // listed, and set, before there are any bots
    c.SV_BotInitCvars();
    // the menus use its precompiler
    SV_BotInitBotLib();

    if (0 < c.sv_callvoteWaitTime.*.integer) c.Cvar_Set("g_failedvotetime", "0");
}

/// SV_FinalMessage: to all clients, at once, as the server is about to go
export fn SV_FinalMessage(message: [*:0]u8) void {
    pingfloor.stop();
    // twice, in case one is lost
    for (0..2) |_| {
        for (slots.all()) |*client| {
            if (client.state < c.CS_CONNECTED) continue;
            // our own client needn't disconnect
            if (client.netchan.remoteAddress.type != c.NA_LOOPBACK) {
                SV_BroadcastMessageToClient(client, "%s", message);
                SV_SendServerCommand(client, "disconnect");
            }
            client.nextSnapshotTime = -1; // whatever its rate
            c.SV_SendClientSnapshot(client);
        }
    }
}

/// SV_Shutdown: as a game ends, and before Sys_Quit or Sys_Error
export fn SV_Shutdown(finalmsg: [*:0]u8) void {
    if (c.com_sv_running == null or c.com_sv_running.*.integer == 0) return;
    Com_Printf("----- Server Shutdown (%s) -----\n", finalmsg);

    if (c.com_dedicated.*.integer != 0) c.Cbuf_ExecuteText(c.EXEC_NOW, "stopserverdemo all");
    if (c.svs.clients != null and c.com_errorEntered == 0) SV_FinalMessage(finalmsg);

    c.SV_RemoveOperatorCommands();
    c.SV_MasterShutdown();
    c.SV_ShutdownGameProgs();
    SV_ClearServer();
    if (c.svs.clients != null) {
        // with the downloads and messages they still had
        for (slots.all()) |*client| c.SV_ClearClient(client);
        c.Z_Free(c.svs.clients);
    }
    @memset(std.mem.asBytes(&c.svs), 0);

    c.Cvar_Set("sv_running", "0");
    c.Cvar_Set("ui_singlePlayerActive", "0");
    Com_Printf("---------------------------\n");

    // our own client goes too
    if (c.sv_killserver.*.integer != 2) c.CL_Disconnect(c.qfalse);
}
