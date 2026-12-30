//! bot_smarter: helps the game's bots with what its own code for them doesn't do.
//! Bits: 1 opens the ways it shut, 2 lets them sprint, 4 makes them bandage;
//! 0 is the game as it is.
//!
//! Ways: when a bot walks into a closed door, the game shuts the areas there for
//! the bots' route finding (BOTLIB_AAS_ENABLE_ROUTING_AREA) and never opens
//! them again, so in time bots know no way to half the map.  Here they open
//! again after five seconds, or later if they are soon shut again.
//!
//! Flags: a slip in the game's code hides from the red team's bots that they
//! carry the blue flag, so they don't bring it home. That is put right in the
//! copy in memory when the game is loaded, unless bot_smarter is 0. Those who
//! carry a flag also no longer turn aside for things that lie about.
//!
//! Keys: the game never sprints, and hardly ever bandages.  Both are only
//! added to a bot's command, while no enemy can be seen.  A player sprints only
//! straight ahead, so the bot is turned to where it is going.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

/// src/server/init.zig
pub var cvar: [*c]c.cvar_t = null;

const Help = enum(c_int) { ways = 1, sprint = 2, bandage = 4 };

fn helps(what: Help) bool {
    return cvar != null and cvar.*.integer & @backingInt(what) != 0;
}

// ---- flags -----------------------------------------------------------------------

/// A number in the code of one known version of the game
pub const Fix = struct {
    crc: u32,
    /// of the OP_CONST with the number, from the code's start
    at: usize,
    was: u32,
    is: u32,

    const op_const = 8;

    pub fn apply(fix: Fix, code: []u8) bool {
        if (code.len < fix.at + 5 or std.hash.Crc32.hash(code) != fix.crc) return false;
        const number = code[fix.at + 1 ..][0..4];
        if (code[fix.at] != op_const or std.mem.readInt(u32, number, .little) != fix.was) return false;
        std.mem.writeInt(u32, number, fix.is, .little);
        return true;
    }
};

/// Urban Terror 4.3.4: to fill in what a bot carries, it asks three times for
/// item 1, the red flag, and not for 2, the blue one, and 3, the neutral one.
/// (The third changes nothing in the game types there are.)
const blue_flag: Fix = .{ .crc = 0x5a001c44, .at = 271088, .was = 1, .is = 2 };

/// The game's code, before it is compiled; whether it was changed
pub fn fixGame(code: []u8) bool {
    flags_known = cvar != null and cvar.*.integer != 0 and blue_flag.apply(code);
    return flags_known;
}

/// The game now loaded is that version, put right. To be cleared before another
/// is loaded: a native one has no code to look at.
pub var flags_known = false;

/// where that version has them in what it says a bot has (its botfiles/inv.h)
pub const inventory = struct {
    pub const red_flag = 3;
    pub const blue_flag = 4;
};

/// Whether a bot with this in its hands leaves what lies near its way
pub fn hurries(has: [*c]const c_int) bool {
    return flags_known and cvar != null and cvar.*.integer != 0 and has != null and
        (has[inventory.red_flag] != 0 or has[inventory.blue_flag] != 0);
}

// ---- ways ------------------------------------------------------------------------

/// milliseconds a way stays shut, at first and at most
const shut_least = 5000;
const shut_most = 40000;
/// shut again within so long of being opened, it stays shut for twice as long
const soon = 10000;
/// opening one makes the bot library find its routes anew: not all the time
const look_every = 1000;

const Way = struct {
    area: c_int = 0,
    shut: bool = false,
    /// when it was shut or, if it isn't, opened
    since: c_int = 0,
    wait: c_int = shut_least,
};
/// those shut so far; with more than this at a time, the rest stay as the game has them
var ways: [256]Way = @splat(.{});
var looked: c_int = 0;

fn since(time: c_int) c_int {
    return c.svs.time -% time;
}

/// The game shuts an area, or opens it
pub fn enabled(area: c_int, enable: c_int) void {
    if (enable < 0 or area <= 0) return; // (it only asks)
    var free: ?*Way = null;
    const way = for (&ways) |*w| {
        if (w.area == area) break w;
        if (free == null and (w.area == 0 or !w.shut and soon < since(w.since))) free = w;
    } else blk: {
        if (enable != 0) return;
        const w = free orelse return;
        w.* = .{ .area = area };
        break :blk w;
    };
    if (enable != 0) {
        way.* = .{};
    } else if (!way.shut) {
        const again = way.since != 0 and since(way.since) <= soon;
        way.* = .{ .area = area, .shut = true, .since = c.svs.time, .wait = if (again) @min(way.wait * 2, shut_most) else shut_least };
    }
}

/// Another map, or none: its areas are others
pub fn forget() void {
    ways = @splat(.{});
    looked = 0;
    bots = @splat(.{});
}

/// Before the bots think.  `enable` is AAS_EnableRoutingArea.
pub fn frame(enable: *const fn (c_int, c_int) callconv(.c) c_int) void {
    if (!helps(.ways) or 0 <= since(looked) and since(looked) < look_every) return;
    looked = c.svs.time;
    for (&ways) |*w| {
        if (!w.shut or since(w.since) < w.wait) continue;
        w.shut = false;
        w.since = c.svs.time;
        _ = enable(w.area, 1);
    }
}

// ---- keys ------------------------------------------------------------------------

/// Urban Terror's (Quake 3's BUTTON_... for others)
pub const key = struct {
    pub const attack = 1;
    pub const reload = 32;
    pub const bandage = 64;
    pub const sprint = 256;
};
/// where the game keeps them in playerState_t.stats, found out by watching it
pub const stat = struct {
    /// 300 for each point of health when rested
    pub const stamina = 0;
    pub const health = 6;
    pub const wounds = 9;
};
pub const wound = struct {
    pub const limps = 128;
    pub const bleeds = 256;
    /// it is being seen to
    pub const bandaging = 512;
};

const Bot = struct {
    /// when it last could see an enemy, when that was looked at, and when it shot
    saw: c_int = -quiet,
    looked: c_int = 0,
    shot: c_int = -quiet,
    sprints: bool = false,
};
var bots: [c.MAX_CLIENTS]Bot = @splat(.{});

/// milliseconds without an enemy before a bot sprints, and before it bandages
const quiet = 1000;
const quiet_hurt = 500;
const enemies_every = 200;
/// how far ahead the way must be free to begin to sprint, and to go on
const clear_begin = 256;
const clear_go_on = 128;

pub fn helpsMoves() bool {
    return helps(.sprint) or helps(.bandage);
}

/// The bot's move, before the game gets it
pub fn think(num: c_int, cmd: *c.usercmd_t) void {
    if (!helpsMoves()) return;
    const n = cast(usize, num);
    if (bots.len <= n) return;
    const bot = &bots[n];
    const ps: *const c.playerState_t = c.SV_GameClientNum(num);
    if (ps.pm_type != c.PM_NORMAL or ps.stats[stat.health] <= 0) {
        bot.* = .{ .saw = c.svs.time -% quiet, .shot = c.svs.time -% quiet };
        return;
    }
    if (enemies_every <= since(bot.looked) or since(bot.looked) < 0) {
        bot.looked = c.svs.time;
        if (seesEnemy(num, ps)) bot.saw = c.svs.time;
    }
    if (cmd.buttons & key.attack != 0) bot.shot = c.svs.time;

    // (they go on shooting for seconds at one who is long gone: bleeding is worse)
    if (helps(.bandage)) bandage(ps, cmd, quiet_hurt <= since(bot.saw));
    bot.sprints = helps(.sprint) and quiet <= since(bot.saw) and quiet <= since(bot.shot) and sprint(num, ps, cmd, bot.sprints);
}

fn bandage(ps: *const c.playerState_t, cmd: *c.usercmd_t, calm: bool) void {
    const wounds = ps.stats[stat.wounds];
    if (wounds & (wound.limps | wound.bleeds) == 0) return;
    if (!calm and wounds & wound.bandaging == 0) return;
    // shooting, reloading and jumping would end it
    cmd.buttons &= ~@as(c_int, key.attack | key.reload);
    cmd.buttons |= key.bandage;
    if (0 < cmd.upmove) cmd.upmove = 0;
}

fn sprint(num: c_int, ps: *const c.playerState_t, cmd: *c.usercmd_t, already: bool) bool {
    if (cmd.buttons & (key.reload | key.bandage) != 0 or cmd.upmove != 0) return false;
    if (ps.groundEntityNum == c.ENTITYNUM_NONE or ps.stats[stat.wounds] & (wound.limps | wound.bleeds | wound.bandaging) != 0) return false;
    const rested = 300 * ps.stats[stat.health];
    // (jumping needs some too)
    if (ps.stats[stat.stamina] < @divTrunc(rested, @as(c_int, if (already) 5 else 2))) return false;

    // at full speed, and about where it looks
    const ahead: f32 = @floatFromInt(cmd.forwardmove);
    const right: f32 = @floatFromInt(cmd.rightmove);
    if (ahead < 80 or ahead * ahead + right * right < 100 * 100) return false;
    const turn = std.math.atan2(-right, ahead);
    const yaw = @as(f32, @floatFromInt(@as(i16, @truncate(cmd.angles[c.YAW] +% ps.delta_angles[c.YAW])))) * (std.math.pi / 32768.0) + turn;
    if (!wayIsClear(num, ps, yaw, if (already) clear_go_on else clear_begin)) return false;

    cmd.angles[c.YAW] = (cmd.angles[c.YAW] +% @as(c_int, @intFromFloat(turn * (32768.0 / std.math.pi)))) & 65535;
    cmd.forwardmove = 127;
    cmd.rightmove = 0;
    cmd.buttons |= key.sprint;
    return true;
}

/// Nothing to run into so far ahead, nor to fall off
fn wayIsClear(num: c_int, ps: *const c.playerState_t, yaw: f32, far: f32) bool {
    const step = 18;
    const dir = [2]f32{ @cos(yaw), @sin(yaw) };
    var mins: c.vec3_t = .{ -15, -15, 0 };
    var maxs: c.vec3_t = .{ 15, 15, 24 };
    var start: c.vec3_t = ps.origin;
    start[2] += step - 24; // from the feet, a step up
    var end = start;
    for (end[0..2], dir) |*e, d| e.* += d * far;
    var tr: c.trace_t = undefined;
    c.SV_Trace(&tr, &start, &mins, &maxs, &end, num, c.MASK_PLAYERSOLID, 0);
    // (a slope up is no wall)
    if (tr.startsolid != 0 or tr.fraction < 1 and tr.plane.normal[2] < 0.7) return false;
    const reached = far * tr.fraction;

    var at: f32 = 32;
    while (at <= reached) : (at += 32) {
        var from = start;
        for (from[0..2], dir) |*f, d| f.* += d * at;
        var to = from;
        to[2] -= step + 24 + at * 0.7; // a step down, or down a slope
        c.SV_Trace(&tr, &from, null, null, &to, num, c.MASK_PLAYERSOLID, 0);
        if (tr.fraction == 1) return false;
    }
    return true;
}

fn seesEnemy(num: c_int, ps: *const c.playerState_t) bool {
    var eye: c.vec3_t = ps.origin;
    eye[2] += @floatFromInt(ps.viewheight);
    const team = ps.persistant[c.PERS_TEAM];
    for (0..cast(usize, c.svs.numClients)) |i| {
        const other = cast(c_int, i);
        if (other == num or c.svs.clients[i].state != c.CS_ACTIVE) continue;
        const them: *const c.playerState_t = c.SV_GameClientNum(other);
        const theirs = them.persistant[c.PERS_TEAM];
        if (theirs == c.TEAM_SPECTATOR or theirs == team and team != c.TEAM_FREE) continue;
        if (them.pm_type != c.PM_NORMAL or them.stats[stat.health] <= 0) continue;
        var to: c.vec3_t = them.origin;
        to[2] += 12;
        var tr: c.trace_t = undefined;
        c.SV_Trace(&tr, &eye, null, null, &to, num, c.CONTENTS_SOLID, 0);
        if (tr.fraction == 1 or tr.entityNum == other) return true;
    }
    return false;
}
