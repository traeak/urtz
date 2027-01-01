//! What each client is sent, in Zig (port of code/server/sv_snapshot.c): the
//! entities it can see (SV_SendClientSnapshot), written as the difference
//! from a snapshot it has, the commands it hasn't acknowledged, and how
//! often, by its rate.
//!
//! The same as the C, which src/server/server_test.zig compares against,
//! with these bugs fixed the same way:
//!  - A client may say it has any command: one that claimed the highest
//!    number there is made the server write two billion of them, hanging it
//!    for everyone.  Only the commands there are (128) are looked at.
//!  - When the commands waiting for a client didn't fit into a message, it
//!    got one without even the number every message starts with, an error
//!    that threw it off the server; 96 long chat lines in a frame did.  It
//!    gets the commands that fit now, in order, and the rest with the next
//!    messages.  A message without room for its end did the same.
//!  - A client that asked for the difference from a snapshot it can't have
//!    yet got one from an old or a half-written one; it gets a whole one.
//!  - An entity shown to a mask of clients ended the game when a client
//!    numbered 32 or higher was there.  Not being in the mask, it isn't sent
//!    the entity.
//!  - An entity in more than 16 clusters wasn't sent to a client that saw
//!    just the last of them.  Those that don't fit are only known by the
//!    last, so such an entity is always sent.
//!  - A rate below 1, as with a small timescale, divided by zero; times past
//!    an int's range were left to the processor; and the server's time went
//!    through a float, which after some hours is whole milliseconds off.
//!  - sv_padPackets went on past the message's end.
//!
//! Known and not fixed (the same in both): a listen server keeps 256
//! entities a client for four snapshots, so with more than that in one
//! snapshot the first are overwritten; a client takes no more than 256.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const slots = @import("slots.zig");
const toInt = @import("num.zig").toInt;
const chan = @import("net_chan.zig");
const hide = @import("hide.zig");
const view = @import("view.zig");
const watch = @import("watch.zig");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;

/// what a message's end, and the codec's last bytes, may need
const room_for_end = 16;

/// a snapshot's i'th entity, in the ring of them all
fn snapshotEntity(i: c_int) *c.entityState_t {
    const ring: [*]c.entityState_t = c.svs.snapshotEntities;
    return &ring[@as(c_uint, @bitCast(i)) % @as(c_uint, @bitCast(c.svs.numSnapshotEntities))];
}

/// The snapshot going out with the client's next message.
fn nextFrame(client: *c.client_t) *c.clientSnapshot_t {
    return &client.frames[cast(usize, client.netchan.outgoingSequence & c.PACKET_MASK)];
}

// ---------------------------------------------------------------------------
// Writing

/// SV_EmitPacketEntities: both lists are in the order of their numbers
fn writeEntities(from: ?*c.clientSnapshot_t, to: *c.clientSnapshot_t, msg: *c.msg_t) void {
    const none = 9999;
    const old_count = if (from) |f| f.num_entities else 0;
    var new_index: c_int = 0;
    var old_index: c_int = 0;
    while (new_index < to.num_entities or old_index < old_count) {
        const new: ?*c.entityState_t = if (new_index < to.num_entities) snapshotEntity(to.first_entity +% new_index) else null;
        const old: ?*c.entityState_t = if (old_index < old_count) snapshotEntity(from.?.first_entity +% old_index) else null;
        const new_num = if (new) |e| e.number else none;
        const old_num = if (old) |e| e.number else none;
        if (new_num == old_num) {
            c.MSG_WriteDeltaEntity(msg, old, new, c.qfalse); // nothing if it hasn't changed
            old_index += 1;
            new_index += 1;
        } else if (new_num < old_num) {
            // a new entity, from the baseline
            c.MSG_WriteDeltaEntity(msg, &c.sv.svEntities[cast(usize, new_num)].baseline, new, c.qtrue);
            new_index += 1;
        } else {
            c.MSG_WriteDeltaEntity(msg, old, null, c.qtrue); // gone
            old_index += 1;
        }
    }
    c.MSG_WriteBits(msg, c.MAX_GENTITIES - 1, c.GENTITYNUM_BITS); // the end
}

/// The snapshot to write the difference from, if the client has one that
/// is still here.
fn deltaFrame(client: *c.client_t) ?*c.clientSnapshot_t {
    // the client is asking for a retransmit
    if (client.deltaMessage <= 0 or client.state != c.CS_ACTIVE) return null;

    const age = client.netchan.outgoingSequence -% client.deltaMessage;
    if (age <= 0 or c.PACKET_BACKUP - 3 <= age) {
        // it hasn't gotten a good message through in a long time
        Com_DPrintf("%s: Delta request from out of date packet.\n", &client.name);
        return null;
    }
    if (client.demo_recording != 0) {
        if (client.demo_deltas <= 0) {
            // a whole one now and then, in the end 1 for every 1024
            Com_DPrintf("Forced a full frame for %s\n", &client.name);
            if (client.demo_backoff < 1024) client.demo_backoff *%= 2;
            client.demo_deltas = client.demo_backoff;
            return null;
        }
        Com_DPrintf("Counted a delta frame for %s\n", &client.name);
        client.demo_deltas -= 1;
    }
    const old = &client.frames[cast(usize, client.deltaMessage & c.PACKET_MASK)];
    if (old.first_entity <= c.svs.nextSnapshotEntities -% c.svs.numSnapshotEntities) {
        // its entities have rolled off the ring
        Com_DPrintf("%s: Delta request from out of date entities.\n", &client.name);
        return null;
    }
    return old;
}

/// SV_WriteSnapshotToClient
fn writeSnapshot(client: *c.client_t, msg: *c.msg_t) void {
    const frame = nextFrame(client);
    const old = deltaFrame(client);

    // a demo starts with a whole snapshot
    if (old == null and client.demo_recording != 0 and client.demo_waiting != 0) {
        client.demo_waiting = c.qfalse;
        Com_DPrintf("Got non-delta frame, recording %s now\n", &client.name);
    }

    c.MSG_WriteByte(msg, c.svc_snapshot);
    // after a restart the time goes on as before, until the client has
    // acknowledged the new gamestate
    c.MSG_WriteLong(msg, c.sv.time +% client.oldServerTime);
    c.MSG_WriteByte(msg, if (old != null) client.netchan.outgoingSequence -% client.deltaMessage else 0);

    var flags = c.svs.snapFlagServerBit;
    if (client.rateDelayed != 0) flags |= c.SNAPFLAG_RATE_DELAYED;
    if (client.state != c.CS_ACTIVE) flags |= c.SNAPFLAG_NOT_ACTIVE;
    c.MSG_WriteByte(msg, flags);

    c.MSG_WriteByte(msg, frame.areabytes);
    c.MSG_WriteData(msg, &frame.areabits, frame.areabytes);
    c.MSG_WriteDeltaPlayerstate(msg, if (old) |o| &o.ps else null, &frame.ps);
    writeEntities(old, frame, msg);

    // padding for rate debugging
    var i: c_int = 0;
    while (i < c.sv_padPackets.*.integer and msg.overflowed == 0) : (i += 1) c.MSG_WriteByte(msg, c.svc_nop);
}

/// The commands the client hasn't acknowledged, or as many as fit.
fn writeCommands(client: *c.client_t, msg: *c.msg_t, what_fits: bool) void {
    // the client says what it has acknowledged: it may be anything
    var count = @min(client.reliableSequence -% client.reliableAcknowledge, c.MAX_RELIABLE_COMMANDS);
    while (0 < count) : (count -= 1) {
        const i = client.reliableSequence -% count +% 1;
        const cmd = &client.reliableCommands[cast(usize, i & (c.MAX_RELIABLE_COMMANDS - 1))];
        // no byte takes more than two
        const size: c_int = cast(c_int, 2 * (c.strlen(cmd) + 6) + room_for_end);
        if (what_fits and msg.maxsize - msg.cursize < size) break;
        c.MSG_WriteByte(msg, c.svc_serverCommand);
        c.MSG_WriteLong(msg, i);
        c.MSG_WriteString(msg, cmd);
    }
    client.reliableSent = client.reliableSequence -% @max(count, 0);
}

/// SV_UpdateServerCommandsToClient: all the commands the client hasn't
/// acknowledged (a gamestate follows)
export fn SV_UpdateServerCommandsToClient(client: *c.client_t, msg: *c.msg_t) void {
    writeCommands(client, msg, false);
}

// ---------------------------------------------------------------------------
// What a client sees

const Seen = struct {
    nums: [c.MAX_GENTITIES]c_int = undefined,
    count: usize = 0,

    /// SV_AddEntToSnapshot: once each, also through portals
    fn add(seen: *Seen, sv_ent: *c.svEntity_t, ent: *c.sharedEntity_t) void {
        sv_ent.snapshotCounter = c.sv.snapshotCounter;
        seen.nums[seen.count] = ent.s.number;
        seen.count += 1;
    }
};

/// Whether the entity's flags keep it from this client.
fn hidden(ent: *const c.sharedEntity_t, client_num: c_int) bool {
    const flags = ent.r.svFlags;
    if (flags & c.SVF_NOCLIENT != 0) return true;
    if (flags & c.SVF_SINGLECLIENT != 0 and ent.r.singleClient != client_num) return true;
    if (flags & c.SVF_NOTSINGLECLIENT != 0 and ent.r.singleClient == client_num) return true;
    if (flags & c.SVF_CLIENTMASK != 0) {
        // the mask has no bit for client 32 on
        if (32 <= client_num) return true;
        if (ent.r.singleClient & @as(c_int, 1) << @intCast(client_num) == 0) return true;
    }
    return false;
}

/// Whether one of the entity's clusters is in the PVS.
fn inPvs(ent: *const c.svEntity_t, pvs: [*c]const u8) bool {
    if (ent.numClusters == 0) return false;
    for (ent.clusternums[0..cast(usize, ent.numClusters)]) |cluster| {
        if (pvs[cast(usize, cluster >> 3)] & @as(u8, 1) << @intCast(cluster & 7) != 0) return true;
    }
    // there are more than fit, of which only the last is known
    return ent.lastCluster != 0;
}

/// The entities that anyone may be sent.  Nothing moves while the snapshots of
/// a frame are made, so those are looked for once and not for each client:
/// the game has them a kilobyte apart.
const Linked = struct {
    num: u16,
    area: c_int,
    area2: c_int,
    flags: c_int,
    misnumbered: bool,

    var all: [c.MAX_GENTITIES]Linked = undefined;
    var len: usize = 0;
    var made = false;

    fn list() []const Linked {
        if (!made) make();
        return all[0..len];
    }

    fn make() void {
        len = 0;
        var e: c_int = 0;
        while (e < c.sv.num_entities) : (e += 1) {
            const ent: *c.sharedEntity_t = c.SV_GentityNum(e);
            if (ent.r.linked == 0) continue; // never send entities that aren't linked in
            const misnumbered = ent.s.number != e;
            if (ent.r.svFlags & c.SVF_NOCLIENT != 0 and !misnumbered) continue;
            const sv_ent = &c.sv.svEntities[cast(usize, e)];
            all[len] = .{ .num = cast(u16, e), .area = sv_ent.areanum, .area2 = sv_ent.areanum2, .flags = ent.r.svFlags, .misnumbered = misnumbered };
            len += 1;
        }
        made = true;
    }
};
const for_some = c.SVF_NOCLIENT | c.SVF_SINGLECLIENT | c.SVF_NOTSINGLECLIENT | c.SVF_CLIENTMASK;

/// SV_AddEntitiesVisibleFromPoint.  `watcher`: who isn't sent players that
/// are behind walls (sv_antiWallhack), if anyone, or whose sight is only looked
/// at (sv_antiWallhackLog); what a portal's camera sees is always sent
fn addVisibleFrom(origin: [*c]const f32, frame: *c.clientSnapshot_t, seen: *Seen, watcher: ?*const c.client_t) void {
    // an error's shutdown message may have to go out after the server has
    // shut down
    if (c.sv.state == c.SS_DEAD) return;

    const leaf = c.CM_PointLeafnum(origin);
    const area = c.CM_LeafArea(leaf);
    const cluster = c.CM_LeafCluster(leaf);
    frame.areabytes = c.CM_WriteAreaBits(&frame.areabits, area);
    const pvs = c.CM_ClusterPVS(cluster);

    // most are in the viewer's area, and the others in few
    var last_area: c_int = -2;
    var last_open = false;
    const open = struct {
        fn open(from: c_int, to: c_int, last: *c_int, was: *bool) bool {
            if (last.* != to) {
                was.* = c.CM_AreasConnected(from, to) != 0;
                last.* = to;
            }
            return was.*;
        }
    }.open;

    for (Linked.list()) |*one| {
        const e: c_int = one.num;
        const sv_ent = &c.sv.svEntities[one.num];
        const ent: *c.sharedEntity_t = c.SV_GentityNum(e);
        if (one.misnumbered and ent.s.number != e) {
            Com_DPrintf("FIXING ENT->S.NUMBER!!!\n");
            ent.s.number = e;
        }
        if (one.flags & for_some != 0 and hidden(ent, frame.ps.clientNum)) continue;

        if (one.flags & c.SVF_BROADCAST != 0) {
            if (sv_ent.snapshotCounter == c.sv.snapshotCounter) continue; // through a portal, already
            if (watcher != null) view.note(e, .always);
            seen.add(sv_ent, ent);
            continue;
        }
        // blocked by a door?  (doors can straddle two areas)
        if (!open(area, one.area, &last_area, &last_open) and c.CM_AreasConnected(area, one.area2) == 0) continue;
        if (!inPvs(sv_ent, pvs)) continue;
        if (sv_ent.snapshotCounter == c.sv.snapshotCounter) continue; // through a portal, already
        if (watcher) |client| {
            const why = hide.why(client, origin[0..3], ent);
            view.note(e, why);
            if (why == .hidden and c.sv_antiWallhack.*.integer != 0) continue;
        }
        seen.add(sv_ent, ent);

        // a portal shows what its camera sees
        if (one.flags & c.SVF_PORTAL != 0) {
            if (ent.s.generic1 != 0) {
                const reach: f32 = cast(f32, ent.s.generic1);
                var distance: f32 = 0;
                for (0..3) |i| {
                    const d = ent.s.origin[i] - origin[i];
                    distance += d * d;
                }
                if (reach * reach < distance) continue;
            }
            addVisibleFrom(&ent.s.origin2, frame, seen, null);
        }
    }
}

/// SV_BuildClientSnapshot: for someone else's eyes, client.gentity can be
/// another's
fn buildSnapshot(client: *c.client_t) void {
    c.sv.snapshotCounter +%= 1; // nobody has been added to this one
    const frame = nextFrame(client);
    @memset(&frame.areabits, 0);
    frame.num_entities = 0; // https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=62
    if (client.gentity == null or client.state == c.CS_ZOMBIE) return;

    const ps: *c.playerState_t = c.SV_GameClientNum(cast(c_int, client - c.svs.clients));
    frame.ps = ps.*;

    // not the client's own entity: it makes that from the playerstate
    const client_num = frame.ps.clientNum;
    if (client_num < 0 or c.MAX_GENTITIES <= client_num) Com_Error(c.ERR_DROP, "SV_SvEntityForGentity: bad gEnt");
    c.sv.svEntities[cast(usize, client_num)].snapshotCounter = c.sv.snapshotCounter;

    var eye = ps.origin;
    eye[2] += cast(f32, ps.viewheight);
    var seen: Seen = .{};
    // (a bot's snapshot is how it hears, and it doesn't cheat)
    const logged = c.sv_antiWallhackLog.*.integer != 0;
    const watched = (c.sv_antiWallhack.*.integer != 0 or logged or view.shows(client)) and client.gentity.*.r.svFlags & c.SVF_BOT == 0;
    view.begin(client);
    addVisibleFrom(&eye, frame, &seen, if (watched) client else null);
    view.end(client);
    if (watched and logged) watch.look(client, &eye);

    // what portals added is out of order
    const nums = seen.nums[0..seen.count];
    std.mem.sortUnstable(c_int, nums, {}, std.sort.asc(c_int));

    // the renderer wants a mask of what can't be seen
    for (&frame.areabits) |*b| b.* = ~b.*;

    frame.first_entity = c.svs.nextSnapshotEntities;
    for (nums) |num| {
        snapshotEntity(c.svs.nextSnapshotEntities).* = c.SV_GentityNum(num).*.s;
        c.svs.nextSnapshotEntities += 1;
        // SV_Frame restarts the map long before
        if (0x7FFFFFFE <= c.svs.nextSnapshotEntities) Com_Error(c.ERR_FATAL, "svs.nextSnapshotEntities wrapped");
        frame.num_entities += 1;
    }
}

// ---------------------------------------------------------------------------
// Sending

/// SV_RateMsec: how long a message of this size takes at the client's rate
fn rateMsec(client: *const c.client_t, message_size: c_int) c_int {
    const header = 48; // ours, the IP header and some overhead
    const size = @min(message_size, 1500); // a fragment is never larger
    var rate = client.rate;
    if (c.sv_maxRate.*.integer != 0) {
        if (c.sv_maxRate.*.integer < 1000) c.Cvar_Set("sv_MaxRate", "1000");
        rate = @min(rate, c.sv_maxRate.*.integer);
    }
    if (c.sv_minRate.*.integer != 0) {
        if (c.sv_minRate.*.integer < 1000) c.Cvar_Set("sv_minRate", "1000");
        rate = @max(rate, c.sv_minRate.*.integer);
    }
    const scaled = @max(toInt(cast(f32, rate) * c.com_timescale.*.value), 1);
    return @divTrunc((size + header) * 1000, scaled);
}

/// SV_SendMessageToClient: a snapshot or a gamestate, and when the next is
/// due
export fn SV_SendMessageToClient(msg: *c.msg_t, client: *c.client_t) void {
    if (client.demo_recording != 0 and client.demo_waiting == 0) {
        c.SVD_WriteDemoFile(client, msg);
        Com_DPrintf("Wrote a frame for %s\n", &client.name);
    }
    const frame = nextFrame(client);
    frame.messageSize = msg.cursize;
    frame.messageSent = c.svs.time;
    frame.messageAcked = -1;
    chan.SV_Netchan_Transmit(client, msg);

    const timescale = c.com_timescale.*.value;
    // local clients get a snapshot every server frame
    // https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=491
    if (client.netchan.remoteAddress.type == c.NA_LOOPBACK or
        (c.sv_lanForceRate.*.integer != 0 and c.Sys_IsLANAddress(client.netchan.remoteAddress) != 0))
    {
        const fps: f64 = cast(f64, c.sv_fps.*.integer);
        client.nextSnapshotTime = c.svs.time +% toInt(1000.0 / fps * timescale);
        return;
    }

    var msec = rateMsec(client, msg.cursize);
    const wanted = cast(f32, client.snapshotMsec) * timescale;
    const delayed = !(cast(f32, msec) < wanted);
    if (!delayed) msec = toInt(wanted); // never more often than this, whatever the rate
    client.rateDelayed = @intFromBool(delayed);
    client.nextSnapshotTime = c.svs.time +% toInt(cast(f32, msec) * timescale);

    // don't pile up empty snapshots while connecting, but for a download; a
    // gigantic message may already take longer
    if (client.state != c.CS_ACTIVE and client.downloadName[0] == 0) {
        client.nextSnapshotTime = @max(client.nextSnapshotTime, c.svs.time +% toInt(1000 * timescale));
    }
}

/// SV_SendClientSnapshot: also by SV_FinalMessage
export fn SV_SendClientSnapshot(client: *c.client_t) void {
    Linked.made = false;
    send(client);
}

fn send(client: *c.client_t) void {
    buildSnapshot(client);
    // bots ask for theirs themselves
    if (client.gentity != null and client.gentity.*.r.svFlags & c.SVF_BOT != 0) return;

    var buffer: [c.MAX_MSGLEN]u8 = undefined;
    var msg: c.msg_t = undefined;
    c.MSG_Init(&msg, &buffer, buffer.len);
    msg.allowoverflow = c.qtrue;

    // which of the client's commands we have
    c.MSG_WriteLong(&msg, client.lastClientCommand);
    writeCommands(client, &msg, false);
    writeSnapshot(client, &msg);
    c.SV_WriteDownloadToClient(client, &msg);

    if (msg.overflowed != 0 or msg.maxsize - msg.cursize < room_for_end) {
        // no snapshot this time, but a message the client can read, with the
        // commands that fit: the next one has room for more
        Com_Printf("WARNING: msg overflowed for %s\n", &client.name);
        c.MSG_Clear(&msg);
        c.MSG_WriteLong(&msg, client.lastClientCommand);
        writeCommands(client, &msg, true);
    }
    SV_SendMessageToClient(&msg, client);
}

/// SV_SendClientMessages: to each client whose time has come
export fn SV_SendClientMessages() void {
    view.check();
    if (c.sv_antiWallhack.*.integer != 0 or view.on()) hide.listen();
    Linked.made = false; // (the game has run)
    for (slots.all()) |*client| {
        if (client.state == c.CS_FREE) continue;
        if (client.downloadName[0] != 0) continue; // downloading: no snapshots
        if (c.svs.time < client.nextSnapshotTime) continue;

        const net = &client.netchan;
        if (net.unsentFragments != 0) {
            // the rest of the last message first
            client.nextSnapshotTime = c.svs.time +% rateMsec(client, net.unsentLength - net.unsentFragmentStart);
            chan.SV_Netchan_TransmitNextFragment(client);
            // the small message after a gamestate, when it overtakes the last
            // of it, has the client drop all of it: they are kept apart
            if (net.unsentFragments == 0 and client.state != c.CS_ACTIVE) {
                client.nextSnapshotTime = @max(client.nextSnapshotTime, c.svs.time +% toInt(1000 * c.com_timescale.*.value));
            }
            continue;
        }
        send(client);
    }
}

/// SV_CheckClientUserinfoTimer: takes a userinfo that came too soon after
/// the last
export fn SV_CheckClientUserinfoTimer() void {
    for (slots.all()) |*client| {
        if (client.state < c.CS_CONNECTED or c.sv_floodProtect.*.integer == 0) continue;
        if (c.svs.time < client.nextReliableUserTime or client.userinfobuffer[0] == 0) continue;
        var line: [2 * c.MAX_INFO_STRING]u8 = undefined;
        const info = std.mem.sliceTo(&client.userinfobuffer, 0);
        c.Cmd_TokenizeString((std.fmt.bufPrintSentinel(&line, "userinfo \"{s}\"", .{info}, 0) catch unreachable).ptr);
        c.SV_UpdateUserinfo_f(client);
    }
}
