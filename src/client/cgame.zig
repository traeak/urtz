//! The cgame's side of the client: Zig replacement for code/client/cl_cgame.c.
//! Loads the cgame VM (CL_InitCGame) and answers its system calls
//! (CL_CgameSystemCalls): the snapshots and user commands it asks for, the
//! server commands it runs (the configstring updates, the big configstrings
//! sent in pieces, Urban Terror's kill spree and chat colours), and the
//! engine calls it makes through the client; and keeps the client's view
//! of the server's time (CL_SetCGameTime).  The client state (cl, clc, cls)
//! comes from code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/cgame_test.zig compares against
//! (code/client/cl_cgame.c with these bugs fixed the same way):
//!  - "disconnect <reason>" passed the server's reason to Com_Error as the
//!    format, so a reason with %s or %n in it read or wrote through the
//!    stack.  It is an argument now; the message is the same.
//!  - "scoresd" and "cchat" looked a player up as configstring
//!    CS_PLAYERS + n, n from the server ("scoresd"'s victim) or from the
//!    gamestate (our client number), unchecked: any n past 479 or below
//!    -544 read outside the configstring table, and 64..479 another
//!    configstring.  A number that isn't a player's (0..MAX_CLIENTS-1) now
//!    reads as no player (team 0).
//!  - The chat line a "tcchat" or "cchat" becomes was CopyString'd and
//!    never freed: a little of the zone lost for every team chat.  It's
//!    tokenized from va's buffer now (Cmd_TokenizeString copies it).
//!  - An unknown system call was assert(0) before the ERR_DROP, so a debug
//!    build stopped the client for what a release build drops the VM for.
//!
//! Known and not fixed (the same in both): a cgame passing 0 for a pointer
//! this file writes through itself (CG_GETGLCONFIG, CG_GETGAMESTATE,
//! CG_GETCURRENTSNAPSHOTNUMBER, CG_GETSNAPSHOT, CG_GETUSERCMD, CG_MEMSET,
//! CG_MEMCPY, CG_STRNCPY, CG_PC_SOURCE_FILE_AND_LINE's line) crashes the
//! client, as VM_ArgBlock hands 0 back as NULL.
//!
//! Not ported: the C's CL_GetParseEntityState, which nothing calls.
const std = @import("std");
const c = @import("client_c");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn va(fmt: [*:0]const u8, ...) [*:0]u8;
extern fn sin(x: f64) f64;
extern fn cos(x: f64) f64;
extern fn atan2(y: f64, x: f64) f64;

// src/net/timesync.zig, src/net/netstats.zig
extern fn NetSync_Adjust(mode: c_int, snapServerTime: c_int, realtime: c_int, delta: c_int, extrapolated: c_int, frameMsec: c_int, timescaleIs1: c_int, kind: *c_int) c_int;
extern fn NetStats_ClientSnapshot() void;
extern fn NetStats_ClientSync(kind: c_int) void;
extern fn NetStats_ClientFrame(snapServerTime: c_int, serverTime: c_int, extrapolated: c_int, enabled: c_int) void;

const ERR_DROP = c.ERR_DROP;
const Args = [*c]isize;

/// Sys_Milliseconds: a function, but on Windows a pointer to one, which
/// translate-c would define rather than refer to
const milliseconds = if (@import("builtin").os.tag == .windows) struct {
    extern var Sys_Milliseconds: ?*const fn () callconv(.c) c_int;
    fn get() c_int {
        return Sys_Milliseconds.?();
    }
}.get else c.Sys_Milliseconds;

/// An unsigned result (a qboolean, an e_status) as the call's result, as C
/// converts it: on a 32-bit target, its bits
fn uret(v: c_uint) isize {
    return if (@bitSizeOf(isize) == 32) @bitCast(v) else v;
}

/// C's (int) of a float on x86-64 (cvttss2si): out of range or NaN is
/// INT_MIN, where Zig's @intFromFloat would be undefined.
fn toInt(f: f32) c_int {
    if (f != f or !(-2147483648.0 <= f and f < 2147483648.0)) return std.math.minInt(c_int);
    return @intFromFloat(f);
}

/// C's (unsigned) of a float on x86-64, as clang does it: through a
/// 64-bit cvttss2si, NaN and out of range giving 0.
fn toUint(f: f32) c_uint {
    if (f != f or !(-9223372036854775808.0 <= f and f < 9223372036854775808.0)) return 0;
    const v: i64 = @intFromFloat(f);
    return @truncate(@as(u64, @bitCast(v)));
}

fn configString(gs: *const c.gameState_t, i: usize) [*c]const u8 {
    return &gs.stringData[@intCast(gs.stringOffsets[i])];
}

/// Player n's configstring, or "" for a number that isn't a player's
/// (see the header).
fn playerInfo(n: c_int) [*c]const u8 {
    if (n < 0 or c.MAX_CLIENTS <= n) return "";
    return configString(&c.cl.gameState, @intCast(c.CS_PLAYERS + n));
}

fn eql(a: [*c]const u8, b: [*:0]const u8) bool {
    return c.strcmp(a, b) == 0;
}

// ---- what the cgame asks for --------------------------------------------

/// CL_GetUserCmd
fn getUserCmd(cmdNumber: c_int, ucmd: *align(1) c.usercmd_t) c_int {
    // cmds[cmdNumber] is the last properly generated command
    // can't return anything that we haven't created yet
    if (c.cl.cmdNumber < cmdNumber) Com_Error(ERR_DROP, "CL_GetUserCmd: %i >= %i", cmdNumber, c.cl.cmdNumber);
    // the usercmd has been overwritten in the wrapping
    // buffer because it is too far out of date
    if (cmdNumber <= c.cl.cmdNumber -% c.CMD_BACKUP) return 0;
    ucmd.* = c.cl.cmds[@intCast(cmdNumber & c.CMD_MASK)];
    return 1;
}

/// CL_GetSnapshot
fn getSnapshot(snapshotNumber: c_int, snapshot: *align(1) c.snapshot_t) c_int {
    if (c.cl.snap.messageNum < snapshotNumber) Com_Error(ERR_DROP, "CL_GetSnapshot: snapshotNumber > cl.snapshot.messageNum");
    // if the frame has fallen out of the circular buffer, we can't return it
    if (c.PACKET_BACKUP <= c.cl.snap.messageNum -% snapshotNumber) return 0;
    // if the frame is not valid, we can't return it
    const clSnap = &c.cl.snapshots[@intCast(snapshotNumber & c.PACKET_MASK)];
    if (clSnap.valid == 0) return 0;
    // if the entities in the frame have fallen out of their
    // circular buffer, we can't return it
    if (c.MAX_PARSE_ENTITIES <= c.cl.parseEntitiesNum -% clSnap.parseEntitiesNum) return 0;

    // write the snapshot
    snapshot.snapFlags = clSnap.snapFlags;
    snapshot.serverCommandSequence = clSnap.serverCommandNum;
    snapshot.ping = clSnap.ping;
    snapshot.serverTime = clSnap.serverTime;
    snapshot.areamask = clSnap.areamask;
    snapshot.ps = clSnap.ps;
    var count = clSnap.numEntities;
    if (c.MAX_ENTITIES_IN_SNAPSHOT < count) {
        c.Com_DPrintf("CL_GetSnapshot: truncated %i entities to %i\n", count, c.MAX_ENTITIES_IN_SNAPSHOT);
        count = c.MAX_ENTITIES_IN_SNAPSHOT;
    }
    snapshot.numEntities = count;
    var i: c_int = 0;
    while (i < count) : (i += 1) {
        snapshot.entities[@intCast(i)] = c.cl.parseEntities[@intCast((clSnap.parseEntitiesNum +% i) & (c.MAX_PARSE_ENTITIES - 1))];
    }
    // FIXME: configstring changes and server commands!!!
    return 1;
}

/// CL_ConfigstringModified: "cs <num> <string>"
fn configstringModified() void {
    const index = c.atoi(c.Cmd_Argv(1));
    if (index < 0 or c.MAX_CONFIGSTRINGS <= index) Com_Error(ERR_DROP, "configstring > MAX_CONFIGSTRINGS");
    // get everything after "cs <num>"
    const s = c.Cmd_ArgsFrom(2);

    const gs = &c.cl.gameState;
    if (c.strcmp(configString(gs, @intCast(index)), s) == 0) return; // unchanged

    // build the new gameState_t
    const oldGs = gs.*;
    gs.* = std.mem.zeroes(c.gameState_t);
    // leave the first 0 for uninitialized strings
    gs.dataCount = 1;
    for (0..c.MAX_CONFIGSTRINGS) |i| {
        const dup: [*c]const u8 = if (i == index) s else configString(&oldGs, i);
        if (dup[0] == 0) continue; // leave with the default empty string
        const len: c_int = @intCast(c.strlen(dup));
        if (c.MAX_GAMESTATE_CHARS < len + 1 + gs.dataCount) Com_Error(ERR_DROP, "MAX_GAMESTATE_CHARS exceeded");
        // append it to the gameState string buffer
        gs.stringOffsets[i] = gs.dataCount;
        @memcpy(gs.stringData[@intCast(gs.dataCount)..][0..@intCast(len + 1)], dup[0..@intCast(len + 1)]);
        gs.dataCount += len + 1;
    }

    // parse serverId and other cvars
    if (index == c.CS_SYSTEMINFO) c.CL_SystemInfoChanged();
}

/// CL_SkinToChatColour: the chat colour of a team's skin (ClearSkies)
fn skinToChatColour(team: c_int, skin_in: c_int) c_int {
    const skin = if (skin_in < 0 or 14 < skin_in) 0 else skin_in;
    var col = skin;
    if (skin == 0) {
        if (team == c.TEAM_RED) {
            col = 1;
        } else if (team == c.TEAM_BLUE) {
            col = 4;
        }
    }
    const skincolours = [15]c_int{
        col, // Default
        2, // Griffins
        1, // Red Dragons
        4, // SWAT
        6, // Purple Haze
        8, // Fugitives
        1, // Oilers -> dark green
        7, // Ice Dragons
        0, // Black Ice
        3, // Desert
        7, // Cowboy
        4, // Cavalry
        7, // Droogs
        6, // DrPink
        5, // DrBlue
    };
    return skincolours[@intCast(skin)];
}

/// "bcs0", "bcs1", "bcs2": a configstring too big for one command, in pieces
var bigConfigString: [c.BIG_INFO_STRING]u8 = @splat(0);

/// CL_GetServerCommand: hands the cgame server command n, tokenized, or
/// returns 0 for one the cgame doesn't see
fn getServerCommand(serverCommandNumber: c_int) c_int {
    // if we have irretrievably lost a reliable command, drop the connection
    if (serverCommandNumber <= c.clc.serverCommandSequence -% c.MAX_RELIABLE_COMMANDS) {
        // when a demo record was started after the client got a whole bunch of
        // reliable commands then the client never got those first reliable commands
        if (c.clc.demoplaying != 0) return 0;
        Com_Error(ERR_DROP, "CL_GetServerCommand: a reliable command was cycled out");
    }
    if (c.clc.serverCommandSequence < serverCommandNumber) Com_Error(ERR_DROP, "CL_GetServerCommand: requested a command not received");

    var s: [*c]u8 = &c.clc.serverCommands[@intCast(serverCommandNumber & (c.MAX_RELIABLE_COMMANDS - 1))];
    c.clc.lastExecutedServerCommand = serverCommandNumber;
    c.Com_DPrintf("serverCommand: %i : %s\n", serverCommandNumber, s);

    var cmd: [*c]u8 = undefined;
    while (true) { // rescan
        c.Cmd_TokenizeString(s);
        cmd = c.Cmd_Argv(0);
        const argc = c.Cmd_Argc();

        if (eql(cmd, "disconnect")) {
            // https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=552
            // allow server to indicate why they were disconnected
            if (2 <= argc) Com_Error(c.ERR_SERVERDISCONNECT, "Server Disconnected - %s", c.Cmd_Argv(1));
            Com_Error(c.ERR_SERVERDISCONNECT, "Server disconnected\n");
        }
        if (eql(cmd, "bcs0")) {
            c.Com_sprintf(&bigConfigString, c.BIG_INFO_STRING, "cs %s \"%s", c.Cmd_Argv(1), c.Cmd_Argv(2));
            return 0;
        }
        if (eql(cmd, "bcs1")) {
            const piece = c.Cmd_Argv(2);
            if (c.BIG_INFO_STRING <= c.strlen(&bigConfigString) + c.strlen(piece)) Com_Error(ERR_DROP, "bcs exceeded BIG_INFO_STRING");
            _ = c.strcat(&bigConfigString, piece);
            return 0;
        }
        if (eql(cmd, "bcs2")) {
            const piece = c.Cmd_Argv(2);
            if (c.BIG_INFO_STRING <= c.strlen(&bigConfigString) + c.strlen(piece) + 1) Com_Error(ERR_DROP, "bcs exceeded BIG_INFO_STRING");
            _ = c.strcat(&bigConfigString, piece);
            _ = c.strcat(&bigConfigString, "\"");
            s = &bigConfigString;
            continue;
        }
        break;
    }

    if (eql(cmd, "cs")) {
        configstringModified();
        // reparse the string, because CL_ConfigstringModified may have done another Cmd_TokenizeString()
        c.Cmd_TokenizeString(s);
        return 1;
    }

    if (eql(cmd, "map_restart")) {
        // clear notify lines and outgoing commands before passing
        // the restart to the cgame
        c.Con_ClearNotify();
        @memset(std.mem.asBytes(&c.cl.cmds), 0);
        return 1;
    }

    // the clientLevelShot command is used during development
    // to generate 128*128 screenshots from the intermission
    // point of levels for the menu system to use
    // we pass it along to the cgame to make apropriate adjustments,
    // but we also clear the console and notify lines here
    if (eql(cmd, "clientLevelShot")) {
        // don't do it if we aren't running the server locally,
        // otherwise malicious remote servers could overwrite
        // the existing thumbnails
        if (c.com_sv_running.*.integer == 0) return 0;
        // close the console
        c.Con_Close();
        // take a special screenshot next frame
        c.Cbuf_AddText("wait ; wait ; wait ; wait ; screenshot levelshot\n");
        return 1;
    }

    // a kill (UrT 4.2 and 4.3): ours, for the spree count
    if (eql(cmd, "scoresd")) {
        if (c.cls.mod != c.MOD_NONE and c.cls.mod != c.MOD_41) {
            const slotIndex = 1;
            const slotIndexOffset: c_int = if (c.cls.mod == c.MOD_42) 11 else 12;
            if (c.atoi(c.Cmd_Argv(slotIndex + slotIndexOffset)) == c.clc.clientNum) {
                const ourTeam = c.cl.snap.ps.persistant[c.PERS_TEAM];
                if (ourTeam == c.TEAM_RED or ourTeam == c.TEAM_BLUE) {
                    const victimNum = c.atoi(c.Cmd_Argv(slotIndex));
                    const victimTeam = c.atoi(c.Info_ValueForKey(playerInfo(victimNum), "t"));
                    if (victimTeam == ourTeam) {
                        c.cl.spreeCount -%= 1; // TK
                    } else {
                        c.cl.spreeCount +%= 1; // KILL OPPONENT
                    }
                } else {
                    c.cl.spreeCount +%= 1; // KILL ENEMY
                }
                // clamp so we can begin right from 0 if we do to many tks
                const spree: f32 = @floatFromInt(c.cl.spreeCount);
                c.cl.spreeCount = toInt(c.Com_Clamp(0, spree, spree));
            }
        }
    }

    if (c.cl_chatArrow.*.integer == 0 and (eql(cmd, "tcchat") or eql(cmd, "cchat"))) {
        const team = c.atoi(c.Cmd_Argv(1));
        var colour: c_int = undefined;
        if (eql(cmd, "tcchat")) {
            colour = skinToChatColour(team, toInt(c.Cvar_VariableValue("cg_skinAlly")));
        } else {
            const myTeam = c.atoi(c.Info_ValueForKey(playerInfo(c.clc.clientNum), "t"));
            if (team == myTeam) {
                colour = skinToChatColour(team, toInt(c.Cvar_VariableValue("cg_skinAlly")));
            } else {
                colour = skinToChatColour(team, toInt(c.Cvar_VariableValue("cg_skinEnemy")));
            }
            if (team == c.TEAM_SPECTATOR or team == c.TEAM_FREE) colour = 7;
        }
        c.Cmd_TokenizeString(va("chat \"^%i%s\"", colour, c.Cmd_Argv(2)));
    }

    // we may want to put a "connect to other server" command here

    // cgame can now act on the command
    return 1;
}

// ---- the system calls -----------------------------------------------------

fn int(a: Args, n: usize) c_int {
    return @truncate(a[n]);
}

fn uint(a: Args, n: usize) c_uint {
    return @bitCast(int(a, n));
}

/// VMF: a float's bits in the low half of the argument
fn flt(a: Args, n: usize) f32 {
    const bits: u32 = @truncate(@as(usize, @bitCast(a[n])));
    return @bitCast(bits);
}

/// A VM pointer for C: UrT's QVMs pass unaligned ones, and C takes them.
fn ptr(comptime T: type, p: ?*anyopaque) [*c]T {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(p));
}

/// VMB: len bytes at argument n, checked against the VM's memory
fn block(a: Args, n: usize, len: isize) ?*anyopaque {
    return c.VM_ArgBlock(a[0], a[n], len);
}

/// VMT: one T
fn typed(comptime T: type, a: Args, n: usize) [*c]T {
    return ptr(T, block(a, n, @sizeOf(T)));
}

/// VMT for what this file writes itself
fn mine(comptime T: type, a: Args, n: usize) *align(1) T {
    return @ptrCast(block(a, n, @sizeOf(T)).?);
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

/// a length for memset and the like (VM_ArgBlock has checked it)
fn size(n: isize) usize {
    return @bitCast(n);
}

/// FloatAsInt: a float's bits as the call's result
fn floatAsInt(f: f64) isize {
    return @as(i32, @bitCast(@as(f32, @floatCast(f))));
}

/// CL_PC_SourceFileAndLine: PC_SourceFileAndLine writes a name of unknown
/// length: write it here, and copy it out checked.  (cgame and ui)
export fn CL_PC_SourceFileAndLine(args: Args) isize {
    var name: [1024]u8 = undefined;
    var line: c_int = undefined;
    if (c.botlib_export.*.PC_SourceFileAndLine.?(int(args, 1), &name, &line) == 0) return 0;
    const len: isize = @intCast(c.strlen(&name));
    _ = c.strcpy(ptr(u8, block(args, 2, len + 1)), &name);
    mine(c_int, args, 3).* = line;
    return 1;
}

const re = &c.re;

/// CL_CgameSystemCalls: the cgame module is making a system call
export fn CL_CgameSystemCalls(args: Args) callconv(.c) isize {
    const a = args;
    switch (a[0]) {
        c.CG_PRINT => c.Com_Printf("%s", str(a, 1)),
        c.CG_ERROR => Com_Error(ERR_DROP, "%s", str(a, 1)),
        c.CG_MILLISECONDS => return milliseconds(),
        c.CG_CVAR_REGISTER => c.Cvar_Register(typed(c.vmCvar_t, a, 1), str(a, 2), str(a, 3), int(a, 4)),
        c.CG_CVAR_UPDATE => c.Cvar_Update(typed(c.vmCvar_t, a, 1)),
        c.CG_CVAR_SET => {
            // exclude some game module cvars
            if (c.Q_stricmp(str(a, 1), "snaps") == 0) return 0;
            c.Cvar_Set(str(a, 1), str(a, 2));
        },
        c.CG_CVAR_VARIABLESTRINGBUFFER => c.Cvar_VariableStringBuffer(str(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.CG_ARGC => return c.Cmd_Argc(),
        c.CG_ARGV => c.Cmd_ArgvBuffer(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.CG_ARGS => c.Cmd_ArgsBuffer(ptr(u8, block(a, 1, a[2])), int(a, 2)),
        c.CG_FS_FOPENFILE => return c.FS_FOpenFileByMode(str(a, 1), typed(c.fileHandle_t, a, 2), uint(a, 3)),
        // (no file, nothing read)
        c.CG_FS_READ => _ = c.FS_Read2(if (a[3] != 0) block(a, 1, a[2]) else null, int(a, 2), int(a, 3)),
        c.CG_FS_WRITE => _ = c.FS_Write(if (a[3] != 0) block(a, 1, a[2]) else null, int(a, 2), int(a, 3)),
        c.CG_FS_FCLOSEFILE => c.FS_FCloseFile(int(a, 1)),
        c.CG_FS_SEEK => return c.FS_Seek(int(a, 1), @truncate(a[2]), int(a, 3)),
        c.CG_SENDCONSOLECOMMAND => c.Cbuf_AddText(str(a, 1)),
        c.CG_ADDCOMMAND => c.Cmd_AddCommand(str(a, 1), null),
        c.CG_REMOVECOMMAND => c.Cmd_RemoveCommand(str(a, 1)),
        c.CG_SENDCLIENTCOMMAND => c.CL_AddReliableCommand(str(a, 1)),
        // this is used during lengthy level loading, so pump message loop
        // (not Com_EventLoop: a restart then crashes, and does happen when
        // the map changes during a pk3 download)
        c.CG_UPDATESCREEN => c.SCR_UpdateScreen(),
        c.CG_CM_LOADMAP => {
            var checksum: c_int = undefined;
            c.CM_LoadMap(str(a, 1), 1, &checksum);
        },
        c.CG_CM_NUMINLINEMODELS => return c.CM_NumInlineModels(),
        c.CG_CM_INLINEMODEL => return c.CM_InlineModel(int(a, 1)),
        c.CG_CM_TEMPBOXMODEL => return c.CM_TempBoxModel(vec(a, 1), vec(a, 2), 0),
        c.CG_CM_TEMPCAPSULEMODEL => return c.CM_TempBoxModel(vec(a, 1), vec(a, 2), 1),
        c.CG_CM_POINTCONTENTS => return c.CM_PointContents(vec(a, 1), int(a, 2)),
        c.CG_CM_TRANSFORMEDPOINTCONTENTS => return c.CM_TransformedPointContents(vec(a, 1), int(a, 2), vec(a, 3), vec(a, 4)),
        c.CG_CM_BOXTRACE => c.CM_BoxTrace(typed(c.trace_t, a, 1), vec(a, 2), vec(a, 3), vec(a, 4), vec(a, 5), int(a, 6), int(a, 7), 0),
        c.CG_CM_CAPSULETRACE => c.CM_BoxTrace(typed(c.trace_t, a, 1), vec(a, 2), vec(a, 3), vec(a, 4), vec(a, 5), int(a, 6), int(a, 7), 1),
        c.CG_CM_TRANSFORMEDBOXTRACE => c.CM_TransformedBoxTrace(typed(c.trace_t, a, 1), vec(a, 2), vec(a, 3), vec(a, 4), vec(a, 5), int(a, 6), int(a, 7), vec(a, 8), vec(a, 9), 0),
        c.CG_CM_TRANSFORMEDCAPSULETRACE => c.CM_TransformedBoxTrace(typed(c.trace_t, a, 1), vec(a, 2), vec(a, 3), vec(a, 4), vec(a, 5), int(a, 6), int(a, 7), vec(a, 8), vec(a, 9), 1),
        // (points[0] is read even for no points)
        c.CG_CM_MARKFRAGMENTS => return re.MarkFragments.?(int(a, 1), array(c.vec3_t, a, 2, if (a[1] < 1) 1 else a[1]), vec(a, 3), int(a, 4), ptr(f32, c.VM_ArgArray(a[0], a[5], a[4], @sizeOf(c.vec3_t))), int(a, 6), array(c.markFragment_t, a, 7, a[6])),
        c.CG_S_STARTSOUND => c.S_StartSound(vec(a, 1), int(a, 2), int(a, 3), int(a, 4)),
        c.CG_S_STARTLOCALSOUND => c.S_StartLocalSound(int(a, 1), int(a, 2)),
        c.CG_S_CLEARLOOPINGSOUNDS => c.S_ClearLoopingSounds(uint(a, 1)),
        c.CG_S_ADDLOOPINGSOUND => c.S_AddLoopingSound(int(a, 1), vec(a, 2), vec(a, 3), int(a, 4)),
        c.CG_S_ADDREALLOOPINGSOUND => c.S_AddRealLoopingSound(int(a, 1), vec(a, 2), vec(a, 3), int(a, 4)),
        c.CG_S_STOPLOOPINGSOUND => c.S_StopLoopingSound(int(a, 1)),
        c.CG_S_UPDATEENTITYPOSITION => c.S_UpdateEntityPosition(int(a, 1), vec(a, 2)),
        c.CG_S_RESPATIALIZE => c.S_Respatialize(int(a, 1), vec(a, 2), ptr(c.vec3_t, block(a, 3, @sizeOf([3]c.vec3_t))), int(a, 4)),
        c.CG_S_REGISTERSOUND => return c.S_RegisterSound(str(a, 1), uint(a, 2)),
        c.CG_S_STARTBACKGROUNDTRACK => c.S_StartBackgroundTrack(str(a, 1), str(a, 2)),
        c.CG_R_LOADWORLDMAP => re.LoadWorld.?(str(a, 1)),
        c.CG_R_REGISTERMODEL => return re.RegisterModel.?(str(a, 1)),
        c.CG_R_REGISTERSKIN => return re.RegisterSkin.?(str(a, 1)),
        c.CG_R_REGISTERSHADER => return re.RegisterShader.?(str(a, 1)),
        c.CG_R_REGISTERSHADERNOMIP => return re.RegisterShaderNoMip.?(str(a, 1)),
        c.CG_R_REGISTERFONT => re.RegisterFont.?(str(a, 1), int(a, 2), typed(c.fontInfo_t, a, 3)),
        c.CG_R_CLEARSCENE => re.ClearScene.?(),
        c.CG_R_ADDREFENTITYTOSCENE => re.AddRefEntityToScene.?(typed(c.refEntity_t, a, 1)),
        c.CG_R_ADDPOLYTOSCENE => re.AddPolyToScene.?(int(a, 1), int(a, 2), array(c.polyVert_t, a, 3, a[2]), 1),
        c.CG_R_ADDPOLYSTOSCENE => {
            if (a[4] < 0 or @divTrunc(c.INT_MAX, @as(c_int, @sizeOf(c.polyVert_t))) < a[4]) Com_Error(ERR_DROP, "CG_R_ADDPOLYSTOSCENE: %d polys", int(a, 4));
            re.AddPolyToScene.?(int(a, 1), int(a, 2), ptr(c.polyVert_t, c.VM_ArgArray(a[0], a[3], a[2], a[4] * @sizeOf(c.polyVert_t))), int(a, 4));
        },
        c.CG_R_LIGHTFORPOINT => return re.LightForPoint.?(vec(a, 1), vec(a, 2), vec(a, 3), vec(a, 4)),
        c.CG_R_ADDLIGHTTOSCENE => re.AddLightToScene.?(vec(a, 1), flt(a, 2), flt(a, 3), flt(a, 4), flt(a, 5)),
        c.CG_R_ADDADDITIVELIGHTTOSCENE => re.AddAdditiveLightToScene.?(vec(a, 1), flt(a, 2), flt(a, 3), flt(a, 4), flt(a, 5)),
        c.CG_R_RENDERSCENE => re.RenderScene.?(typed(c.refdef_t, a, 1)),
        c.CG_R_SETCOLOR => re.SetColor.?(ptr(f32, block(a, 1, @sizeOf([4]f32)))),
        c.CG_R_DRAWSTRETCHPIC => re.DrawStretchPic.?(flt(a, 1), flt(a, 2), flt(a, 3), flt(a, 4), flt(a, 5), flt(a, 6), flt(a, 7), flt(a, 8), int(a, 9)),
        c.CG_R_MODELBOUNDS => re.ModelBounds.?(int(a, 1), vec(a, 2), vec(a, 3)),
        c.CG_R_LERPTAG => return re.LerpTag.?(typed(c.orientation_t, a, 1), int(a, 2), int(a, 3), int(a, 4), flt(a, 5), str(a, 6)),
        c.CG_GETGLCONFIG => mine(c.glconfig_t, a, 1).* = c.cls.glconfig,
        c.CG_GETGAMESTATE => mine(c.gameState_t, a, 1).* = c.cl.gameState,
        c.CG_GETCURRENTSNAPSHOTNUMBER => {
            // (both checked before either is written)
            const snapshotNumber = mine(c_int, a, 1);
            const serverTime = mine(c_int, a, 2);
            snapshotNumber.* = c.cl.snap.messageNum;
            serverTime.* = c.cl.snap.serverTime;
        },
        c.CG_GETSNAPSHOT => return getSnapshot(int(a, 1), mine(c.snapshot_t, a, 2)),
        c.CG_GETSERVERCOMMAND => return getServerCommand(int(a, 1)),
        c.CG_GETCURRENTCMDNUMBER => return c.cl.cmdNumber,
        c.CG_GETUSERCMD => return getUserCmd(int(a, 1), mine(c.usercmd_t, a, 2)),
        c.CG_SETUSERCMDVALUE => {
            c.cl.cgameUserCmdValue = int(a, 1);
            c.cl.cgameSensitivity = flt(a, 2);
        },
        c.CG_MEMORY_REMAINING => return c.Hunk_MemoryRemaining(),
        c.CG_KEY_ISDOWN => return uret(c.Key_IsDown(int(a, 1))),
        c.CG_KEY_GETCATCHER => return c.Key_GetCatcher(),
        c.CG_KEY_SETCATCHER => c.Key_SetCatcher(int(a, 1)),
        c.CG_KEY_GETKEY => return c.Key_GetKey(str(a, 1)),

        c.CG_MEMSET => _ = c.memset(block(a, 1, a[3]), int(a, 2), size(a[3])),
        c.CG_MEMCPY => _ = c.memcpy(block(a, 1, a[3]), block(a, 2, a[3]), size(a[3])),
        c.CG_STRNCPY => {
            _ = c.strncpy(ptr(u8, block(a, 1, a[3])), c.VM_ArgStringN(a[0], a[2], a[3]), size(a[3]));
            return a[1];
        },
        c.CG_SIN => return floatAsInt(sin(flt(a, 1))),
        c.CG_COS => return floatAsInt(cos(flt(a, 1))),
        c.CG_ATAN2 => return floatAsInt(atan2(flt(a, 1), flt(a, 2))),
        c.CG_SQRT => return floatAsInt(@sqrt(@as(f64, flt(a, 1)))),
        c.CG_FLOOR => return floatAsInt(@floor(@as(f64, flt(a, 1)))),
        c.CG_CEIL => return floatAsInt(@ceil(@as(f64, flt(a, 1)))),
        c.CG_ACOS => return floatAsInt(c.Q_acos(flt(a, 1))),

        c.CG_PC_ADD_GLOBAL_DEFINE => return c.botlib_export.*.PC_AddGlobalDefine.?(str(a, 1)),
        c.CG_PC_LOAD_SOURCE => return c.botlib_export.*.PC_LoadSourceHandle.?(str(a, 1)),
        c.CG_PC_FREE_SOURCE => return c.botlib_export.*.PC_FreeSourceHandle.?(int(a, 1)),
        c.CG_PC_READ_TOKEN => return c.botlib_export.*.PC_ReadTokenHandle.?(int(a, 1), typed(c.pc_token_t, a, 2)),
        c.CG_PC_SOURCE_FILE_AND_LINE => return CL_PC_SourceFileAndLine(a),

        c.CG_S_STOPBACKGROUNDTRACK => c.S_StopBackgroundTrack(),
        c.CG_REAL_TIME => return c.Com_RealTime(typed(c.qtime_t, a, 1)),
        c.CG_SNAPVECTOR => c.Sys_SnapVector(vec(a, 1)),

        c.CG_CIN_PLAYCINEMATIC => return c.CIN_PlayCinematic(str(a, 1), int(a, 2), int(a, 3), int(a, 4), int(a, 5), int(a, 6)),
        c.CG_CIN_STOPCINEMATIC => return uret(c.CIN_StopCinematic(int(a, 1))),
        c.CG_CIN_RUNCINEMATIC => return uret(c.CIN_RunCinematic(int(a, 1))),
        c.CG_CIN_DRAWCINEMATIC => c.CIN_DrawCinematic(int(a, 1)),
        c.CG_CIN_SETEXTENTS => c.CIN_SetExtents(int(a, 1), int(a, 2), int(a, 3), int(a, 4), int(a, 5)),

        c.CG_R_REMAP_SHADER => re.RemapShader.?(str(a, 1), str(a, 2), str(a, 3)),
        c.CG_GET_ENTITY_TOKEN => return uret(re.GetEntityToken.?(ptr(u8, block(a, 1, a[2])), int(a, 2))),
        c.CG_R_INPVS => return uret(re.inPVS.?(vec(a, 1), vec(a, 2))),

        else => Com_Error(ERR_DROP, "Bad cgame system trap: %ld", @as(c_long, @truncate(a[0]))),
    }
    return 0;
}

// ---- loading and running the cgame ----------------------------------------

/// CL_InitCGame: should only be called by CL_StartHunkUsers
export fn CL_InitCGame() void {
    const t1 = milliseconds();

    // put away the console
    c.Con_Close();

    // find the current mapname
    const info = configString(&c.cl.gameState, c.CS_SERVERINFO);
    const mapname = c.Info_ValueForKey(info, "mapname");
    c.Com_sprintf(&c.cl.mapname, @sizeOf(@TypeOf(c.cl.mapname)), "maps/%s.bsp", mapname);

    // load the dll or bytecode
    // (if sv_pure is set we only allow qvms to be loaded)
    const interpret: c.vmInterpret_t = if (c.cl_connectedToPureServer != 0) c.VMI_COMPILED else toUint(c.Cvar_VariableValue("vm_cgame"));
    c.cgvm = c.VM_Create("cgame", CL_CgameSystemCalls, interpret);
    if (c.cgvm == null) Com_Error(ERR_DROP, "VM_Create on cgame failed");
    c.cls.state = c.CA_LOADING;

    // init for this gamestate
    // use the lastExecutedServerCommand instead of the serverCommandSequence
    // otherwise server commands sent just before a gamestate are dropped
    _ = c.VM_Call(c.cgvm, c.CG_INIT, c.clc.serverMessageSequence, c.clc.lastExecutedServerCommand, c.clc.clientNum);

    // reset any CVAR_CHEAT cvars registered by cgame
    if (c.clc.demoplaying == 0 and c.cl_connectedToCheatServer == 0) c.Cvar_SetCheatState();

    // we will send a usercmd this frame, which
    // will cause the server to send us the first snapshot
    c.cls.state = c.CA_PRIMED;

    const t2 = milliseconds();
    c.Com_Printf("CL_InitCGame: %5.2f seconds\n", @as(f64, @floatFromInt(t2 -% t1)) / 1000.0);

    // have the renderer touch all its images, so they are present
    // on the card even if the driver does deferred loading
    re.EndRegistration.?();

    // make sure everything is paged in
    if (c.Sys_LowPhysicalMemory() == 0) c.Com_TouchMemory();

    // unlock snaps cvar so it can be tuned on our side
    const snaps = c.Cvar_FindVar("snaps");
    if (snaps != null) {
        c.Com_Printf("CL_InitCGame: removing CVAR_CHEAT flag from '%s' cvar\n", snaps.*.name);
        snaps.*.flags &= ~c.CVAR_CHEAT;
    }

    // read modversion so we can turn the engine for Urban Terror 4.2/4.3
    const modversion = c.Cvar_VariableString("ui_modversion");
    if (c.Q_strsub(modversion, "4.3") != 0) {
        c.Com_Printf("CL_InitCGame: working in Urban Terror 4.3 mode (ui_modversion=%s)", modversion);
        c.cls.mod = c.MOD_43;
    } else if (c.Q_strsub(modversion, "4.2") != 0) {
        c.Com_Printf("CL_InitCGame: working in Urban Terror 4.2 mode (ui_modversion=%s)", modversion);
        c.cls.mod = c.MOD_42;
    } else if (c.Q_strsub(modversion, "4.1") != 0) {
        c.Com_Printf("CL_InitCGame: working in Urban Terror 4.1 mode (ui_modversion=%s)", modversion);
        c.cls.mod = c.MOD_41;
    } else {
        c.Com_Printf("CL_InitCGame: non-optimized game detected (ui_modversion=%s)", modversion);
        c.cls.mod = c.MOD_NONE;
    }

    // clear anything that got printed
    c.Con_ClearNotify();
}

/// CL_ShutdownCGame
export fn CL_ShutdownCGame() void {
    c.cls.keyCatchers &= ~c.KEYCATCH_CGAME;
    c.cls.cgameStarted = 0;
    if (c.cgvm == null) return;
    _ = c.VM_Call(c.cgvm, c.CG_SHUTDOWN);
    c.VM_Free(c.cgvm);
    c.cgvm = null;
}

/// CL_GameCommand: see if the current console command is claimed by the cgame
export fn CL_GameCommand() c.qboolean {
    if (c.cgvm == null) return 0;
    return @truncate(@as(usize, @bitCast(c.VM_Call(c.cgvm, c.CG_CONSOLE_COMMAND))));
}

/// CL_CGameRendering
export fn CL_CGameRendering(stereo: c.stereoFrame_t) void {
    _ = c.VM_Call(c.cgvm, c.CG_DRAW_ACTIVE_FRAME, c.cl.serverTime, stereo, c.clc.demoplaying);
    c.VM_Debug(0);
}

/// CL_AdjustTimeDelta: adjust the client's view of server time.
///
/// We attempt to have cl.serverTime exactly equal the server's view of
/// time plus the timeNudge, but with variable latencies over the internet
/// it will often need to drift a bit to match conditions.  Our ideal time
/// would be to have the adjusted time approach, but not pass, the very
/// latest snapshot.  Adjustments are only made when a new snapshot arrives
/// with a rational latency, which keeps the adjustment process framerate
/// independent and prevents massive overadjustment during times of
/// significant packet loss or bursted delayed packets.  (The decision is
/// src/net/timesync.zig's.)
fn adjustTimeDelta() void {
    var kind: c_int = 0;
    c.cl.newSnapshots = 0;

    // the delta never drifts when replaying a demo
    if (c.clc.demoplaying != 0) return;

    const timescale = c.com_timescale.*.value;
    c.cl.serverTimeDelta = NetSync_Adjust(c.cl_timeSync.*.integer, c.cl.snap.serverTime, c.cls.realtime, c.cl.serverTimeDelta, @bitCast(c.cl.extrapolatedSnapshot), c.cls.frametime, @intFromBool(timescale == 0 or timescale == 1), &kind);
    if (kind == 0) {
        c.cl.oldServerTime = c.cl.snap.serverTime; // FIXME: is this a problem for cgame?
        c.cl.serverTime = c.cl.snap.serverTime;
        if (c.cl_showTimeDelta.*.integer != 0) c.Com_Printf("<RESET> ");
    } else if (kind == 1 and c.cl_showTimeDelta.*.integer != 0) {
        c.Com_Printf("<FAST> ");
    }
    // legacy only consumes the flag on its -2 step; jitter-aware mode doesn't use it
    if (kind == 3 or c.cl_timeSync.*.integer == 1) c.cl.extrapolatedSnapshot = 0;
    if (kind != 4) NetStats_ClientSync(kind);

    if (c.cl_showTimeDelta.*.integer != 0) c.Com_Printf("%i ", c.cl.serverTimeDelta);
}

/// CL_FirstSnapshot
export fn CL_FirstSnapshot() void {
    // ignore snapshots that don't have entities
    if (c.cl.snap.snapFlags & c.SNAPFLAG_NOT_ACTIVE != 0) return;
    c.cls.state = c.CA_ACTIVE;

    // set the timedelta so we are exactly on this first frame
    c.cl.serverTimeDelta = c.cl.snap.serverTime -% c.cls.realtime;
    c.cl.oldServerTime = c.cl.snap.serverTime;

    c.clc.timeDemoBaseTime = c.cl.snap.serverTime;

    // if this is the first frame of active play,
    // execute the contents of activeAction now
    // this is to allow scripting a timedemo to start right
    // after loading
    if (c.cl_activeAction.*.string[0] != 0) {
        c.Cbuf_AddText(c.cl_activeAction.*.string);
        c.Cvar_Set("activeAction", "");
    }

    c.Sys_BeginProfiling();
}

/// CL_SetCGameTime
export fn CL_SetCGameTime() void {
    // getting a valid frame message ends the connection process
    if (c.cls.state != c.CA_ACTIVE) {
        if (c.cls.state != c.CA_PRIMED) return;
        if (c.clc.demoplaying != 0) {
            // we shouldn't get the first snapshot on the same frame
            // as the gamestate, because it causes a bad time skip
            if (c.clc.firstDemoFrameSkipped == 0) {
                c.clc.firstDemoFrameSkipped = 1;
                return;
            }
            c.CL_ReadDemoMessage();
        }
        if (c.cl.newSnapshots != 0) {
            c.cl.newSnapshots = 0;
            CL_FirstSnapshot();
        }
        if (c.cls.state != c.CA_ACTIVE) return;
    }

    // if we have gotten to this point, cl.snap is guaranteed to be valid
    if (c.cl.snap.valid == 0) Com_Error(ERR_DROP, "CL_SetCGameTime: !cl.snap.valid");

    // allow pause in single player
    if (c.sv_paused.*.integer != 0 and c.CL_CheckPaused() != 0 and c.com_sv_running.*.integer != 0) return; // paused

    if (c.cl.snap.serverTime < c.cl.oldFrameServerTime) Com_Error(ERR_DROP, "cl.snap.serverTime < cl.oldFrameServerTime");
    c.cl.oldFrameServerTime = c.cl.snap.serverTime;

    // get our current view of time
    if (c.clc.demoplaying != 0 and c.cl_freezeDemo.*.integer != 0) {
        // cl_freezeDemo is used to lock a demo in place for single frame advances
    } else {
        // cl_timeNudge is a user adjustable cvar that allows more
        // or less latency to be added in the interest of better
        // smoothness or better responsiveness.
        const tn = std.math.clamp(c.cl_timeNudge.*.integer, -30, 30);
        c.cl.serverTime = c.cls.realtime +% c.cl.serverTimeDelta -% tn;

        // guarantee that time will never flow backwards, even if
        // serverTimeDelta made an adjustment or cl_timeNudge was changed
        if (c.cl.serverTime < c.cl.oldServerTime) c.cl.serverTime = c.cl.oldServerTime;
        c.cl.oldServerTime = c.cl.serverTime;

        // note if we are almost past the latest frame (without timeNudge),
        // so we will try and adjust back a bit when the next snapshot arrives
        if (c.cl.snap.serverTime -% 5 <= c.cls.realtime +% c.cl.serverTimeDelta) c.cl.extrapolatedSnapshot = 1;
    }

    // if we have gotten new snapshots, drift serverTimeDelta
    // don't do this every frame, or a period of packet loss would
    // make a huge adjustment
    if (c.clc.demoplaying == 0) NetStats_ClientFrame(c.cl.snap.serverTime, c.cl.serverTime, @bitCast(c.cl.extrapolatedSnapshot), c.cl_netstats.*.integer);
    if (c.cl.newSnapshots != 0) {
        NetStats_ClientSnapshot();
        adjustTimeDelta();
    }

    if (c.clc.demoplaying == 0) return;

    // if we are playing a demo back, we can just keep reading
    // messages from the demo file until the cgame definately
    // has valid snapshots to interpolate between

    // a timedemo will always use a deterministic set of time samples
    // no matter what speed machine it is run on,
    // while a normal demo may have different time samples
    // each time it is played back
    if (c.cl_timedemo.*.integer != 0) {
        if (c.clc.timeDemoStart == 0) c.clc.timeDemoStart = milliseconds();
        c.clc.timeDemoFrames +%= 1;
        c.cl.serverTime = c.clc.timeDemoBaseTime +% c.clc.timeDemoFrames *% 50;
    }

    while (c.cl.snap.serverTime <= c.cl.serverTime) {
        // feed another messag, which should change
        // the contents of cl.snap
        c.CL_ReadDemoMessage();
        if (c.cls.state != c.CA_ACTIVE) return; // end of demo
    }
}
