//! The server's side of a client's connection, in Zig (port of
//! code/server/sv_net_chan.c): messages are encoded with what both sides
//! know (the challenge and the last commands), and one that comes while the
//! last is still going out in fragments waits in the client's queue, to be
//! encoded when its turn comes.
//!
//! The same as the C, which src/server/server_test.zig compares against,
//! with these bugs fixed the same way:
//!  - After sv_maxclients changed under connected clients, an empty queue's
//!    end still pointed into the clients' old memory, and the next message
//!    to wait was written there.
//!  - One message in eight ended with a byte of whatever was on the stack.
const c = @import("server_c");
const cast = @import("cast").cast;
const pingfloor = @import("pingfloor.zig");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;

/// XORs data[from..to] with a key that changes with each byte of s, a
/// command started over at its end.
fn xorWith(data: [*c]u8, from: c_int, to: c_int, key0: c_int, s: [*]const u8) void {
    var key: u8 = @truncate(@as(c_uint, @bitCast(key0)));
    var index: usize = 0;
    var i = from;
    while (i < to) : (i += 1) {
        if (s[index] == 0) index = 0;
        const ch = if (127 < s[index] or s[index] == '%') '.' else s[index];
        key ^= if (i & 1 != 0) ch << 1 else ch;
        index += 1;
        data[cast(usize, i)] ^= key;
    }
}

fn encode(client: *c.client_t, msg: *c.msg_t) void {
    xorWith(msg.data, c.SV_ENCODE_START, msg.cursize, client.challenge ^ client.netchan.outgoingSequence, @ptrCast(&client.lastClientCommandString));
}

fn decode(client: *c.client_t, msg: *c.msg_t) void {
    const start = msg.*;
    msg.oob = c.qfalse;
    const server_id = c.MSG_ReadLong(msg);
    const message_ack = c.MSG_ReadLong(msg);
    const reliable_ack = c.MSG_ReadLong(msg);
    msg.oob = start.oob;
    msg.bit = start.bit;
    msg.readcount = start.readcount;

    const command = &client.reliableCommands[cast(usize, reliable_ack & (c.MAX_RELIABLE_COMMANDS - 1))];
    xorWith(msg.data, msg.readcount + c.SV_DECODE_START, msg.cursize, client.challenge ^ server_id ^ message_ack, @ptrCast(command));
}

fn nextFragment(client: *c.client_t) void {
    pingfloor.begin(client);
    defer pingfloor.end();
    c.Netchan_TransmitNextFragment(&client.netchan);
}

fn transmit(client: *c.client_t, msg: *c.msg_t) void {
    pingfloor.begin(client);
    defer pingfloor.end();
    c.Netchan_Transmit(&client.netchan, msg.cursize, msg.data);
}

/// SV_Netchan_TransmitNextFragment: and after the last one, the first
/// message waiting
pub export fn SV_Netchan_TransmitNextFragment(client: *c.client_t) void {
    nextFragment(client);
    if (client.netchan.unsentFragments != 0) return;

    // make sure the netchan queue has been properly initialized (you never know)
    if (client.netchan_end_queue == null and c.CS_CONNECTED <= client.state)
        Com_Error(c.ERR_DROP, "netchan queue is not properly initialized in SV_Netchan_TransmitNextFragment\n");
    if (client.netchan_start_queue == null) return;

    Com_DPrintf("#462 Netchan_TransmitNextFragment: popping a queued message for transmit\n");
    const waiting: *c.netchan_buffer_t = client.netchan_start_queue;
    encode(client, &waiting.msg);
    transmit(client, &waiting.msg);
    client.netchan_start_queue = waiting.next;
    if (client.netchan_start_queue == null) {
        Com_DPrintf("#462 Netchan_TransmitNextFragment: emptied queue\n");
        client.netchan_end_queue = &client.netchan_start_queue;
    } else {
        Com_DPrintf("#462 Netchan_TransmitNextFragment: remaining queued message\n");
    }
    c.Z_Free(waiting);
}

/// SV_Netchan_Transmit: or keeps it for after the message being sent
/// https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=462
pub export fn SV_Netchan_Transmit(client: *c.client_t, msg: *c.msg_t) void {
    c.MSG_WriteByte(msg, c.svc_EOF);
    // a message that ends with a byte still counts the next one, which
    // nobody has written
    if (0 < msg.cursize and msg.bit & 7 == 0) msg.data[cast(usize, msg.cursize - 1)] = 0;
    if (client.netchan.unsentFragments == 0) {
        encode(client, msg);
        transmit(client, msg);
        return;
    }
    Com_DPrintf("#462 SV_Netchan_Transmit: unsent fragments, stacked\n");
    const waiting: *c.netchan_buffer_t = @ptrCast(@alignCast(c.Z_Malloc(@sizeOf(c.netchan_buffer_t))));
    // not encoded: that depends on what we still have to finish sending
    c.MSG_Copy(&waiting.msg, &waiting.msgBuffer, waiting.msgBuffer.len, msg);
    waiting.next = null;
    // when empty, the queue ends in the client itself, wherever that is now
    if (client.netchan_start_queue == null) client.netchan_end_queue = &client.netchan_start_queue;
    client.netchan_end_queue.* = waiting;
    client.netchan_end_queue = &waiting.next;
    // the next fragment of the current message for now
    nextFragment(client);
}

/// SV_Netchan_Process
export fn SV_Netchan_Process(client: *c.client_t, msg: *c.msg_t) c.qboolean {
    if (c.Netchan_Process(&client.netchan, msg) == 0) return c.qfalse;
    decode(client, msg);
    return c.qtrue;
}
