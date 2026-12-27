//! The server's clients, in Zig (port of code/server/sv_client.c): how they
//! connect and leave, the gamestate they start from, the check of their pk3
//! files, downloads, their commands and their movement.  Nearly all of it
//! works on what anyone on the internet may have sent.
//!
//! The same as the C, which src/server/client_test.zig compares against,
//! with these bugs fixed the same way:
//!  - Each "donedl", or message that claimed to have missed the gamestate,
//!    was answered with another gamestate, 16 KB that waited in memory for
//!    its turn: one client could use up the server's memory, which ends it.
//!    None is added to `max_queued_gamestates` messages waiting.
//!  - A client still connecting could change its userinfo any number of
//!    times at once, and send any number of "tell"s.  Each is a command to
//!    others, and more than 128 at a time throw them off the server.  The
//!    flood protection of the userinfo holds from the start now, and tell,
//!    follow, save and load are only for clients in the game.
//!  - "tell" took new lines, which wrote lines of the sender's choice into
//!    the log that admin tools read.
//!  - A userinfo without room for the address was let in without one (bans go
//!    by it), and one thrown out for its length while connecting was then
//!    connected all the same.  It is refused.
//!  - A client dropped for a userinfo that was too long was shown to the
//!    others as a player without a name.
//!  - Connecting again kept the old connection's open download, its demo
//!    and its waiting messages in memory for good.
//!  - A client could acknowledge commands it hadn't been sent, and then was
//!    sent none; and blocks of a download that hadn't been read, after which
//!    the server could crash.
//!  - A download wrote blocks into a message without room for them, and they
//!    were lost together with the rest of it.
//!  - Commands waiting for a client could leave its gamestate no room, and
//!    what it got was no gamestate.  They come after it then.
//!  - With all slots reserved (sv_privateClients), the host's own connection
//!    wrote past the clients and threw one of them out.  The host needs no
//!    reserved slot.
//!  - A client dropped for a full queue by the news of its own leaving was
//!    dropped twice.
//!  - A connection before the first frame with sv_fps 0 divided by zero.
//!  - A saved position with a 0 in it couldn't be loaded, an auth ban saved
//!    one without its angles, and angles past an int's range were left to the
//!    processor.
//!  - The wait before the next vote was rounded down to minutes, not up, and
//!    the count of lost commands was 2 too high.
//!
//! Known and not fixed (the same in both): sv_minRate and sv_maxRate only
//! touch rates above 90000 here (snapshot.zig applies them to all); nothing
//! is sent to a client while it downloads, so downloads from the server
//! itself don't work (players get maps over HTTP); a challenge comes from
//! rand(), which can be guessed with enough effort.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const lagcap = @import("lagcap.zig");
const fairmode = @import("fairmode.zig");
const pingfloor = @import("pingfloor.zig");
const slots = @import("slots.zig");
const toInt = @import("num.zig").toInt;

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn NET_OutOfBandPrint(sock: c_uint, adr: c.netadr_t, fmt: [*:0]const u8, ...) void;
extern fn SV_BroadcastMessageToClient(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;
extern fn SV_SendServerCommand(client: ?*c.client_t, fmt: [*:0]const u8, ...) void;
extern fn SV_LogPrintf(fmt: [*:0]const u8, ...) void;

const max_queued_gamestates = 4;

fn slotOf(client: *const c.client_t) c_int {
    return cast(c_int, client - @as([*]const c.client_t, c.svs.clients));
}

fn argv(i: c_int) [*:0]u8 {
    return c.Cmd_Argv(i);
}

fn eql(a: [*:0]const u8, b: [*:0]const u8) bool {
    return c.Q_stricmp(a, b) == 0;
}

/// Has the game execute the command that was tokenized last.
fn gameCommand(client: *c.client_t) void {
    _ = c.VM_Call(c.gvm, c.GAME_CLIENT_COMMAND, slotOf(client));
}

// ---------------------------------------------------------------------------
// Connecting

/// SV_GetChallenge: answers with a number to connect with, so nobody can
/// connect from an address that isn't theirs
export fn SV_GetChallenge(from: c.netadr_t) void {
    var oldest = &c.svs.challenges[0];
    var oldest_time: c_int = std.math.maxInt(c_int);
    const challenge = for (&c.svs.challenges) |*ch| {
        if (ch.connected == 0 and c.NET_CompareAdr(from, ch.adr) != 0) break ch;
        if (ch.time < oldest_time) {
            oldest_time = ch.time;
            oldest = ch;
        }
    } else new: {
        oldest.challenge = ((c.rand() << 16) ^ c.rand()) ^ c.svs.time;
        oldest.adr = from;
        oldest.pingTime = -1;
        oldest.firstTime = c.svs.time;
        oldest.time = c.svs.time;
        oldest.connected = c.qfalse;
        break :new oldest;
    };
    if (challenge.pingTime == -1) challenge.pingTime = c.svs.time;
    NET_OutOfBandPrint(c.NS_SERVER, from, "challengeResponse %i", challenge.challenge);
}

/// SV_AuthorizeIpPacket: the authorize server's answer about a challenge
export fn SV_AuthorizeIpPacket(from: c.netadr_t) void {
    if (c.NET_CompareBaseAdr(from, c.svs.authorizeAddress) == 0) {
        Com_Printf("SV_AuthorizeIpPacket: not from authorize server\n");
        return;
    }
    const number = c.atoi(argv(1));
    const challenge = for (&c.svs.challenges) |*ch| {
        if (ch.challenge == number) break ch;
    } else {
        Com_Printf("SV_AuthorizeIpPacket: challenge not found\n");
        return;
    };
    if (challenge.pingTime == -1) challenge.pingTime = c.svs.time;

    const answer = argv(2);
    if (eql(answer, "demo")) {
        NET_OutOfBandPrint(c.NS_SERVER, challenge.adr, "print\nServer is not a demo server\n");
    } else if (eql(answer, "accept")) {
        NET_OutOfBandPrint(c.NS_SERVER, challenge.adr, "challengeResponse %i", challenge.challenge);
        return;
    } else {
        NET_OutOfBandPrint(c.NS_SERVER, challenge.adr, "print\n%s\n", argv(3)); // the reason
    }
    // so it won't time out and let them through
    challenge.* = std.mem.zeroes(c.challenge_t);
}

/// SV_ApproveGuid: 32 digits 0-9 and A-F, if sv_checkClientGuid wants it
export fn SV_ApproveGuid(guid: [*:0]const u8) c.qboolean {
    if (c.sv_checkClientGuid.*.integer <= 0) return c.qtrue;
    const digits = std.mem.span(guid);
    if (digits.len != 32) return c.qfalse;
    for (digits) |ch| switch (ch) {
        '0'...'9', 'A'...'F' => {},
        else => return c.qfalse,
    };
    return c.qtrue;
}

/// Whether the client's connection is from this address: some routers
/// change the port
fn isFrom(client: *const c.client_t, from: c.netadr_t, qport: c_int) bool {
    const chan = &client.netchan;
    return c.NET_CompareBaseAdr(from, chan.remoteAddress) != 0 and
        (chan.qport == qport or from.port == chan.remoteAddress.port);
}

/// Forces the "ip" info key, which the game bans by: false if there is no
/// room for it.
fn forceIp(userinfo: [*:0]u8, ip: [*:0]const u8) bool {
    _ = c.Info_SetValueForKey(userinfo, "ip", ip);
    return c.strcmp(c.Info_ValueForKey(userinfo, "ip"), ip) == 0;
}

fn refuse(from: c.netadr_t, reason: [*:0]const u8) void {
    NET_OutOfBandPrint(c.NS_SERVER, from, "print\n%s\n", reason);
}

/// The limits on a client from the internet.
fn welcome(from: c.netadr_t, userinfo: [*:0]const u8, qport: c_int, ping: c_int, i: c_int) bool {
    var same_ip: c_int = 0;
    for (slots.all()) |*client| {
        if (client.state == c.CS_FREE) continue;
        if (c.NET_CompareBaseAdr(from, client.netchan.remoteAddress) != 0 and !isFrom(client, from, qport)) same_ip += 1;
    }
    if (c.sv_clientsPerIp.*.integer != 0 and c.sv_clientsPerIp.*.integer <= same_ip) {
        refuse(from, "Too many connections from the same IP");
        Com_DPrintf("Client %i rejected due to too many connections from the same IP\n", i);
        return false;
    }
    if (SV_ApproveGuid(c.Info_ValueForKey(userinfo, "cl_guid")) == 0) {
        refuse(from, "Invalid GUID detected: get legit bro!");
        Com_DPrintf("Invalid cl_guid: rejected connection from %s\n", c.NET_AdrToString(from));
        return false;
    }
    const ms: f32 = cast(f32, ping);
    if (c.sv_minPing.*.value != 0 and ms < c.sv_minPing.*.value) {
        refuse(from, "Server is for high pings only");
        Com_DPrintf("Client %i rejected on a too low ping\n", i);
        return false;
    }
    if (c.sv_maxPing.*.value != 0 and c.sv_maxPing.*.value < ms) {
        refuse(from, "Server is for low pings only");
        Com_DPrintf("Client %i rejected on a too high ping\n", i);
        return false;
    }
    return true;
}

/// A slot for a new client.  sv_privateClients of them are for those who
/// know the password (and the host); an info request doesn't count them.
fn freeSlot(from: c.netadr_t, userinfo: [*:0]const u8) ?*c.client_t {
    const local = c.NET_IsLocalAddress(from) != 0;
    const password = c.Info_ValueForKey(userinfo, "password");
    const start: usize = if (c.strcmp(password, c.sv_privatePassword.*.string) == 0 or local)
        0
    else
        cast(usize, @max(c.sv_privateClients.*.integer, 0));

    const all = slots.all();
    const open = all[@min(start, all.len)..];
    for (open) |*client| if (client.state == c.CS_FREE) return client;

    if (!local) {
        refuse(from, "Server is full");
        Com_DPrintf("Rejected a connection.\n");
        return null;
    }
    // the host takes a bot's place, if they're all bots
    for (open) |*client| {
        if (client.netchan.remoteAddress.type != c.NA_BOT) Com_Error(c.ERR_FATAL, "server is full on local connect\n");
    }
    const last = &all[all.len - 1];
    SV_DropClient(last, "only bots on server");
    return last;
}

/// SV_ClearClient: empties a slot for a new connection, or as the server
/// ends, giving back what the last one still held.
pub export fn SV_ClearClient(client: *c.client_t) void {
    stopDemo(client);
    closeDownload(client);
    while (client.netchan_start_queue != null) {
        const next = client.netchan_start_queue.*.next;
        c.Z_Free(client.netchan_start_queue);
        client.netchan_start_queue = next;
    }
    @memset(std.mem.asBytes(client), 0);
}

fn connectedClients() c_int {
    var count: c_int = 0;
    for (slots.all()) |*client| count += @intFromBool(c.CS_CONNECTED <= client.state);
    return count;
}

/// SV_DirectConnect: a "connect" packet
export fn SV_DirectConnect(from: c.netadr_t) void {
    Com_DPrintf("SV_DirectConnect()\n");
    var info: [c.MAX_INFO_STRING]u8 = undefined;
    c.Q_strncpyz(&info, argv(1), info.len);
    const userinfo: [*:0]u8 = @ptrCast(&info);

    const version = c.atoi(c.Info_ValueForKey(userinfo, "protocol"));
    if (version != c.PROTOCOL_VERSION) {
        NET_OutOfBandPrint(c.NS_SERVER, from, "print\nServer uses protocol version %i\n", @as(c_int, c.PROTOCOL_VERSION));
        Com_DPrintf("Rejected connection from version %i\n", version);
        return;
    }
    const number = c.atoi(c.Info_ValueForKey(userinfo, "challenge"));
    const qport = c.atoi(c.Info_ValueForKey(userinfo, "qport"));

    for (slots.all()) |*client| {
        if (client.state == c.CS_FREE or !isFrom(client, from, qport)) continue;
        if (c.svs.time -% client.lastConnectTime < c.sv_reconnectlimit.*.integer *% 1000) {
            Com_DPrintf("%s:reconnect rejected : too soon\n", c.NET_AdrToString(from));
            return;
        }
        break;
    }

    // the game filters by the ip we force on it
    const has_ip = if (c.NET_IsLocalAddress(from) != 0) forceIp(userinfo, "localhost") else has: {
        // those not local need a challenge
        const challenge, const i: c_int = for (&c.svs.challenges, 0..) |*ch, i| {
            if (c.NET_CompareAdr(from, ch.adr) != 0 and ch.challenge == number) break .{ ch, cast(c_int, i) };
        } else {
            refuse(from, "No or bad challenge for address.");
            return;
        };
        const has = forceIp(userinfo, c.NET_AdrToString(from));

        // logged only the first time: a client that is rejected can go on
        // sending this
        if (challenge.connected == 0) {
            challenge.challengePing = c.svs.time -% challenge.pingTime;
            Com_Printf("Client %i connecting with %i challenge ping\n", i, challenge.challengePing);
        } else {
            Com_DPrintf("Client %i connecting again with %i challenge ping\n", i, challenge.challengePing);
        }
        challenge.connected = c.qtrue;

        // never reject a LAN client based on ping
        if (c.Sys_IsLANAddress(from) == 0 and !welcome(from, userinfo, qport, challenge.challengePing, i)) return;
        break :has has;
    };
    if (!has_ip) {
        // the game couldn't tell whether this ip is banned
        refuse(from, "Userinfo string length exceeded.");
        Com_DPrintf("Userinfo too long: rejected connection from %s\n", c.NET_AdrToString(from));
        return;
    }

    // a client that connects again keeps its slot
    const client = for (slots.all()) |*client| {
        if (client.state == c.CS_FREE or !isFrom(client, from, qport)) continue;
        Com_Printf("%s:reconnect\n", c.NET_AdrToString(from));
        break client;
    } else freeSlot(from, userinfo) orelse return;

    // the only place a client is set up, but for bots
    SV_ClearClient(client);
    const slot = slotOf(client);
    client.gentity = c.SV_GentityNum(slot);
    client.challenge = number;
    c.Netchan_Setup(c.NS_SERVER, &client.netchan, from, qport);
    client.netchan_end_queue = &client.netchan_start_queue;
    client.demo_file = -1;
    client.demo_backoff = 1;
    c.Q_strncpyz(&client.userinfo, userinfo, client.userinfo.len);

    // the game may refuse, or change the userinfo
    const denied = c.VM_Call(c.gvm, c.GAME_CLIENT_CONNECT, slot, @as(c_int, c.qtrue), @as(c_int, c.qfalse));
    if (denied != 0) {
        // VM_ArgPtr is only good inside a VM_Call
        const reason = c.VM_ExplicitArgString(c.gvm, denied);
        NET_OutOfBandPrint(c.NS_SERVER, from, "print\n%s\n", reason);
        Com_DPrintf("Game rejected a connection: %s.\n", reason);
        return;
    }
    SV_UserinfoChanged(client);
    if (client.state == c.CS_ZOMBIE) return; // dropped: the game made it too long

    NET_OutOfBandPrint(c.NS_SERVER, from, "connectResponse");
    Com_DPrintf("Going from CS_FREE to CS_CONNECTED for %s\n", &client.name);
    client.state = c.CS_CONNECTED;
    client.nextSnapshotTime = c.svs.time;
    client.lastPacketTime = c.svs.time;
    client.lastConnectTime = c.svs.time;
    // its first message will be for another serverId, and after this one:
    // it is sent the gamestate
    client.gamestateMessageNum = -1;

    c.SV_LoadPositionFromFile(client, c.sv_mapname.*.string);

    // the first client, or the last there's room for: tell the master
    const count = connectedClients();
    if (count == 1 or count == c.svs.numClients) c.SV_Heartbeat_f();
}

// ---------------------------------------------------------------------------
// Leaving

fn stopDemo(client: *c.client_t) void {
    if (c.com_dedicated.*.integer == 0 or client.demo_recording == 0) return;
    var line: [32]u8 = undefined;
    c.Cbuf_ExecuteText(c.EXEC_NOW, (std.fmt.bufPrintSentinel(&line, "stopserverdemo {d}", .{slotOf(client)}, 0) catch unreachable).ptr);
}

/// What an auth ban and any other leave have in common: what everyone is
/// told, and what the client is.
fn drop(client: *c.client_t, news: [*:0]const u8, goodbye: ?[*:0]const u8) void {
    const bot = client.netchan.remoteAddress.type == c.NA_BOT;
    if (!bot) {
        // its challenge is good for connecting again
        for (&c.svs.challenges) |*ch| {
            if (c.NET_CompareAdr(client.netchan.remoteAddress, ch.adr) == 0) continue;
            ch.connected = c.qfalse;
            break;
        }
    }
    closeDownload(client);
    if (goodbye == null) {
        SV_BroadcastMessageToClient(null, "%s %s%s", &client.name, c.S_COLOR_WHITE, news);
    } else {
        SV_BroadcastMessageToClient(null, "%s %swas %sauth banned %sby an admin", &client.name, c.S_COLOR_WHITE, c.S_COLOR_RED, c.S_COLOR_WHITE);
    }
    // that was one command too many, which dropped the client
    if (client.state == c.CS_ZOMBIE) return;

    stopDemo(client);
    // removes the body, among other things
    const slot = slotOf(client);
    _ = c.VM_Call(c.gvm, c.GAME_CLIENT_DISCONNECT, slot);

    if (goodbye) |text| {
        SV_SendServerCommand(client, "disconnect \"%s\"", text);
    } else {
        var text: [c.MAX_STRING_CHARS]u8 = undefined;
        if (c.sv_dropSuffix.*.string != null) {
            c.Com_sprintf(&text, text.len, "%s\n\n%s%s\n\n%s%s", news, c.S_COLOR_WHITE, c.sv_dropSuffix.*.string, c.S_COLOR_WHITE, c.sv_dropSignature.*.string);
        } else {
            c.Com_sprintf(&text, text.len, "%s%s", c.S_COLOR_RED, news);
        }
        SV_SendServerCommand(client, "disconnect \"%s\"", &text);
    }
    if (bot) c.SV_BotFreeClient(slot);
    c.SV_SavePositionToFile(client, c.sv_mapname.*.string);
    c.SV_SetUserinfo(slot, "");

    Com_DPrintf("Going to CS_ZOMBIE for %s\n", &client.name);
    client.state = c.CS_ZOMBIE; // free in a few seconds

    // the last one: the master should know the server is empty
    if (connectedClients() == 0) c.SV_Heartbeat_f();
}

/// SV_DropClient: a client leaves, willingly or not (when the server ends,
/// SV_FinalMessage tells them)
export fn SV_DropClient(client: *c.client_t, reason: [*:0]const u8) void {
    if (client.state != c.CS_ZOMBIE) drop(client, reason, null);
}

/// SV_Auth_DropClient: banned by the auth server
export fn SV_Auth_DropClient(client: *c.client_t, reason: [*:0]const u8, message: [*:0]const u8) void {
    if (client.state != c.CS_ZOMBIE) drop(client, reason, message);
}

// ---------------------------------------------------------------------------
// Entering

/// SV_SendClientGameState: what a client needs of a level before the first
/// snapshot; again if it seems not to have got it
fn sendGameState(client: *c.client_t) void {
    // a client can ask for any number of these: each one waiting takes memory
    var waiting = client.netchan_start_queue;
    var count: c_int = 0;
    while (waiting != null) : (waiting = waiting.*.next) count += 1;
    if (max_queued_gamestates <= count) {
        Com_DPrintf("%s : too many messages waiting, no gamestate\n", &client.name);
        return;
    }

    Com_DPrintf("SV_SendClientGameState() for %s\n", &client.name);
    Com_DPrintf("Going from CS_CONNECTED to CS_PRIMED for %s\n", &client.name);
    client.state = c.CS_PRIMED;
    client.pureAuthentic = 0;
    client.gotCP = c.qfalse;
    // a message acknowledged after this one, for another serverId, means
    // that this one was lost
    client.gamestateMessageNum = client.netchan.outgoingSequence;

    var buffer: [c.MAX_MSGLEN]u8 = undefined;
    var msg: c.msg_t = undefined;
    c.MSG_Init(&msg, &buffer, buffer.len);
    writeGameState(client, &msg, true);
    if (msg.overflowed != 0 and client.reliableSequence != client.reliableAcknowledge) {
        // the commands left no room for it: they come with the next messages
        c.MSG_Init(&msg, &buffer, buffer.len);
        writeGameState(client, &msg, false);
    }
    c.SV_SendMessageToClient(&msg, client);
}

fn writeGameState(client: *c.client_t, msg: *c.msg_t, commands: bool) void {
    c.MSG_WriteLong(msg, client.lastClientCommand); // which of its commands we have
    // the client takes the number after svc_gamestate for that of its last
    // command, so those waiting go first
    if (commands) c.SV_UpdateServerCommandsToClient(client, msg);
    c.MSG_WriteByte(msg, c.svc_gamestate);
    c.MSG_WriteLong(msg, if (commands) client.reliableSequence else client.reliableAcknowledge);

    for (c.sv.configstrings, 0..) |string, i| {
        if (string[0] == 0) continue;
        c.MSG_WriteByte(msg, c.svc_configstring);
        c.MSG_WriteShort(msg, cast(c_int, i));
        c.MSG_WriteBigString(msg, string);
    }
    var none = std.mem.zeroes(c.entityState_t);
    for (&c.sv.svEntities) |*ent| {
        if (ent.baseline.number == 0) continue;
        c.MSG_WriteByte(msg, c.svc_baseline);
        c.MSG_WriteDeltaEntity(msg, &none, &ent.baseline, c.qtrue);
    }
    c.MSG_WriteByte(msg, c.svc_EOF);
    c.MSG_WriteLong(msg, slotOf(client));
    c.MSG_WriteLong(msg, c.sv.checksumFeed);
}

/// SV_ClientEnterWorld
export fn SV_ClientEnterWorld(client: *c.client_t, cmd: ?*const c.usercmd_t) void {
    Com_DPrintf("Going from CS_PRIMED to CS_ACTIVE for %s\n", &client.name);
    client.state = c.CS_ACTIVE;
    // those that changed while it was CS_PRIMED
    c.SV_UpdateConfigstrings(client);

    const slot = slotOf(client);
    const ent: *c.sharedEntity_t = c.SV_GentityNum(slot);
    ent.s.number = slot;
    client.gentity = ent;
    client.deltaMessage = -1;
    client.nextSnapshotTime = c.svs.time; // a snapshot at once
    client.lastUsercmd = if (cmd) |m| m.* else std.mem.zeroes(c.usercmd_t);
    _ = c.VM_Call(c.gvm, c.GAME_CLIENT_BEGIN, slot);
}

// ---------------------------------------------------------------------------
// Downloads

fn closeDownload(client: *c.client_t) void {
    if (client.download != 0) c.FS_FCloseFile(client.download);
    client.download = 0;
    client.downloadName[0] = 0;
    for (&client.downloadBlocks) |*block| {
        if (block.* == null) continue;
        c.Z_Free(block.*);
        block.* = null;
    }
}

/// SV_StopDownload_f
fn stopDownload(client: *c.client_t) void {
    if (client.downloadName[0] != 0)
        Com_DPrintf("clientDownload: %d : file \"%s\" aborted\n", slotOf(client), &client.downloadName);
    closeDownload(client);
}

/// SV_DoneDownload_f: the game may have changed meanwhile
fn doneDownload(client: *c.client_t) void {
    if (client.state == c.CS_ACTIVE) return;
    Com_DPrintf("clientDownload: %s Done\n", &client.name);
    sendGameState(client);
}

fn ringIndex(block: c_int) usize {
    return cast(usize, @mod(block, c.MAX_DOWNLOAD_WINDOW));
}

/// SV_NextDownload_f: the client has a block, which has to be the first that
/// it hadn't
fn nextDownload(client: *c.client_t) void {
    const block = c.atoi(argv(1));
    if (block != client.downloadClientBlock or client.downloadCurrentBlock <= block) {
        // FIXME: the client never reads the reason, its cgame isn't there yet
        SV_DropClient(client, "broken download");
        return;
    }
    Com_DPrintf("clientDownload: %d : client acknowledge of block %d\n", slotOf(client), block);
    if (client.downloadBlockSize[ringIndex(block)] == 0) {
        // the empty one at the end
        Com_Printf("clientDownload: %d : file \"%s\" completed\n", slotOf(client), &client.downloadName);
        closeDownload(client);
        return;
    }
    client.downloadSendTime = c.svs.time;
    client.downloadClientBlock += 1;
}

/// SV_BeginDownload_f: SV_WriteDownloadToClient opens the file
fn beginDownload(client: *c.client_t) void {
    closeDownload(client);
    c.Q_strncpyz(&client.downloadName, argv(1), client.downloadName.len);
}

/// Opens the file the client asked for, if it may have it, or tells it why
/// not.
fn openDownload(client: *c.client_t, msg: *c.msg_t) bool {
    const slot = slotOf(client);
    const name: [*:0]const u8 = @ptrCast(&client.downloadName);

    // only pk3s in use, so not any file there is, and none of id's
    var referenced = false;
    var mission_pack = false;
    var id_pack = false;
    var base = client.downloadName;
    if (std.mem.findScalarLast(u8, std.mem.sliceTo(&base, 0), '.')) |dot| {
        base[dot] = 0;
        if (eql(name + dot + 1, "pk3")) {
            c.Cmd_TokenizeStringIgnoreQuotes(c.FS_ReferencedPakNames());
            const count = c.Cmd_Argc();
            var i: c_int = 0;
            while (i < count) : (i += 1) {
                if (c.FS_FilenameCompare(argv(i), &base) != 0) continue;
                referenced = true;
                mission_pack = c.FS_idPak(&base, @constCast("missionpack")) != 0;
                id_pack = mission_pack or c.FS_idPak(&base, @constCast(c.BASEGAME)) != 0;
                break;
            }
        }
    }

    const enabled = c.sv_allowDownload.*.integer & c.DLF_ENABLE != 0 and c.sv_allowDownload.*.integer & c.DLF_NO_UDP == 0;
    if (enabled and referenced and !id_pack) {
        client.downloadSize = c.FS_SV_FOpenFileRead(name, &client.download);
        if (0 < client.downloadSize) {
            Com_Printf("clientDownload: %d : beginning \"%s\"\n", slot, name);
            client.downloadCurrentBlock = 0;
            client.downloadClientBlock = 0;
            client.downloadXmitBlock = 0;
            client.downloadCount = 0;
            client.downloadEOF = c.qfalse;
            return true;
        }
    }

    var text: [1024]u8 = undefined;
    if (!referenced) {
        Com_Printf("clientDownload: %d : \"%s\" is not referenced and cannot be downloaded.\n", slot, name);
        c.Com_sprintf(&text, text.len, "File \"%s\" is not referenced and cannot be downloaded.", name);
    } else if (id_pack) {
        Com_Printf("clientDownload: %d : \"%s\" cannot download id pk3 files\n", slot, name);
        c.Com_sprintf(&text, text.len, if (mission_pack)
            "Cannot autodownload Team Arena file \"%s\"\n" ++
                "The Team Arena mission pack can be found in your local game store."
        else
            "Cannot autodownload id pk3 file \"%s\"", name);
    } else if (!enabled) {
        Com_Printf("clientDownload: %d : \"%s\" download disabled\n", slot, name);
        c.Com_sprintf(&text, text.len, if (c.sv_pure.*.integer != 0)
            "Could not download \"%s\" because autodownload is disabled.\n\n" ++
                "You will need to get this file elsewhere before you " ++
                "can connect to this pure server.\n"
        else
            "Could not download \"%s\" because autodownloading is disabled.\n\n" ++
                "The server you are connecting to is not a pure server, " ++
                "set autodownload to NO in your settings and you might be " ++
                "able to join the game anyway.\n", name);
    } else {
        // in use, so it was there
        Com_Printf("clientDownload: %d : \"%s\" file not found on server\n", slot, name);
        c.Com_sprintf(&text, text.len, "File \"%s\" not found on server for autodownloading.\n", name);
    }
    c.MSG_WriteByte(msg, c.svc_download);
    c.MSG_WriteShort(msg, 0); // the client expects block zero
    c.MSG_WriteLong(msg, -1); // of a file with no size
    c.MSG_WriteString(msg, &text);
    client.downloadName[0] = 0;
    return false;
}

/// Reads as many blocks as there may be on their way, and after the file's
/// end an empty one.
fn readDownload(client: *c.client_t) void {
    const window = c.MAX_DOWNLOAD_WINDOW;
    while (client.downloadCurrentBlock - client.downloadClientBlock < window and client.downloadSize != client.downloadCount) {
        const i = ringIndex(client.downloadCurrentBlock);
        if (client.downloadBlocks[i] == null) client.downloadBlocks[i] = @ptrCast(c.Z_Malloc(c.MAX_DOWNLOAD_BLKSIZE));
        const size = c.FS_Read(client.downloadBlocks[i], c.MAX_DOWNLOAD_BLKSIZE, client.download);
        client.downloadBlockSize[i] = size;
        if (size < 0) {
            client.downloadCount = client.downloadSize; // the end, then
            break;
        }
        client.downloadCount += size;
        client.downloadCurrentBlock += 1;
    }
    if (client.downloadCount == client.downloadSize and client.downloadEOF == 0 and
        client.downloadCurrentBlock - client.downloadClientBlock < window)
    {
        client.downloadBlockSize[ringIndex(client.downloadCurrentBlock)] = 0;
        client.downloadCurrentBlock += 1;
        client.downloadEOF = c.qtrue;
    }
}

/// How many blocks the client's rate allows in one message.
fn blocksPerMessage(client: *const c.client_t) c_int {
    var rate = client.rate;
    if (c.sv_maxRate.*.integer != 0) {
        if (c.sv_maxRate.*.integer < 1000) c.Cvar_Set("sv_MaxRate", "1000");
        rate = @min(rate, c.sv_maxRate.*.integer);
    }
    if (c.sv_minRate.*.integer != 0) {
        if (c.sv_minRate.*.integer < 1000) c.Cvar_Set("sv_minRate", "1000");
        rate = @max(rate, c.sv_minRate.*.integer);
    }
    if (rate == 0) return 1;
    const bytes = @divTrunc(@as(i64, rate) * client.snapshotMsec, 1000) + c.MAX_DOWNLOAD_BLKSIZE;
    const blocks: c_int = @truncate(@divTrunc(bytes, c.MAX_DOWNLOAD_BLKSIZE));
    return if (blocks < 0) 1 else blocks;
}

/// SV_WriteDownloadToClient: the next blocks of the file the client wants
export fn SV_WriteDownloadToClient(client: *c.client_t, msg: *c.msg_t) void {
    if (client.downloadName[0] == 0) return;
    if (client.download == 0 and !openDownload(client, msg)) return;
    readDownload(client);

    var left = blocksPerMessage(client);
    while (0 < left) : (left -= 1) {
        if (client.downloadClientBlock == client.downloadCurrentBlock) return; // it has them all
        if (client.downloadXmitBlock == client.downloadCurrentBlock) {
            // all sent: again, if it doesn't answer
            // FIXME: the second should depend on the client's rate
            if (c.svs.time -% client.downloadSendTime <= 1000) return;
            client.downloadXmitBlock = client.downloadClientBlock;
        }
        const i = ringIndex(client.downloadXmitBlock);
        const size = client.downloadBlockSize[i];
        // with the next message, if there's no room (no byte takes more than two)
        if (msg.maxsize - msg.cursize < 2 * (size + 9) + 16) return;

        c.MSG_WriteByte(msg, c.svc_download);
        c.MSG_WriteShort(msg, @as(i16, @truncate(client.downloadXmitBlock)));
        if (client.downloadXmitBlock == 0) c.MSG_WriteLong(msg, client.downloadSize);
        c.MSG_WriteShort(msg, size);
        if (size != 0) c.MSG_WriteData(msg, client.downloadBlocks[i], size);
        Com_DPrintf("clientDownload: %d: writing block %d\n", slotOf(client), client.downloadXmitBlock);
        client.downloadXmitBlock += 1;
        client.downloadSendTime = c.svs.time;
    }
}

// ---------------------------------------------------------------------------
// The client's commands

/// SV_Disconnect_f
fn disconnect(client: *c.client_t) void {
    SV_DropClient(client, "disconnected");
}

/// Whether the "cp" command has the checksums of our cgame and ui, only
/// those of pk3s that we have, each once, and the right sum of them all:
/// cp serverId cgame ui @ first ... last sum
fn paksMatch(cgame: c_int, ui: c_int) bool {
    const argc = c.Cmd_Argc();
    if (argc < 6) return false;
    if (argv(2)[0] == '@' or c.atoi(argv(2)) != cgame) return false;
    if (argv(3)[0] == '@' or c.atoi(argv(3)) != ui) return false;
    if (argv(4)[0] != '@') return false;

    var given: [c.MAX_STRING_TOKENS]c_int = undefined;
    const count: usize = cast(usize, argc - 6); // the last is the sum
    for (given[0 .. count + 1], 5..) |*sum, i| sum.* = c.atoi(argv(cast(c_int, i)));
    const paks = given[0..count];
    for (paks, 0..) |sum, i| if (std.mem.findScalar(c_int, paks[0..i], sum) != null) return false;

    c.Cmd_TokenizeString(c.FS_LoadedPakPureChecksums());
    var ours: [c.MAX_STRING_TOKENS]c_int = undefined;
    const have: usize = cast(usize, c.Cmd_Argc());
    for (ours[0..have], 0..) |*sum, i| sum.* = c.atoi(argv(cast(c_int, i)));
    var all = c.sv.checksumFeed ^ cast(c_int, count);
    for (paks) |sum| {
        if (std.mem.findScalar(c_int, ours[0..have], sum) == null) return false;
        all ^= sum;
    }
    return all == given[count];
}

/// SV_VerifyPaks_f: on a pure server, throws out a client with other pk3s
fn verifyPaks(client: *c.client_t) void {
    if (c.sv_pure.*.integer == 0) return;
    var cgame: c_int = 0;
    var ui: c_int = 0;
    const found = c.FS_FileIsInPAK("vm/cgame.qvm", &cgame) == 1 and c.FS_FileIsInPAK("vm/ui.qvm", &ui) == 1;
    // it may be for an earlier checksumFeed (serverIds only go up)
    // https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=475
    if (c.atoi(argv(1)) < c.sv.checksumFeedServerId) {
        Com_DPrintf("ignoring outdated cp command from client %s\n", &client.name);
        return;
    }
    const good = found and paksMatch(cgame, ui);
    client.gotCP = c.qtrue;
    client.pureAuthentic = @intFromBool(good);
    if (good) return;
    client.nextSnapshotTime = -1;
    client.state = c.CS_ACTIVE;
    c.SV_SendClientSnapshot(client);
    SV_DropClient(client, "Unpure client detected: invalid .pk3 files referenced!");
}

/// SV_ResetPureClient_f
fn resetPure(client: *c.client_t) void {
    client.pureAuthentic = 0;
    client.gotCP = c.qfalse;
}

fn ghostWanted(client: *c.client_t) c.qboolean {
    return if (c.sv_gametype.*.integer == c.GT_JUMP) c.SV_IsClientGhost(client) else c.qfalse;
}

/// SV_UserinfoChanged: what the server itself needs of it
export fn SV_UserinfoChanged(client: *c.client_t) void {
    c.Q_strncpyz(&client.name, c.Info_ValueForKey(&client.userinfo, "name"), client.name.len);

    // no limit on the same network, unless this is a server for the internet
    if (c.Sys_IsLANAddress(client.netchan.remoteAddress) != 0 and c.com_dedicated.*.integer != 2 and c.sv_lanForceRate.*.integer == 1) {
        client.rate = 99999;
    } else {
        const rate = c.Info_ValueForKey(&client.userinfo, "rate");
        client.rate = if (rate[0] == 0) 64000 else c.atoi(rate);
        if (client.rate < 32000) {
            client.rate = 32000; // enough for sv_fps 60, whatever the client says
        } else if (90000 < client.rate) {
            client.rate = @max(90000, c.sv_minRate.*.integer);
            if (client.rate == 90000 and 0 < c.sv_maxRate.*.integer) client.rate = @min(90000, c.sv_maxRate.*.integer);
        }
    }
    // as many snapshots as the server has frames
    client.snapshotMsec = @divTrunc(1000, @max(c.sv_fps.*.integer, 1));

    // banning relies on the address being there
    const ip: [*:0]const u8 = if (c.NET_IsLocalAddress(client.netchan.remoteAddress) != 0) "localhost" else c.NET_AdrToString(client.netchan.remoteAddress);
    const old = c.Info_ValueForKey(&client.userinfo, "ip");
    const len = c.strlen(ip) + c.strlen(&client.userinfo);
    if (c.MAX_INFO_STRING <= if (old[0] != 0) len - c.strlen(old) else len + 4) {
        SV_DropClient(client, "userinfo string length exceeded");
    } else {
        _ = c.Info_SetValueForKey(&client.userinfo, "ip", ip);
    }
    client.ghost = ghostWanted(client);
    c.Info_RemoveKey(&client.userinfo, "handicap"); // not used
}

/// SV_UpdateUserinfo_f: one that comes too soon after the last waits for
/// SV_CheckClientUserinfoTimer
export fn SV_UpdateUserinfo_f(client: *c.client_t) void {
    // also before the client is in the game: each one can be a command to
    // everyone
    if (c.sv_floodProtect.*.integer != 0 and c.svs.time < client.nextReliableUserTime) {
        c.Q_strncpyz(&client.userinfobuffer, argv(1), client.userinfobuffer.len);
        if (c.CS_ACTIVE <= client.state) SV_BroadcastMessageToClient(client, "^7[^3WARNING^7] Command ^1delayed ^7due to sv_floodprotect!");
        return;
    }
    client.userinfobuffer[0] = 0;
    client.nextReliableUserTime = c.svs.time +% 5000;
    c.Q_strncpyz(&client.userinfo, argv(1), client.userinfo.len);
    SV_UserinfoChanged(client);
    if (client.state == c.CS_ZOMBIE) return; // dropped: too long
    _ = c.VM_Call(c.gvm, c.GAME_CLIENT_USERINFO_CHANGED, slotOf(client));
    // the game may have changed it
    client.ghost = ghostWanted(client);
}

/// Whether the client may save or load its position (in jump mode).
fn mayPosition(client: *c.client_t) bool {
    return c.sv_gametype.*.integer == c.GT_JUMP and
        c.SV_GetClientTeam(slotOf(client)) != c.TEAM_SPECTATOR and
        0 < c.Cvar_VariableIntegerValue("g_allowPosSaving");
}

fn isZero(v: [3]f32) bool {
    return v[0] == 0 and v[1] == 0 and v[2] == 0;
}

fn logPosition(what: [*:0]const u8, client: *c.client_t) void {
    const p = client.savedPosition;
    SV_LogPrintf("%s: %d - %f - %f - %f\n", what, slotOf(client), @as(f64, p[0]), @as(f64, p[1]), @as(f64, p[2]));
}

/// SV_SavePosition_f
fn savePosition(client: *c.client_t) void {
    if (!mayPosition(client)) return;
    const ps: *c.playerState_t = c.SV_GameClientNum(slotOf(client));
    const refusal: ?[*:0]const u8 = if (!isZero(ps.velocity))
        "You can't save your position while moving"
    else if (ps.pm_type != c.PM_NORMAL)
        "You must be alive and in-game to save your position"
    else if (ps.pm_flags & c.PMF_DUCKED != 0)
        "You cannot save your position while being crouched"
    else if (ps.groundEntityNum != c.ENTITYNUM_WORLD)
        "You must be standing on a solid ground to save your position"
    else
        null;
    if (refusal) |text| return SV_BroadcastMessageToClient(client, text);

    client.savedPosition = ps.origin;
    client.savedPositionAngle = ps.viewangles;
    logPosition("ClientSavePosition", client);
    SV_BroadcastMessageToClient(client, "Your position has been saved");
}

/// "ready" starts and stops a run's timer
fn toggleReady(client: *c.client_t) void {
    c.Cmd_TokenizeString("ready");
    gameCommand(client);
}

/// SV_LoadPosition_f
fn loadPosition(client: *c.client_t) void {
    const running = client.ready != 0;
    if (!mayPosition(client)) return;
    const ent: *c.sharedEntity_t = c.SV_GentityNum(slotOf(client));
    const ps: *c.playerState_t = c.SV_GameClientNum(slotOf(client));
    if (isZero(client.savedPosition)) return SV_BroadcastMessageToClient(client, "There is no position to load");
    if (ps.pm_type != c.PM_NORMAL) return SV_BroadcastMessageToClient(client, "You must be alive and in-game to load your position");

    if (running) toggleReady(client);
    ps.origin = client.savedPosition;
    for (&ps.delta_angles, client.savedPositionAngle, client.lastUsercmd.angles) |*delta, angle, cmd| {
        delta.* = (toInt(angle * 65536 / 360) & 65535) -% cmd;
    }
    ent.s.angles = client.savedPositionAngle;
    ps.viewangles = ent.s.angles;
    ps.velocity = @splat(0);
    fillStamina(ps);
    if (running) toggleReady(client);
    logPosition("ClientLoadPosition", client);
    SV_BroadcastMessageToClient(client, "Your position has been loaded");
}

fn fillStamina(ps: *c.playerState_t) void {
    ps.stats[c.STAT_STAMINA] = ps.stats[cast(usize, c.STAT_HEALTH)] *% 300;
}

/// The client's name without colors.
fn plainName(client: *const c.client_t) [c.MAX_NAME_LENGTH]u8 {
    var name: [c.MAX_NAME_LENGTH]u8 = @splat(0);
    c.Q_strncpyz(&name, &client.name, name.len);
    _ = c.Q_CleanStr(&name);
    return name;
}

/// SV_Tell_f: a private message
fn tell(client: *c.client_t) void {
    if (c.Cmd_Argc() < 3) return SV_BroadcastMessageToClient(client, "Usage: tell <client> <text>");
    // no new lines, which would forge lines in the log
    c.Cmd_Args_Sanitize();
    const target: *c.client_t = c.SV_GetPlayerByParam(argv(1)) orelse return;
    const name = plainName(client);
    var text: [c.MAX_STRING_CHARS]u8 = undefined;
    c.Com_sprintf(&text, text.len, "^6[pm] ^7%s: ^3%s", &name, c.Cmd_ArgsFrom(2));
    SV_LogPrintf("saytell: %d %d %s: %s\n", slotOf(client), slotOf(target), &name, &text);
    SV_SendServerCommand(target, "chat \"%s\n\"", &text);
    SV_SendServerCommand(client, "chat \"%s\n\"", &text);
}

/// SV_Follow_f: the game's, but a part of the name will do
fn follow(client: *c.client_t) void {
    if (c.Cmd_Argc() < 2) return Com_Printf("Usage: follow <client>\n");
    const target: *c.client_t = c.SV_GetPlayerByParam(argv(1)) orelse return;
    var line: [32]u8 = undefined;
    c.Cmd_TokenizeString((std.fmt.bufPrintSentinel(&line, "follow {d}", .{slotOf(target)}, 0) catch unreachable).ptr);
    gameCommand(client);
}

const Command = struct {
    name: [*:0]const u8,
    run: *const fn (*c.client_t) void,
    /// only for a client that is in the game
    in_game: bool = false,
};

const command_list = [_]Command{
    .{ .name = "userinfo", .run = updateUserinfo },
    .{ .name = "disconnect", .run = disconnect },
    .{ .name = "cp", .run = verifyPaks },
    .{ .name = "vdr", .run = resetPure },
    .{ .name = "download", .run = beginDownload },
    .{ .name = "nextdl", .run = nextDownload },
    .{ .name = "stopdl", .run = stopDownload },
    .{ .name = "donedl", .run = doneDownload },
    .{ .name = "save", .run = savePosition, .in_game = true },
    .{ .name = "savepos", .run = savePosition, .in_game = true },
    .{ .name = "load", .run = loadPosition, .in_game = true },
    .{ .name = "loadpos", .run = loadPosition, .in_game = true },
    .{ .name = "tell", .run = tell, .in_game = true },
    .{ .name = "follow", .run = follow, .in_game = true },
};

fn updateUserinfo(client: *c.client_t) void {
    SV_UpdateUserinfo_f(client);
}

/// A chat line for an admin bot (b3), which only its sender gets to see.
fn hideBotCommand(client: *c.client_t) bool {
    if (c.sv_hideChatCmd.*.integer <= 0) return false;
    const text = std.mem.trimStart(u8, std.mem.span(argv(1)), " ");
    if (text.len == 0 or std.mem.findScalar(u8, "!@&/", text[0]) == null) return false;
    const name = plainName(client);
    SV_LogPrintf("say: %d %s: %s\n", slotOf(client), &name, c.Cmd_Args());
    SV_SendServerCommand(client, "chat \"^7%s: ^8%s\n\"", &name, c.Cmd_Args());
    return true;
}

/// Whether the arguments are more than the game has room for, counting what
/// it may put in place of $location and the like.
fn tooLong(max: c_int) bool {
    var chars = @max(c.Cmd_Argc() - 2, 0); // the spaces
    var dollars: c_int = 0;
    var i: c_int = 1;
    while (i < c.Cmd_Argc()) : (i += 1) {
        const arg = std.mem.span(argv(i));
        chars += @intCast(arg.len);
        dollars += cast(c_int, std.mem.countScalar(u8, arg, '$'));
    }
    return c.MAX_DOLLAR_VARS < dollars or max < chars + dollars * c.STRLEN_INCREMENT_PER_DOLLAR_VAR;
}

/// Whether it's too soon for another vote, by anyone, with others playing.
fn voteTooSoon(client: *c.client_t) bool {
    if (c.Cmd_Argc() < 2 or c.SV_CallvoteEnabled(argv(1)) == 0) return false;
    if (c.SV_CheckCallvoteArgs() == 0) return false; // the game won't take it
    var players: c_int = 0;
    for (slots.all(), 0..) |*other, i| {
        if (other.state != c.CS_FREE and c.SV_GetClientTeam(cast(c_int, i)) != c.TEAM_SPECTATOR) players += 1;
    }
    if (players <= 1) return false;

    const next = c.sv.lastVoteTime +% c.sv_callvoteWaitTime.*.integer *% 1000;
    if (c.sv.lastVoteTime == 0 or next <= c.svs.time) {
        c.sv.lastVoteTime = c.svs.time;
        return false;
    }
    const seconds = @divTrunc(next -% c.svs.time, 1000);
    const minutes = @divTrunc(seconds +% 59, 60);
    const wait, const unit: [*:0]const u8 = if (seconds < 60)
        .{ seconds, if (seconds != 1) "seconds" else "second" }
    else
        .{ minutes, if (minutes != 1) "minutes" else "minute" };
    SV_BroadcastMessageToClient(client, "You need to wait ^1%d ^7%s before calling another vote", wait, unit);
    return true;
}

/// What the server does about a command for the game: false if the game
/// isn't to have it.
fn allowed(client: *c.client_t) bool {
    const name = argv(0);
    const max: c_int = if (eql(name, "say") or eql(name, "say_team")) say: {
        if (hideBotCommand(client)) return false;
        break :say c.MAX_SAY_STRLEN;
    } else if (eql(name, "ut_radio")) radio: {
        if (c.sv_gametype.*.integer == c.GT_JUMP and 0 < c.sv_disableRadio.*.integer) return false;
        break :radio c.MAX_RADIO_STRLEN + 4; // "1 1 " before the text
    } else if (eql(name, "callvote"))
        return !voteTooSoon(client)
    else
        return true;

    if (!tooLong(max)) return true;
    Com_Printf("Buffer overflow exploit radio/say, possible attempt from %s\n", c.NET_AdrToString(client.netchan.remoteAddress));
    SV_BroadcastMessageToClient(client, "Chat dropped due to message length constraints");
    return false;
}

/// SV_ExecuteClientCommand: also for bots.  Those that the flood protection
/// stops (ok false) are only looked at.
export fn SV_ExecuteClientCommand(client: *c.client_t, line: [*:0]const u8, ok: c.qboolean) void {
    c.Cmd_TokenizeString(line);
    for (command_list) |command| {
        if (!eql(argv(0), command.name)) continue;
        if (ok != 0 and (!command.in_game or client.state == c.CS_ACTIVE)) command.run(client);
        return;
    }
    if (ok == 0) {
        Com_DPrintf("Client text ignored for %s: %s\n", &client.name, argv(0));
        return;
    }
    // the rest is for the game
    if (c.sv.state != c.SS_GAME or client.state != c.CS_ACTIVE) return;
    c.Cmd_Args_Sanitize();
    if (allowed(client)) gameCommand(client);
}

/// SV_ClientCommand: false if the rest of the message isn't to be read
fn clientCommand(client: *c.client_t, msg: *c.msg_t) bool {
    const seq = c.MSG_ReadLong(msg);
    const line = c.MSG_ReadString(msg);
    if (seq <= client.lastClientCommand) return true; // we have it
    Com_DPrintf("clientCommand: %s : %i : %s\n", &client.name, seq, line);

    if (client.lastClientCommand +% 1 < seq) {
        Com_Printf("Client %s lost %i clientCommands\n", &client.name, seq -% client.lastClientCommand -% 1);
        SV_DropClient(client, "Lost reliable commands");
        return false;
    }

    // two commands every 1.5 seconds: the lowest bit of the time is for
    // whether there was a second.  Not while connecting, where many are
    // normal.
    var ok = true;
    if (c.com_cl_running.*.integer == 0 and c.CS_ACTIVE <= client.state and c.sv_floodProtect.*.integer != 0) {
        if (1500 <= @as(c_uint, @bitCast(c.svs.time -% client.lastReliableTime))) {
            client.lastReliableTime = c.svs.time & ~@as(c_int, 1);
        } else if (client.lastReliableTime & 1 == 0) {
            client.lastReliableTime |= 1;
        } else {
            ok = false;
        }
    }
    SV_ExecuteClientCommand(client, line, @intFromBool(ok));
    client.lastClientCommand = seq;
    c.Com_sprintf(&client.lastClientCommandString, client.lastClientCommandString.len, "%s", line);
    return true;
}

// ---------------------------------------------------------------------------
// Movement

/// SV_GhostThink: in jump mode a client that wants to passes through the
/// others; the mark is only there when it touches one, so that names can be
/// seen otherwise
export fn SV_GhostThink(client: *c.client_t) void {
    if (c.sv_gametype.*.integer != c.GT_JUMP) return;
    if (c.SV_GetClientTeam(slotOf(client)) == c.TEAM_SPECTATOR) return;
    if (client.ghost == 0) return;

    const ent: *c.sharedEntity_t = c.SV_GentityNum(slotOf(client));
    const radius = c.Com_Clamp(4, 1000, c.sv_ghostRadius.*.value);
    var mins: c.vec3_t = undefined;
    var maxs: c.vec3_t = undefined;
    for (&mins, &maxs, ent.r.currentOrigin) |*lo, *hi, x| {
        lo.* = x - radius;
        hi.* = x + radius;
    }
    var touched: [c.MAX_GENTITIES]c_int = undefined;
    const count: usize = cast(usize, c.SV_AreaEntities(&mins, &maxs, &touched, touched.len));
    for (touched[0..count]) |num| {
        if (slots.get(num) == null) continue;
        const other: *c.sharedEntity_t = c.SV_GentityNum(num);
        if (ent.s.number == other.s.number) continue;
        Com_DPrintf("SV_GhostThink: client %d is touching client %d\n", ent.s.number, other.s.number);
        ent.r.contents = ent.r.contents & ~@as(c_int, c.CONTENTS_BODY) | c.CONTENTS_CORPSE;
        return;
    }
    ent.r.contents = ent.r.contents & ~@as(c_int, c.CONTENTS_CORPSE) | c.CONTENTS_BODY;
}

/// SV_ClientThink: runs the game for one of the client's moves
export fn SV_ClientThink(client: *c.client_t, cmd: *const c.usercmd_t) void {
    client.lastUsercmd = cmd.*;
    if (client.state != c.CS_ACTIVE) return; // thrown out by the move before
    const ps: *c.playerState_t = c.SV_GameClientNum(slotOf(client));
    SV_GhostThink(client);
    lagcap.begin(slotOf(client), cmd.serverTime);
    _ = c.VM_Call(c.gvm, c.GAME_CLIENT_THINK, slotOf(client));
    lagcap.end();
    if (0 < c.sv_noStamina.*.integer) fillStamina(ps);
    // hopefully the last slot is empty: the first has the knife
    if (0 < c.sv_noKnife.*.integer) ps.powerups[0] = ps.powerups[c.MAX_POWERUPS - 1];
}

/// SV_UserMove: the moves since the last message, and some of those before,
/// in case it was lost
fn userMove(client: *c.client_t, msg: *c.msg_t, delta: bool) void {
    client.deltaMessage = if (delta) client.messageAcknowledge else -1;

    const count = c.MSG_ReadByte(msg);
    if (count < 1) return Com_Printf("cmdCount < 1\n");
    if (c.MAX_PACKET_USERCMDS < count) return Com_Printf("cmdCount > MAX_PACKET_USERCMDS\n");

    const last_command = &client.reliableCommands[cast(usize, client.reliableAcknowledge & (c.MAX_RELIABLE_COMMANDS - 1))];
    const key = c.sv.checksumFeed ^ client.messageAcknowledge ^ c.Com_HashKey(last_command, 32);
    var buffer: [c.MAX_PACKET_USERCMDS]c.usercmd_t = undefined;
    const cmds = buffer[0..cast(usize, count)];
    const none = std.mem.zeroes(c.usercmd_t);
    for (cmds, 0..) |*cmd, i| {
        c.MSG_ReadDeltaUsercmdKey(msg, key, @constCast(if (i == 0) &none else &cmds[i - 1]), cmd);
    }

    // for the ping
    pingfloor.answer(client, client.messageAcknowledge);
    client.frames[cast(usize, client.messageAcknowledge & c.PACKET_MASK)].messageAcked = c.svs.time;

    // on a pure server without its "cp" yet: if it's in the game, start over,
    // otherwise these are moves from before
    if (c.sv_pure.*.integer != 0 and client.pureAuthentic == 0 and client.gotCP == 0) {
        if (client.state == c.CS_ACTIVE) {
            Com_DPrintf("%s: didn't get cp command, resending gamestate\n", &client.name);
            sendGameState(client);
        }
        return;
    }
    // the first move since the gamestate
    if (client.state == c.CS_PRIMED) SV_ClientEnterWorld(client, &cmds[0]);
    // a bad "cp"
    if (c.sv_pure.*.integer != 0 and client.pureAuthentic == 0) {
        SV_DropClient(client, "Cannot validate pure client!");
        return;
    }
    if (client.state != c.CS_ACTIVE) {
        client.deltaMessage = -1;
        return;
    }
    for (cmds) |*cmd| {
        if (cmds[cmds.len - 1].serverTime < cmd.serverTime) continue; // from before a map_restart
        if (cmd.serverTime <= fairmode.newest(client)) continue; // done already, or waiting
        if (!fairmode.take(client, cmd)) SV_ClientThink(client, cmd);
    }
    fairmode.run();
}

/// In a debug build this drops the client; otherwise it's left hanging,
/// which annoys those who send such things more.
fn illegible(client: *c.client_t) void {
    if (!@hasDecl(c, "NDEBUG")) SV_DropClient(client, "DEBUG: illegible client message");
}

/// SV_ExecuteClientMessage: a message from a client
export fn SV_ExecuteClientMessage(client: *c.client_t, msg: *c.msg_t) void {
    c.MSG_Bitstream(msg);
    const server_id = c.MSG_ReadLong(msg);
    client.messageAcknowledge = c.MSG_ReadLong(msg);
    if (client.messageAcknowledge < 0) return illegible(client);

    // only a command that it may have and that is still here: it decides how
    // many are sent again
    client.reliableAcknowledge = c.MSG_ReadLong(msg);
    if (client.reliableAcknowledge < client.reliableSequence -% c.MAX_RELIABLE_COMMANDS or
        client.reliableSequence < client.reliableAcknowledge)
    {
        illegible(client);
        client.reliableAcknowledge = client.reliableSequence;
        return;
    }

    // For another gamestate: nothing in it matters, but the client may need
    // the new one.  Not while it downloads, which goes on when the gamestate
    // changes; after the last "nextdl" it is sent one.
    // https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=536
    if (server_id != c.sv.serverId and client.downloadName[0] == 0 and c.strstr(&client.lastClientCommandString, "nextdl") == null) {
        if (c.sv.restartedServerId <= server_id and server_id < c.sv.serverId) {
            // it hasn't noticed a map_restart, or several, yet
            Com_DPrintf("%s : ignoring pre map_restart / outdated client message\n", &client.name);
        } else if (client.gamestateMessageNum < client.messageAcknowledge) {
            Com_DPrintf("%s : dropped gamestate, resending\n", &client.name);
            sendGameState(client);
        }
        return;
    }

    // it has the new gamestate, so it can have the real time again
    if (client.oldServerTime != 0 and server_id == c.sv.serverId) {
        Com_DPrintf("%s acknowledged gamestate\n", &client.name);
        client.oldServerTime = 0;
    }

    const kind = while (true) {
        const kind = c.MSG_ReadByte(msg);
        if (kind != c.clc_clientCommand) break kind;
        if (!clientCommand(client, msg)) return;
        if (client.state == c.CS_ZOMBIE) return; // "disconnect", for one
    };
    switch (kind) {
        c.clc_move => userMove(client, msg, true),
        c.clc_moveNoDelta => userMove(client, msg, false),
        c.clc_EOF => {},
        else => Com_Printf("WARNING: bad command byte for client %i\n", slotOf(client)),
    }
}
