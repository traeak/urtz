//! src/server/lagcap.zig (sv_maxRewind): what time the game finds when it
//! shoots, and that it is the game's own again right after.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const lagcap = @import("lagcap.zig");

export var sv: c.server_t = undefined;
var cap: c.cvar_t = undefined;
export var sv_maxRewind: [*c]c.cvar_t = &cap;

const size = 7000;
var game: [3][size]u8 align(16) = undefined;
export fn SV_GameClientNum(n: c_int) [*c]c.playerState_t {
    return @ptrCast(@alignCast(&game[cast(usize, n)]));
}
var said: usize = 0;
export fn Com_Printf(_: [*:0]const u8, ...) void {
    said += 1;
}

fn at(client: usize, offset: usize) *align(1) c_int {
    return @ptrCast(&game[client][offset]);
}
const now = 50000;

fn unlink(num: c_int) void {
    var ent = std.mem.zeroes(c.sharedEntity_t);
    ent.s.number = num;
    lagcap.unlinked(&ent);
}

/// Client 1's move from `ago` milliseconds ago is being run
fn start(ago: c_int, nudge: c_int) void {
    sv = std.mem.zeroes(c.server_t);
    sv.gameClientSize = size;
    sv.time = now;
    cap = std.mem.zeroes(c.cvar_t);
    cap.integer = 150;
    for (&game) |*client| @memset(client, 0);
    for (0..3) |i| at(i, lagcap.command_time).* = now - ago;
    at(1, lagcap.nudge).* = nudge;
    said = 0;
    lagcap.begin(1, now - ago);
}

/// How long ago the game shoots at
fn shoot() c_int {
    unlink(1);
    const then = at(1, lagcap.command_time).* - at(1, lagcap.nudge).*;
    lagcap.restore();
    return now - then;
}

test "a shot goes back no further than sv_maxRewind" {
    for ([_][3]c_int{
        .{ 0, 0, 0 },      .{ 60, 0, 60 },    .{ 149, 0, 149 },  .{ 150, 0, 150 },
        .{ 151, 0, 150 },  .{ 400, 0, 150 },  .{ 5000, 0, 150 },
        // the nudge is part of it
        .{ 60, 50, 110 },
        .{ 100, 50, 150 }, .{ 101, 50, 150 }, .{ 400, 50, 150 }, .{ -20, 0, -20 },
    }) |t| {
        start(t[0], t[1]);
        try testing.expectEqual(t[2], shoot());
        // twice in a move
        try testing.expectEqual(t[2], shoot());
        // the game's own again
        try testing.expectEqual(now - t[0], at(1, lagcap.command_time).*);
        try testing.expectEqual(t[1], at(1, lagcap.nudge).*);
        try testing.expectEqual(0, said);
        lagcap.end();
    }
}

test "0 turns it off, and another cap holds" {
    start(400, 0);
    cap.integer = 0;
    try testing.expectEqual(400, shoot());
    cap.integer = -1;
    try testing.expectEqual(400, shoot());
    cap.integer = 250;
    try testing.expectEqual(250, shoot());
    cap.integer = 20;
    at(1, lagcap.nudge).* = 50;
    try testing.expectEqual(20, shoot());
    lagcap.end();
}

test "nothing else is touched" {
    start(400, 0);
    // others that are unlinked in the move, and any outside one
    const before = game;
    unlink(0);
    unlink(2);
    unlink(500);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&game));
    lagcap.end();
    unlink(1);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&game));
    // only the one number while it shoots
    lagcap.begin(1, now - 400);
    unlink(1);
    at(1, lagcap.command_time).* = now - 400;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&game));
    lagcap.end();
}

test "the end of the move gives it back too, and an error's leftover isn't written" {
    start(400, 0);
    unlink(1);
    try testing.expectEqual(now - 150, at(1, lagcap.command_time).*);
    lagcap.end();
    try testing.expectEqual(now - 400, at(1, lagcap.command_time).*);

    lagcap.begin(1, now - 400);
    unlink(1); // the game ends here with an error; another map loads
    at(1, lagcap.command_time).* = 7;
    lagcap.begin(2, now - 400);
    lagcap.restore();
    try testing.expectEqual(7, at(1, lagcap.command_time).*);
    lagcap.end();
}

test "another game is left alone, and it is said once" {
    // the time isn't the move's
    start(400, 0);
    lagcap.reset();
    lagcap.begin(1, now - 400);
    at(1, lagcap.command_time).* = 12;
    const before = game;
    for (0..9) |_| unlink(1);
    try testing.expectEqual(0, said);
    for (0..30) |_| unlink(1);
    try testing.expectEqual(1, said);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&game));
    // and again for the next game
    lagcap.reset();
    lagcap.begin(1, now - 400);
    for (0..30) |_| unlink(1);
    try testing.expectEqual(2, said);
    // a nudge that can't be one
    start(400, 51);
    try testing.expectEqual(451, shoot());
    start(400, -1);
    try testing.expectEqual(399, shoot());
    // too small to have it
    start(400, 0);
    sv.gameClientSize = lagcap.command_time + 3;
    try testing.expectEqual(400, shoot());
    lagcap.end();
}

test "respawning isn't another game" {
    start(400, 0);
    lagcap.reset();
    lagcap.begin(1, now - 400);
    at(1, lagcap.command_time).* = 0;
    for (0..3) |_| unlink(1);
    at(1, lagcap.command_time).* = now - 400;
    try testing.expectEqual(150, shoot());
    at(1, lagcap.command_time).* = 0;
    for (0..50) |_| unlink(1);
    try testing.expectEqual(0, said);
    lagcap.end();
}

test "nothing is left of a move when the game is loaded again" {
    start(400, 0);
    unlink(1); // an error ends the move here
    at(1, lagcap.command_time).* = now - 400;
    lagcap.reset();
    const before = game;
    unlink(1);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&game));
}
