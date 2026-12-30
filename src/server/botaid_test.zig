//! src/server/botaid.zig (bot_smarter): when shut ways open again, and what is
//! added to a bot's moves, in a world of the test's own.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const botaid = @import("botaid.zig");

export var svs: c.serverStatic_t = undefined;
var smarter: c.cvar_t = undefined;
var clients: [3]c.client_t = undefined;
var states: [3]c.playerState_t = undefined;
export fn SV_GameClientNum(n: c_int) [*c]c.playerState_t {
    return &states[cast(usize, n)];
}

/// The world: a floor at 0 up to `ledge`, a wall at `wall` (both along x), and
/// whether something is between the players
var ledge: f32 = undefined;
var wall: f32 = undefined;
var hidden: bool = undefined;
export fn SV_Trace(tr: *c.trace_t, start: [*c]f32, mins: [*c]f32, _: [*c]f32, end: [*c]f32, _: c_int, mask: c_int, _: c_int) void {
    tr.* = std.mem.zeroes(c.trace_t);
    tr.fraction = 1;
    tr.entityNum = c.ENTITYNUM_NONE;
    if (mask == c.CONTENTS_SOLID) {
        if (hidden) tr.fraction = 0.5;
    } else if (mins != null) {
        if (wall < end[0]) tr.fraction = @max((wall - start[0]) / (end[0] - start[0]), 0);
    } else if (end[2] < 0 and start[0] < ledge) {
        tr.fraction = start[2] / (start[2] - end[2]);
    }
}

test "a number is only changed in the code it is meant for" {
    var code = [_]u8{ 1, 2, 8, 1, 0, 0, 0, 33, 12 };
    const was = code;
    const fix: botaid.Fix = .{ .crc = std.hash.Crc32.hash(&code), .at = 2, .was = 1, .is = 2 };
    // another version of the game
    code[8] = 13;
    try testing.expect(!fix.apply(&code));
    code[8] = 12;
    // the wrong place, another number there, or past the end
    for ([_]botaid.Fix{
        .{ .crc = fix.crc, .at = 1, .was = 1, .is = 2 },
        .{ .crc = fix.crc, .at = 1, .was = 0x108, .is = 2 },
        .{ .crc = fix.crc, .at = 2, .was = 3, .is = 2 },
        .{ .crc = fix.crc, .at = 5, .was = 0, .is = 2 },
        .{ .crc = fix.crc, .at = 100, .was = 1, .is = 2 },
    }) |wrong| try testing.expect(!wrong.apply(&code));
    try testing.expectEqualSlices(u8, &was, &code);

    try testing.expect(fix.apply(&code));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 8, 2, 0, 0, 0, 33, 12 }, &code);
    // (not twice)
    try testing.expect(!fix.apply(&code));

    // nor any other game, whatever bot_smarter is
    begin(7);
    try testing.expect(!botaid.fixGame(&code));
}

test "who has a flag hurries home" {
    begin(7);
    var has: [256]c_int = @splat(1);
    has[botaid.inventory.red_flag] = 0;
    has[botaid.inventory.blue_flag] = 0;
    botaid.flags_known = true;
    try testing.expect(!botaid.hurries(&has));
    try testing.expect(!botaid.hurries(null));
    for ([_]usize{ 3, 4 }) |flag| {
        has[flag] = 1;
        defer has[flag] = 0;
        begin(7);
        try testing.expect(botaid.hurries(&has));
        // whichever help is on, but not as the game has it
        begin(1);
        try testing.expect(botaid.hurries(&has));
        begin(0);
        try testing.expect(!botaid.hurries(&has));
        // another game may have other things there
        begin(7);
        botaid.flags_known = false;
        try testing.expect(!botaid.hurries(&has));
        botaid.flags_known = true;
    }
    var other = [_]u8{ 8, 1, 0, 0, 0 };
    try testing.expect(!botaid.fixGame(&other));
    try testing.expect(!botaid.flags_known);
}

fn begin(helps: c_int) void {
    svs = std.mem.zeroes(c.serverStatic_t);
    clients = @splat(std.mem.zeroes(c.client_t));
    states = @splat(std.mem.zeroes(c.playerState_t));
    svs.clients = &clients;
    svs.numClients = clients.len;
    svs.time = 100000;
    smarter = std.mem.zeroes(c.cvar_t);
    smarter.integer = helps;
    botaid.cvar = &smarter;
    botaid.forget();
    ledge = 10000;
    wall = 10000;
    hidden = true;
    opened = 0;
    for (&clients, &states, 0..) |*cl, *ps, i| {
        cl.state = c.CS_ACTIVE;
        ps.pm_type = c.PM_NORMAL;
        ps.origin = .{ 0, 0, 24 };
        ps.stats[botaid.stat.health] = 100;
        ps.stats[botaid.stat.stamina] = 30000;
        ps.persistant[c.PERS_TEAM] = if (i == 1) c.TEAM_BLUE else c.TEAM_RED;
    }
}

fn move(ahead: i8, right: i8) c.usercmd_t {
    var cmd = std.mem.zeroes(c.usercmd_t);
    cmd.forwardmove = ahead;
    cmd.rightmove = right;
    return cmd;
}

/// Bot 0's move after a while in which nothing happens
fn thought(from: c.usercmd_t) c.usercmd_t {
    var cmd = from;
    for (0..30) |_| {
        svs.time += 50;
        cmd = from;
        botaid.think(0, &cmd);
    }
    return cmd;
}

fn sprints(cmd: c.usercmd_t) bool {
    return cmd.buttons & botaid.key.sprint != 0;
}

var opened: usize = 0;
var opened_area: c_int = 0;
fn enable(area: c_int, on: c_int) callconv(.c) c_int {
    std.debug.assert(on == 1);
    opened += 1;
    opened_area = area;
    return 0;
}

/// Milliseconds until something is opened, up to a minute
fn wait() ?c_int {
    const from = svs.time;
    const before = opened;
    while (svs.time - from < 60000) {
        svs.time += 50;
        botaid.frame(enable);
        if (opened != before) return svs.time - from;
    }
    return null;
}

test "a shut way opens again, later if it is soon shut again" {
    begin(1);
    try testing.expectEqual(null, wait());
    var least: c_int = 5000;
    for (0..5) |_| {
        botaid.enabled(7, 0);
        const t = wait().?;
        try testing.expect(least <= t and t <= least + 1000);
        try testing.expectEqual(7, opened_area);
        least = @min(least * 2, 40000);
    }
    try testing.expectEqual(null, wait());
    // a minute later it is as if for the first time
    botaid.enabled(7, 0);
    try testing.expect(wait().? <= 6000);
}

test "shut while shut doesn't make it longer; the game's own opening ends it; asking does nothing" {
    begin(1);
    botaid.enabled(7, 0);
    svs.time += 4000;
    botaid.enabled(7, 0);
    try testing.expect(wait().? <= 2000);

    begin(1);
    botaid.enabled(7, 0);
    botaid.enabled(7, 1);
    botaid.enabled(8, -1);
    botaid.enabled(9, 1);
    botaid.enabled(0, 0);
    try testing.expectEqual(null, wait());
}

test "another map's ways are forgotten, and more than fit do no harm" {
    begin(1);
    botaid.enabled(7, 0);
    botaid.forget();
    try testing.expectEqual(null, wait());
    for (1..1000) |i| botaid.enabled(cast(c_int, i), 0);
    _ = wait();
    try testing.expectEqual(256, opened);
    // those just opened are kept, for how long they stay shut the next time
    botaid.enabled(6000, 0);
    try testing.expectEqual(null, wait());
    // there is room again after a while
    svs.time += 20000;
    botaid.enabled(5000, 0);
    try testing.expect(wait() != null);
    try testing.expectEqual(5000, opened_area);
}

test "off, nothing is done" {
    for ([_]c_int{ 0, 2 | 4 }) |helps| {
        begin(helps);
        botaid.enabled(7, 0);
        try testing.expectEqual(null, wait());
    }
    for ([_]c_int{ 0, 1 }) |helps| {
        begin(helps);
        states[0].stats[botaid.stat.wounds] = botaid.wound.bleeds;
        try testing.expectEqual(move(127, 0), thought(move(127, 0)));
    }
}

test "sprints on a long free way, turned to where it goes" {
    begin(2);
    try testing.expectEqual(127, thought(move(127, 0)).forwardmove);
    try testing.expect(sprints(thought(move(127, 0))));
    const cmd = thought(move(100, 60));
    try testing.expect(sprints(cmd));
    try testing.expectEqual(127, cmd.forwardmove);
    try testing.expectEqual(0, cmd.rightmove);
    // to the right is a smaller yaw: 31 degrees
    try testing.expectApproxEqAbs(@as(f32, 360 - 30.96), @as(f32, @floatFromInt(cmd.angles[1])) * 360 / 65536, 0.02);
}

test "doesn't sprint" {
    const go = move(127, 0);
    begin(2);
    for ([_]c.usercmd_t{ move(0, 0), move(60, 0), move(-127, 0), move(0, 127), move(70, 127) }) |cmd|
        try testing.expectEqual(cmd, thought(cmd));
    var cmd = go;
    cmd.upmove = 127;
    try testing.expectEqual(cmd, thought(cmd));
    cmd = go;
    cmd.buttons = botaid.key.reload;
    try testing.expectEqual(cmd, thought(cmd));
    cmd.buttons = botaid.key.attack;
    try testing.expectEqual(cmd, thought(cmd));
    // hurt, in the air, dead, following someone
    states[0].stats[botaid.stat.wounds] = botaid.wound.limps;
    try testing.expectEqual(go, thought(go));
    begin(2);
    states[0].groundEntityNum = c.ENTITYNUM_NONE;
    try testing.expectEqual(go, thought(go));
    begin(2);
    states[0].stats[botaid.stat.health] = 0;
    try testing.expectEqual(go, thought(go));
    begin(2);
    states[0].pm_type = c.PM_SPECTATOR;
    try testing.expectEqual(go, thought(go));
    // near a wall, or where the floor ends
    begin(2);
    wall = 200;
    try testing.expectEqual(go, thought(go));
    begin(2);
    ledge = 200;
    try testing.expectEqual(go, thought(go));
    // an enemy in sight, but not a friend, nor a dead or watching enemy
    begin(2);
    hidden = false;
    try testing.expectEqual(go, thought(go));
    states[1].stats[botaid.stat.health] = 0;
    try testing.expect(sprints(thought(go)));
    states[1].stats[botaid.stat.health] = 100;
    states[1].persistant[c.PERS_TEAM] = c.TEAM_SPECTATOR;
    try testing.expect(sprints(thought(go)));
    // everyone for themselves
    for (&states) |*ps| ps.persistant[c.PERS_TEAM] = c.TEAM_FREE;
    try testing.expectEqual(go, thought(go));
}

test "sprinting goes on closer to a wall and with less breath than it begins" {
    const go = move(127, 0);
    begin(2);
    wall = 200;
    try testing.expect(!sprints(thought(go)));
    wall = 300;
    try testing.expect(sprints(thought(go)));
    wall = 200;
    states[0].stats[botaid.stat.stamina] = 7000;
    try testing.expect(sprints(thought(go)));
    wall = 100;
    try testing.expect(!sprints(thought(go)));
    wall = 300;
    try testing.expect(!sprints(thought(go)));
    states[0].stats[botaid.stat.stamina] = 16000;
    try testing.expect(sprints(thought(go)));
    states[0].stats[botaid.stat.stamina] = 5000;
    try testing.expect(!sprints(thought(go)));
}

test "bandages when hurt and no enemy is in sight, without shooting or jumping" {
    var cmd = move(127, 0);
    cmd.upmove = 127;
    cmd.buttons = botaid.key.reload;
    for ([_]c_int{ botaid.wound.bleeds, botaid.wound.limps }) |w| {
        begin(2 | 4);
        states[0].stats[botaid.stat.wounds] = w;
        const did = thought(cmd);
        try testing.expectEqual(botaid.key.bandage, did.buttons);
        try testing.expectEqual(0, did.upmove);
        try testing.expectEqual(127, did.forwardmove);
    }
    // still shooting at one who is gone
    cmd.buttons |= botaid.key.attack;
    try testing.expectEqual(botaid.key.bandage, thought(cmd).buttons);
    // well
    states[0].stats[botaid.stat.wounds] = 0;
    try testing.expectEqual(cmd, thought(cmd));
    // an enemy: only what has begun is finished
    states[0].stats[botaid.stat.wounds] = botaid.wound.bleeds;
    hidden = false;
    try testing.expectEqual(cmd, thought(cmd));
    states[0].stats[botaid.stat.wounds] |= botaid.wound.bandaging;
    try testing.expectEqual(botaid.key.bandage, thought(cmd).buttons);
}
