//! The network's sockets, in Zig (port of code/qcommon/net_ip.c): one UDP
//! socket for all packets, which can go through a SOCKS5 server, the local
//! addresses, and a dedicated server's sleep until a packet comes.
//!
//! The same as the C, which src/qcommon/net_ip_test.zig compares against (but
//! for macOS, where the local addresses come from getifaddrs), with these bugs
//! fixed the same way:
//!  - Through a SOCKS server nothing could be received: the relay's header
//!    stayed in front of each packet.  On BSDs, macOS among them, the relay's
//!    packets weren't even known as its.
//!  - The user name and password for it went past a buffer on the stack when
//!    long, and large packets past one behind the program's data; that a
//!    password can be given was sent as a byte never set; short answers were
//!    read past their end, and ones that came in parts refused.
//!  - Without SOCKS again, packets still went to its closed relay.
//!  - A dedicated server without a map didn't read its console on Linux until
//!    a packet came, and on Windows never slept.
//!  - Socket 0, which a program started without a stdin gets, was taken for
//!    none.  Sockets were left open when something failed.
//!  - With a net_ip that can't be found the server listened on all addresses
//!    and didn't say so (now it does).
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn va(format: [*:0]const u8, ...) [*:0]u8;
extern var com_dedicated: *c.cvar_t; // src/qcommon/common.zig
extern fn NetSim_MsUntilNext() c_int; // src/net/netsim.zig

// ---- the system's ----------------------------------------------------------

const windows = builtin.os.tag == .windows;
const darwin = builtin.os.tag.isDarwin();
const ws2 = std.os.windows.ws2_32;

const Socket = if (windows) usize else c_int;
const no_socket: Socket = if (windows) std.math.maxInt(usize) else -1;
const Address = std.c.sockaddr.in;
const Length = c_int; // socklen_t is as long
const Host = extern struct {
    name: [*:0]const u8,
    aliases: [*:null]const ?[*:0]const u8,
    addrtype: if (windows) c_short else c_int,
    length: if (windows) c_short else c_int,
    addr_list: [*:null]const ?*const [4]u8,
};
const Timeval = if (windows) extern struct { sec: c_long, usec: c_long } else std.c.timeval;
/// select's: an array of sockets on Windows, else a bit for each
const Set = if (windows) extern struct { n: c_uint, sockets: [64]usize } else [1024 / @bitSizeOf(usize)]usize;
const Interface = extern struct {
    next: ?*Interface,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*const std.c.sockaddr,
    netmask: ?*const std.c.sockaddr,
    dstaddr: ?*const std.c.sockaddr,
    data: ?*const anyopaque,
};

const AF_INET = 2;
const SOCK_STREAM = 1;
const SOCK_DGRAM = 2;
const IPPROTO_TCP = 6;
const IPPROTO_UDP = 17;
const FIONBIO = if (builtin.os.tag == .linux) std.os.linux.T.FIONBIO else 0x8004667e;

/// The test has a network of its own
fn sys(comptime name: []const u8, comptime T: type) *const T {
    return @extern(*const T, .{ .name = if (builtin.is_test) "sim_" ++ name else name });
}
const socket = sys("socket", fn (c_int, c_int, c_int) callconv(.c) Socket);
const closesocket = sys(if (windows) "closesocket" else "close", fn (Socket) callconv(.c) c_int);
const setsockopt = sys("setsockopt", fn (Socket, c_int, c_int, *const anyopaque, Length) callconv(.c) c_int);
const bind = sys("bind", fn (Socket, *const Address, Length) callconv(.c) c_int);
const connect = sys("connect", fn (Socket, *const Address, Length) callconv(.c) c_int);
const Size = if (windows) c_int else usize;
const Result = if (windows) c_int else isize;
const send = sys("send", fn (Socket, [*]const u8, Size, c_int) callconv(.c) Result);
const recv = sys("recv", fn (Socket, [*]u8, Size, c_int) callconv(.c) Result);
const sendto = sys("sendto", fn (Socket, ?[*]const u8, Size, c_int, *const Address, Length) callconv(.c) Result);
const recvfrom = sys("recvfrom", fn (Socket, [*c]u8, Size, c_int, *Address, *Length) callconv(.c) Result);
const select = sys("select", fn (c_int, ?*Set, ?*Set, ?*Set, *const Timeval) callconv(.c) c_int);
const gethostbyname = sys("gethostbyname", fn ([*c]const u8) callconv(.c) ?*const Host);
const gethostname = sys("gethostname", fn ([*]u8, Size) callconv(.c) c_int);
extern fn inet_addr(s: [*c]const u8) u32;

// Windows only
extern fn WSAStartup(version: c_ushort, data: *align(8) [512]u8) c_int;
extern fn WSACleanup() c_int;
extern fn WSAGetLastError() c_int;
extern fn Sleep(ms: c_ulong) void;
extern fn ioctlsocket(s: usize, cmd: c_long, arg: *c_ulong) c_int;
// the others'
extern fn strerror(err: c_int) [*:0]const u8;
extern fn getifaddrs(list: *?*Interface) c_int;
extern fn freeifaddrs(list: ?*Interface) void;

fn nonblocking(s: Socket) bool {
    if (windows) {
        var on: c_ulong = 1;
        return ioctlsocket(s, @bitCast(@as(c_ulong, FIONBIO)), &on) == 0;
    }
    var on: c_int = 1;
    return sys("ioctl", fn (c_int, c_ulong, ...) callconv(.c) c_int)(s, FIONBIO, &on) == 0;
}

fn lastError() c_int {
    return if (windows) WSAGetLastError() else std.c._errno().*;
}

/// One of the system's error numbers
fn code(comptime e: std.c.E, comptime winsock: c_int) c_int {
    return if (windows) winsock else @backingInt(e);
}

const winsock_errors = [_]struct { c_int, [*:0]const u8 }{
    .{ 10004, "WSAEINTR" },           .{ 10009, "WSAEBADF" },           .{ 10013, "WSAEACCES" },
    .{ 10014, "WSAEFAULT" },          .{ 10022, "WSAEINVAL" },          .{ 10024, "WSAEMFILE" },
    .{ 10035, "WSAEWOULDBLOCK" },     .{ 10036, "WSAEINPROGRESS" },     .{ 10037, "WSAEALREADY" },
    .{ 10038, "WSAENOTSOCK" },        .{ 10039, "WSAEDESTADDRREQ" },    .{ 10040, "WSAEMSGSIZE" },
    .{ 10041, "WSAEPROTOTYPE" },      .{ 10042, "WSAENOPROTOOPT" },     .{ 10043, "WSAEPROTONOSUPPORT" },
    .{ 10044, "WSAESOCKTNOSUPPORT" }, .{ 10045, "WSAEOPNOTSUPP" },      .{ 10046, "WSAEPFNOSUPPORT" },
    .{ 10047, "WSAEAFNOSUPPORT" },    .{ 10048, "WSAEADDRINUSE" },      .{ 10049, "WSAEADDRNOTAVAIL" },
    .{ 10050, "WSAENETDOWN" },        .{ 10051, "WSAENETUNREACH" },     .{ 10052, "WSAENETRESET" },
    .{ 10053, "WSAECONNABORTED" },    .{ 10054, "WSAECONNRESET" },      .{ 10055, "WSAENOBUFS" },
    .{ 10056, "WSAEISCONN" },         .{ 10057, "WSAENOTCONN" },        .{ 10058, "WSAESHUTDOWN" },
    .{ 10059, "WSAETOOMANYREFS" },    .{ 10060, "WSAETIMEDOUT" },       .{ 10061, "WSAECONNREFUSED" },
    .{ 10062, "WSAELOOP" },           .{ 10063, "WSAENAMETOOLONG" },    .{ 10064, "WSAEHOSTDOWN" },
    .{ 10091, "WSASYSNOTREADY" },     .{ 10092, "WSAVERNOTSUPPORTED" }, .{ 10093, "WSANOTINITIALISED" },
    .{ 10101, "WSAEDISCON" },         .{ 11001, "WSAHOST_NOT_FOUND" },  .{ 11002, "WSATRY_AGAIN" },
    .{ 11003, "WSANO_RECOVERY" },     .{ 11004, "WSANO_DATA" },
};

fn errorString() [*:0]const u8 {
    const err = lastError();
    if (!windows) return strerror(err);
    for (winsock_errors) |e| {
        if (e[0] == err) return e[1];
    }
    return "NO ERROR";
}

// ---- state -----------------------------------------------------------------

var enabled = false; // networking is
var ip_socket = no_socket;

/// The connection to the SOCKS server, which is open while the relay is used
var socks_socket = no_socket;
var using_socks = false;
var relay: Address = undefined;
var socks_buffer: [65536]u8 = undefined;
/// In front of each packet to and from the relay: 0 0, the fragment (0), 1
/// for IPv4, address and port
const socks_header = 10;

const max_ips = 16;
var num_ips: usize = 0;
var local_ips: [max_ips][4]u8 = undefined;

// ---- addresses -------------------------------------------------------------

/// What is set is what the C sets (the rest is for BSDs' length)
fn address(ip: [4]u8, port: u16) Address {
    return .{ .port = port, .addr = @bitCast(ip) };
}

/// Port 0.  Null if the name isn't found.
fn lookup(s: [*c]const u8) ?Address {
    if ('0' <= s[0] and s[0] <= '9') return address(@bitCast(inet_addr(s)), 0);
    const host = gethostbyname(s) orelse return null;
    return address(host.addr_list[0].?.*, 0);
}

export fn Sys_StringToAdr(s: [*c]const u8, a: *c.netadr_t) c.qboolean {
    const adr = lookup(s) orelse return c.qfalse;
    fromAddress(adr, a);
    return c.qtrue;
}

fn fromAddress(adr: Address, a: *c.netadr_t) void {
    if (adr.family != AF_INET) return;
    a.type = c.NA_IP;
    a.ip = @bitCast(adr.addr);
    a.port = adr.port;
}

/// Players from there can have any rate.  By the old classes of networks, as
/// masks aren't known.
export fn Sys_IsLANAddress(adr: c.netadr_t) c.qboolean {
    if (adr.type == c.NA_LOOPBACK) return c.qtrue;
    if (adr.type != c.NA_IP) return c.qfalse;
    const ip = adr.ip;
    // RFC 1918's, and this machine
    if (ip[0] == 10 or (ip[0] == 172 and ip[1] & 0xf0 == 16) or (ip[0] == 192 and ip[1] == 168)) return c.qtrue;
    if (std.mem.eql(u8, &ip, &.{ 127, 0, 0, 1 })) return c.qtrue;
    const net: usize = if (ip[0] < 0x80) 1 else if (ip[0] < 0xc0) 2 else 3;
    for (local_ips[0..num_ips]) |local| {
        if (std.mem.eql(u8, ip[0..net], local[0..net])) return c.qtrue;
    }
    return c.qfalse;
}

fn printIp(ip: [4]u8) void {
    Com_Printf("IP: %i.%i.%i.%i\n", @as(c_int, ip[0]), @as(c_int, ip[1]), @as(c_int, ip[2]), @as(c_int, ip[3]));
}

export fn Sys_ShowIP() void {
    for (local_ips[0..num_ips]) |ip| printIp(ip);
}

/// Finds this machine's addresses, by its name
fn findLocalIps() void {
    if (darwin) return findInterfaces();
    var name: [256]u8 = undefined;
    if (gethostname(&name, name.len) != 0) return;
    const host = gethostbyname(&name) orelse return;
    Com_Printf("Hostname: %s\n", host.name);
    for (std.mem.span(host.aliases)) |alias| Com_Printf("Alias: %s\n", alias.?);
    if (host.addrtype != AF_INET) return;
    num_ips = 0;
    for (std.mem.span(host.addr_list)) |ip| {
        if (num_ips == max_ips) break;
        addLocalIp(ip.?.*);
        printIp(ip.?.*);
    }
}

fn addLocalIp(ip: [4]u8) void {
    local_ips[num_ips] = ip;
    num_ips += 1;
}

/// Macs are often called localhost, so by their interfaces
fn findInterfaces() void {
    num_ips = 0;
    var list: ?*Interface = null;
    if (getifaddrs(&list) != 0) {
        Com_Printf("NET_GetLocalAddress: Unable to get list of network interfaces, errno = %d\n", lastError());
        return;
    }
    defer freeifaddrs(list);
    var at = list;
    while (at) |i| : (at = i.next) {
        const adr = i.addr orelse continue;
        const loopback = 8;
        if (adr.family != AF_INET or i.flags & loopback != 0 or num_ips == max_ips) continue;
        const ip: [4]u8 = @bitCast(@as(*align(1) const Address, @ptrCast(adr)).addr);
        addLocalIp(ip);
        Com_Printf("IP: %i.%i.%i.%i (%s)\n", @as(c_int, ip[0]), @as(c_int, ip[1]), @as(c_int, ip[2]), @as(c_int, ip[3]), i.name);
    }
}

// ---- packets ---------------------------------------------------------------

/// Told each time that there is none left (src/client/graph.zig)
export var net_when_empty: ?*const fn () callconv(.c) void = null;

/// The next packet, if there is one
export fn Sys_GetPacket(from: *c.netadr_t, msg: *c.msg_t) c.qboolean {
    if (ip_socket == no_socket) return c.qfalse;
    var adr: Address = undefined;
    var adr_len: Length = @sizeOf(Address);
    const ret = recvfrom(ip_socket, msg.data, @intCast(msg.maxsize), 0, &adr, &adr_len);
    if (ret == -1) {
        const err = lastError();
        if (net_when_empty) |tell| tell();
        // the last one sent may have reset it
        if (err != code(.AGAIN, 10035) and err != code(.CONNRESET, 10054)) Com_Printf("NET_GetPacket: %s\n", errorString());
        return c.qfalse;
    }

    const all = msg.data[0..@intCast(ret)];
    var data = all;
    if (using_socks and adr.family == AF_INET and adr.addr == relay.addr and adr.port == relay.port) {
        if (all.len < socks_header or !std.mem.eql(u8, all[0..4], &.{ 0, 0, 0, 1 })) return c.qfalse;
        from.type = c.NA_IP;
        from.ip = all[4..8].*;
        from.port = @bitCast(all[8..10].*);
        data = all[socks_header..];
    } else fromAddress(adr, from);

    // what was longer has been cut off
    if (ret == msg.maxsize) {
        Com_Printf("Oversize packet from %s\n", c.NET_AdrToString(from.*));
        return c.qfalse;
    }
    @memmove(all[0..data.len], data);
    msg.readcount = 0;
    msg.cursize = cast(c_int, data.len);
    return c.qtrue;
}

export fn Sys_SendPacket(length: c_int, data: ?*const anyopaque, to: c.netadr_t) void {
    if (to.type != c.NA_BROADCAST and to.type != c.NA_IP) Com_Error(c.ERR_FATAL, "Sys_SendPacket: bad address type");
    if (ip_socket == no_socket) return;
    const bytes: ?[*]const u8 = @ptrCast(data);
    const broadcast = to.type == c.NA_BROADCAST;
    const adr = address(if (broadcast) @splat(255) else to.ip, to.port);

    const ret = if (using_socks and !broadcast) relayed: {
        if (length < 0 or socks_buffer.len - socks_header < length) {
            Com_Printf("NET_SendPacket: %i bytes are too many\n", length);
            return;
        }
        const n: usize = cast(usize, length);
        socks_buffer[0..4].* = .{ 0, 0, 0, 1 };
        socks_buffer[4..8].* = to.ip;
        socks_buffer[8..10].* = @bitCast(to.port);
        @memcpy(socks_buffer[socks_header..][0..n], bytes.?[0..n]);
        break :relayed sendto(ip_socket, &socks_buffer, @intCast(n + socks_header), 0, &relay, @sizeOf(Address));
    } else sendto(ip_socket, bytes, if (windows) length else @bitCast(@as(isize, length)), 0, &adr, @sizeOf(Address));

    if (ret == -1) {
        const err = lastError();
        if (err == code(.AGAIN, 10035)) return;
        // some links have no broadcasts
        if (err == code(.ADDRNOTAVAIL, 10049) and broadcast) return;
        Com_Printf("NET_SendPacket: %s\n", errorString());
    }
}

// ---- opening ---------------------------------------------------------------

fn portOf(port: c_int) u16 {
    return std.mem.nativeToBig(u16, @truncate(@as(c_uint, @bitCast(port))));
}

/// A UDP socket on one of this machine's addresses, or on all
fn openSocket(interface: [*c]const u8, port: c_int) Socket {
    Com_Printf("Opening IP socket: %s:%i\n", interface, port);
    const s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == no_socket) {
        if (lastError() != code(.AFNOSUPPORT, 10047)) Com_Printf("WARNING: UDP_OpenSocket: socket: %s\n", errorString());
        return no_socket;
    }
    if (!nonblocking(s)) return failed(s, "ioctl FIONBIO");
    const on: c_int = 1;
    const SO = if (windows) ws2.SO else std.c.SO;
    const SOL = if (windows) ws2.SOL else std.c.SOL;
    if (setsockopt(s, SOL.SOCKET, SO.BROADCAST, &on, @sizeOf(c_int)) != 0) return failed(s, "setsockopt SO_BROADCAST");

    const any = address(@splat(0), 0);
    var adr = if (interface[0] == 0 or c.Q_stricmp(interface, "localhost") == 0) any else lookup(interface) orelse adr: {
        Com_Printf("WARNING: couldn't find %s: listening on all addresses\n", interface);
        break :adr any;
    };
    adr.port = if (port == c.PORT_ANY) 0 else portOf(port);
    if (bind(s, &adr, @sizeOf(Address)) != 0) return failed(s, "bind");
    return s;
}

fn failed(s: Socket, what: [*:0]const u8) Socket {
    Com_Printf("WARNING: UDP_OpenSocket: %s: %s\n", what, errorString());
    _ = closesocket(s);
    return no_socket;
}

/// Up to as many bytes as buf has, which can come in parts.  Null if there
/// was an error.
fn socksRecv(buf: []u8) ?usize {
    var got: usize = 0;
    while (got < buf.len) {
        const n = recv(socks_socket, buf.ptr + got, @intCast(buf.len - got), 0);
        if (n == 0) break;
        if (n == -1) {
            Com_Printf("NET_OpenSocks: recv: %s\n", errorString());
            return null;
        }
        got += @intCast(n);
    }
    return got;
}

fn socksSend(buf: []const u8) bool {
    if (send(socks_socket, buf.ptr, @intCast(buf.len), 0) != -1) return true;
    Com_Printf("NET_OpenSocks: send: %s\n", errorString());
    return false;
}

/// Connects to the SOCKS server and asks for a relay for port (RFC 1928,
/// 1929)
fn socksHandshake(port: c_int) bool {
    const user = std.mem.span(@as([*:0]const u8, @ptrCast(net_socksUsername.*.string)));
    const password = std.mem.span(@as([*:0]const u8, @ptrCast(net_socksPassword.*.string)));
    // the lengths are sent as a byte
    if (255 < user.len or 255 < password.len) {
        Com_Printf("WARNING: NET_OpenSocks: the user name or password is too long\n");
        return false;
    }
    const host = gethostbyname(net_socksServer.*.string) orelse {
        Com_Printf("WARNING: NET_OpenSocks: couldn't find %s\n", net_socksServer.*.string);
        return false;
    };
    if (host.addrtype != AF_INET) {
        Com_Printf("WARNING: NET_OpenSocks: gethostbyname: address type was not AF_INET\n");
        return false;
    }
    const adr = address(host.addr_list[0].?.*, portOf(net_socksPort.*.integer));
    if (connect(socks_socket, &adr, @sizeOf(Address)) != 0) {
        Com_Printf("NET_OpenSocks: connect: %s\n", errorString());
        return false;
    }

    // the ways to authenticate: none (0), and if there is one a user name (2)
    if (!socksSend(if (user.len != 0 or password.len != 0) &.{ 5, 2, 0, 2 } else &.{ 5, 1, 0 })) return false;
    var buf: [6]u8 = undefined;
    var n = socksRecv(buf[0..2]) orelse return false;
    if (n != 2 or buf[0] != 5) return badResponse();
    switch (buf[1]) {
        0 => {},
        2 => {
            var request: [3 + 255 + 255]u8 = undefined;
            request[0] = 1; // the version of this part
            request[1] = cast(u8, user.len);
            @memcpy(request[2..][0..user.len], user);
            request[2 + user.len] = cast(u8, password.len);
            @memcpy(request[3 + user.len ..][0..password.len], password);
            if (!socksSend(request[0 .. 3 + user.len + password.len])) return false;
            n = socksRecv(buf[0..2]) orelse return false;
            if (n != 2 or buf[0] != 1) return badResponse();
            if (buf[1] != 0) {
                Com_Printf("NET_OpenSocks: authentication failed\n");
                return false;
            }
        },
        else => {
            Com_Printf("NET_OpenSocks: request denied\n");
            return false;
        },
    }

    // UDP associate (3), from any IPv4 address (1) and our port
    const from: [2]u8 = @bitCast(portOf(port));
    if (!socksSend(&.{ 5, 3, 0, 1, 0, 0, 0, 0, from[0], from[1] })) return false;
    n = socksRecv(buf[0..4]) orelse return false;
    if (n < 4 or buf[0] != 5) return badResponse();
    if (buf[1] != 0) {
        Com_Printf("NET_OpenSocks: request denied: %i\n", @as(c_int, buf[1]));
        return false;
    }
    if (buf[3] != 1) {
        Com_Printf("NET_OpenSocks: relay address is not IPV4: %i\n", @as(c_int, buf[3]));
        return false;
    }
    n = socksRecv(&buf) orelse return false;
    if (n < 6) return badResponse();
    relay = address(buf[0..4].*, @bitCast(buf[4..6].*));
    return true;
}

fn badResponse() bool {
    Com_Printf("NET_OpenSocks: bad response\n");
    return false;
}

fn openSocks(port: c_int) void {
    using_socks = false;
    Com_Printf("Opening connection to SOCKS server.\n");
    socks_socket = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (socks_socket == no_socket) {
        Com_Printf("WARNING: NET_OpenSocks: socket: %s\n", errorString());
        return;
    }
    using_socks = socksHandshake(port);
    if (!using_socks) close(&socks_socket);
}

fn close(s: *Socket) void {
    if (s.* != no_socket) _ = closesocket(s.*);
    s.* = no_socket;
}

fn open() void {
    const ip = c.Cvar_Get("net_ip", "localhost", c.CVAR_LATCH);
    const port = c.Cvar_Get("net_port", va("%i", @as(c_int, c.PORT_SERVER)), c.CVAR_LATCH).*.integer;
    // the next free port, so several servers can be started
    for (0..10) |i| {
        const p = port +% cast(c_int, i);
        ip_socket = openSocket(ip.*.string, p);
        if (ip_socket == no_socket) continue;
        c.Cvar_SetValue("net_port", cast(f32, p));
        if (net_socksEnabled.*.integer != 0) openSocks(p);
        findLocalIps();
        return;
    }
    Com_Printf("WARNING: Couldn't allocate IP port\n");
}

// ---- starting and stopping -------------------------------------------------

var net_noudp: [*c]c.cvar_t = null;
var net_socksEnabled: [*c]c.cvar_t = null;
var net_socksServer: [*c]c.cvar_t = null;
var net_socksPort: [*c]c.cvar_t = null;
var net_socksUsername: [*c]c.cvar_t = null;
var net_socksPassword: [*c]c.cvar_t = null;

/// Takes what was set since the last time.  True if something was.
fn getCvars() bool {
    var modified = false;
    for ([_]struct { *[*c]c.cvar_t, [*:0]const u8, [*:0]const u8 }{
        .{ &net_noudp, "net_noudp", "0" },
        .{ &net_socksEnabled, "net_socksEnabled", "0" },
        .{ &net_socksServer, "net_socksServer", "" },
        .{ &net_socksPort, "net_socksPort", "1080" },
        .{ &net_socksUsername, "net_socksUsername", "" },
        .{ &net_socksPassword, "net_socksPassword", "" },
    }) |cvar| {
        if (cvar[0].* != null and cvar[0].*.*.modified != 0) modified = true;
        cvar[0].* = c.Cvar_Get(cvar[1], cvar[2], c.CVAR_LATCH | c.CVAR_ARCHIVE);
    }
    return modified;
}

/// Opens or closes the sockets, or both if a cvar was changed
export fn NET_Config(enable: c.qboolean) void {
    const modified = getCvars();
    const noudp = net_noudp.*.integer != 0;
    const on = enable != 0 and !noudp;
    if (on == enabled and !modified) return;
    const stop = enabled;
    enabled = on;
    if (stop) {
        close(&ip_socket);
        close(&socks_socket);
        using_socks = false;
    }
    if (on) open();
}

export fn NET_Init() void {
    if (windows) {
        var data: [512]u8 align(8) = undefined; // a WSADATA, which has 408
        const r = WSAStartup(0x0101, &data);
        if (r != 0) {
            Com_Printf("WARNING: Winsock initialization failed, returned %d\n", r);
            return;
        }
        Com_Printf("Winsock Initialized\n");
    }
    _ = getCvars(); // there they are
    NET_Config(c.qtrue);
}

export fn NET_Shutdown() void {
    if (!enabled) return;
    NET_Config(c.qfalse);
    if (windows) _ = WSACleanup();
}

export fn NET_Restart() void {
    NET_Config(@intFromBool(enabled));
}

/// A dedicated server's: for msec (below 0: as long as there's nothing), or
/// until a packet comes.  Not for long: what is typed on the console isn't
/// waited for, as that can be at its end, where there is always something to
/// read.
export fn NET_Sleep(msec: c_int) void {
    if (com_dedicated.integer == 0) return;
    const longest = 50;
    var ms: c_int = if (msec < 0) longest else @min(msec, longest);
    // not over one held back by sv_packetdelay or sv_packetjitter
    const pending = NetSim_MsUntilNext();
    if (0 <= pending) ms = @min(ms, pending);

    const time: Timeval = .{ .sec = 0, .usec = @intCast(ms * 1000) };
    if (windows) {
        if (ip_socket == no_socket) return Sleep(@intCast(ms));
        var set: Set = .{ .n = 1, .sockets = undefined };
        set.sockets[0] = ip_socket;
        _ = select(0, &set, null, null, &time);
        return;
    }
    // one that isn't in the set is asked again after the sleep
    if (ip_socket == no_socket or @bitSizeOf(Set) <= ip_socket) {
        _ = select(0, null, null, null, &time);
        return;
    }
    var set: Set = @splat(0);
    const bit: usize = @intCast(ip_socket);
    set[bit / @bitSizeOf(usize)] = @as(usize, 1) << @intCast(bit % @bitSizeOf(usize));
    _ = select(ip_socket + 1, &set, null, null, &time);
}
