//! The server browser: Zig replacement for code/client/cl_servers.c (which
//! was part of cl_main.c).  The lists of servers the menus show: from the
//! masters (globalservers; the next master is asked when one doesn't
//! answer), from the local network (localservers), the favourites; the
//! pings that fill them in; a server's status, for the menus and for
//! serverstatus; and the check of a CD key.  The client state comes from
//! code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/servers_test.zig compares against
//! (code/client/cl_servers.c with these bugs fixed the same way):
//!  - A master listing more than twice 4096 servers wrote past the end of
//!    the second list, over what follows it in cls.
//!  - The menus' ping numbers weren't checked: one out of the list read
//!    memory outside it.  It's an empty slot now.
//!  - The newline put after a server's reply on the local network went one
//!    past the buffer's end when the reply filled it.
//!  - There's room for four masters and a cvar for three: when none of them
//!    answered or resolved, asking the fourth was a crash.
//!  - serverstatus printed the last character of a line twice when the line
//!    was as long as they get and had no backslash.
//!  - The request to the master was used as a format: a % in globalservers'
//!    keywords printed what was on the stack, or worse.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn NET_OutOfBandPrint(sock: c.netsrc_t, adr: c.netadr_t, fmt: [*:0]const u8, ...) void;
extern var cl_serverStatusResendTime: *c.cvar_t;

const max_pings = c.MAX_PINGREQUESTS;

pub const ServerStatus = extern struct {
    string: [c.BIG_INFO_STRING]u8,
    address: c.netadr_t,
    time: c_int,
    startTime: c_int,
    pending: c.qboolean,
    print: c.qboolean,
    retrieved: c.qboolean,
};

pub var pings: [max_pings]c.ping_t = std.mem.zeroes([max_pings]c.ping_t);
pub var statuses: [c.MAX_SERVERSTATUSREQUESTS]ServerStatus = std.mem.zeroes([c.MAX_SERVERSTATUSREQUESTS]ServerStatus);

fn cstr(p: anytype) [*:0]const u8 {
    return @ptrCast(p);
}

fn same(a: c.netadr_t, b: c.netadr_t) bool {
    return c.NET_CompareAdr(a, b) != 0;
}

/// A server from a master's list, of which nothing more is known yet
fn initServer(server: *c.serverInfo_t, address: c.serverAddress_t) void {
    server.adr.type = c.NA_IP;
    server.adr.ip = address.ip;
    server.adr.port = address.port;
    unknown(server);
    server.netType = 0;
}

fn unknown(server: *c.serverInfo_t) void {
    server.clients = 0;
    server.hostName[0] = 0;
    server.mapName[0] = 0;
    server.maxClients = 0;
    server.maxPing = 0;
    server.minPing = 0;
    server.ping = -1;
    server.game[0] = 0;
    server.gameType = 0;
    server.auth = 0;
    server.password = 0;
    server.modversion[0] = 0;
}

// ---- the masters --------------------------------------------------------------

/// How long a master has to answer before the next one is asked, in msec
const master_timeout = 2000;

/// The request, kept for the next master when one does not answer.  Only
/// the master asked is listened to, so a slow one can't add its list on
/// top of the next one's.
pub const Masters = extern struct {
    command: [1024]u8,
    adr: [c.CL_MAX_MASTER_SERVERS]c.netadr_t,
    asked: c_int, // the master asked, or -1
    askTime: c_int,
};
pub var masters: Masters = blk: {
    var m = std.mem.zeroes(Masters);
    m.asked = -1;
    break :blk m;
};

/// CL_ServersResponsePacket: (part of) a master's list
export fn CL_ServersResponsePacket(from: c.netadr_t, msg: *c.msg_t) void {
    const cls = &c.cls;
    Com_Printf("CL_ServersResponsePacket\n");
    if (masters.asked < 0 or !same(from, masters.adr[cast(usize, masters.asked)])) {
        Com_Printf("Ignoring a server list from %s: no list was asked of it\n", c.NET_AdrToString(from));
        return;
    }
    // -1 is no answer yet
    if (cls.numglobalservers == -1) {
        cls.numglobalservers = 0;
        cls.numGlobalServerAddresses = 0;
    }
    if (cls.nummplayerservers == -1) cls.nummplayerservers = 0;

    var list: [256]c.serverAddress_t = undefined;
    const servers = list[0..parseList(msg.data[0..cast(usize, msg.cursize)], &list)];

    const global = cls.masterNum == 0;
    const known: []c.serverInfo_t = if (global) &cls.globalServers else &cls.mplayerServers;
    const count = if (global) &cls.numglobalservers else &cls.nummplayerservers;
    var i: usize = 0;
    while (i < servers.len and count.* < known.len) : (i += 1) {
        initServer(&known[cast(usize, count.*)], servers[i]);
        count.* += 1;
    }
    var total = count.*;
    if (global) {
        // the rest as addresses only, to take the place of servers that
        // don't answer
        while (i < servers.len and cls.numGlobalServerAddresses < cls.globalServerAddresses.len) : (i += 1) {
            cls.globalServerAddresses[cast(usize, cls.numGlobalServerAddresses)] = servers[i];
            cls.numGlobalServerAddresses += 1;
        }
        total += cls.numGlobalServerAddresses;
    }
    Com_Printf("%d servers parsed (total %d)\n", cast(c_int, servers.len), total);
}

/// Each server is a backslash, four bytes of address and two of port;
/// after the last comes \EOT
fn parseList(data: []const u8, list: []c.serverAddress_t) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (n < list.len) {
        at = 1 + (std.mem.findScalarPos(u8, data, at, '\\') orelse break);
        if (data.len <= at + 6) break;
        const ip = data[at..][0..4].*;
        const port: u16 = @bitCast(data[at + 4 ..][0..2].*); // kept in the network's order
        at += 6;
        if (data[at] != '\\') break;
        list[n] = .{ .ip = ip, .port = port };
        Com_DPrintf("server: %d ip: %d.%d.%d.%d:%d\n", cast(c_int, n), @as(c_int, ip[0]), @as(c_int, ip[1]), @as(c_int, ip[2]), @as(c_int, ip[3]), @as(c_int, port));
        n += 1;
        if (std.mem.startsWith(u8, data[at + 1 ..], "EOT")) break;
    }
    return n;
}

/// Sends the request to the first master from `first` on that resolves
fn askMaster(first: usize) bool {
    for (c.cl_masters[first..], masters.adr[first..], first..) |cv, *adr, i| {
        if (cv == null or cv.*.string[0] == 0) continue;
        if (cv.*.modified != 0 or adr.type == 0) {
            cv.*.modified = c.qfalse;
            Com_Printf("Resolving %s\n", cv.*.string);
            if (c.NET_StringToAdr(cv.*.string, adr) == 0) {
                // cleared, so as not to ask the DNS for it again and again
                Com_Printf("Couldn't resolve address: %s\n", cv.*.string);
                c.Cvar_Set(cv.*.name, "");
                cv.*.modified = c.qfalse;
                continue;
            }
            adr.type = c.NA_IP;
            if (std.mem.findScalar(u8, std.mem.span(cstr(cv.*.string)), ':') == null) {
                adr.port = std.mem.nativeToBig(u16, c.PORT_MASTER);
            }
        }
        Com_Printf("%s resolved to %i.%i.%i.%i:%i\n", cv.*.string, @as(c_int, adr.ip[0]), @as(c_int, adr.ip[1]), @as(c_int, adr.ip[2]), @as(c_int, adr.ip[3]), @as(c_int, @as(i16, @bitCast(std.mem.bigToNative(u16, adr.port)))));
        masters.asked = cast(c_int, i);
        masters.askTime = c.cls.realtime;
        NET_OutOfBandPrint(c.NS_SERVER, adr.*, "%s", cstr(&masters.command));
        return true;
    }
    masters.asked = -1;
    return false;
}

/// CL_CheckMasters: once a frame; asks the next master if the one asked
/// has not answered
export fn CL_CheckMasters() void {
    if (masters.asked < 0) return;
    const waiting = if (c.cls.masterNum == 1) c.cls.nummplayerservers else c.cls.numglobalservers;
    if (waiting != -1 or c.cls.realtime -% masters.askTime < master_timeout) return;
    const asked: usize = cast(usize, masters.asked);
    Com_Printf("%s did not answer\n", c.cl_masters[asked].*.string);
    if (!askMaster(asked + 1)) Com_Printf("No master server answered\n");
}

/// globalservers <master# 0-1> <protocol> [keywords]
export fn CL_GlobalServers_f() void {
    const cls = &c.cls;
    if (c.Cmd_Argc() < 3) {
        Com_Printf("usage: globalservers <master# 0-1> <protocol> [keywords]\n");
        return;
    }
    cls.masterNum = c.atoi(c.Cmd_Argv(1));
    Com_Printf("Requesting servers from the master...\n");
    if (cls.masterNum == 1) {
        cls.nummplayerservers = -1; // no answer yet
        cls.pingUpdateSource = c.AS_MPLAYER;
    } else {
        cls.numglobalservers = -1;
        cls.pingUpdateSource = c.AS_GLOBAL;
    }
    const command = &masters.command;
    c.Com_sprintf(command, command.len, "getservers %s", c.Cmd_Argv(2));
    var i: c_int = 3;
    while (i < c.Cmd_Argc()) : (i += 1) {
        c.Q_strcat(command, command.len, " ");
        c.Q_strcat(command, command.len, c.Cmd_Argv(i));
    }
    if (c.Cvar_VariableValue("fs_restrict") != 0) c.Q_strcat(command, command.len, " demo");
    if (!askMaster(0)) Com_Printf("No master server to ask\n");
}

// ---- the servers' answers ------------------------------------------------------

fn setInfo(server: *c.serverInfo_t, info: ?[*:0]const u8, ping: c_int) void {
    if (info) |s| {
        server.clients = infoInt(s, "clients");
        server.bots = infoInt(s, "bots");
        infoString(&server.hostName, s, "hostname");
        infoString(&server.mapName, s, "mapname");
        server.maxClients = infoInt(s, "sv_maxclients");
        infoString(&server.game, s, "game");
        server.gameType = infoInt(s, "gametype");
        server.netType = infoInt(s, "nettype");
        server.minPing = infoInt(s, "minping");
        server.maxPing = infoInt(s, "maxping");
        server.punkbuster = infoInt(s, "punkbuster");
        server.auth = infoInt(s, "auth");
        server.password = infoInt(s, "password");
        infoString(&server.modversion, s, "modversion");
    }
    server.ping = ping;
}

fn infoInt(info: [*:0]const u8, key: [*:0]const u8) c_int {
    return c.atoi(c.Info_ValueForKey(info, key));
}

fn infoString(to: *[c.MAX_NAME_LENGTH]u8, info: [*:0]const u8, key: [*:0]const u8) void {
    c.Q_strncpyz(to, c.Info_ValueForKey(info, key), to.len);
}

/// What's known of the server at the address, in every list that has it
fn setInfoByAddress(from: c.netadr_t, info: ?[*:0]const u8, ping: c_int) void {
    const cls = &c.cls;
    for ([_][]c.serverInfo_t{ &cls.localServers, &cls.mplayerServers, &cls.globalServers, &cls.favoriteServers }) |list| {
        for (list) |*server| if (same(from, server.adr)) setInfo(server, info, ping);
    }
}

/// CL_ServerInfoPacket: an infoResponse, to a ping or to localservers
export fn CL_ServerInfoPacket(from: c.netadr_t, msg: *c.msg_t) void {
    const cls = &c.cls;
    const info = cstr(c.MSG_ReadString(msg));
    if (infoInt(info, "protocol") != c.PROTOCOL_VERSION) {
        Com_DPrintf("Different protocol info packet: %s\n", info);
        return;
    }
    for (&pings) |*ping| {
        if (ping.adr.port == 0 or ping.time != 0 or !same(from, ping.adr)) continue;
        ping.time = cls.realtime -% ping.start +% 1;
        Com_DPrintf("ping time %dms from %s\n", ping.time, c.NET_AdrToString(from));
        c.Q_strncpyz(&ping.info, info, ping.info.len);
        // the ui's netnames go by this number
        const udp = from.type == c.NA_BROADCAST or from.type == c.NA_IP;
        _ = c.Info_SetValueForKey(&ping.info, "nettype", if (udp) "1" else "0");
        setInfoByAddress(from, info, ping.time);
        return;
    }

    // not a ping's: a new one on the local network, if that's being scanned
    if (cls.pingUpdateSource != c.AS_LOCAL) return;
    const server, const n = for (&cls.localServers, 1..) |*server, n| {
        if (server.adr.port == 0) break .{ server, n };
        if (same(from, server.adr)) return;
    } else {
        Com_DPrintf("MAX_OTHER_SERVERS hit, dropping infoResponse\n");
        return;
    };
    cls.numlocalservers = cast(c_int, n);
    server.adr = from;
    unknown(server);
    server.netType = cast(c_int, from.type);
    server.punkbuster = 0;

    var text: [c.MAX_INFO_STRING]u8 = undefined;
    c.Q_strncpyz(&text, c.MSG_ReadString(msg), text.len);
    const len = std.mem.findScalar(u8, &text, 0).?;
    if (len == 0) return;
    if (text[len - 1] != '\n') c.Q_strcat(&text, text.len, "\n");
    Com_Printf("%s: %s", c.NET_AdrToString(from), cstr(&text));
}

/// localservers: asks on every port a server may have, twice, in case a
/// packet is lost
export fn CL_LocalServers_f() void {
    const cls = &c.cls;
    Com_Printf("Scanning for servers on the local network...\n");
    cls.numlocalservers = 0;
    cls.pingUpdateSource = c.AS_LOCAL;
    for (&cls.localServers) |*server| {
        const visible = server.visible;
        server.* = std.mem.zeroes(c.serverInfo_t);
        server.visible = visible;
    }
    var to = std.mem.zeroes(c.netadr_t);
    to.type = c.NA_BROADCAST;
    // the xxx is a challenge the server sends back; nothing here needs it
    const message = "\xff\xff\xff\xffgetinfo xxx";
    for (0..2) |_| {
        for (0..c.NUM_SERVER_PORTS) |i| {
            to.port = std.mem.nativeToBig(u16, cast(u16, c.PORT_SERVER + i));
            c.NET_SendPacket(c.NS_CLIENT, message.len, message, to);
        }
    }
}

// ---- a server's status -----------------------------------------------------------

/// The slot for that address: its own, one that's done with, or the oldest
fn statusSlot(adr: c.netadr_t) *ServerStatus {
    for (&statuses) |*s| if (same(adr, s.address)) return s;
    for (&statuses) |*s| if (s.retrieved != 0) return s;
    var oldest = &statuses[0];
    for (&statuses) |*s| if (s.startTime < oldest.startTime) {
        oldest = s;
    };
    return oldest;
}

fn askStatus(s: *ServerStatus, to: c.netadr_t) void {
    s.print = c.qfalse;
    s.pending = c.qtrue;
    s.retrieved = c.qfalse;
    s.time = 0;
    s.startTime = c.Com_Milliseconds();
    NET_OutOfBandPrint(c.NS_CLIENT, to, "getstatus");
}

/// CL_ServerStatus: for the menus, called until it returns true with the
/// status.  Without an address it forgets all requests, without room for
/// the status that one.
export fn CL_ServerStatus(serverAddress: ?[*:0]const u8, serverStatusString: ?[*]u8, maxLen: c_int) c_int {
    const address = serverAddress orelse {
        for (&statuses) |*s| {
            s.address.port = 0;
            s.retrieved = c.qtrue;
        }
        return c.qfalse;
    };
    var to: c.netadr_t = undefined;
    if (c.NET_StringToAdr(address, &to) == 0) return c.qfalse;
    const s = statusSlot(to);
    const out = serverStatusString orelse {
        s.retrieved = c.qtrue;
        return c.qfalse;
    };
    if (same(to, s.address)) {
        if (s.pending == 0) {
            c.Q_strncpyz(out, &s.string, maxLen);
            s.retrieved = c.qtrue;
            s.startTime = 0;
            return c.qtrue;
        }
        // asked again every so often
        if (s.startTime < c.Com_Milliseconds() -% cl_serverStatusResendTime.integer) askStatus(s, to);
    } else if (s.retrieved != 0) {
        s.address = to;
        askStatus(s, to);
    }
    return c.qfalse;
}

/// Appends to a status, cut at its end
fn append(s: *ServerStatus, comptime fmt: [*:0]const u8, args: anytype) void {
    const len = std.mem.findScalar(u8, &s.string, 0).?;
    @call(.auto, c.Com_sprintf, .{ @as([*c]u8, s.string[len..].ptr), cast(c_int, s.string.len - len), fmt } ++ args);
}

/// CL_ServerStatusResponse: the cvars on a line, then one for each player
export fn CL_ServerStatusResponse(from: c.netadr_t, msg: *c.msg_t) void {
    const s = for (&statuses) |*s| {
        if (same(from, s.address)) break s;
    } else return; // not asked

    const cvars = cstr(c.MSG_ReadStringLine(msg));
    c.Com_sprintf(&s.string, s.string.len, "%s", cvars);
    if (s.print != 0) {
        Com_Printf("Server settings:\n");
        printCvars(std.mem.span(cvars));
    }
    append(s, "\\", .{});
    if (s.print != 0) {
        Com_Printf("\nPlayers:\n");
        Com_Printf("num: score: ping: name:\n");
    }
    var i: c_int = 0;
    while (true) : (i += 1) {
        const line = cstr(c.MSG_ReadStringLine(msg));
        if (line[0] == 0) break;
        append(s, "\\%s", .{line});
        if (s.print != 0) printPlayer(i, line);
    }
    append(s, "\\", .{});
    s.time = c.Com_Milliseconds();
    s.address = from;
    s.pending = c.qfalse;
    if (s.print != 0) s.retrieved = c.qtrue;
}

/// \name\value\name\value...
fn printCvars(line: []const u8) void {
    var at: usize = 0;
    while (at < line.len) {
        for ([_][*:0]const u8{ "%-24s", "%s\n" }) |fmt| {
            if (at == line.len) break;
            if (line[at] == '\\') at += 1;
            // an empty one takes the backslash after it along
            const end = if (at == line.len) at else std.mem.findScalarPos(u8, line, at + 1, '\\') orelse line.len;
            var word: [c.MAX_INFO_STRING]u8 = undefined;
            const n = end - at; // a line is shorter than that
            @memcpy(word[0..n], line[at..end]);
            word[n] = 0;
            Com_Printf(fmt, cstr(&word));
            at = end;
        }
    }
}

/// score ping "name"
fn printPlayer(i: c_int, line: [*:0]const u8) void {
    var score: c_int = 0;
    var ping: c_int = 0;
    var end: [*c]u8 = undefined;
    const first = c.strtol(line, &end, 10);
    if (end != @as([*c]const u8, line)) {
        score = @truncate(first);
        const after: [*c]const u8 = end;
        const second = c.strtol(after, &end, 10);
        if (end != after) ping = @truncate(second);
    }
    const text = std.mem.span(line);
    const name: [*:0]const u8 = blk: {
        const a = std.mem.findScalar(u8, text, ' ') orelse break :blk "unknown";
        const b = std.mem.findScalarPos(u8, text, a + 1, ' ') orelse break :blk "unknown";
        break :blk line + b + 1;
    };
    Com_Printf("%-2d   %-3d    %-3d   %s\n", i, score, ping, name);
}

/// serverstatus [<server>]: printed when it arrives
export fn CL_ServerStatus_f() void {
    const server = if (c.Cmd_Argc() == 2) c.Cmd_Argv(1) else blk: {
        if (c.cls.state != c.CA_ACTIVE or c.clc.demoplaying != 0) {
            Com_Printf("You are not connected to a server\n");
            Com_Printf("Usage: serverstatus [<server>]\n");
            return;
        }
        break :blk @as([*c]u8, &c.cls.servername);
    };
    var to = std.mem.zeroes(c.netadr_t);
    if (c.NET_StringToAdr(server, &to) == 0) return;
    NET_OutOfBandPrint(c.NS_CLIENT, to, "getstatus");
    const s = statusSlot(to);
    s.address = to;
    s.print = c.qtrue;
    s.pending = c.qtrue;
}

// ---- pings -----------------------------------------------------------------------

fn pingAt(n: c_int) ?*c.ping_t {
    if (n < 0 or max_pings <= n) return null;
    const ping = &pings[cast(usize, n)];
    return if (ping.adr.port == 0) null else ping;
}

/// CL_GetPing: a ping's address and time, 0 while it's waited for
export fn CL_GetPing(n: c_int, buf: [*]u8, buflen: c_int, pingtime: *c_int) void {
    const ping = pingAt(n) orelse {
        buf[0] = 0;
        pingtime.* = 0;
        return;
    };
    c.Q_strncpyz(buf, c.NET_AdrToString(ping.adr), buflen);
    pingtime.* = pingTime(ping);
}

/// The ping's time, or how long it has been waited for once that's too
/// long, or else 0; and its server gets what's known
fn pingTime(ping: *const c.ping_t) c_int {
    var time = ping.time;
    if (time == 0) {
        time = c.cls.realtime -% ping.start;
        if (time < @max(100, c.Cvar_VariableIntegerValue("cl_maxPing"))) time = 0;
    }
    setInfoByAddress(ping.adr, cstr(&ping.info), ping.time);
    return time;
}

/// CL_GetPingInfo: what the pinged server said
export fn CL_GetPingInfo(n: c_int, buf: [*]u8, buflen: c_int) void {
    const ping = pingAt(n) orelse {
        if (buflen != 0) buf[0] = 0;
        return;
    };
    c.Q_strncpyz(buf, &ping.info, buflen);
}

/// CL_ClearPing
export fn CL_ClearPing(n: c_int) void {
    if (pingAt(n)) |ping| ping.adr.port = 0;
}

/// CL_GetPingQueueCount: the slots in use
export fn CL_GetPingQueueCount() c_int {
    var count: c_int = 0;
    for (&pings) |*ping| count += @intFromBool(ping.adr.port != 0);
    return count;
}

/// A slot that's free, lost or long, or else the oldest
fn freePing() *c.ping_t {
    for (&pings) |*ping| {
        if (ping.adr.port != 0) {
            if (ping.time == 0) {
                if (c.cls.realtime -% ping.start < 500) continue; // waited for
            } else if (ping.time < 500) continue; // not looked at yet
        }
        ping.adr.port = 0;
        return ping;
    }
    var best = &pings[0];
    for (&pings) |*ping| {
        if (c.cls.realtime -% best.start < c.cls.realtime -% ping.start) best = ping;
    }
    return best;
}

/// ping <server>
export fn CL_Ping_f() void {
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: ping <server>\n");
        return;
    }
    var to = std.mem.zeroes(c.netadr_t);
    if (c.NET_StringToAdr(c.Cmd_Argv(1), &to) == 0) return;
    const ping = freePing();
    ping.adr = to;
    ping.start = c.cls.realtime;
    ping.time = 0;
    setInfoByAddress(to, null, 0);
    NET_OutOfBandPrint(c.NS_CLIENT, to, "getinfo xxx");
}

/// CL_UpdateVisiblePings_f: pings the servers the menu shows and doesn't
/// know yet, as many at a time as there are slots; true while there's more
/// to come
export fn CL_UpdateVisiblePings_f(source: c_int) c.qboolean {
    const cls = &c.cls;
    const servers: [*]c.serverInfo_t, const count = switch (source) {
        c.AS_LOCAL => .{ &cls.localServers, cls.numlocalservers },
        c.AS_MPLAYER => .{ &cls.mplayerServers, cls.nummplayerservers },
        c.AS_GLOBAL => .{ &cls.globalServers, cls.numglobalservers },
        c.AS_FAVORITES => .{ &cls.favoriteServers, cls.numfavoriteservers },
        else => return c.qfalse,
    };
    cls.pingUpdateSource = source;
    var status = false;
    var slots = CL_GetPingQueueCount();
    if (slots < max_pings) for (servers[0..cast(usize, @max(0, count))]) |*server| {
        if (server.visible == 0) continue;
        if (server.ping == -1) {
            if (max_pings <= slots) break;
            const pinged = for (&pings) |*ping| {
                if (ping.adr.port != 0 and same(ping.adr, server.adr)) break true;
            } else false;
            if (pinged) continue;
            status = true;
            const ping = for (&pings) |*ping| {
                if (ping.adr.port == 0) break ping;
            } else unreachable; // slots counts them
            ping.adr = server.adr;
            ping.start = cls.realtime;
            ping.time = 0;
            NET_OutOfBandPrint(c.NS_CLIENT, ping.adr, "getinfo xxx");
            slots += 1;
        } else if (server.ping == 0 and source == c.AS_GLOBAL and 0 < cls.numGlobalServerAddresses) {
            // it didn't answer, or too late: one of those that didn't fit
            // the list takes its place
            cls.numGlobalServerAddresses -= 1;
            initServer(server, cls.globalServerAddresses[cast(usize, cls.numGlobalServerAddresses)]);
        }
    };
    if (slots != 0) status = true;
    for (&pings) |*ping| {
        if (ping.adr.port == 0) continue;
        if (pingTime(ping) != 0) {
            ping.adr.port = 0;
            status = true;
        }
    }
    return @intFromBool(status);
}

// ---- the rest ----------------------------------------------------------------------

/// showip
export fn CL_ShowIP_f() void {
    c.Sys_ShowIP();
}

/// CL_CDKeyValidate: 16 of certain letters and digits; with a checksum,
/// that it's theirs
export fn CL_CDKeyValidate(key: [*:0]const u8, checksum: ?[*:0]const u8) c.qboolean {
    const k = std.mem.span(key);
    if (k.len != c.CDKEY_LEN) return c.qfalse;
    var sum: u8 = 0;
    for (k) |byte| {
        const ch = std.ascii.toUpper(byte);
        if (std.mem.findScalar(u8, "237ABCDGHJLPRSTW", ch) == null) return c.qfalse;
        sum +%= ch;
    }
    const want = std.mem.span(checksum orelse return c.qtrue);
    var hex: [2]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x:0>2}", .{sum}) catch unreachable;
    return @intFromBool(std.ascii.eqlIgnoreCase(&hex, want));
}
