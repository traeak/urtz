//! Connecting to a server and leaving it: Zig replacement for
//! code/client/cl_connect.c (which was part of cl_main.c).  connect,
//! disconnect, reconnect and rcon; the reliable commands; the handshake's
//! requests, sent again until they're answered; the packets that come, the
//! connectionless ones and the server's; the timeout; and, with a new
//! gamestate, which maps are missing and the question whether to download
//! them.  The client state comes from code/client/client.h, translated by
//! build.zig.
//!
//! The same as the C, which src/client/connect_test.zig compares against
//! (code/client/cl_connect.c with these bugs fixed the same way):
//!  - With 128 commands waiting for the server the next one took the place
//!    of the first; and the error after that disconnects, which is a
//!    command too and so an error in the error, which ended the game.
//!  - A reliable command took the place of the console command being
//!    executed: connect from one server to another left nonsense in
//!    cl_currentServerAddress, demo lost its argument.
//!  - During a demo commands piled up for a server that isn't there, and
//!    vid_restart's did when not connected.
//!  - Every packet counted as a sign of life, also the disconnect a server
//!    sends to one it doesn't know: that was ignored, as it only counts
//!    after 3 seconds without one, and the client hung there for good.  Only
//!    the server's own count now; and while we download a map, having left,
//!    the disconnect is expected.
//!  - After a quick reconnect a packet the server had still sent to the last
//!    connection could come after the connectResponse: it can't be read, an
//!    error that ended the new connection, or its number, far ahead, had the
//!    server's packets dropped as old ones.
//!  - rcon with spaces before it, as in an indented config, sent part of
//!    its own name with the command.
//!  - A yes to one download could stay for a later server's.
//!  - A port from 32768 on was printed, and kept for reconnect, as negative.
//!    (cl_guid is still made of that one, or it would be another.)
//!  - connectResponse from a wrong address printed one address twice.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");
const toInt = @import("syscall.zig").toInt;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn NET_OutOfBandPrint(sock: c.netsrc_t, adr: c.netadr_t, fmt: [*:0]const u8, ...) void;
extern fn va(fmt: [*:0]const u8, ...) [*:0]u8;
extern fn atoi(s: [*c]const u8) c_int;
extern fn strstr(s: [*c]const u8, find: [*c]const u8) ?[*:0]u8;

extern var rcon_client_password: *c.cvar_t;
extern var rconAddress: *c.cvar_t;
extern var cl_guidServerUniq: *c.cvar_t;
extern var cl_lastServerAddress: *c.cvar_t;
extern var cl_timeout: *c.cvar_t;

const max_commands = c.MAX_RELIABLE_COMMANDS;

fn span(s: [*c]const u8) [:0]const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(s)));
}

fn is(s: [*c]const u8, name: [*:0]const u8) bool {
    return c.Q_stricmp(s, name) == 0;
}

fn connected() bool {
    return c.CA_CONNECTED <= c.cls.state;
}

// ---- reliable commands --------------------------------------------------------

/// Whether a command is one whose text is shown to players.  Not with
/// Cmd_TokenizeString, which takes the place of the command being executed.
fn isChat(cmd: []const u8) bool {
    var i: usize = 0;
    while (i < cmd.len and cmd[i] <= ' ') i += 1;
    if (i < cmd.len and cmd[i] == '"') i += 1;
    const start = i;
    while (i < cmd.len and ' ' < cmd[i] and cmd[i] != '"') i += 1;
    for ([_][]const u8{ "say", "say_team", "ut_radio", "tell", "tell_target", "tell_attacker" }) |chat| {
        if (std.ascii.eqlIgnoreCase(cmd[start..i], chat)) return true;
    }
    return false;
}

fn putReliableCommand(cmd: [*c]const u8) void {
    c.clc.reliableSequence +%= 1;
    const slot = &c.clc.reliableCommands[cast(usize, c.clc.reliableSequence & (max_commands - 1))];
    c.Q_strncpyz(slot, cmd, slot.len);
}

/// Sent with every packet until the server has acknowledged it
export fn CL_AddReliableCommand(cmd: [*:0]const u8) void {
    if (c.clc.demoplaying != 0) return; // nobody there to get it
    var text: [c.MAX_STRING_CHARS]u8 = undefined;
    c.Q_strncpyz(&text, cmd, text.len);
    if (isChat(std.mem.span(cmd))) {
        for (std.mem.sliceTo(&text, 0)) |*ch| {
            if (ch.* == '%') ch.* = 31;
        }
    }
    // the next would take the place of one the server doesn't have yet
    if (max_commands <= c.clc.reliableSequence -% c.clc.reliableAcknowledge) Com_Error(c.ERR_DROP, "Client command overflow");
    putReliableCommand(&text);
}

/// The command line, as it isn't one of ours
export fn CL_ForwardCommandToServer(string: [*:0]const u8) void {
    const cmd = c.Cmd_Argv(0);
    if (cmd[0] == '-') return; // a key let go
    if (c.clc.demoplaying != 0 or !connected() or cmd[0] == '+') {
        Com_Printf(">>> unknown command: ^3%s^7\n", cmd);
        return;
    }
    CL_AddReliableCommand(if (1 < c.Cmd_Argc()) string else @ptrCast(cmd));
}

/// cmd <command>
export fn CL_ForwardToServer_f() void {
    if (c.cls.state != c.CA_ACTIVE or c.clc.demoplaying != 0) {
        Com_Printf("You are not connected to a server\n");
        return;
    }
    if (1 < c.Cmd_Argc()) CL_AddReliableCommand(@ptrCast(c.Cmd_Args()));
}

/// The checksums of the pk3 files in use, for a pure server
export fn CL_SendPureChecksums() void {
    const checksums = c.FS_ReferencedPakPureChecksums();
    var cmd: [c.MAX_INFO_VALUE]u8 = undefined;
    Com_sprintf(&cmd, cmd.len, "Yf ");
    c.Q_strcat(&cmd, cmd.len, va("%d ", c.cl.serverId));
    c.Q_strcat(&cmd, cmd.len, checksums);
    for (cmd[0..2]) |*ch| ch.* += 10;
    CL_AddReliableCommand(@ptrCast(&cmd));
}

/// Not pure until it sends the checksums again
export fn CL_ResetPureClientAtServer() void {
    if (connected() and c.cls.state != c.CA_CINEMATIC) CL_AddReliableCommand("vdr");
}

export fn CL_CheckPaused() c.qboolean {
    // modified: it was changed in this frame.  Paused still, so the server
    // doesn't lag behind.
    return @intFromBool(c.cl_paused.*.integer != 0 or c.cl_paused.*.modified != 0);
}

/// The player's settings, when they've changed
export fn CL_CheckUserinfo() void {
    if (!connected()) return;
    // don't overflow the reliable commands when paused
    if (CL_CheckPaused() != 0) return;
    if (c.cvar_modifiedFlags & c.CVAR_USERINFO != 0) {
        c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_USERINFO);
        CL_AddReliableCommand(va("userinfo \"%s\"", c.Cvar_InfoString(c.CVAR_USERINFO)));
    }
}

// ---- connecting ---------------------------------------------------------------

/// A local server starts to load a map: shows it, and connects to it
export fn CL_MapLoading() void {
    if (c.com_cl_running.*.integer == 0) return;
    c.Con_Close();
    c.cls.keyCatchers = 0;
    const clc = &c.clc;
    if (connected() and is(&c.cls.servername, "localhost")) {
        // stay connected
        c.cls.state = c.CA_CONNECTED; // so the connect screen is drawn
        @memset(&c.cls.updateInfoString, 0);
        @memset(&clc.serverMessage, 0);
        c.cl.gameState = std.mem.zeroes(c.gameState_t);
        clc.lastPacketSentTime = -9999;
        c.SCR_UpdateScreen();
        return;
    }
    // clear nextmap so the cinematic shutdown doesn't execute it
    c.Cvar_Set("nextmap", "");
    CL_Disconnect(c.qtrue);
    c.Q_strncpyz(&c.cls.servername, "localhost", c.cls.servername.len);
    c.cls.state = c.CA_CHALLENGING; // so the connect screen is drawn
    c.cls.keyCatchers = 0;
    c.SCR_UpdateScreen();
    clc.connectTime = -c.RETRANSMIT_TIMEOUT;
    _ = c.NET_StringToAdr(&c.cls.servername, &clc.serverAddress);
    // no challenge is needed on the localhost
    CL_CheckForResend();
}

/// Before a gamestate
export fn CL_ClearState() void {
    @memset(std.mem.asBytes(&c.cl), 0);
}

/// cl_guid: of the key file and, for cl_guidServerUniq, the server's address
export fn CL_UpdateGUID(prefix: [*c]u8, prefix_len: c_int) void {
    var f: c.fileHandle_t = 0;
    const len = c.FS_SV_FOpenFileRead(c.QKEY_FILE, &f);
    c.FS_FCloseFile(f);
    c.Cvar_Set("cl_guid", if (len == c.QKEY_SIZE) c.Com_MD5File(c.QKEY_FILE, c.QKEY_SIZE, prefix, prefix_len) else "");
}

/// From a server, demo or cinematic to the menu or the console.  Also in
/// Com_Error and at the end, so it must not cause an error.
export fn CL_Disconnect(showMainMenu: c.qboolean) void {
    if (c.com_cl_running == null or c.com_cl_running.*.integer == 0) return;
    const clc = &c.clc;
    c.Cvar_Set("r_uiFullScreen", "1");
    if (clc.demorecording != 0) c.CL_StopRecord_f();
    c.CL_HTTP_Stop();
    if (clc.download != 0) {
        c.FS_FCloseFile(clc.download);
        clc.download = 0;
    }
    clc.downloadTempName[0] = 0;
    clc.downloadName[0] = 0;
    c.Cvar_Set("cl_downloadName", "");
    if (clc.demofile != 0) {
        c.FS_FCloseFile(clc.demofile);
        clc.demofile = 0;
    }
    if (c.uivm != null and showMainMenu != 0) _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_NONE);
    c.SCR_StopCinematic();
    c.S_ClearSoundBuffer();

    // a few times, in case one is lost
    if (connected()) {
        // also when there's no room: this may be the error about that
        putReliableCommand("disconnect");
        for (0..3) |_| c.CL_WritePacket();
    }

    CL_ClearState();
    @memset(std.mem.asBytes(clc), 0);
    c.cls.state = c.CA_DISCONNECTED;
    c.Cvar_Set("sv_cheats", "1"); // allow cheats locally
    c.cl_connectedToPureServer = 0;
    if (c.CL_VideoRecording() != 0) {
        c.SCR_UpdateScreen(); // finish the current frame
        _ = c.CL_CloseAVI();
    }
    CL_UpdateGUID(null, 0);
}

export fn CL_Disconnect_f() void {
    c.SCR_StopCinematic();
    c.Cvar_Set("ui_singlePlayerActive", "0");
    // our own server ends with our game, in its next frame: it may be what is
    // running this
    if (c.com_sv_running.*.integer != 0) c.Cvar_Set("sv_killserver", "1");
    if (c.cls.state != c.CA_DISCONNECTED and c.cls.state != c.CA_CINEMATIC) {
        Com_Error(c.ERR_DISCONNECT, "Disconnected from server");
    }
}

/// To the last server
export fn CL_Reconnect_f() void {
    const last = cl_lastServerAddress.string;
    if (last[0] == 0 or std.mem.eql(u8, span(last), "localhost")) {
        Com_Printf("Can't reconnect to localhost\n");
        return;
    }
    c.Cvar_Set("ui_singlePlayerActive", "0");
    c.Cbuf_AddText(va("connect %s\n", last));
}

/// connect <server>
export fn CL_Connect_f() void {
    const clc = &c.clc;
    const cls = &c.cls;
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: connect <server>\n");
        return;
    }
    c.Cvar_Set("ui_singlePlayerActive", "0");
    clc.serverMessage[0] = 0; // "server full" and the like
    const server = c.Cmd_Argv(1);
    c.Q_strncpyz(&cls.servername, server, cls.servername.len);

    if (c.com_sv_running.*.integer != 0 and std.mem.eql(u8, span(server), "localhost")) c.SV_Shutdown(@constCast("Server quit"));
    // make sure a local server is killed
    c.Cvar_Set("sv_killserver", "1");
    c.SV_Frame(0);

    CL_Disconnect(c.qtrue);
    c.Con_Close();

    const to = &clc.serverAddress;
    if (c.NET_StringToAdr(&cls.servername, to) == 0) {
        Com_Printf("^3WARNING^7: bad server address\n");
        cls.state = c.CA_DISCONNECTED;
        return;
    }
    if (to.port == 0) to.port = netPort(c.PORT_SERVER);
    const port = netPort(to.port);
    var buf: [40]u8 = undefined;
    const address = std.fmt.bufPrintSentinel(&buf, "{d}.{d}.{d}.{d}:{d}", .{ to.ip[0], to.ip[1], to.ip[2], to.ip[3], port }, 0) catch unreachable;
    Com_Printf("%s resolved to %s\n", &cls.servername, address.ptr);

    if (cl_guidServerUniq.integer != 0) {
        // with the port as it always was here, negative from 32768 on and
        // cut short: another string would be another guid
        var guid: [40]u8 = undefined;
        const s = std.fmt.bufPrint(&guid, "{d}.{d}.{d}.{d}:{d}", .{ to.ip[0], to.ip[1], to.ip[2], to.ip[3], @as(i16, @bitCast(port)) }) catch unreachable;
        const len = @min(s.len, 21);
        guid[len] = 0;
        CL_UpdateGUID(&guid, cast(c_int, len));
    } else {
        CL_UpdateGUID(null, 0);
    }

    // a local server needs no challenge
    cls.state = if (c.NET_IsLocalAddress(to.*) != 0) c.CA_CHALLENGING else c.CA_CONNECTING;
    c.Cvar_Set("cl_lastServerAddress", address.ptr);
    cls.keyCatchers = 0;
    clc.connectTime = -99999;
    clc.connectPacketCount = 0;
    // for the ui (not the argument, which may be gone by now)
    c.Cvar_Set("cl_currentServerAddress", &cls.servername);
}

/// A port between the net's order and ours
fn netPort(port: u16) u16 {
    return std.mem.bigToNative(u16, port);
}

/// rcon <command>: the rest of the line, quotes and all, as a packet of its own
export fn CL_Rcon_f() void {
    if (rcon_client_password.string[0] == 0) {
        Com_Printf("You must set 'rconpassword' before issuing an rcon command\n");
        return;
    }
    var message: [1024]u8 = undefined;
    @memcpy(message[0..5], "\xff\xff\xff\xff\x00");
    for ([_][*c]const u8{ "rcon ", rcon_client_password.string, " ", c.Cmd_ArgsFromRaw(1) }) |s| c.Q_strcat(&message, message.len, s);

    var to: c.netadr_t = undefined;
    if (connected()) {
        to = c.clc.netchan.remoteAddress;
    } else {
        if (rconAddress.string[0] == 0) {
            Com_Printf("^3WARNING^7: you must either be connected or set the 'rconAddress' cvar to issue rcon commands\n");
            return;
        }
        _ = c.NET_StringToAdr(rconAddress.string, &to);
        if (to.port == 0) to.port = netPort(c.PORT_SERVER);
    }
    c.NET_SendPacket(c.NS_CLIENT, cast(c_int, std.mem.sliceTo(&message, 0).len + 1), &message, to);
}

/// The handshake's request, again when it isn't answered
export fn CL_CheckForResend() void {
    const clc = &c.clc;
    if (clc.demoplaying != 0) return;
    if (c.cls.state != c.CA_CONNECTING and c.cls.state != c.CA_CHALLENGING) return;
    if (c.cls.realtime -% clc.connectTime < c.RETRANSMIT_TIMEOUT) return;
    clc.connectTime = c.cls.realtime;
    clc.connectPacketCount += 1;

    if (c.cls.state == c.CA_CONNECTING) {
        NET_OutOfBandPrint(c.NS_CLIENT, clc.serverAddress, "getchallenge");
        return;
    }
    // with the challenge; in quotes, or the server would cut the userinfo
    // at a space
    const start = "connect \"";
    var data: [c.MAX_INFO_STRING + 11]u8 = undefined;
    @memcpy(data[0..start.len], start);
    const info = data[start.len..][0..c.MAX_INFO_STRING];
    const port = toInt(c.Cvar_VariableValue("net_qport"));
    c.Q_strncpyz(info, c.Cvar_InfoString(c.CVAR_USERINFO), info.len);
    _ = c.Info_SetValueForKey(info, "protocol", va("%i", @as(c_int, c.PROTOCOL_VERSION)));
    _ = c.Info_SetValueForKey(info, "qport", va("%i", port));
    _ = c.Info_SetValueForKey(info, "challenge", va("%i", clc.challenge));
    const len = start.len + std.mem.sliceTo(info, 0).len;
    data[len] = '"';
    c.NET_OutOfBandData(c.NS_CLIENT, clc.serverAddress, &data, cast(c_int, len + 1));
    // it has the newest userinfo
    c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_USERINFO);
}

// ---- packets ------------------------------------------------------------------

/// The server doesn't know us, and the disconnect it sent got lost
fn disconnectPacket(from: c.netadr_t) void {
    if (c.cls.state < c.CA_AUTHORIZING) return;
    // we left it ourselves, to download a map
    if (c.clc.httpDisconnected != 0) return;
    if (c.NET_CompareAdr(from, c.clc.netchan.remoteAddress) == 0) return;
    // it might be somebody else's when the server's packets still come
    if (c.cls.realtime -% c.clc.lastPacketTime < 3000) return;
    const why = "^1ERROR^7: server disconnected for unknown reason\n";
    Com_Printf(why);
    c.Cvar_Set("com_errorMessage", why);
    CL_Disconnect(c.qtrue);
}

fn challengeResponse(from: c.netadr_t) void {
    const clc = &c.clc;
    if (c.cls.state != c.CA_CONNECTING) {
        Com_Printf("Unwanted challenge response received: ignored!\n");
        return;
    }
    clc.challenge = atoi(c.Cmd_Argv(1));
    c.cls.state = c.CA_CHALLENGING;
    clc.connectPacketCount = 0;
    clc.connectTime = -99999;
    // the server's address from now on: a proxy can hand us to another
    clc.serverAddress = from;
    Com_DPrintf("challengeResponse: %d\n", clc.challenge);
}

fn connectResponse(from: c.netadr_t) void {
    const clc = &c.clc;
    if (connected()) {
        Com_Printf("Dup connect received: ignored!\n");
        return;
    }
    if (c.cls.state != c.CA_CHALLENGING) {
        Com_Printf("connectResponse packet while not connecting: ignored\n");
        return;
    }
    if (c.NET_CompareBaseAdr(from, clc.serverAddress) == 0) {
        Com_Printf("connectResponse from a different address: ignored\n");
        // it has one buffer
        var is_: [64]u8 = undefined;
        c.Q_strncpyz(&is_, c.NET_AdrToString(from), is_.len);
        Com_Printf("%s should have been %s\n", &is_, c.NET_AdrToString(clc.serverAddress));
        return;
    }
    c.Netchan_Setup(c.NS_CLIENT, &clc.netchan, from, toInt(c.Cvar_VariableValue("net_qport")));
    c.cls.state = c.CA_CONNECTED;
    clc.lastPacketTime = c.cls.realtime;
    clc.lastPacketSentTime = -9999; // send first packet immediately
}

/// One that starts with -1: answers to broadcasts and the like
fn connectionlessPacket(from: c.netadr_t, msg: *c.msg_t) void {
    c.MSG_BeginReadingOOB(msg);
    _ = c.MSG_ReadLong(msg); // skip the -1
    c.Cmd_TokenizeString(c.MSG_ReadStringLine(msg));
    const cmd = c.Cmd_Argv(0);
    Com_DPrintf("CL packet %s: %s\n", c.NET_AdrToString(from), cmd);

    if (is(cmd, "challengeResponse")) {
        challengeResponse(from);
    } else if (is(cmd, "connectResponse")) {
        connectResponse(from);
    } else if (is(cmd, "infoResponse")) {
        c.CL_ServerInfoPacket(from, msg);
    } else if (is(cmd, "statusResponse")) {
        c.CL_ServerStatusResponse(from, msg);
    } else if (is(cmd, "disconnect")) {
        disconnectPacket(from);
    } else if (is(cmd, "echo")) {
        NET_OutOfBandPrint(c.NS_CLIENT, from, "%s", c.Cmd_Argv(1));
    } else if (is(cmd, "keyAuthorize")) {
        // not used now
    } else if (is(cmd, "print")) {
        const s = c.MSG_ReadString(msg);
        c.Q_strncpyz(&c.clc.serverMessage, s, c.clc.serverMessage.len);
        Com_Printf("%s", s);
    } else if (c.Q_strncmp(cmd, "getserversResponse", 18) == 0) {
        c.CL_ServersResponsePacket(from, msg);
    } else if (strstr(cmd, "AUTH:CL") != null) {
        // what it got of the address as a 64-bit vararg
        if (c.uivm != null) _ = c.VM_Call(c.uivm, c.UI_AUTHSERVER_PACKET, from.type, @as(c_int, from.port));
    } else {
        Com_DPrintf("Unknown connectionless packet command.\n");
    }
}

/// Whether a server's packet is one of the last connection to it, which it
/// goes on sending for up to two seconds after we left: one that comes after
/// the connectResponse can't be read, and its number is far past what the
/// server can have sent since we asked to connect (at up to 125 a second).
/// (After a connection of a second or so it isn't, and that isn't noticed.)
fn leftover(msg: *const c.msg_t) bool {
    if (c.cls.state != c.CA_CONNECTED or c.clc.netchan.remoteAddress.type == c.NA_LOOPBACK) return false;
    const since = c.cls.realtime -% c.clc.connectTime;
    if (since < 0 or 3000 <= since) return false;
    const sequence = std.mem.readInt(c_int, msg.data[0..4], .little) & std.math.maxInt(c_int);
    return 16 + @divTrunc(since, 8) < sequence;
}

/// A packet has come
export fn CL_PacketEvent(from: c.netadr_t, msg: *c.msg_t) void {
    // only the server's own packets keep the connection from timing out,
    // not its telling us that it doesn't know us
    const size: usize = cast(usize, msg.cursize);
    if (4 <= size and std.mem.readInt(u32, msg.data[0..4], .native) == 0xffffffff) return connectionlessPacket(from, msg);
    const clc = &c.clc;
    if (!connected()) return; // can't be one of the server's
    if (size < 4) {
        Com_Printf("%s: Runt packet\n", c.NET_AdrToString(from));
        return;
    }
    if (c.NET_CompareAdr(from, clc.netchan.remoteAddress) == 0) {
        Com_DPrintf("%s: sequenced packet without connection\n", c.NET_AdrToString(from));
        return;
    }
    if (leftover(msg)) {
        Com_DPrintf("%s: packet of the last connection\n", c.NET_AdrToString(from));
        return;
    }
    // the small message after the gamestate doesn't keep it from being read
    clc.netchan.lateFragments = @intFromBool(c.cls.state == c.CA_CONNECTED);
    if (c.CL_Netchan_Process(&clc.netchan, msg) == 0) return; // out of order, duplicated, etc

    const header = msg.readcount; // its length differs
    // acknowledged in our packets, so the server can tell a lost gamestate
    clc.serverMessageSequence = std.mem.readInt(c_int, msg.data[0..4], .little);
    clc.lastPacketTime = c.cls.realtime;
    c.CL_ParseServerMessage(msg);

    // only after it's parsed is it known whether it can be in the demo
    if (clc.demorecording != 0 and clc.demowaiting == 0) c.CL_WriteDemoMessage(msg, header);
}

/// Leaves a server that has been silent for cl_timeout seconds
export fn CL_CheckTimeout() void {
    const silent = c.cls.realtime -% c.clc.lastPacketTime;
    if ((CL_CheckPaused() == 0 or c.sv_paused.*.integer == 0) and
        connected() and c.cls.state != c.CA_CINEMATIC and
        cl_timeout.value * 1000 < cast(f32, silent))
    {
        // not at once: the packets may be there, after a long frame
        c.cl.timeoutcount += 1;
        if (5 < c.cl.timeoutcount) {
            Com_Printf("\nServer connection timed out\n");
            CL_Disconnect(c.qtrue);
        }
    } else {
        c.cl.timeoutcount = 0;
    }
}

// ---- missing maps -------------------------------------------------------------

/// The user said yes to the next download
var allowed = false;

/// With a new gamestate: downloads what's missing, or goes on
export fn CL_InitDownloads() void {
    const clc = &c.clc;
    if (c.cl_autoDownload.*.integer & c.DLF_ENABLE == 0) {
        var missing: [1024]u8 = undefined;
        if (c.FS_ComparePaks(&missing, missing.len, c.qfalse) != 0) {
            Com_Printf("^3WARNING^7: you are missing some files referenced by the server: %s\n" ++
                "You might not be able to join the game. Go to the setting menu to turn " ++
                "on autodownload, or get the file elsewhere\n\n", &missing);
        }
    } else if (c.FS_ComparePaks(&clc.downloadList, clc.downloadList.len, c.qtrue) != 0) {
        Com_Printf("Need paks: %s\n", &clc.downloadList);
        if (clc.downloadList[0] != 0) {
            c.cls.state = c.CA_CONNECTED;
            onlyTheMap();
            return CL_NextDownload();
        }
    }
    downloadsComplete();
}

/// Of what's missing, only the map's own pk3
fn onlyTheMap() void {
    const list = &c.clc.downloadList;
    switch (c.clc.mapname[0]) {
        'a'...'y', 'A'...'Y' => {},
        else => {
            list[0] = 0;
            return;
        },
    }
    const entry = strstr(list, va("/%s.pk3@", &c.clc.mapname)) orelse {
        list[0] = 0;
        return;
    };
    // what's after it, then what's before it
    if (c.Q_strnchr(entry, '@', 2)) |end| end[0] = 0;
    if (c.Q_strnrchr(list, '@', 2)) |start| moveUp(start);
}

/// The list from there on becomes the list
fn moveUp(from: [*c]u8) void {
    const rest = span(from);
    std.mem.copyForwards(u8, c.clc.downloadList[0 .. rest.len + 1], rest.ptr[0 .. rest.len + 1]);
}

/// The first in the list (@remotename@localname, and so on), also after one
/// is done; or, with none left, on to the game
export fn CL_NextDownload() void {
    const clc = &c.clc;
    const yes = allowed; // it's for one download
    allowed = false;
    const list = std.mem.sliceTo(&clc.downloadList, 0);
    if (list.len == 0) return downloadsComplete();

    const remote = @intFromBool(list[0] == '@');
    const local = 1 + (std.mem.findScalarPos(u8, list, remote, '@') orelse return downloadsComplete());
    if (!yes) {
        c.Cvar_Set("com_errorMessage", va("To play on this server, you need the map:\n\n%s\n\n" ++
            "If you trust data from this server and want to try to " ++
            "automatically download the map, press ANY key.\n\n" ++
            "To cancel and disconnect, press ESC.", &clc.mapname));
        _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_MAIN);
        clc.dlquerying = 1;
        return;
    }
    list[local - 1] = 0;
    var rest = list.len; // the 0
    if (std.mem.findScalarPos(u8, list, local, '@')) |end| {
        list[end] = 0;
        rest = end + 1;
    }
    if (clc.sv_dlURL[0] == 0) {
        Com_Error(c.ERR_DROP, "^7[^3WARNING^7] Could not autodownload missing file(s), because the server " ++
            "does not have a download URL set \n\nYou can try disabling autodownload or " ++
            "searching for the map on an UrT mapsite");
    }
    c.CL_HTTP_BeginDownload(@ptrCast(&clc.downloadList[local]), va("%s/%s", &clc.sv_dlURL, @as([*:0]const u8, @ptrCast(&clc.downloadList[remote]))));
    clc.downloadRestart = 1;
    moveUp(&clc.downloadList[rest]);
}

/// A key while the question is up: ESC is no, any other yes
export fn CL_DownloadMenu(key: c_int) void {
    c.clc.dlquerying = 0;
    c.Cvar_Set("com_errorMessage", "");
    if (key == c.K_ESCAPE) {
        c.clc.downloadList[0] = 0;
        CL_Disconnect(c.qtrue);
    } else {
        allowed = true;
        _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_NONE);
        CL_NextDownload();
    }
}

export fn CL_IsDownloading() c.qboolean {
    return c.clc.httpUsed;
}

/// Nothing is missing (any more): loads the game, or, after a download,
/// gets a new gamestate first
fn downloadsComplete() void {
    const clc = &c.clc;
    if (clc.httpUsed != 0) {
        clc.httpUsed = 0;
        c.CL_HTTP_Stop();
        if (clc.httpDisconnected != 0) {
            if (clc.downloadRestart != 0) {
                c.FS_Restart(clc.checksumFeed);
                clc.downloadRestart = 0;
            }
            clc.httpDisconnected = 0;
            return CL_Reconnect_f();
        }
    }
    if (clc.downloadRestart != 0) {
        clc.downloadRestart = 0;
        c.FS_Restart(clc.checksumFeed); // finds the new pk3 files
        CL_AddReliableCommand("donedl"); // asks for a new gamestate
        return;
    }

    c.cls.state = c.CA_LOADING;
    // this may bring a new gamestate, with which everything is loaded
    _ = c.Com_EventLoop();
    if (c.cls.state != c.CA_LOADING) return;

    // out of the full screen ui
    c.Cvar_Set("r_uiFullScreen", "0");
    // (re)loads the ui too.  With a local server only the client's part of
    // the hunk is cleared, as the hunk mark has been set.
    c.CL_FlushMemory();
    c.cls.cgameStarted = 1;
    c.CL_InitCGame();
    CL_SendPureChecksums();
    for (0..3) |_| c.CL_WritePacket();
}

// ---- what there is to see -----------------------------------------------------

export fn CL_OpenedPK3List_f() void {
    Com_Printf("Opened PK3 names: %s\n", c.FS_LoadedPakNames());
}

export fn CL_ReferencedPK3List_f() void {
    Com_Printf("Referenced PK3 names: %s\n", c.FS_ReferencedPakNames());
}

export fn CL_Configstrings_f() void {
    if (c.cls.state != c.CA_ACTIVE) {
        Com_Printf("You are not connected to a server\n");
        return;
    }
    const gs = &c.cl.gameState;
    for (gs.stringOffsets, 0..) |offset, i| {
        if (offset != 0) Com_Printf("%4i: %s\n", cast(c_int, i), &gs.stringData[cast(usize, offset)]);
    }
}

export fn CL_Clientinfo_f() void {
    Com_Printf("--------- Client Information ---------\n");
    Com_Printf("State: %i\n", c.cls.state);
    Com_Printf("Server: %s\n", &c.cls.servername);
    Com_Printf("User info settings:\n");
    c.Info_Print(c.Cvar_InfoString(c.CVAR_USERINFO));
    Com_Printf("--------------------------------------\n");
}
