//! The network channel, in Zig (port of code/qcommon/net_chan.c): a
//! connection's sequenced packets, with the messages too long for one sent
//! in fragments and put back together; the loopback the local player's
//! client and server talk through; addresses compared and written out; and
//! the one way every packet leaves (to the loopback, the packet delay of
//! src/net/netsim.zig, or the socket).
//!
//! The fragments of a message are taken in any order (the C dropped all that
//! came before one still missing, so a gamestate with one of them overtaken had
//! to come again), and the channel can be told (lateFragments) to finish a
//! message after a later one was read: what a client that has no gamestate yet
//! wants, as the small message after it is easily read first.
//!
//! NET_OutOfBandPrint takes printf arguments, so it stays in C
//! (code/qcommon/net_varargs.c): it formats and calls NET_SendPacket here.
//!
//! The same as the C, which src/qcommon/net_chan_test.zig compares against,
//! with these bugs fixed the same way:
//!  - The last fragment of a message was let through when the message, but
//!    not the sequence number in front of it, fit the buffer it is put back
//!    together in: a message of 16381 to 16384 bytes, which the server can
//!    send, went up to 4 bytes past the end of it.  Com_EventLoop's buffer
//!    (src/qcommon/common.zig) has room for those 4 bytes now, so they still
//!    come through.
//!  - A loopback slot held a packet (1400 bytes), but out-of-band replies
//!    to the local client can be longer (a server status with many players
//!    and a long serverinfo: up to a message, 16 KB): they went past the end
//!    of it.  It holds a message now, one longer is
//!    dropped, and one longer than the buffer it is read into is skipped,
//!    as one from the network is.
//!  - NET_AdrToString gave the last address it wrote for one it can't
//!    write (bad, broadcast); "bad" now.
//!  - Netchan_Transmit took a length below 0, and NET_OutOfBandData one past
//!    its buffer; both are errors now.  NET_OutOfBandData's message had no
//!    maxsize (Huff_Compress doesn't look at it).
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn va(format: [*:0]const u8, ...) [*c]u8;
extern fn NetSim_Queue(length: c_int, data: ?*const anyopaque, to: *const c.netadr_t, delay_ms: c_int, jitter_ms: c_int) void;
extern fn NetSim_Flush() void;
extern fn NetSim_Hold(length: c_int, data: ?*const anyopaque, to: *const c.netadr_t) c_int;

const fragment_size = c.MAX_PACKETLEN - 100;
const fragment_bit: c_int = @bitCast(@as(c_uint, 1 << 31));

var showpackets: [*c]c.cvar_t = null;
var showdrop: [*c]c.cvar_t = null;
var qport: [*c]c.cvar_t = null;

const netsrc_string = [2][*:0]const u8{ "client", "server" };

export fn Netchan_Init(port: c_int) void {
    showpackets = c.Cvar_Get("showpackets", "0", c.CVAR_TEMP);
    showdrop = c.Cvar_Get("showdrop", "0", c.CVAR_TEMP);
    qport = c.Cvar_Get("net_qport", va("%i", port & 0xffff), c.CVAR_INIT);
}

/// A channel to a remote system, from the start
export fn Netchan_Setup(sock: c.netsrc_t, chan: *c.netchan_t, adr: c.netadr_t, qport_: c_int) void {
    chan.* = std.mem.zeroes(c.netchan_t);
    chan.sock = sock;
    chan.remoteAddress = adr;
    chan.qport = qport_;
    chan.incomingSequence = 0;
    chan.outgoingSequence = 1;
}

/// The next fragment of the message being sent
export fn Netchan_TransmitNextFragment(chan: *c.netchan_t) void {
    var send: c.msg_t = undefined;
    var send_buf: [c.MAX_PACKETLEN]u8 = undefined;
    c.MSG_InitOOB(&send, &send_buf, send_buf.len);
    c.MSG_WriteLong(&send, chan.outgoingSequence | fragment_bit);
    // the qport, from a client
    if (chan.sock == c.NS_CLIENT) c.MSG_WriteShort(&send, qport.*.integer);

    var fragment_length: c_int = fragment_size;
    if (chan.unsentLength < chan.unsentFragmentStart + fragment_length) {
        fragment_length = chan.unsentLength - chan.unsentFragmentStart;
    }
    c.MSG_WriteShort(&send, chan.unsentFragmentStart);
    c.MSG_WriteShort(&send, fragment_length);
    c.MSG_WriteData(&send, @as([*]const u8, &chan.unsentBuffer) + cast(usize, chan.unsentFragmentStart), fragment_length);

    NET_SendPacket(chan.sock, send.cursize, send.data, chan.remoteAddress);

    if (showpackets.*.integer != 0) {
        Com_Printf("%s send %4i : s=%i fragment=%i,%i\n", netsrc_string[cast(usize, chan.sock)], send.cursize, chan.outgoingSequence, chan.unsentFragmentStart, fragment_length);
    }

    chan.unsentFragmentStart += fragment_length;
    // a message of a whole number of fragments ends with one of none, so
    // the other side can tell no more follow
    if (chan.unsentFragmentStart == chan.unsentLength and fragment_length != fragment_size) {
        chan.outgoingSequence +%= 1;
        chan.unsentFragments = c.qfalse;
    }
}

/// A message to the other side, in fragments if it is too long for one
/// packet (only the first goes now); one of 0 bytes is still sent
export fn Netchan_Transmit(chan: *c.netchan_t, length: c_int, data: [*c]const u8) void {
    if (length < 0 or c.MAX_MSGLEN < length) Com_Error(c.ERR_DROP, "Netchan_Transmit: length = %i", length);
    chan.unsentFragmentStart = 0;

    if (fragment_size <= length) {
        chan.unsentFragments = c.qtrue;
        chan.unsentLength = length;
        @memcpy(chan.unsentBuffer[0..cast(usize, length)], data[0..cast(usize, length)]);
        Netchan_TransmitNextFragment(chan);
        return;
    }

    var send: c.msg_t = undefined;
    var send_buf: [c.MAX_PACKETLEN]u8 = undefined;
    c.MSG_InitOOB(&send, &send_buf, send_buf.len);
    c.MSG_WriteLong(&send, chan.outgoingSequence);
    chan.outgoingSequence +%= 1;
    if (chan.sock == c.NS_CLIENT) c.MSG_WriteShort(&send, qport.*.integer);
    c.MSG_WriteData(&send, data, length);

    NET_SendPacket(chan.sock, send.cursize, send.data, chan.remoteAddress);

    if (showpackets.*.integer != 0) {
        Com_Printf("%s send %4i : s=%i ack=%i\n", netsrc_string[cast(usize, chan.sock)], send.cursize, chan.outgoingSequence -% 1, chan.incomingSequence);
    }
}

/// Whether the packet is one to read: not out of order, and not a fragment
/// (but the one that completes a message, which puts all of it into msg,
/// which must hold MAX_MSGLEN)
export fn Netchan_Process(chan: *c.netchan_t, msg: *c.msg_t) c.qboolean {
    c.MSG_BeginReadingOOB(msg);
    var sequence = c.MSG_ReadLong(msg);
    const fragmented = sequence & fragment_bit != 0;
    if (fragmented) sequence &= ~fragment_bit;

    // the qport, at a server
    if (chan.sock == c.NS_SERVER) _ = c.MSG_ReadShort(msg);

    var fragment_start: c_int = 0;
    var fragment_length: c_int = 0;
    if (fragmented) {
        fragment_start = c.MSG_ReadShort(msg);
        fragment_length = c.MSG_ReadShort(msg);
    }

    const sock = netsrc_string[cast(usize, chan.sock)];
    if (showpackets.*.integer != 0) {
        if (fragmented) {
            Com_Printf("%s recv %4i : s=%i fragment=%i,%i\n", sock, msg.cursize, sequence, fragment_start, fragment_length);
        } else {
            Com_Printf("%s recv %4i : s=%i\n", sock, msg.cursize, sequence);
        }
    }
    const show = showdrop.*.integer != 0 or showpackets.*.integer != 0;

    // the rest of a message that a later one overtook?
    const late = fragmented and chan.lateFragments != 0 and chan.fragmentsHere != 0 and
        sequence == chan.fragmentSequence and sequence < chan.incomingSequence;
    // out of order, or again
    if (sequence <= chan.incomingSequence and !late) {
        if (show) Com_Printf("%s:Out of order packet %i at %i\n", NET_AdrToString(chan.remoteAddress), sequence, chan.incomingSequence);
        return c.qfalse;
    }

    // those dropped don't keep this one from being read
    chan.dropped = if (late) 0 else sequence -% (chan.incomingSequence +% 1);
    if (0 < chan.dropped and show) {
        Com_Printf("%s:Dropped %i packets at %i\n", NET_AdrToString(chan.remoteAddress), chan.dropped, sequence);
    }

    if (fragmented) {
        // of a message before the one being put together (one far before it
        // starts over: that one was a stray)
        if (sequence < chan.fragmentSequence and chan.fragmentSequence - sequence < 32) {
            if (show) Com_Printf("%s:Dropped a message fragment\n", NET_AdrToString(chan.remoteAddress));
            return c.qfalse;
        }
        if (sequence != chan.fragmentSequence) {
            chan.fragmentSequence = sequence;
            chan.fragmentLength = 0;
            chan.fragmentsHere = 0;
            chan.fragmentsLast = 0;
        }
        // each has its place, as all but the last are of one size
        if (fragment_start < 0 or @rem(fragment_start, fragment_size) != 0 or
            fragment_length < 0 or fragment_size < fragment_length or
            msg.cursize < msg.readcount + fragment_length or
            chan.fragmentBuffer.len < cast(usize, fragment_start + fragment_length))
        {
            if (show) Com_Printf("%s:illegal fragment length\n", NET_AdrToString(chan.remoteAddress));
            return c.qfalse;
        }
        const len: usize = cast(usize, fragment_length);
        const at: usize = cast(usize, fragment_start);
        @memcpy(chan.fragmentBuffer[at..][0..len], msg.data[cast(usize, msg.readcount)..][0..len]);
        const bit = @as(c_uint, 1) << @intCast(@divTrunc(fragment_start, fragment_size));
        chan.fragmentsHere |= bit;
        // only the last is shorter
        if (fragment_length < fragment_size) {
            chan.fragmentLength = fragment_start + fragment_length;
            chan.fragmentsLast = bit;
        }

        // some still missing: all up to the last make 2 * last - 1
        if (chan.fragmentsLast == 0 or chan.fragmentsHere != 2 * chan.fragmentsLast - 1) return c.qfalse;

        // with the sequence number before it
        if (msg.maxsize < chan.fragmentLength + 4) {
            Com_Printf("%s:fragmentLength %i > msg->maxsize\n", NET_AdrToString(chan.remoteAddress), chan.fragmentLength);
            return c.qfalse;
        }

        // the whole message over the fragment, after the sequence number
        std.mem.writeInt(i32, msg.data[0..4], sequence, .little);
        const total: usize = cast(usize, chan.fragmentLength);
        @memcpy(msg.data[4..][0..total], chan.fragmentBuffer[0..total]);
        msg.cursize = chan.fragmentLength + 4;
        chan.fragmentLength = 0;
        chan.fragmentsHere = 0;
        chan.fragmentsLast = 0;
        msg.readcount = 4;
        msg.bit = 32;
        // acknowledged too
        if (!late) chan.incomingSequence = sequence;
        return c.qtrue;
    }

    chan.incomingSequence = sequence;
    return c.qtrue;
}

// ---- addresses -----------------------------------------------------------

fn sameIp(a: c.netadr_t, b: c.netadr_t) bool {
    return std.mem.eql(u8, &a.ip, &b.ip);
}

/// The same machine, whatever the port
export fn NET_CompareBaseAdr(a: c.netadr_t, b: c.netadr_t) c.qboolean {
    if (a.type != b.type) return c.qfalse;
    if (a.type == c.NA_LOOPBACK) return c.qtrue;
    if (a.type == c.NA_IP) return @intFromBool(sameIp(a, b));
    Com_Printf("NET_CompareBaseAdr: bad address type\n");
    return c.qfalse;
}

var adr_string: [64]u8 = @splat(0);

export fn NET_AdrToString(a: c.netadr_t) [*c]const u8 {
    switch (a.type) {
        c.NA_LOOPBACK => c.Com_sprintf(&adr_string, adr_string.len, "loopback"),
        c.NA_BOT => c.Com_sprintf(&adr_string, adr_string.len, "bot"),
        c.NA_IP => c.Com_sprintf(&adr_string, adr_string.len, "%i.%i.%i.%i:%hu", @as(c_int, a.ip[0]), @as(c_int, a.ip[1]), @as(c_int, a.ip[2]), @as(c_int, a.ip[3]), @as(c_uint, std.mem.bigToNative(u16, a.port))),
        // not the last address asked for
        else => c.Com_sprintf(&adr_string, adr_string.len, "bad"),
    }
    return &adr_string;
}

export fn NET_CompareAdr(a: c.netadr_t, b: c.netadr_t) c.qboolean {
    if (a.type != b.type) return c.qfalse;
    if (a.type == c.NA_LOOPBACK) return c.qtrue;
    if (a.type == c.NA_IP) return @intFromBool(sameIp(a, b) and a.port == b.port);
    Com_Printf("NET_CompareAdr: bad address type\n");
    return c.qfalse;
}

export fn NET_IsLocalAddress(adr: c.netadr_t) c.qboolean {
    return @intFromBool(adr.type == c.NA_LOOPBACK);
}

// ---- the loopback for the local player -----------------------------------

// enough for a whole gamestate of the largest size
const max_loopback = 16;

const Loopback = struct {
    // a whole message: out-of-band replies (a server status) can be longer than a packet
    msgs: [max_loopback]struct { data: [c.MAX_MSGLEN]u8, datalen: c_int },
    get: c_int,
    send: c_int,
};
var loopbacks: [2]Loopback = std.mem.zeroes([2]Loopback);

export fn NET_GetLoopPacket(sock: c.netsrc_t, net_from: *c.netadr_t, net_message: *c.msg_t) c.qboolean {
    const loop = &loopbacks[cast(usize, sock)];
    if (max_loopback < loop.send -% loop.get) loop.get = loop.send -% max_loopback;
    const m = while (true) {
        if (loop.send <= loop.get) return c.qfalse;
        const m = &loop.msgs[cast(usize, loop.get & (max_loopback - 1))];
        loop.get +%= 1;
        if (m.datalen <= net_message.maxsize) break m;
        // as one too big from the network is
        Com_Printf("Oversize packet from loopback\n");
    };
    const len: usize = cast(usize, m.datalen);
    @memcpy(net_message.data[0..len], m.data[0..len]);
    net_message.cursize = m.datalen;
    net_from.* = std.mem.zeroes(c.netadr_t);
    net_from.type = c.NA_LOOPBACK;
    return c.qtrue;
}

export fn NET_SendLoopPacket(sock: c.netsrc_t, length: c_int, data: ?*const anyopaque, to: c.netadr_t) void {
    _ = to;
    const loop = &loopbacks[cast(usize, sock ^ 1)];
    if (length < 0 or c.MAX_MSGLEN < length) {
        Com_Printf("NET_SendLoopPacket: dropped a packet of %i bytes\n", length);
        return;
    }
    const m = &loop.msgs[cast(usize, loop.send & (max_loopback - 1))];
    loop.send +%= 1;
    const len: usize = cast(usize, length);
    @memcpy(m.data[0..len], @as([*]const u8, @ptrCast(data))[0..len]);
    m.datalen = length;
}

// ---- sending -------------------------------------------------------------

export fn NET_FlushPacketQueue() void {
    NetSim_Flush();
}

/// A game or UI module's NET_SENDPACKET (socket, length, data, address)
export fn NET_VMSendPacket(args: [*]isize) void {
    if ((args[1] != c.NS_CLIENT and args[1] != c.NS_SERVER) or args[2] < 0 or c.MAX_PACKETLEN < args[2]) {
        Com_Error(c.ERR_DROP, "NET_SENDPACKET: bad socket %d or length %d", @as(c_int, @truncate(args[1])), @as(c_int, @truncate(args[2])));
    }
    var addr: c.netadr_t = undefined;
    _ = NET_StringToAdr(c.VM_ArgString(args[0], args[4]), &addr);
    // at least the 4 bytes NET_SendPacket looks at
    const data = c.VM_ArgBlock(args[0], args[3], @max(args[2], 4));
    NET_SendPacket(cast(c_uint, args[1]), cast(c_int, args[2]), data, addr);
}

pub export fn NET_SendPacket(sock: c.netsrc_t, length: c_int, data: ?*const anyopaque, to: c.netadr_t) void {
    // the sequenced ones are shown by the channel
    if (showpackets.*.integer != 0 and std.mem.readInt(i32, @as(*const [4]u8, @ptrCast(data)), .little) == -1) {
        Com_Printf("send packet %4i\n", length);
    }
    switch (to.type) {
        c.NA_LOOPBACK => return NET_SendLoopPacket(sock, length, data, to),
        c.NA_BOT, c.NA_BAD => return,
        else => {},
    }
    // to a player with a low ping (sv_pingFloor)?
    if (sock == c.NS_SERVER and NetSim_Hold(length, data, &to) != 0) return;
    if (sock == c.NS_CLIENT and (0 < c.cl_packetdelay.*.integer or 0 < c.cl_packetjitter.*.integer)) {
        NetSim_Queue(length, data, &to, c.cl_packetdelay.*.integer, c.cl_packetjitter.*.integer);
    } else if (sock == c.NS_SERVER and (0 < c.sv_packetdelay.*.integer or 0 < c.sv_packetjitter.*.integer)) {
        NetSim_Queue(length, data, &to, c.sv_packetdelay.*.integer, c.sv_packetjitter.*.integer);
    } else {
        c.Sys_SendPacket(length, data, to);
    }
}

/// A data message out of band, Huffman coded (only "connect")
export fn NET_OutOfBandData(sock: c.netsrc_t, adr: c.netadr_t, format: [*c]const u8, len: c_int) void {
    if (len < 0 or c.MAX_MSGLEN < len) Com_Error(c.ERR_DROP, "NET_OutOfBandData: length %i", len);
    var string: [c.MAX_MSGLEN * 2]u8 = undefined;
    @memset(string[0..4], 0xff);
    const n: usize = cast(usize, len);
    @memcpy(string[4..][0..n], format[0..n]);
    var mbuf = std.mem.zeroes(c.msg_t);
    mbuf.data = &string;
    mbuf.maxsize = string.len;
    mbuf.cursize = len + 4;
    c.Huff_Compress(&mbuf, 12);
    NET_SendPacket(sock, mbuf.cursize, mbuf.data, adr);
}

/// "localhost" is the loopback; the rest go to the system, with a port
/// after a :, else the server's
export fn NET_StringToAdr(s: [*c]const u8, a: *c.netadr_t) c.qboolean {
    if (c.strcmp(s, "localhost") == 0) {
        a.* = std.mem.zeroes(c.netadr_t);
        a.type = c.NA_LOOPBACK;
        return c.qtrue;
    }
    var base: [c.MAX_STRING_CHARS]u8 = undefined;
    c.Q_strncpyz(&base, s, base.len);
    const b = std.mem.sliceTo(&base, 0);
    var port: ?[*:0]const u8 = null;
    if (std.mem.indexOfScalar(u8, b, ':')) |i| {
        base[i] = 0;
        port = @ptrCast(&base[i + 1]);
    }

    if (c.Sys_StringToAdr(&base, a) == 0) {
        a.type = c.NA_BAD;
        return c.qfalse;
    }
    // what inet_addr gives for one out of range
    if (std.mem.eql(u8, &a.ip, &[4]u8{ 255, 255, 255, 255 })) {
        a.type = c.NA_BAD;
        return c.qfalse;
    }
    const p: u16 = if (port) |ps| @truncate(@as(c_uint, @bitCast(c.atoi(ps)))) else c.PORT_SERVER;
    a.port = std.mem.nativeToBig(u16, p);
    return c.qtrue;
}

// ---- for the test --------------------------------------------------------
comptime {
    if (builtin.is_test) {
        @export(&testLoop, .{ .name = "net_chan_zig_loop" });
        @export(&testReset, .{ .name = "net_chan_zig_reset" });
    }
}
fn testLoop(sock: c_int, slot: c_int, get: *c_int, send: *c_int, len: *c_int) callconv(.c) [*]const u8 {
    const l = &loopbacks[cast(usize, sock)];
    get.* = l.get;
    send.* = l.send;
    len.* = l.msgs[cast(usize, slot)].datalen;
    return &l.msgs[cast(usize, slot)].data;
}
fn testReset() callconv(.c) void {
    loopbacks = std.mem.zeroes([2]Loopback);
    adr_string = @splat(0);
}
