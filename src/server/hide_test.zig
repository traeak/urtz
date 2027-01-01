//! src/server/hide.zig (sv_antiWallhack): who is sent to whom, with a wall
//! that hides everything on its other side.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const hide = @import("hide.zig");
const view = @import("view.zig");

export var sv: c.server_t = undefined;
export var svs: c.serverStatic_t = undefined;
var fps: c.cvar_t = undefined;
export var sv_fps: [*c]c.cvar_t = &fps;
var lead: c.cvar_t = undefined;
export var sv_antiWallhackLead: [*c]c.cvar_t = &lead;
var sounds: c.cvar_t = undefined;
export var sv_antiWallhackSounds: [*c]c.cvar_t = &sounds;
var hiding: c.cvar_t = undefined;
export var sv_antiWallhack: [*c]c.cvar_t = &hiding;
var logging: c.cvar_t = undefined;
export var sv_antiWallhackLog: [*c]c.cvar_t = &logging;
export fn Com_Printf(_: [*:0]const u8, ...) void {}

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
export fn CM_SightBetween(_: c_int, _: c_int) void {}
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
    logging.integer = 0;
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

test "nobody looks for whom they hear" {
    start();
    wall_end = -10000; // in view
    ents[1].s.event = 31;
    hide.listen();
    looks = 0;
    try testing.expect(sent());
    try testing.expectEqual(0, looks);
    // but for the log, which wants to know who was seen
    logging.integer = 1;
    try testing.expect(sent());
    try testing.expect(0 < looks);
    // and when it is quiet again
    logging.integer = 0;
    sv.time += 5000;
    looks = 0;
    try testing.expect(sent());
    try testing.expect(0 < looks);
    sv.time += 5000;
    wall_end = 10000;
    try testing.expect(!sent());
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

fn reason() hide.Why {
    return hide.why(&clients[0], &.{ -500, 0, 26 }, &ents[1]);
}

test "why someone is sent" {
    defer hide.exact = false;
    for ([_]bool{ false, true }) |exact| {
        hide.exact = exact;
        start();
        try testing.expectEqual(.hidden, reason());
        ents[1].s.event = 39;
        hide.listen();
        try testing.expectEqual(.step, reason());
        ents[1].s.event = 31;
        hide.listen();
        try testing.expectEqual(.step, reason()); // both: a step is sent whatever sv_antiWallhackSounds is
        start();
        ents[1].s.event = 31;
        hide.listen();
        try testing.expectEqual(.sound, reason());
        sounds.value = 900;
        try testing.expectEqual(.hidden, reason());
        start();
        ents[1].s.loopSound = 5;
        try testing.expectEqual(.sound, reason());
        start();
        ents[1].r.currentOrigin = .{ -400, 0, 0 };
        try testing.expectEqual(.near, reason());
        start();
        wall_end = -10000;
        try testing.expectEqual(.in_view, reason());
        wall_end = 10000;
        try testing.expectEqual(.just_seen, reason());
        start();
        states[1].persistant[c.PERS_TEAM] = c.TEAM_RED;
        try testing.expectEqual(.always, reason());
        // behind the wall's end at y = 0 now, past it in time
        start();
        wall_end = 0;
        clients[0].ping = 300;
        states[1].velocity = .{ 0, 1200, 0 };
        ents[1].r.currentOrigin = .{ 500, -200, 0 };
        try testing.expectEqual(if (exact) hide.Why.soon else .in_view, hide.why(&clients[0], &.{ -500, -200, 26 }, &ents[1]));
    }
}

test "to be exact doesn't change who is sent" {
    defer hide.exact = false;
    var results: [2][400]bool = undefined;
    for (&results, [_]bool{ false, true }) |*result, exact| {
        hide.exact = exact;
        start();
        wall_end = 0;
        var random = std.Random.DefaultPrng.init(7);
        var y: f32 = -300;
        for (result) |*r| {
            y = std.math.clamp(y + random.random().float(f32) * 200 - 100, -400, 500);
            ents[1].r.currentOrigin = .{ 500, y, 0 };
            sv.time += 50;
            r.* = hide.hides(&clients[0], &.{ -500, -100, 26 }, &ents[1]);
        }
    }
    try testing.expectEqualSlices(bool, &results[0], &results[1]);
    try testing.expect(std.mem.indexOfScalar(bool, &results[0], true) != null and std.mem.indexOfScalar(bool, &results[0], false) != null);
}

/// What snapshot.zig does for client 0, who is asked about everyone but client 3
fn snapshot() void {
    view.begin(&clients[0]);
    for (1..3) |i| view.note(cast(c_int, i), hide.why(&clients[0], &.{ -500, 0, 26 }, &ents[i]));
    view.end(&clients[0]);
}

fn counts(why: hide.Why) [2]c_int {
    var both: [2]c_int = .{ -1, -1 };
    _ = view.SV_HideViewCounts(@backingInt(why), &both[0], &both[1]);
    return both;
}

test "the view of who is sent" {
    var shown: c.cvar_t = std.mem.zeroes(c.cvar_t);
    view.cvar = &shown;
    defer view.cvar = null;
    start();
    sv.state = c.SS_GAME;
    hiding.integer = 1;
    clients[0].netchan.remoteAddress.type = c.NA_LOOPBACK;
    ents[3].r.currentOrigin = .{ 700, 0, 0 };
    var a: c_int = 0;
    var b: c_int = 0;
    var mins: [3]f32 = undefined;
    var maxs: [3]f32 = undefined;

    // off: nothing
    snapshot();
    try testing.expectEqual(0, view.SV_HideViewCounts(0, &a, &b));
    shown.integer = 1;
    // not for a player over the network
    clients[0].netchan.remoteAddress.type = c.NA_IP;
    snapshot();
    try testing.expectEqual(0, view.SV_HideViewCounts(0, &a, &b));
    try testing.expectEqual(-1, view.SV_HideViewMark(1, sv.time, &mins, &maxs));

    clients[0].netchan.remoteAddress.type = c.NA_LOOPBACK;
    snapshot();
    try testing.expect(!hide.exact); // only for that client's snapshot
    try testing.expectEqual(2, view.SV_HideViewCounts(0, &a, &b));
    try testing.expectEqual([2]c_int{ 1, 1 }, counts(.hidden)); // 1; 2 is a teammate
    try testing.expectEqual([2]c_int{ 1, 1 }, counts(.apart)); // 3, whom nobody asked about
    try testing.expectEqual(-1, view.SV_HideViewMark(0, sv.time, &mins, &maxs));
    try testing.expectEqual(-1, view.SV_HideViewMark(2, sv.time, &mins, &maxs));
    try testing.expectEqual(-1, view.SV_HideViewMark(64, sv.time, &mins, &maxs));

    // a step, and 40 units to the side: the box goes there meanwhile
    sv.time += 50;
    ents[1].s.event = 39;
    ents[1].r.currentOrigin[1] = 40;
    hide.listen();
    snapshot();
    try testing.expectEqual([2]c_int{ 0, 1 }, counts(.hidden));
    try testing.expectEqual([2]c_int{ 1, 1 }, counts(.step));
    for ([_]c_int{ -80, -50, -25, 0, 30 }, [_]f32{ 0, 0, 20, 40, 40 }) |late, y| {
        try testing.expectEqual(@as(c_int, @backingInt(hide.Why.step)), view.SV_HideViewMark(1, sv.time + late, &mins, &maxs));
        try testing.expectEqual([3]f32{ 485, y - 15, -24 }, mins);
        try testing.expectEqual([3]f32{ 515, y + 15, 32 }, maxs);
    }
    // somewhere else at once
    sv.time += 50;
    ents[1].r.currentOrigin[1] = 900;
    snapshot();
    _ = view.SV_HideViewMark(1, sv.time - 50, &mins, &maxs);
    try testing.expectEqual(885, mins[1]);
    // each snapshot counts, and whoever isn't asked about any more is elsewhere
    const walked = counts(.step)[1];
    const elsewhere = counts(.apart)[1];
    snapshot();
    try testing.expectEqual(walked + 1, counts(.step)[1]);
    view.begin(&clients[0]);
    view.end(&clients[0]);
    try testing.expectEqual([2]c_int{ 0, walked + 1 }, counts(.step));
    try testing.expectEqual([2]c_int{ 2, elsewhere + 3 }, counts(.apart));
    // the dead have no box
    states[1].pm_type = c.PM_DEAD;
    snapshot();
    try testing.expectEqual(-1, view.SV_HideViewMark(1, sv.time, &mins, &maxs));

    // another map: from the start again
    sv.time = 100;
    states[1].pm_type = c.PM_NORMAL;
    snapshot();
    try testing.expectEqual(0, counts(.step)[1]);
    hiding.integer = 0;
    try testing.expectEqual(1, view.SV_HideViewCounts(0, &a, &b));
    shown.integer = 0;
    view.check();
    try testing.expectEqual(0, view.SV_HideViewCounts(0, &a, &b));
    for (0..9) |i| try testing.expect(view.SV_HideViewName(cast(c_int, i)) != null);
    try testing.expectEqual(null, view.SV_HideViewName(9)); // src/client/hideview.zig has 9 colours
}
