//! src/server/pingfloor.zig (sv_pingFloor): how long each client's messages
//! are held, with a clock and a network of the test's own.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const pingfloor = @import("pingfloor.zig");

export var svs: c.serverStatic_t = undefined;
var fps: c.cvar_t = undefined;
export var sv_fps: [*c]c.cvar_t = &fps;
var least: c.cvar_t = undefined;
export var sv_pingFloor: [*c]c.cvar_t = &least;
var clients: [3]c.client_t = undefined;
// for sv_fairMode, which is off here: src/server/fairmode_test.zig tests it
export var sv: c.server_t = undefined;
export var sv_maxRewind: [*c]c.cvar_t = null;
export var com_dedicated: [*c]c.cvar_t = null;
export fn SV_GetClientTeam(_: c_int) c_int {
    unreachable;
}

var now: i64 = 0;
var until: i64 = 0;
var let_go: usize = 0;
export fn NetSim_Now() i64 {
    return now;
}
export fn NetSim_HoldUntil(us: i64) void {
    until = us;
}
export fn NetSim_SendAll() void {
    let_go += 1;
}

fn start(floor: c_int) void {
    svs = std.mem.zeroes(c.serverStatic_t);
    clients = @splat(std.mem.zeroes(c.client_t));
    svs.clients = &clients;
    svs.numClients = clients.len;
    fps = std.mem.zeroes(c.cvar_t);
    fps.integer = 20;
    least = std.mem.zeroes(c.cvar_t);
    least.integer = floor;
    pingfloor.stop();
    let_go = 0;
    now = 1_000_000;
    until = 0;
    for (&clients, 1..) |*cl, i| {
        cl.state = c.CS_ACTIVE;
        cl.challenge = cast(c_int, i * 77);
        cl.netchan.remoteAddress.type = c.NA_IP;
        cl.netchan.outgoingSequence = 1;
        cl.snapshotMsec = 50;
    }
}

/// A message to the client: when it leaves
fn send(cl: *c.client_t) i64 {
    pingfloor.begin(cl);
    const leaves = @max(until, now);
    pingfloor.end();
    std.debug.assert(until == 0);
    cl.netchan.outgoingSequence += 1;
    return leaves;
}

/// So many snapshots, answered after way microseconds, and once more later;
/// how long the last was held
fn play(cl: *c.client_t, way: i64, times: usize) i64 {
    var held: i64 = 0;
    for (0..times) |_| {
        const at = now;
        const leaves = send(cl);
        held = leaves - at;
        now = leaves + way;
        pingfloor.answer(cl, cl.netchan.outgoingSequence - 1);
        now += 10_000;
        pingfloor.answer(cl, cl.netchan.outgoingSequence - 1);
        now = @max(now, at + 50_000);
    }
    return held;
}

test "a low ping is brought up to the floor, and stays there" {
    start(50);
    try testing.expectEqual(null, pingfloor.ping(&clients[0]));
    try testing.expectEqual(0, play(&clients[0], 12_000, 8));
    try testing.expectEqual(1000, play(&clients[0], 12_000, 1)); // a little at a time
    try testing.expectEqual(38_000, play(&clients[0], 12_000, 100));
    try testing.expectEqual(38_000, play(&clients[0], 12_000, 100));
    try testing.expectEqual(50, pingfloor.ping(&clients[0]).?);
    // the way gets longer
    try testing.expectEqual(20_000, play(&clients[0], 30_000, 100));
    try testing.expectEqual(50, pingfloor.ping(&clients[0]).?);
}

test "a high ping isn't held" {
    start(50);
    try testing.expectEqual(0, play(&clients[0], 50_000, 100));
    try testing.expectEqual(0, play(&clients[0], 120_000, 100));
    try testing.expectEqual(120, pingfloor.ping(&clients[0]).?);
}

test "each client has its own" {
    start(50);
    for (0..100) |_| {
        _ = play(&clients[0], 5_000, 1);
        _ = play(&clients[1], 80_000, 1);
    }
    try testing.expectEqual(45_000, play(&clients[0], 5_000, 1));
    try testing.expectEqual(0, play(&clients[1], 80_000, 1));
}

test "a few late answers change nothing" {
    start(50);
    _ = play(&clients[0], 10_000, 100);
    try testing.expectEqual(40_000, play(&clients[0], 300_000, 6));
    try testing.expectEqual(40_000, play(&clients[0], 10_000, 1));
}

test "who isn't held" {
    // no floor
    start(0);
    try testing.expectEqual(0, play(&clients[0], 5_000, 100));
    try testing.expectEqual(null, pingfloor.ping(&clients[0]));
    start(-50);
    try testing.expectEqual(0, play(&clients[0], 5_000, 100));
    // the server's own player, and a bot
    for ([_]c_uint{ c.NA_LOOPBACK, c.NA_BOT }) |kind| {
        start(50);
        clients[0].netchan.remoteAddress.type = kind;
        try testing.expectEqual(0, play(&clients[0], 5_000, 100));
        try testing.expectEqual(null, pingfloor.ping(&clients[0]));
    }
    // who isn't in the game yet, whatever was before
    start(50);
    _ = play(&clients[0], 5_000, 100);
    clients[0].state = c.CS_PRIMED;
    now += 1_000_000;
    try testing.expectEqual(0, play(&clients[0], 5_000, 10));
}

test "messages stay in their order" {
    start(50);
    _ = play(&clients[0], 5_000, 100);
    const first = send(&clients[0]);
    try testing.expectEqual(now + 45_000, first);
    clients[0].state = c.CS_PRIMED; // another map: at once, but for those that wait
    now += 1_000;
    try testing.expectEqual(first, send(&clients[0]));
}

test "the parts of a message are one" {
    start(50);
    _ = play(&clients[0], 20_000, 100);
    for (0..40) |_| {
        const at = now;
        for (0..3) |_| { // 10 ms apart
            pingfloor.begin(&clients[0]);
            now += 10_000;
        }
        const leaves = until;
        pingfloor.end();
        clients[0].netchan.outgoingSequence += 1;
        now = leaves + 20_000;
        pingfloor.answer(&clients[0], clients[0].netchan.outgoingSequence - 1);
        now = at + 100_000;
    }
    // the way back is counted from the last, the ping from the first
    try testing.expectEqual(30_000, play(&clients[0], 20_000, 1));
    try testing.expectEqual(70, pingfloor.ping(&clients[0]).?);
}

test "answers to what wasn't sent, or hasn't left, don't count" {
    start(50);
    for (0..100) |i| {
        const at = now;
        const leaves = send(&clients[0]);
        pingfloor.answer(&clients[0], clients[0].netchan.outgoingSequence + 3);
        pingfloor.answer(&clients[0], clients[0].netchan.outgoingSequence - 40);
        pingfloor.answer(&clients[0], -1);
        if (at < leaves) pingfloor.answer(&clients[0], clients[0].netchan.outgoingSequence - 1); // not yet
        now = leaves + 5_000;
        pingfloor.answer(&clients[0], clients[0].netchan.outgoingSequence - 1 - c.PACKET_BACKUP); // kept in the same place
        now = leaves + 20_000;
        pingfloor.answer(&clients[0], clients[0].netchan.outgoingSequence - 1);
        now = at + 100_000;
        if (i == 99) try testing.expectEqual(30_000, leaves - at);
    }
}

test "the most there is" {
    start(5000);
    _ = play(&clients[0], 10_000, 1000);
    try testing.expectEqual(140_000, play(&clients[0], 10_000, 1));
    // 16 snapshots of 8 ms
    start(200);
    fps.integer = 125;
    clients[0].snapshotMsec = 8;
    _ = play(&clients[0], 10_000, 1000);
    try testing.expectEqual(118_000, play(&clients[0], 10_000, 1));
}

test "who no longer answers has no ping" {
    start(50);
    _ = play(&clients[0], 5_000, 100);
    for (0..c.PACKET_BACKUP - 1) |_| {
        _ = send(&clients[0]);
        now += 50_000;
    }
    try testing.expectEqual(50, pingfloor.ping(&clients[0]).?);
    _ = send(&clients[0]);
    try testing.expectEqual(null, pingfloor.ping(&clients[0]));
}

test "someone else in the slot starts anew" {
    start(50);
    _ = play(&clients[0], 5_000, 100);
    clients[0].challenge += 1;
    clients[0].netchan.outgoingSequence = 1;
    now += 1_000_000;
    try testing.expectEqual(0, play(&clients[0], 5_000, 1));
    try testing.expectEqual(null, pingfloor.ping(&clients[0]));
}

test "nothing is held once the server goes" {
    start(50);
    _ = play(&clients[0], 5_000, 100);
    pingfloor.stop();
    try testing.expectEqual(1, let_go);
    try testing.expectEqual(now, send(&clients[0]));
    least.integer = 0;
    pingfloor.letGo();
    try testing.expectEqual(1, let_go);
}
