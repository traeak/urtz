//! src/server/hide.zig (sv_antiWallhack): who is sent to whom, with a wall
//! that hides everything on its other side.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const hide = @import("hide.zig");

export var sv: c.server_t = undefined;
export var svs: c.serverStatic_t = undefined;
var fps: c.cvar_t = undefined;
export var sv_fps: [*c]c.cvar_t = &fps;
var lead: c.cvar_t = undefined;
export var sv_antiWallhackLead: [*c]c.cvar_t = &lead;
var sounds: c.cvar_t = undefined;
export var sv_antiWallhackSounds: [*c]c.cvar_t = &sounds;

var clients: [4]c.client_t = undefined;
var states: [4]c.playerState_t = undefined;
var ents: [8]c.sharedEntity_t = undefined;

export fn SV_GameClientNum(n: c_int) *c.playerState_t {
    return &states[cast(usize, n)];
}
export fn SV_GentityNum(n: c_int) *c.sharedEntity_t {
    return &ents[cast(usize, n)];
}

/// the wall is at x = 0, from y = -infinity to this
var wall_end: f32 = 0;
var looks: usize = 0;

fn past(from: *const [3]f32, x: f32, y: f32) bool {
    if ((from[0] < 0) == (x < 0)) return false;
    const t = from[0] / (from[0] - x);
    return from[1] + (y - from[1]) * t < wall_end;
}
export fn CM_SightLineBlocked(from: *const [3]f32, to: *const [3]f32) c_int {
    return @intFromBool(past(from, to[0], to[1]));
}
export fn CM_SightBoxHidden(from: *const [3]f32, mins: *const [3]f32, maxs: *const [3]f32, _: f32) c_int {
    looks += 1;
    for ([_]f32{ mins[0], maxs[0] }) |x| for ([_]f32{ mins[1], maxs[1] }) |y| if (!past(from, x, y)) return 0;
    return 1;
}

/// Client 0 on one side of the wall, client 1 on the other, in different teams
fn start() void {
    sv = std.mem.zeroes(c.server_t);
    svs = std.mem.zeroes(c.serverStatic_t);
    clients = @splat(std.mem.zeroes(c.client_t));
    states = @splat(std.mem.zeroes(c.playerState_t));
    ents = @splat(std.mem.zeroes(c.sharedEntity_t));
    svs.clients = &clients;
    svs.numClients = clients.len;
    fps.integer = 20;
    lead.value = 50;
    sounds.value = 0;
    // long after anything a test before this left behind
    time += 100000;
    sv.time = time;
    wall_end = 10000;
    for (&clients, &states, 0..) |*client, *ps, i| {
        client.state = c.CS_ACTIVE;
        client.ping = 50;
        ps.clientNum = cast(c_int, i);
        ps.persistant[c.PERS_TEAM] = if (i % 2 == 0) c.TEAM_RED else c.TEAM_BLUE;
    }
    for (&ents, 0..) |*e, i| {
        e.s.number = cast(c_int, i);
        e.r.mins = .{ -15, -15, -24 };
        e.r.maxs = .{ 15, 15, 32 };
    }
    ents[1].r.currentOrigin = .{ 500, 0, 0 };
    hide.listen();
    sv.time += 1000;
}
var time: c_int = 0;

fn sent() bool {
    return !hide.hides(&clients[0], &.{ -500, 0, 26 }, &ents[1]);
}

test "an enemy behind a wall isn't sent, and one in view is" {
    start();
    try testing.expect(!sent());
    wall_end = -10000;
    try testing.expect(sent());
}

test "who is always sent" {
    start();
    states[1].persistant[c.PERS_TEAM] = c.TEAM_RED;
    try testing.expect(sent()); // the same team
    states[0].persistant[c.PERS_TEAM] = c.TEAM_FREE;
    states[1].persistant[c.PERS_TEAM] = c.TEAM_FREE;
    try testing.expect(!sent()); // everyone for themselves
    states[0].persistant[c.PERS_TEAM] = c.TEAM_SPECTATOR;
    try testing.expect(sent());

    start();
    states[0].pm_type = c.PM_DEAD;
    try testing.expect(sent());
    states[0].pm_type = c.PM_NORMAL;
    try testing.expect(!sent());
    states[0].clientNum = 2; // follows someone
    try testing.expect(sent());

    start();
    clients[1].state = c.CS_ZOMBIE;
    try testing.expect(sent());
    start(); // not a player
    ents[1].s.number = 5;
    try testing.expect(sent());
    start(); // close by
    ents[1].r.currentOrigin = .{ -400, 0, 0 };
    try testing.expect(sent());
    start(); // where the game left nonsense
    ents[1].r.currentOrigin = .{ std.math.nan(f32), 0, 0 };
    try testing.expect(sent());
    start();
    ents[1].r.currentOrigin = .{ 500, 0, 0 };
    states[1].velocity = .{ 0, 1e30, 0 };
    wall_end = std.math.inf(f32); // there is no looking at that box
    try testing.expect(sent());
}

test "someone seen stays for half a second" {
    start();
    wall_end = -10000;
    try testing.expect(sent());
    wall_end = 10000;
    sv.time += 500;
    try testing.expect(sent());
    sv.time += 1;
    try testing.expect(!sent());
    // and as long as they are in view, without looking every time
    wall_end = -10000;
    try testing.expect(sent());
    looks = 0;
    for (0..40) |_| {
        sv.time += 50;
        try testing.expect(sent());
    }
    try testing.expect(0 < looks and looks < 10);
    wall_end = 10000;
    sv.time += 200;
    try testing.expect(sent());
    // the time starts again with a new map
    sv.time = 10;
    try testing.expect(!sent());
}

test "sounds" {
    start();
    ents[1].s.event = 39;
    hide.listen();
    try testing.expect(sent());
    sv.time += 500;
    hide.listen();
    try testing.expect(sent());
    sv.time += 1;
    try testing.expect(!sent());
    ents[1].s.event = 39 | 0x100; // the same again
    hide.listen();
    try testing.expect(sent());
    ents[1].r.currentOrigin[0] = 1100; // too far away to hear
    try testing.expect(!sent());
    ents[1].r.currentOrigin[0] = 500;
    sv.time += 1000;
    try testing.expect(!sent());
    ents[1].s.loopSound = 3;
    try testing.expect(sent());
}

fn sentPast() bool {
    return !hide.hides(&clients[0], &.{ -500, -200, 26 }, &ents[1]);
}

/// Whether someone so far away is sent just after this event
fn heardFrom(event: c_int, away: f32) !bool {
    start();
    ents[1].r.currentOrigin[0] = away - 500;
    ents[1].s.event = event;
    hide.listen();
    const was = sent();
    sv.time += 501;
    try testing.expect(!sent());
    return was;
}

test "how far away each sound is heard" {
    // a footstep, and new ones; a shot and others
    for ([_]c_int{ 39, 39 | 0x100, 39 | 0x300, 1, 3, 5 }) |event| {
        try testing.expect(try heardFrom(event, 1570));
        try testing.expect(!try heardFrom(event, 1590));
    }
    for ([_]c_int{ 6, 31, 38, 40, 99 | 0x100 }) |event| {
        try testing.expect(try heardFrom(event, 3100));
        try testing.expect(!try heardFrom(event, 3120));
    }
    // a shot, and a step after it
    start();
    ents[1].r.currentOrigin[0] = 2000;
    ents[1].s.event = 31;
    hide.listen();
    sv.time += 50;
    ents[1].s.event = 39;
    hide.listen();
    try testing.expect(sent());
}

test "sv_antiWallhackSounds: only footsteps are heard further away" {
    for ([_]struct { event: c_int, away: f32, most: f32, want: bool }{
        .{ .event = 31, .away = 900, .most = 1000, .want = true },
        .{ .event = 31, .away = 1100, .most = 1000, .want = false },
        .{ .event = 99, .away = 1100, .most = 1000, .want = false },
        .{ .event = 39, .away = 1100, .most = 1000, .want = true },
        .{ .event = 39, .away = 1600, .most = 1000, .want = false },
        .{ .event = 39, .away = 1500, .most = 1, .want = true },
        .{ .event = 31, .away = 3200, .most = 5000, .want = false },
        .{ .event = 31, .away = 3000, .most = -1, .want = true },
    }) |case| {
        start();
        sounds.value = case.most;
        ents[1].r.currentOrigin[0] = case.away - 500;
        ents[1].s.event = case.event;
        hide.listen();
        try testing.expectEqual(case.want, sent());
    }
    start();
    ents[1].s.loopSound = 3;
    try testing.expect(sent());
    sounds.value = 900;
    try testing.expect(!sent());
    sounds.value = 0;
    ents[1].r.currentOrigin[0] = 1500;
    try testing.expect(!sent());
}

test "sv_antiWallhackLead: how much before" {
    start(); // no more than half a second
    wall_end = 0;
    clients[0].ping = 0;
    lead.value = 5000;
    states[1].velocity = .{ 0, 100, 0 };
    ents[1].r.currentOrigin = .{ 500, 21, 0 };
    try testing.expect(!sentPast());
    // 110 units from the corner, at 1000 a second: 110 ms, of which the frame is 50
    for ([_][2]f32{ .{ 0, 0 }, .{ 40, 0 }, .{ 80, 1 }, .{ 500, 1 }, .{ -50, 0 }, .{ std.math.nan(f32), 0 } }) |case| {
        start();
        wall_end = 0;
        clients[0].ping = 0;
        lead.value = case[0];
        states[1].velocity = .{ 0, 1000, 0 };
        ents[1].r.currentOrigin = .{ 500, 21, 0 };
        try testing.expectEqual(case[1] != 0, sentPast());
    }
}

test "who is about to come into view is sent before" {
    // past the wall's end at y = 0; the eye is at -200, the player's box ends at -167
    for ([_]struct { vec: [3]f32, ping: c_int, viewer: bool, want: bool }{
        .{ .vec = .{ 0, 0, 0 }, .ping = 50, .viewer = false, .want = false },
        .{ .vec = .{ 0, 300, 0 }, .ping = 50, .viewer = false, .want = false }, // not in time
        .{ .vec = .{ 0, 1200, 0 }, .ping = 300, .viewer = false, .want = true },
        .{ .vec = .{ 0, 1200, 0 }, .ping = 0, .viewer = false, .want = false },
        .{ .vec = .{ 0, -1200, 0 }, .ping = 300, .viewer = false, .want = false }, // away from it
        .{ .vec = .{ 0, 1100, 0 }, .ping = 300, .viewer = true, .want = true },
        .{ .vec = .{ 0, 1100, 0 }, .ping = 0, .viewer = true, .want = false },
    }) |case| {
        start();
        wall_end = 0;
        clients[0].ping = case.ping;
        states[if (case.viewer) 0 else 1].velocity = case.vec;
        ents[1].r.currentOrigin = .{ 500, -200, 0 };
        try testing.expectEqual(case.want, !hide.hides(&clients[0], &.{ -500, -200, 26 }, &ents[1]));
    }
    // a step to the side is enough
    start();
    wall_end = 0;
    ents[1].r.currentOrigin = .{ 500, -30, 0 };
    try testing.expect(!hide.hides(&clients[0], &.{ -500, -15, 26 }, &ents[1]));
    try testing.expect(hide.hides(&clients[2], &.{ -500, -60, 26 }, &ents[1]));
}
