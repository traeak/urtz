//! sv_fairMode: players' moves are carried out in the order of the moment that
//! was on each player's screen, whatever their pings.
//!
//! Protocol 68 already says which moment that was: the time in each move is the
//! server's time that the client drew.  A move waits (src/server/fair.zig) until
//! nearly all that saw the same are here, those of the slowest connection too,
//! but never longer than sv_fairModeLimit; whoever is slower than that is still
//! behind.  So that a low ping doesn't see the world earlier either, what the
//! server sends is held back by half of what the pings differ
//! (src/server/pingfloor.zig).
//!
//! A shot then goes back in time by as much as moves wait, so they never wait
//! longer than sv_maxRewind allows.
//!
//! Only on a dedicated server: whoever plays on the computer that hosts the game
//! has no connection to measure, and wouldn't wait.  Bots don't wait: they see
//! nothing on a screen.
//!
//! What it can't stop is a changed client that answers late as well as saying
//! that it saw something old: that is what a slower connection looks like.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const fair = @import("fair.zig");
const pingfloor = @import("pingfloor.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn NetSim_Now() i64;
extern fn SV_ClientThink(client: *c.client_t, cmd: *const c.usercmd_t) void;

/// sv_fairMode and sv_fairModeLimit; null in the tests against the C, which
/// doesn't have them: off
pub var cvar: [*c]c.cvar_t = null;
pub var limit_cvar: [*c]c.cvar_t = null;

/// the longest a move may wait, in milliseconds: what sv_maxRewind is by default
const most = 200;
/// more than nearly all of them need
const spare = 5;
/// of the latest moves of a player, for how late they come
const samples = 128;
/// So many of one player's wait at most: 200 ms at 500 frames a second.  Those
/// beyond aren't carried out: the next that is moves the player just as far.
const waiting_max = 128;

/// A move names a moment that much older than the ping explains: the client draws
/// a little behind the newest snapshot, which is a server frame old at most.
/// Of an honest client's latest moves the one in the middle, on top of a server
/// frame, and any single one.
const usual_middle = 6;
const usual_most = 30;

const Player = struct {
    challenge: c_int = 0,
    connected: c_int = 0,
    /// the time of the last that waits, or has
    newest: c_int = 0,
    n: usize = 0,
    /// how long after its moment each came
    late: [samples]i32 = @splat(0),
    /// how much of that the ping doesn't explain
    extra: [samples]i32 = @splat(0),
    /// the middle of them, less what is usual
    lie: i64 = 0,
    /// what the last was taken for
    moment: i64 = 0,
};
const Move = struct { cmd: c.usercmd_t, challenge: c_int, connected: c_int };

var players: [c.MAX_CLIENTS]Player = @splat(.{});
var queue: fair.Queue(Move, c.MAX_CLIENTS, waiting_max) = .{};
/// how long moves wait now
var wait: i64 = 0;
var running = false;
/// the server's time, and the clock's when it was that; not known until the
/// level's first frame
var known = false;
var base: i64 = 0;
var base_us: i64 = 0;

pub fn on() bool {
    return cvar != null and cvar.*.integer != 0 and c.com_dedicated.*.integer != 0;
}

fn limit() i64 {
    const rewind = c.sv_maxRewind.*.integer;
    return std.math.clamp(limit_cvar.*.integer, 0, if (0 < rewind) @min(rewind, most) else most);
}

/// The server's time, between its frames too
fn now() i64 {
    return base + @divTrunc(NetSim_Now() - base_us, 1000);
}

fn slotOf(client: *const c.client_t) usize {
    return cast(usize, client - @as([*]const c.client_t, c.svs.clients));
}

fn playerOf(client: *const c.client_t) *Player {
    const p = &players[slotOf(client)];
    if (p.challenge != client.challenge or p.connected != client.lastConnectTime) {
        p.* = .{ .challenge = client.challenge, .connected = client.lastConnectTime };
    }
    return p;
}

/// The time of the client's last move, carried out or not
pub fn newest(client: *const c.client_t) c_int {
    const last = client.lastUsercmd.serverTime;
    if (!on()) return last;
    return @max(last, playerOf(client).newest);
}

/// Keeps the move until its turn; false if it's to be carried out now
pub fn take(client: *const c.client_t, cmd: *const c.usercmd_t) bool {
    if (!on() or !known or client.netchan.remoteAddress.type != c.NA_IP) return false;
    const p = playerOf(client);
    const time = now();
    // (a player's own stay in order)
    p.moment = @min(@max(believed(p, client, cmd.serverTime, time), p.moment), time);
    if (!queue.add(.{
        .player = slotOf(client),
        .moment = p.moment,
        .command = .{ .cmd = cmd.*, .challenge = client.challenge, .connected = client.lastConnectTime },
    })) return true;
    p.newest = cmd.serverTime;
    return true;
}

/// The moment a move is taken for: the one it names, unless that is older than
/// the client's connection explains.  Someone who says so of all their moves
/// would have them carried out before their turn.
fn believed(p: *Player, client: *const c.client_t, named: i64, time: i64) i64 {
    // (a client that doesn't let its ping be measured waits the longest)
    const ping = pingfloor.whole(client) orelse return time;
    const frame_ms = @divTrunc(1000, @max(c.sv_fps.*.integer, 1));
    const extra = time - named - ping;
    p.extra[p.n % samples] = cast(i32, std.math.clamp(extra, -999, 999));
    if (p.n % 16 == 0 and samples <= p.n) p.lie = @max(fair.percentile(samples, p.extra, 50) - frame_ms - usual_middle, 0);

    const moment = @min(@max(named + p.lie, time - ping - frame_ms - usual_most), time);
    p.late[p.n % samples] = cast(i32, @min(time - moment, 999));
    p.n += 1;
    return moment;
}

/// Carries out those whose turn it is
pub fn run() void {
    if (running or queue.isEmpty()) return;
    running = true;
    defer running = false;
    const time = now();
    while (queue.next(time, if (on()) wait else 0)) |item| {
        const client: *c.client_t = @ptrCast(&c.svs.clients[item.player]);
        const move = &item.command;
        if (client.state != c.CS_ACTIVE or client.challenge != move.challenge or client.lastConnectTime != move.connected) continue;
        if (move.cmd.serverTime <= client.lastUsercmd.serverTime) continue;
        SV_ClientThink(client, &move.cmd);
    }
}

/// The server's frames are done: what time it is, and how long to wait now
pub fn frame() void {
    if (cvar == null) return;
    if (cvar.*.modified != 0) {
        cvar.*.modified = c.qfalse;
        if (cvar.*.integer != 0 and !on()) Com_Printf("sv_fairMode is only for dedicated servers\n");
    }
    if (!on()) {
        known = false;
        return;
    }
    known = true;
    base = @as(i64, c.sv.time) + c.sv.timeResidual;
    base_us = NetSim_Now();

    var slowest: i64 = 0;
    for (0..cast(usize, c.svs.numClients)) |i| {
        const p = measured(i) orelse continue;
        if (!plays(i)) continue;
        slowest = @max(slowest, fair.percentile(samples, p.late, 95));
    }
    // (a little at a time, so that nobody jumps)
    wait += std.math.clamp(@min(slowest + spare, limit()) - wait, -1, 5);
}

/// The player in the slot, if their moves wait and there have been enough
fn measured(slot: usize) ?*const Player {
    const client: *const c.client_t = @ptrCast(&c.svs.clients[slot]);
    if (client.state != c.CS_ACTIVE or client.netchan.remoteAddress.type != c.NA_IP) return null;
    const p = playerOf(client);
    return if (p.n < samples) null else p;
}

/// Whether the others wait for the one in the slot: not for someone who watches
pub fn plays(slot: usize) bool {
    return c.SV_GetClientTeam(cast(c_int, slot)) != c.TEAM_SPECTATOR;
}

/// Another level: the time starts again, and what waits is from before
pub fn reset() void {
    queue.clear();
    players = @splat(.{});
    wait = 0;
    known = false;
}

/// "fairstatus", for the server's console
pub fn status() callconv(.c) void {
    if (c.com_sv_running.*.integer == 0) return Com_Printf("Server is not running.\n");
    if (!on()) return Com_Printf("sv_fairMode is off.\n");
    Com_Printf("Moves wait until %d ms after what was on the screen, at most %d.\n", cast(c_int, wait), cast(c_int, limit()));
    Com_Printf("num ping held needs late usual name\n");
    for (0..cast(usize, c.svs.numClients)) |i| {
        const p = measured(i) orelse continue;
        const client: *const c.client_t = @ptrCast(&c.svs.clients[i]);
        var late: usize = 0;
        for (p.late) |ms| late += @intFromBool(wait < ms);
        Com_Printf("%3d %4d %4d %5d %3d%% %5d %s\n", cast(c_int, i), cast(c_int, pingfloor.whole(client) orelse 0), cast(c_int, pingfloor.held(client)), fair.percentile(samples, p.late, 95), cast(c_int, late * 100 / samples), fair.percentile(samples, p.extra, 50), &client.name);
    }
    Com_Printf("held: how much later what they see is sent; needs: how long their moves take;\n" ++
        "late: how many of them come too late to be in order; usual: how much older\nthan the ping explains what they see is\n");
}
