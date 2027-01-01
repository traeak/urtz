//! src/server/watch.zig (sv_antiWallhackLog): whose aim it tells about, and
//! whose not.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const watch = @import("watch.zig");

export var sv: c.server_t = undefined;
export var svs: c.serverStatic_t = undefined;
var fps: c.cvar_t = undefined;
export var sv_fps: [*c]c.cvar_t = &fps;
var zero: c.cvar_t = undefined;
export var sv_antiWallhackLead: [*c]c.cvar_t = &zero;
export var sv_antiWallhackSounds: [*c]c.cvar_t = &zero;
var logging: c.cvar_t = undefined;
export var sv_antiWallhackLog: [*c]c.cvar_t = &logging;

var clients: [3]c.client_t = undefined;
var states: [3]c.playerState_t = undefined;
var ents: [3]c.sharedEntity_t = undefined;

export fn SV_GameClientNum(n: c_int) *c.playerState_t {
    return &states[cast(usize, n)];
}
export fn SV_GentityNum(n: c_int) *c.sharedEntity_t {
    return &ents[cast(usize, n)];
}
var walls = true;
export fn CM_SightBetween(_: c_int, _: c_int) void {}
export fn CM_SightLineBlocked(_: *const [3]f32, _: *const [3]f32) c_int {
    return @intFromBool(walls);
}
export fn CM_SightBoxHidden(_: *const [3]f32, _: *const [3]f32, _: *const [3]f32, _: f32) c_int {
    return @intFromBool(walls);
}
var said: usize = 0;
export fn Com_Printf(_: [*:0]const u8, ...) void {
    said += 1;
}

const hide = @import("hide.zig");
const eye = [3]f32{ 0, 0, 26 };
var now: c_int = 0;

/// Client 0 looks at 1, who is 800 away behind a wall; 2 is far to the side
fn start() void {
    now += 100000;
    sv = std.mem.zeroes(c.server_t);
    svs = std.mem.zeroes(c.serverStatic_t);
    clients = @splat(std.mem.zeroes(c.client_t));
    states = @splat(std.mem.zeroes(c.playerState_t));
    ents = @splat(std.mem.zeroes(c.sharedEntity_t));
    zero = std.mem.zeroes(c.cvar_t);
    logging.integer = 1;
    fps.integer = 20;
    svs.clients = &clients;
    svs.numClients = 3;
    walls = true;
    said = 0;
    for (0..3) |i| {
        clients[i].state = c.CS_ACTIVE;
        states[i].clientNum = cast(c_int, i);
        states[i].persistant[c.PERS_TEAM] = if (i == 0) c.TEAM_RED else c.TEAM_BLUE;
        ents[i].s.number = cast(c_int, i);
        ents[i].r.mins = .{ -15, -15, -24 };
        ents[i].r.maxs = .{ 15, 15, 32 };
    }
    ents[1].r.currentOrigin = .{ 800, 0, 0 };
    ents[2].r.currentOrigin = .{ 0, 800, 0 };
}

fn frame() void {
    now += 50;
    sv.time = now;
    for (1..3) |i| _ = hide.hides(&clients[0], &eye, &ents[i]);
    watch.look(&clients[0], &eye);
}

fn aim(at: usize, off: f32) void {
    const o = ents[at].r.currentOrigin;
    states[0].viewangles = .{ 2, std.math.radiansToDegrees(std.math.atan2(o[1], o[0])) + off, 0 };
}

/// Client 1 walks to the side for so many frames of 50 ms, with the aim so
/// many degrees off, and then the aim goes elsewhere
fn follow(frames: usize, step: f32, off: f32) usize {
    said = 0;
    for (0..frames) |_| {
        ents[1].r.currentOrigin[1] += step;
        aim(1, off);
        frame();
    }
    states[0].viewangles = .{ 0, 180, 0 };
    for (0..4) |_| frame();
    return said;
}

test "who follows a hidden enemy is told about, once" {
    start();
    try testing.expectEqual(1, follow(40, 10, 0));
    try testing.expectEqual(1, follow(22, -10, 1));
    start(); // also in a game without teams
    for (&states) |*s| s.persistant[c.PERS_TEAM] = c.TEAM_FREE;
    try testing.expectEqual(1, follow(40, 10, 0));
}

test "who isn't" {
    start();
    try testing.expectEqual(0, follow(15, 10, 0)); // not for long
    try testing.expectEqual(0, follow(40, 0, 0)); // they stand still
    try testing.expectEqual(0, follow(40, 2, 0)); // they hardly move
    try testing.expectEqual(0, follow(40, 10, 3)); // beside them
    start();
    states[1].persistant[c.PERS_TEAM] = c.TEAM_RED;
    try testing.expectEqual(0, follow(40, 10, 0)); // the same team
    start();
    walls = false;
    try testing.expectEqual(0, follow(40, 10, 0)); // in sight
    walls = true;
    try testing.expectEqual(0, follow(30, 10, 0)); // and until a second ago
    try testing.expectEqual(1, follow(45, 10, 0));
    for ([_]usize{ 0, 1 }) |i| {
        start();
        states[i].pm_type = c.PM_DEAD;
        try testing.expectEqual(0, follow(40, 10, 0));
        start();
        states[i].persistant[c.PERS_TEAM] = c.TEAM_SPECTATOR;
        try testing.expectEqual(0, follow(40, 10, 0));
        start();
        states[i].clientNum = 2;
        try testing.expectEqual(0, follow(40, 10, 0));
    }
    start();
    clients[1].state = c.CS_ZOMBIE;
    try testing.expectEqual(0, follow(40, 10, 0));
    for ([_]f32{ -3, 6 }) |pitch| { // over their head, and at the ground before them
        start();
        for (0..40) |_| {
            ents[1].r.currentOrigin[1] += 10;
            aim(1, 0);
            states[0].viewangles[0] = pitch;
            frame();
        }
        states[0].viewangles = .{ 0, 180, 0 };
        for (0..4) |_| frame();
        try testing.expectEqual(0, said);
    }
    start(); // right behind
    said = 0;
    for (0..40) |_| {
        ents[1].r.currentOrigin[1] += 10;
        aim(1, 180);
        states[0].viewangles[0] = 0;
        frame();
    }
    states[0].viewangles = .{ 0, 90, 0 };
    for (0..4) |_| frame();
    try testing.expectEqual(0, said);
    start(); // close by, and far away
    ents[1].r.currentOrigin = .{ 190, -30, 0 };
    try testing.expectEqual(0, follow(40, 4, 0));
    start();
    ents[1].r.currentOrigin = .{ 3200, 0, 0 };
    try testing.expectEqual(0, follow(40, 10, 0));
}

test "the aim may slip for a moment, not longer" {
    for ([_]usize{ 1, 4 }, [_]usize{ 1, 0 }) |frames, want| {
        start();
        said = 0;
        for (0..30) |i| {
            ents[1].r.currentOrigin[1] += 10;
            aim(1, if (15 <= i and i < 15 + frames) 5 else 0);
            frame();
        }
        states[0].viewangles = .{ 0, 180, 0 };
        for (0..4) |_| frame();
        try testing.expectEqual(want, said);
    }
}

test "a new map, and nonsense" {
    start();
    for (0..30) |_| {
        ents[1].r.currentOrigin[1] += 10;
        aim(1, 0);
        frame();
    }
    said = 0;
    const later = now + 1000;
    now = 100;
    states[0].viewangles = .{ 0, 180, 0 };
    frame();
    now = later;
    frame();
    try testing.expectEqual(0, said);
    now = 10_000_000;
    start();
    ents[1].r.currentOrigin = @splat(std.math.nan(f32));
    states[0].viewangles = @splat(std.math.nan(f32));
    for (0..40) |_| frame();
    states[0].viewangles = @splat(std.math.inf(f32));
    for (0..40) |_| frame();
    try testing.expectEqual(0, said);
}
