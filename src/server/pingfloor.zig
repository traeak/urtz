//! sv_pingFloor: the least ping anyone in the game has.  With sv_fairMode
//! (src/server/fairmode.zig), which takes its place, everyone sees the world
//! equally late instead.
//!
//! What the server sends to a player whose ping is lower is held back until
//! the way to them and back takes that long.  Only this way is made longer:
//! a player sees, reacts and is heard a round trip later, whichever half of it
//! takes the time.  What comes without a connection (the server browser's
//! questions, and connecting), the server's own player and bots aren't held.
//!
//! The engine's own ping can't tell how long to hold: it counts in server
//! frames, 50 ms each, so 5 and 45 may be the same.  So with a floor a ping is
//! measured with a real clock, from when a message really left until the first
//! answer to it, and that is what the scoreboard shows of everyone.
//!
//! A player who answers late on purpose has a higher ping and is held less: it
//! gains them nothing, as their answers carry their moves.  A changed client
//! could send its moves at once and only say late what it got.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const fairmode = @import("fairmode.zig");

// src/net/netsim.zig
extern fn NetSim_Now() i64;
extern fn NetSim_HoldUntil(us: i64) void;
extern fn NetSim_SendAll() void;

/// the highest floor, in milliseconds: with more, shots would come up against
/// sv_maxRewind's 200, which has to hold a server frame too
const most = 150;
/// but no more than so many snapshots: 32 are remembered, for what has changed
/// since one the player has
const snapshots_max = 16;
/// so many answers tell the ping
const answers_max = 16;
/// and fewer than this don't yet
const answers_least = 8;
/// microseconds the hold changes with each answer, so that the player's clock
/// can follow
const step = 1000;

const Answers = struct {
    us: [answers_max]i64 = undefined,
    n: usize = 0,

    fn add(a: *Answers, us: i64) void {
        a.us[a.n % answers_max] = us;
        a.n += 1;
    }

    /// The one in the middle, which a few late ones don't change
    fn middle(a: *const Answers) ?i64 {
        if (a.n < answers_least) return null;
        var sorted = a.us;
        const all = sorted[0..@min(a.n, answers_max)];
        std.mem.sort(i64, all, {}, std.sort.asc(i64));
        return all[all.len / 2];
    }
};

const Message = struct {
    sequence: c_int = 0,
    /// when it was sent, and when the last of it left
    sent: i64 = 0,
    left: i64 = 0,
    answered: bool = true,
};

const Player = struct {
    challenge: c_int = 0,
    connected: c_int = 0,
    /// microseconds
    hold: i64 = 0,
    /// nothing leaves before this has: messages stay in their order
    last: i64 = 0,
    messages: [c.PACKET_BACKUP]Message = @splat(.{}),
    /// the ping without the hold, and with it
    own: Answers = .{},
    whole: Answers = .{},
};
var players: [c.MAX_CLIENTS]Player = @splat(.{});

fn used() bool {
    return c.sv_pingFloor.*.integer != 0 or fairmode.on();
}

/// sv_fairMode: half of what the slowest's ping is higher than this one's own,
/// as that is how much earlier this one would see everything
fn fairHold(own: i64) i64 {
    var slowest = own;
    for (0..cast(usize, c.svs.numClients)) |i| {
        const client: *const c.client_t = @ptrCast(&c.svs.clients[i]);
        if (client.state != c.CS_ACTIVE or !fairmode.plays(i)) continue;
        const p = playerOf(client) orelse continue;
        slowest = @max(slowest, p.own.middle() orelse continue);
    }
    return @divTrunc(@min(slowest, most * 1000) - @min(own, most * 1000), 2);
}

/// The floor in microseconds, 0 if there is none
fn floor(client: *const c.client_t) i64 {
    if (fairmode.on()) return most * 1000;
    const ms = @min(c.sv_pingFloor.*.integer, most);
    if (ms <= 0) return 0;
    const between = @max(client.snapshotMsec, @divTrunc(1000, @max(c.sv_fps.*.integer, 1)), 1);
    return @as(i64, @min(ms, between *| snapshots_max)) * 1000;
}

fn playerOf(client: *const c.client_t) ?*Player {
    const slot = cast(usize, client - @as([*]const c.client_t, c.svs.clients));
    if (players.len <= slot or client.netchan.remoteAddress.type != c.NA_IP) return null;
    const p = &players[slot];
    if (p.challenge != client.challenge or p.connected != client.lastConnectTime) {
        p.* = .{ .challenge = client.challenge, .connected = client.lastConnectTime };
    }
    return p;
}

/// The client's next message, or a part of it, is about to be sent
pub fn begin(client: *const c.client_t) void {
    if (floor(client) == 0) return;
    const p = playerOf(client) orelse return;
    const now = NetSim_Now();
    const hold = if (client.state == c.CS_ACTIVE) p.hold else 0;
    p.last = @max(now + hold, p.last);

    const sequence = client.netchan.outgoingSequence;
    const m = &p.messages[cast(usize, sequence & c.PACKET_MASK)];
    if (m.sequence != sequence or m.answered) m.* = .{ .sequence = sequence, .sent = now, .answered = false };
    m.left = p.last;
    if (now < p.last) NetSim_HoldUntil(p.last);
}

/// It has been
pub fn end() void {
    if (used()) NetSim_HoldUntil(0);
}

/// The client has the message with this number
pub fn answer(client: *const c.client_t, sequence: c_int) void {
    const least = floor(client);
    if (least == 0 or client.state != c.CS_ACTIVE) return;
    const p = playerOf(client) orelse return;
    const m = &p.messages[cast(usize, sequence & c.PACKET_MASK)];
    const now = NetSim_Now();
    // (the first answer only: until the next message, others say the same)
    if (m.sequence != sequence or m.answered or now < m.left) return;
    m.answered = true;
    p.own.add(now - m.left);
    p.whole.add(now - m.sent);

    const own = p.own.middle() orelse return;
    const wanted = if (fairmode.on()) fairHold(own) else std.math.clamp(least - own, 0, least);
    p.hold += std.math.clamp(wanted - p.hold, -step, step);
}

/// The client's ping in milliseconds; null if the engine's own has to do, as
/// for one who has answered none of the messages that are remembered
pub fn ping(client: *const c.client_t) ?c_int {
    if (floor(client) == 0) return null;
    const p = playerOf(client) orelse return null;
    for (p.messages) |m| {
        if (m.answered) break;
    } else return null;
    const us = p.whole.middle() orelse return null;
    return cast(c_int, @min(@divTrunc(us + 500, 1000), 999));
}

/// From a message's making to its answer, with the hold, in milliseconds
pub fn whole(client: *const c.client_t) ?i64 {
    const p = playerOf(client) orelse return null;
    return @divTrunc(p.whole.middle() orelse return null, 1000);
}

/// How long the client's messages are held, in milliseconds
pub fn held(client: *const c.client_t) i64 {
    const p = playerOf(client) orelse return 0;
    return @divTrunc(p.hold, 1000);
}

/// Sends what is held, as the server is about to be busy with another map
pub fn letGo() void {
    if (used()) NetSim_SendAll();
}

/// The same, and holds nothing more, as the server is about to go
pub fn stop() void {
    letGo();
    players = @splat(.{});
}
