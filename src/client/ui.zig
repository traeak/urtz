//! The ui's side of the client: Zig replacement for code/client/cl_ui.c.
//! Loads the ui VM (CL_InitUI) and answers its system calls
//! (CL_UISystemCalls): the engine calls it makes through the client, the
//! client's state it reads (the connection, configstrings, the server
//! browser's lists and pings, the key bindings, the clipboard and the CD
//! key), and the server lists it keeps (LAN_*), with their cache,
//! servercache.dat.  The client state (cl, clc, cls) comes from
//! code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/ui_test.zig compares against
//! (code/client/cl_ui.c with these bugs fixed the same way):
//!  - servercache.dat's three counts were believed: a count past its list's
//!    end, or below 0, from a damaged file sent LAN_RemoveServer reading
//!    and moving servers outside the list, and LAN_AddServer writing past
//!    it.  A count that doesn't fit its list reads as an empty list.
//!  - A servercache.dat cut short in its header left the lists' size
//!    unread, and what was on the stack decided whether the lists were
//!    read.  Such a file has no lists now.
//!  - LAN_AddServer wrote servers[-1] while the global or mplayer list was
//!    waiting for the master's answer (its count is -1 then): a server's
//!    worth of cls before the list, the count among it.  A list waiting for
//!    the master takes no servers now (-1, as for a full list).
//!  - UI_COPYSTRING copied the ui's string into the zone and dropped the
//!    copy: a leak each call, with nothing to show for it.  It only checks
//!    the string now.
//!
//! Known and not fixed (the same in both): a ui passing 0 for a pointer
//! this file writes through (UI_GETCLIENTSTATE, UI_GETGLCONFIG, the buffers
//! of UI_GETCONFIGSTRING, UI_GETCLIPBOARDDATA, UI_KEY_GETBINDINGBUF and the
//! LAN_ queries, UI_GET_CDKEY, UI_MEMSET, UI_MEMCPY, UI_STRNCPY) crashes
//! the client, as VM_ArgBlock hands 0 back as NULL; and a buffer length
//! below 1 where Q_strncpyz copies is its ERR_FATAL.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn va(fmt: [*:0]const u8, ...) [*:0]u8;
extern fn sin(x: f64) f64;
extern fn cos(x: f64) f64;
extern fn atan2(y: f64, x: f64) f64;

const ERR_DROP = c.ERR_DROP;

const sc = @import("syscall.zig");
const Args = sc.Args;
const milliseconds = sc.milliseconds;
const uret = sc.uret;
const toUint = sc.toUint;
const int = sc.int;
const uint = sc.uint;
const flt = sc.flt;
const ptr = sc.ptr;
const block = sc.block;
const typed = sc.typed;
const mine = sc.mine;
const vec = sc.vec;
const array = sc.array;
const str = sc.str;
const size = sc.size;
const floatAsInt = sc.floatAsInt;

const re = &c.re;

/// the ui's VM (client.h's uivm)
export var uivm: ?*c.vm_t = null;

/// GetClientState
fn getClientState(state: *align(1) c.uiClientState_t) void {
    state.connectPacketCount = c.clc.connectPacketCount;
    state.connState = c.cls.state;
    c.Q_strncpyz(&state.servername, &c.cls.servername, @sizeOf(@TypeOf(state.servername)));
    c.Q_strncpyz(&state.updateInfoString, &c.cls.updateInfoString, @sizeOf(@TypeOf(state.updateInfoString)));
    c.Q_strncpyz(&state.messageString, &c.clc.serverMessage, @sizeOf(@TypeOf(state.messageString)));
    c.Q_strncpyz(&state.serverAddress, c.NET_AdrToString(c.clc.serverAddress), @sizeOf(@TypeOf(state.serverAddress)));
    state.clientNum = c.cl.snap.ps.clientNum;
}

// ---- the server lists -----------------------------------------------------

const List = struct { servers: [*]c.serverInfo_t, count: *c_int, max: c_int };

/// A source's list (AS_LOCAL, AS_MPLAYER, AS_GLOBAL, AS_FAVORITES), or null
fn list(source: c_int) ?List {
    return switch (source) {
        c.AS_LOCAL => .{ .servers = &c.cls.localServers, .count = &c.cls.numlocalservers, .max = c.MAX_OTHER_SERVERS },
        c.AS_MPLAYER => .{ .servers = &c.cls.mplayerServers, .count = &c.cls.nummplayerservers, .max = c.MAX_OTHER_SERVERS },
        c.AS_GLOBAL => .{ .servers = &c.cls.globalServers, .count = &c.cls.numglobalservers, .max = c.MAX_GLOBAL_SERVERS },
        c.AS_FAVORITES => .{ .servers = &c.cls.favoriteServers, .count = &c.cls.numfavoriteservers, .max = c.MAX_OTHER_SERVERS },
        else => null,
    };
}

/// LAN_GetServerPtr: server n of a source's list, if n is inside the list's
/// array (not its count)
fn serverPtr(source: c_int, n: c_int) ?*c.serverInfo_t {
    const l = list(source) orelse return null;
    if (n < 0 or l.max <= n) return null;
    return &l.servers[cast(usize, n)];
}

/// A count from servercache.dat, or 0 for one that doesn't fit its list
/// (see the header)
fn cachedCount(count: c_int, max: c_int) c_int {
    return if (count < 0 or max < count) 0 else count;
}

const cacheSize = @sizeOf(@TypeOf(c.cls.globalServers)) + @sizeOf(@TypeOf(c.cls.favoriteServers)) + @sizeOf(@TypeOf(c.cls.mplayerServers));

/// LAN_LoadCachedServers
export fn LAN_LoadCachedServers() void {
    c.cls.numglobalservers = 0;
    c.cls.nummplayerservers = 0;
    c.cls.numfavoriteservers = 0;
    c.cls.numGlobalServerAddresses = 0;
    var fileIn: c.fileHandle_t = undefined;
    if (c.FS_SV_FOpenFileRead("servercache.dat", &fileIn) == 0) return;
    var sz: c_int = 0; // (a file cut short in its header has no lists)
    _ = c.FS_Read(&c.cls.numglobalservers, @sizeOf(c_int), fileIn);
    _ = c.FS_Read(&c.cls.nummplayerservers, @sizeOf(c_int), fileIn);
    _ = c.FS_Read(&c.cls.numfavoriteservers, @sizeOf(c_int), fileIn);
    _ = c.FS_Read(&sz, @sizeOf(c_int), fileIn);
    if (sz == cacheSize) {
        _ = c.FS_Read(&c.cls.globalServers, @sizeOf(@TypeOf(c.cls.globalServers)), fileIn);
        _ = c.FS_Read(&c.cls.mplayerServers, @sizeOf(@TypeOf(c.cls.mplayerServers)), fileIn);
        _ = c.FS_Read(&c.cls.favoriteServers, @sizeOf(@TypeOf(c.cls.favoriteServers)), fileIn);
    } else {
        c.cls.numglobalservers = 0;
        c.cls.nummplayerservers = 0;
        c.cls.numfavoriteservers = 0;
        c.cls.numGlobalServerAddresses = 0;
    }
    c.FS_FCloseFile(fileIn);
    c.cls.numglobalservers = cachedCount(c.cls.numglobalservers, c.MAX_GLOBAL_SERVERS);
    c.cls.nummplayerservers = cachedCount(c.cls.nummplayerservers, c.MAX_OTHER_SERVERS);
    c.cls.numfavoriteservers = cachedCount(c.cls.numfavoriteservers, c.MAX_OTHER_SERVERS);
}

/// LAN_SaveServersToCache
export fn LAN_SaveServersToCache() void {
    const fileOut = c.FS_SV_FOpenFileWrite("servercache.dat");
    _ = c.FS_Write(&c.cls.numglobalservers, @sizeOf(c_int), fileOut);
    _ = c.FS_Write(&c.cls.nummplayerservers, @sizeOf(c_int), fileOut);
    _ = c.FS_Write(&c.cls.numfavoriteservers, @sizeOf(c_int), fileOut);
    const sz: c_int = cacheSize;
    _ = c.FS_Write(&sz, @sizeOf(c_int), fileOut);
    _ = c.FS_Write(&c.cls.globalServers, @sizeOf(@TypeOf(c.cls.globalServers)), fileOut);
    _ = c.FS_Write(&c.cls.mplayerServers, @sizeOf(@TypeOf(c.cls.mplayerServers)), fileOut);
    _ = c.FS_Write(&c.cls.favoriteServers, @sizeOf(@TypeOf(c.cls.favoriteServers)), fileOut);
    c.FS_FCloseFile(fileOut);
}

/// LAN_ResetPings
fn resetPings(source: c_int) void {
    const l = list(source) orelse return;
    for (l.servers[0..cast(usize, l.max)]) |*s| s.ping = -1;
}

/// LAN_AddServer: 1 added, 0 already there, -1 no room (or no such list,
/// or one waiting for the master: see the header)
fn addServer(source: c_int, name: [*c]const u8, address: [*c]const u8) c_int {
    const l = list(source) orelse return -1;
    if (l.count.* < 0 or l.max <= l.count.*) return -1;
    var adr: c.netadr_t = undefined;
    _ = c.NET_StringToAdr(address, &adr);
    const n: usize = cast(usize, l.count.*);
    for (l.servers[0..n]) |s| {
        if (c.NET_CompareAdr(s.adr, adr) != 0) return 0;
    }
    const s = &l.servers[n];
    s.adr = adr;
    c.Q_strncpyz(&s.hostName, name, @sizeOf(@TypeOf(s.hostName)));
    s.visible = 1;
    l.count.* += 1;
    return 1;
}

/// LAN_RemoveServer
fn removeServer(source: c_int, addr: [*c]const u8) void {
    const l = list(source) orelse return;
    var comp: c.netadr_t = undefined;
    _ = c.NET_StringToAdr(addr, &comp);
    var i: c_int = 0;
    while (i < l.count.*) : (i += 1) {
        if (c.NET_CompareAdr(comp, l.servers[cast(usize, i)].adr) != 0) {
            var j = i;
            while (j < l.count.* - 1) : (j += 1) {
                _ = c.Com_Memcpy(&l.servers[cast(usize, j)], &l.servers[cast(usize, j + 1)], @sizeOf(c.serverInfo_t));
            }
            l.count.* -= 1;
            return;
        }
    }
}

/// LAN_GetServerCount
fn serverCount(source: c_int) c_int {
    const l = list(source) orelse return 0;
    return l.count.*;
}

/// LAN_GetServerAddressString
fn serverAddressString(source: c_int, n: c_int, buf: [*c]u8, buflen: c_int) void {
    if (serverPtr(source, n)) |s| {
        c.Q_strncpyz(buf, c.NET_AdrToString(s.adr), buflen);
        return;
    }
    buf[0] = 0;
}

/// LAN_GetServerInfo
fn serverInfo(source: c_int, n: c_int, buf: [*c]u8, buflen: c_int) void {
    var info: [c.MAX_STRING_CHARS]u8 = undefined;
    info[0] = 0;
    const server = serverPtr(source, n);
    if (server != null and buf != null) {
        const s = server.?;
        buf[0] = 0;
        _ = c.Info_SetValueForKey(&info, "hostname", &s.hostName);
        _ = c.Info_SetValueForKey(&info, "mapname", &s.mapName);
        _ = c.Info_SetValueForKey(&info, "clients", va("%i", s.clients));
        _ = c.Info_SetValueForKey(&info, "bots", va("%i", s.bots));
        _ = c.Info_SetValueForKey(&info, "sv_maxclients", va("%i", s.maxClients));
        _ = c.Info_SetValueForKey(&info, "ping", va("%i", s.ping));
        _ = c.Info_SetValueForKey(&info, "minping", va("%i", s.minPing));
        _ = c.Info_SetValueForKey(&info, "maxping", va("%i", s.maxPing));
        _ = c.Info_SetValueForKey(&info, "game", &s.game);
        _ = c.Info_SetValueForKey(&info, "gametype", va("%i", s.gameType));
        _ = c.Info_SetValueForKey(&info, "nettype", va("%i", s.netType));
        _ = c.Info_SetValueForKey(&info, "addr", c.NET_AdrToString(s.adr));
        _ = c.Info_SetValueForKey(&info, "punkbuster", va("%i", s.punkbuster));
        _ = c.Info_SetValueForKey(&info, "auth", va("%i", s.auth));
        _ = c.Info_SetValueForKey(&info, "password", va("%i", s.password));
        _ = c.Info_SetValueForKey(&info, "modversion", &s.modversion);
        c.Q_strncpyz(buf, &info, buflen);
    } else if (buf != null) {
        buf[0] = 0;
    }
}

/// LAN_GetServerPing
fn serverPing(source: c_int, n: c_int) c_int {
    const s = serverPtr(source, n) orelse return -1;
    return s.ping;
}

/// -1, 0 or 1 as a < b, a == b, a > b
fn order(a: c_int, b: c_int) c_int {
    if (a < b) return -1;
    if (b < a) return 1;
    return 0;
}

/// LAN_CompareServers
fn compareServers(source: c_int, sortKey: c_int, sortDir: c_int, s1: c_int, s2: c_int) c_int {
    const server1 = serverPtr(source, s1) orelse return 0;
    const server2 = serverPtr(source, s2) orelse return 0;
    const res: c_int = switch (sortKey) {
        c.SORT_HOST => c.Q_stricmp(&server1.hostName, &server2.hostName),
        c.SORT_MAP => c.Q_stricmp(&server1.mapName, &server2.mapName),
        c.SORT_CLIENTS => order(server1.clients, server2.clients),
        c.SORT_GAME => order(server1.gameType, server2.gameType),
        c.SORT_PING => order(server1.ping, server2.ping),
        else => 0,
    };
    if (sortDir != 0) return order(0, res);
    return res;
}

/// LAN_MarkServerVisible: n -1 is all of the list
fn markServerVisible(source: c_int, n: c_int, visible: c.qboolean) void {
    if (n == -1) {
        const l = list(source) orelse return;
        for (l.servers[0..cast(usize, l.max)]) |*s| s.visible = visible;
    } else if (serverPtr(source, n)) |s| {
        s.visible = visible;
    }
}

/// LAN_ServerIsVisible: the flag as an int (it is stored as the ui gave it)
fn serverIsVisible(source: c_int, n: c_int) c_int {
    const s = serverPtr(source, n) orelse return 0;
    return @bitCast(s.visible);
}

// ---- the client's state the ui reads ----------------------------------------

/// CL_GetClipboardData
fn clipboardData(buf: [*c]u8, buflen: c_int) void {
    const cbd = c.Sys_GetClipboardData();
    if (cbd == null) {
        buf[0] = 0;
        return;
    }
    c.Q_strncpyz(buf, cbd, buflen);
    c.Z_Free(cbd);
}

/// Key_GetBindingBuf
fn bindingBuf(keynum: c_int, buf: [*c]u8, buflen: c_int) void {
    const value = c.Key_GetBinding(keynum);
    if (value != null) {
        c.Q_strncpyz(buf, value, buflen);
    } else {
        buf[0] = 0;
    }
}

/// Key_GetCatcher
export fn Key_GetCatcher() c_int {
    return c.cls.keyCatchers;
}

/// Key_SetCatcher
export fn Key_SetCatcher(catcher: c_int) void {
    c.cls.keyCatchers = catcher;
}

/// Whether the ui and fs_game have their own CD key (the second half of
/// cl_cdkey)
fn ownCDKey() bool {
    const fs = c.Cvar_Get("fs_game", "", c.CVAR_INIT | c.CVAR_SYSTEMINFO);
    return UI_usesUniqueCDKey() != 0 and fs != null and fs.*.string[0] != 0;
}

/// CLUI_GetCDKey: 16 characters and a 0
fn getCDKey(buf: [*c]u8) void {
    const key: [*c]const u8 = if (ownCDKey()) c.cl_cdkey[16..] else &c.cl_cdkey;
    _ = c.Com_Memcpy(buf, key, 16);
    buf[16] = 0;
}

/// CLUI_SetCDKey
fn setCDKey(buf: [*c]const u8) void {
    if (ownCDKey()) {
        _ = c.Com_Memcpy(c.cl_cdkey[16..], buf, 16);
        c.cl_cdkey[32] = 0;
    } else {
        _ = c.Com_Memcpy(&c.cl_cdkey, buf, 16);
    }
    // set the flag so the file will be written at the next opportunity
    c.cvar_modifiedFlags |= c.CVAR_ARCHIVE;
}

/// GetConfigString
fn getConfigString(index: c_int, buf: [*c]u8, sz: c_int) c_int {
    if (index < 0 or c.MAX_CONFIGSTRINGS <= index) return 0;
    const offset = c.cl.gameState.stringOffsets[cast(usize, index)];
    if (offset == 0) {
        if (sz != 0) buf[0] = 0;
        return 0;
    }
    c.Q_strncpyz(buf, &c.cl.gameState.stringData[cast(usize, offset)], sz);
    return 1;
}

/// The commands a ui mayn't run now (EXEC_NOW), argument 2: they would
/// free it under itself.  (The string is checked for each, as the C does.)
fn restartsUs(a: Args) bool {
    return c.strncmp(str(a, 2), "snd_restart", 11) == 0 or c.strncmp(str(a, 2), "vid_restart", 11) == 0 or c.strncmp(str(a, 2), "quit", 5) == 0;
}

// ---- the system calls -----------------------------------------------------

/// CL_UISystemCalls: the ui module is making a system call
export fn CL_UISystemCalls(args: Args) callconv(.c) isize {
    const a = args;
    switch (a[0]) {
        c.UI_ERROR => Com_Error(ERR_DROP, "%s", str(a, 1)),
        c.UI_PRINT => c.Com_Printf("%s", str(a, 1)),
        c.UI_MILLISECONDS => return milliseconds(),
        c.UI_CVAR_REGISTER => c.Cvar_Register(typed(c.vmCvar_t, a, 1), str(a, 2), str(a, 3), int(a, 4)),
        c.UI_CVAR_UPDATE => c.Cvar_Update(typed(c.vmCvar_t, a, 1)),
        c.UI_CVAR_SET => c.Cvar_Set(str(a, 1), str(a, 2)),
        c.UI_CVAR_VARIABLEVALUE => return floatAsInt(c.Cvar_VariableValue(str(a, 1))),
        c.UI_CVAR_VARIABLESTRINGBUFFER => c.Cvar_VariableStringBuffer(str(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.UI_CVAR_SETVALUE => c.Cvar_SetValue(str(a, 1), flt(a, 2)),
        c.UI_CVAR_RESET => c.Cvar_Reset(str(a, 1)),
        c.UI_CVAR_CREATE => _ = c.Cvar_Get(str(a, 1), str(a, 2), int(a, 3)),
        c.UI_CVAR_INFOSTRINGBUFFER => c.Cvar_InfoStringBuffer(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.UI_ARGC => return c.Cmd_Argc(),
        c.UI_ARGV => c.Cmd_ArgvBuffer(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.UI_CMD_EXECUTETEXT => {
            if (a[1] == c.EXEC_NOW and restartsUs(a)) {
                c.Com_Printf(c.S_COLOR_YELLOW ++ "Turning EXEC_NOW '%.11s' into EXEC_INSERT\n", str(a, 2));
                a[1] = c.EXEC_INSERT;
            }
            c.Cbuf_ExecuteText(int(a, 1), str(a, 2));
        },
        c.UI_FS_FOPENFILE => return c.FS_FOpenFileByMode(str(a, 1), typed(c.fileHandle_t, a, 2), uint(a, 3)),
        // (no file, nothing read)
        c.UI_FS_READ => _ = c.FS_Read2(if (a[3] != 0) block(a, 1, a[2]) else null, int(a, 2), int(a, 3)),
        c.UI_FS_WRITE => _ = c.FS_Write(if (a[3] != 0) block(a, 1, a[2]) else null, int(a, 2), int(a, 3)),
        c.UI_FS_FCLOSEFILE => c.FS_FCloseFile(int(a, 1)),
        c.UI_FS_GETFILELIST => return c.FS_GetFileList(str(a, 1), str(a, 2), ptr(u8, block(a, 3, a[4])), int(a, 4)),
        c.UI_FS_SEEK => return c.FS_Seek(int(a, 1), @truncate(a[2]), int(a, 3)),

        c.UI_R_REGISTERMODEL => return re.RegisterModel.?(str(a, 1)),
        c.UI_R_REGISTERSKIN => return re.RegisterSkin.?(str(a, 1)),
        c.UI_R_REGISTERSHADERNOMIP => return re.RegisterShaderNoMip.?(str(a, 1)),
        c.UI_R_CLEARSCENE => re.ClearScene.?(),
        c.UI_R_ADDREFENTITYTOSCENE => re.AddRefEntityToScene.?(typed(c.refEntity_t, a, 1)),
        c.UI_R_ADDPOLYTOSCENE => re.AddPolyToScene.?(int(a, 1), int(a, 2), array(c.polyVert_t, a, 3, a[2]), 1),
        c.UI_R_ADDLIGHTTOSCENE => re.AddLightToScene.?(vec(a, 1), flt(a, 2), flt(a, 3), flt(a, 4), flt(a, 5)),
        c.UI_R_RENDERSCENE => re.RenderScene.?(typed(c.refdef_t, a, 1)),
        c.UI_R_SETCOLOR => re.SetColor.?(ptr(f32, block(a, 1, @sizeOf([4]f32)))),
        c.UI_R_DRAWSTRETCHPIC => re.DrawStretchPic.?(flt(a, 1), flt(a, 2), flt(a, 3), flt(a, 4), flt(a, 5), flt(a, 6), flt(a, 7), flt(a, 8), int(a, 9)),
        c.UI_R_MODELBOUNDS => re.ModelBounds.?(int(a, 1), vec(a, 2), vec(a, 3)),
        c.UI_UPDATESCREEN => c.SCR_UpdateScreen(),
        c.UI_CM_LERPTAG => _ = re.LerpTag.?(typed(c.orientation_t, a, 1), int(a, 2), int(a, 3), int(a, 4), flt(a, 5), str(a, 6)),
        c.UI_S_REGISTERSOUND => return c.S_RegisterSound(str(a, 1), uint(a, 2)),
        c.UI_S_STARTLOCALSOUND => c.S_StartLocalSound(int(a, 1), int(a, 2)),

        c.UI_KEY_KEYNUMTOSTRINGBUF => c.Q_strncpyz(ptr(u8, block(a, 2, a[3])), c.Key_KeynumToString(int(a, 1)), int(a, 3)),
        c.UI_KEY_GETBINDINGBUF => bindingBuf(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.UI_KEY_SETBINDING => c.Key_SetBinding(int(a, 1), str(a, 2)),
        c.UI_KEY_ISDOWN => return uret(c.Key_IsDown(int(a, 1))),
        c.UI_KEY_GETOVERSTRIKEMODE => return uret(c.Key_GetOverstrikeMode()),
        c.UI_KEY_SETOVERSTRIKEMODE => c.Key_SetOverstrikeMode(uint(a, 1)),
        c.UI_KEY_CLEARSTATES => c.Key_ClearStates(),
        c.UI_KEY_GETCATCHER => return Key_GetCatcher(),
        c.UI_KEY_SETCATCHER => Key_SetCatcher(int(a, 1)),
        c.UI_GETCLIPBOARDDATA => clipboardData(ptr(u8, block(a, 1, a[2])), int(a, 2)),
        c.UI_GETCLIENTSTATE => getClientState(mine(c.uiClientState_t, a, 1)),
        c.UI_GETGLCONFIG => mine(c.glconfig_t, a, 1).* = c.cls.glconfig,
        c.UI_GETCONFIGSTRING => return getConfigString(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),

        c.UI_LAN_LOADCACHEDSERVERS => LAN_LoadCachedServers(),
        c.UI_LAN_SAVECACHEDSERVERS => LAN_SaveServersToCache(),
        c.UI_LAN_ADDSERVER => return addServer(int(a, 1), str(a, 2), str(a, 3)),
        c.UI_LAN_REMOVESERVER => removeServer(int(a, 1), str(a, 2)),
        c.UI_LAN_GETPINGQUEUECOUNT => return c.CL_GetPingQueueCount(),
        c.UI_LAN_CLEARPING => c.CL_ClearPing(int(a, 1)),
        c.UI_LAN_GETPING => c.CL_GetPing(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3), typed(c_int, a, 4)),
        c.UI_LAN_GETPINGINFO => c.CL_GetPingInfo(int(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.UI_LAN_GETSERVERCOUNT => return serverCount(int(a, 1)),
        c.UI_LAN_GETSERVERADDRESSSTRING => serverAddressString(int(a, 1), int(a, 2), ptr(u8, block(a, 3, a[4])), int(a, 4)),
        c.UI_LAN_GETSERVERINFO => serverInfo(int(a, 1), int(a, 2), ptr(u8, block(a, 3, a[4])), int(a, 4)),
        c.UI_LAN_GETSERVERPING => return serverPing(int(a, 1), int(a, 2)),
        c.UI_LAN_MARKSERVERVISIBLE => markServerVisible(int(a, 1), int(a, 2), uint(a, 3)),
        c.UI_LAN_SERVERISVISIBLE => return serverIsVisible(int(a, 1), int(a, 2)),
        c.UI_LAN_UPDATEVISIBLEPINGS => return uret(c.CL_UpdateVisiblePings_f(int(a, 1))),
        c.UI_LAN_RESETPINGS => resetPings(int(a, 1)),
        c.UI_LAN_SERVERSTATUS => return c.CL_ServerStatus(str(a, 1), ptr(u8, block(a, 2, a[3])), int(a, 3)),
        c.UI_LAN_COMPARESERVERS => return compareServers(int(a, 1), int(a, 2), int(a, 3), int(a, 4), int(a, 5)),

        c.UI_MEMORY_REMAINING => return c.Hunk_MemoryRemaining(),
        c.UI_GET_CDKEY => getCDKey(ptr(u8, block(a, 1, 17))), // (writes 17 bytes)
        c.UI_SET_CDKEY => setCDKey(ptr(u8, block(a, 1, 16))),
        c.UI_SET_PBCLSTATUS => {},
        c.UI_R_REGISTERFONT => re.RegisterFont.?(str(a, 1), int(a, 2), typed(c.fontInfo_t, a, 3)),

        c.UI_MEMSET => _ = c.memset(block(a, 1, a[3]), int(a, 2), size(a[3])),
        c.UI_MEMCPY => _ = c.memcpy(block(a, 1, a[3]), block(a, 2, a[3]), size(a[3])),
        c.UI_STRNCPY => {
            _ = c.strncpy(ptr(u8, block(a, 1, a[3])), c.VM_ArgStringN(a[0], a[2], a[3]), size(a[3]));
            return a[1];
        },
        c.UI_SIN => return floatAsInt(sin(flt(a, 1))),
        c.UI_COS => return floatAsInt(cos(flt(a, 1))),
        c.UI_ATAN2 => return floatAsInt(atan2(flt(a, 1), flt(a, 2))),
        c.UI_SQRT => return floatAsInt(@sqrt(@as(f64, flt(a, 1)))),
        c.UI_FLOOR => return floatAsInt(@floor(@as(f64, flt(a, 1)))),
        c.UI_CEIL => return floatAsInt(@ceil(@as(f64, flt(a, 1)))),

        c.UI_PC_ADD_GLOBAL_DEFINE => return c.botlib_export.*.PC_AddGlobalDefine.?(str(a, 1)),
        c.UI_PC_LOAD_SOURCE => return c.botlib_export.*.PC_LoadSourceHandle.?(str(a, 1)),
        c.UI_PC_FREE_SOURCE => return c.botlib_export.*.PC_FreeSourceHandle.?(int(a, 1)),
        c.UI_PC_READ_TOKEN => return c.botlib_export.*.PC_ReadTokenHandle.?(int(a, 1), typed(c.pc_token_t, a, 2)),
        c.UI_PC_SOURCE_FILE_AND_LINE => return c.CL_PC_SourceFileAndLine(a),

        c.UI_S_STOPBACKGROUNDTRACK => c.S_StopBackgroundTrack(),
        c.UI_S_STARTBACKGROUNDTRACK => c.S_StartBackgroundTrack(str(a, 1), str(a, 2)),
        c.UI_REAL_TIME => return c.Com_RealTime(typed(c.qtime_t, a, 1)),

        c.UI_CIN_PLAYCINEMATIC => {
            c.Com_DPrintf("UI_CIN_PlayCinematic\n");
            return c.CIN_PlayCinematic(str(a, 1), int(a, 2), int(a, 3), int(a, 4), int(a, 5), int(a, 6));
        },
        c.UI_CIN_STOPCINEMATIC => return uret(c.CIN_StopCinematic(int(a, 1))),
        c.UI_CIN_RUNCINEMATIC => return uret(c.CIN_RunCinematic(int(a, 1))),
        c.UI_CIN_DRAWCINEMATIC => c.CIN_DrawCinematic(int(a, 1)),
        c.UI_CIN_SETEXTENTS => c.CIN_SetExtents(int(a, 1), int(a, 2), int(a, 3), int(a, 4), int(a, 5)),

        c.UI_R_REMAP_SHADER => re.RemapShader.?(str(a, 1), str(a, 2), str(a, 3)),
        c.UI_VERIFY_CDKEY => return uret(c.CL_CDKeyValidate(str(a, 1), str(a, 2))),

        c.UI_NET_STRINGTOADR => return uret(c.NET_StringToAdr(str(a, 1), typed(c.netadr_t, a, 2))),
        // (a va_list from the module can't be checked; UrT's ui doesn't use this)
        c.UI_Q_VSNPRINTF => Com_Error(ERR_DROP, "UI_Q_VSNPRINTF is not supported"),
        c.UI_NET_SENDPACKET => c.NET_VMSendPacket(a),
        // (the copy was the ui's to lose: see the header)
        c.UI_COPYSTRING => _ = str(a, 1),

        else => Com_Error(ERR_DROP, "Bad UI system trap: %ld", @as(c_long, @truncate(a[0]))),
    }
    return 0;
}

// ---- loading and running the ui -----------------------------------------------

/// CL_ShutdownUI
export fn CL_ShutdownUI() void {
    c.cls.keyCatchers &= ~c.KEYCATCH_UI;
    c.cls.uiStarted = 0;
    if (c.uivm == null) return;
    _ = c.VM_Call(c.uivm, c.UI_SHUTDOWN);
    c.VM_Free(c.uivm);
    c.uivm = null;
}

/// the ui of Quake III 1.32, which UrT's is
const UI_OLD_API_VERSION = 4;

/// CL_InitUI
export fn CL_InitUI() void {
    // load the dll or bytecode
    // (if sv_pure is set we only allow qvms to be loaded)
    const interpret: c.vmInterpret_t = if (c.cl_connectedToPureServer != 0) c.VMI_COMPILED else toUint(c.Cvar_VariableValue("vm_ui"));
    c.uivm = c.VM_Create("ui", CL_UISystemCalls, interpret);
    if (c.uivm == null) Com_Error(c.ERR_FATAL, "VM_Create on UI failed. It may be because you are running a different version from this server. Please check that you are up to date on www.urbanterror.info\n");

    // sanity check
    const v: c_int = @truncate(c.VM_Call(c.uivm, c.UI_GETAPIVERSION));
    if (v != UI_OLD_API_VERSION and v != c.UI_API_VERSION) Com_Error(ERR_DROP, "User Interface is version %d, expected %d", v, @as(c_int, c.UI_API_VERSION));
    // init for this gamestate
    _ = c.VM_Call(c.uivm, c.UI_INIT, @as(c_int, @intFromBool(c.CA_AUTHORIZING <= c.cls.state and c.cls.state < c.CA_ACTIVE)));

    // reset any CVAR_CHEAT cvars registered by ui
    if (c.clc.demoplaying == 0 and c.cl_connectedToCheatServer == 0) c.Cvar_SetCheatState();
}

/// UI_usesUniqueCDKey
export fn UI_usesUniqueCDKey() c.qboolean {
    if (c.uivm == null) return 0;
    return @intFromBool(c.VM_Call(c.uivm, c.UI_HASUNIQUECDKEY) == 1);
}

/// UI_GameCommand: see if the current console command is claimed by the ui
export fn UI_GameCommand() c.qboolean {
    if (c.uivm == null) return 0;
    return @truncate(@as(usize, @bitCast(c.VM_Call(c.uivm, c.UI_CONSOLE_COMMAND, c.cls.realtime))));
}
