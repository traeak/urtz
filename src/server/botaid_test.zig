//! src/server/botaid.zig (bot_smarter): when shut ways open again, and what is
//! added to a bot's moves, in a world of the test's own.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const botaid = @import("botaid.zig");

export var svs: c.serverStatic_t = undefined;
var smarter: c.cvar_t = undefined;
var clients: [4]c.client_t = undefined;
var states: [4]c.playerState_t = undefined;
export fn SV_GameClientNum(n: c_int) [*c]c.playerState_t {
    return &states[cast(usize, n)];
}

var entities: [4]c.sharedEntity_t = undefined;
export fn SV_GentityNum(n: c_int) [*c]c.sharedEntity_t {
    return &entities[cast(usize, n)];
}

/// The game's memory: its clock, and what its bots have in mind
export var gvm: ?*c.vm_t = null;
const mind = botaid.mind;
var clock: f32 = undefined;
var game_type: c_int = undefined;
var minds: [4][mind.size / 4]c_int = undefined;
export fn VM_ExplicitArgPtr(_: ?*c.vm_t, at: isize) ?*anyopaque {
    if (at == mind.clock) return &clock;
    if (at == mind.game_type) return &game_type;
    const from = cast(usize, at - mind.first);
    return &minds[from / mind.size][from % mind.size / 4];
}
fn has(num: usize, what: usize) *c_int {
    return &minds[num][what / 4];
}
fn hasTime(num: usize, what: usize) f32 {
    return @bitCast(has(num, what).*);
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
    var inv: [256]c_int = @splat(1);
    inv[botaid.inventory.red_flag] = 0;
    inv[botaid.inventory.blue_flag] = 0;
    botaid.flags_known = true;
    try testing.expect(!botaid.hurries(&inv));
    try testing.expect(!botaid.hurries(null));
    for ([_]usize{ 3, 4 }) |flag| {
        inv[flag] = 1;
        defer inv[flag] = 0;
        begin(7);
        try testing.expect(botaid.hurries(&inv));
        // whichever help is on, but not as the game inv it
        begin(1);
        try testing.expect(botaid.hurries(&inv));
        begin(0);
        try testing.expect(!botaid.hurries(&inv));
        // another game may have other things there
        begin(7);
        botaid.flags_known = false;
        try testing.expect(!botaid.hurries(&inv));
        botaid.flags_known = true;
    }
    var other = [_]u8{ 8, 1, 0, 0, 0 };
    try testing.expect(!botaid.fixGame(&other));
    try testing.expect(!botaid.flags_known);
}

/// All four on the red team, 0 has the blue flag; what 1 and 2 do half a second later
fn escorting() [2]bool {
    svs.time += 500;
    clock += 0.5;
    botaid.frame(enable);
    var goes: [2]bool = undefined;
    for (&goes, 1..) |*g, i| g.* = has(i, mind.job).* == botaid.accompany and has(i, mind.mate).* == 0;
    return goes;
}
fn beginEscort() void {
    begin(7);
    botaid.flags_known = true;
    for (&states, 0..) |*ps, i| {
        ps.persistant[c.PERS_TEAM] = c.TEAM_RED;
        ps.origin[0] = @floatFromInt(500 * i);
    }
    entities[0].s.powerups = 0x10 | 4;
}

test "the nearest friends go with who has a flag, as if they had seen them" {
    beginEscort();
    defer botaid.flags_known = false;
    // whatever they were doing by themselves
    has(1, mind.job).* = 3;
    has(1, mind.say_at).* = 5;
    try testing.expectEqual([2]bool{ true, true }, escorting());
    try testing.expectEqual(1, has(1, mind.decided_by).*);
    try testing.expectEqual(0, has(1, mind.say_at).*);
    try testing.expectEqual(1, hasTime(1, mind.arrived));
    try testing.expectEqual(clock, hasTime(1, mind.mate_seen));
    try testing.expectEqual(clock + 600, hasTime(1, mind.job_until));
    try testing.expectEqual(55, has(1, mind.next_decision).*);
    try testing.expectEqual(112, hasTime(1, mind.distance));
    // they don't lose sight of the carrier, and keep going while the carrier does
    states[0].velocity = .{ 90, -90, 0 };
    for (0..100) |_| try testing.expectEqual([2]bool{ true, true }, escorting());
    // two are enough, until one of them is gone
    try testing.expectEqual(0, has(3, mind.job).*);
    states[2].stats[botaid.stat.health] = 0;
    _ = escorting();
    try testing.expectEqual(botaid.accompany, has(3, mind.job).*);
    try testing.expectEqual(clock, hasTime(1, mind.mate_seen));
    try testing.expectEqual(0, hasTime(1, mind.distance));
    states[0].velocity = .{ 0, 0, 300 };
    _ = escorting();
    try testing.expectEqual(112, hasTime(1, mind.distance));
    // (the job is given once: the rest is the game's)
    try testing.expectEqual(650.5, hasTime(1, mind.job_until));
}

test "who doesn't go with a flag carrier" {
    defer botaid.flags_known = false;
    const no: [2]bool = .{ false, true };
    // told by a player to do something else
    beginEscort();
    has(1, mind.ordered).* = 1;
    has(1, mind.job).* = 4;
    try testing.expectEqual(no, escorting());
    // told by the carrier to come along: it does that as it was told
    beginEscort();
    states[0].velocity = .{ 300, 0, 0 };
    has(1, mind.ordered).* = 1;
    has(1, mind.job).* = botaid.accompany;
    has(1, mind.distance).* = 77;
    try testing.expectEqual([2]bool{ true, true }, escorting());
    try testing.expectEqual(77, has(1, mind.distance).*);
    try testing.expectEqual(0, has(1, mind.mate_seen).*);
    // after their own flag, while that is away (the other one always is)
    beginEscort();
    has(1, mind.job).* = botaid.bring_back;
    has(1, mind.red_away).* = 1;
    try testing.expectEqual(no, escorting());
    beginEscort();
    has(1, mind.job).* = botaid.bring_back;
    has(1, mind.blue_away).* = 1;
    try testing.expectEqual([2]bool{ true, true }, escorting());
    beginEscort();
    has(1, mind.job).* = 4;
    has(1, mind.red_away).* = 1;
    try testing.expectEqual([2]bool{ true, true }, escorting());
    // with someone else already
    beginEscort();
    has(1, mind.job).* = botaid.accompany;
    has(1, mind.mate).* = 2;
    try testing.expectEqual(no, escorting());
    try testing.expectEqual(0, hasTime(1, mind.mate_seen));
    // an enemy, one who is dead, watches, has left, or has a flag too
    beginEscort();
    states[1].persistant[c.PERS_TEAM] = c.TEAM_BLUE;
    try testing.expectEqual(no, escorting());
    beginEscort();
    states[1].stats[botaid.stat.health] = 0;
    try testing.expectEqual(no, escorting());
    beginEscort();
    states[1].pm_type = c.PM_SPECTATOR;
    try testing.expectEqual(no, escorting());
    beginEscort();
    clients[1].state = c.CS_FREE;
    try testing.expectEqual(no, escorting());
    beginEscort();
    entities[1].s.powerups = 8;
    try testing.expect(!escorting()[0]);
    // a player, or a place that isn't this one's
    beginEscort();
    has(1, mind.in_use).* = 0;
    try testing.expectEqual(no, escorting());
    beginEscort();
    has(1, mind.client).* = 2;
    try testing.expectEqual(no, escorting());
    // too far away
    beginEscort();
    states[1].origin[0] = 2001;
    states[3].origin[0] = 5000;
    try testing.expectEqual(no, escorting());
}

test "nobody goes when there is no flag to bring home, or the game isn't the one known" {
    defer botaid.flags_known = false;
    const none: [2]bool = .{ false, false };
    beginEscort();
    entities[0].s.powerups = 0x170;
    try testing.expectEqual(none, escorting());
    beginEscort();
    states[0].stats[botaid.stat.health] = 0;
    try testing.expectEqual(none, escorting());
    beginEscort();
    botaid.flags_known = false;
    try testing.expectEqual(none, escorting());
    beginEscort();
    smarter.integer = 0;
    try testing.expectEqual(none, escorting());
    beginEscort();
    game_type = 8;
    try testing.expectEqual(none, escorting());
    // whichever help is on
    beginEscort();
    smarter.integer = 2;
    try testing.expectEqual([2]bool{ true, true }, escorting());
}

fn begin(helps: c_int) void {
    clock = 50;
    game_type = 7;
    minds = @splat(@splat(0));
    entities = @splat(std.mem.zeroes(c.sharedEntity_t));
    for (0..minds.len) |i| {
        has(i, mind.in_use).* = 1;
        has(i, mind.client).* = cast(c_int, i);
    }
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
