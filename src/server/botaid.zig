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
//! carry a flag also no longer turn aside for things that lie about, and the
//! nearest of their team go with them.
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
        return fix.put(code, std.hash.Crc32.hash(code));
    }

    /// The same, for more than one: crc is the code's before any
    pub fn put(fix: Fix, code: []u8, crc: u32) bool {
        if (code.len < fix.at + 5 or crc != fix.crc) return false;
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

// ---- escorts ---------------------------------------------------------------------

/// Where that version of the game keeps what each of its bots has in mind
/// (Quake 3's bot_state_t), in its own memory
pub const mind = struct {
    pub const first = 35145324;
    pub const size = 9108;
    /// the game's clock, in seconds
    pub const clock = 35728236;
    pub const game_type = 35139456;

    // from the start of a bot's
    pub const in_use = 0;
    pub const client = 8;
    pub const arrived = 6172;
    pub const job = 6600;
    pub const mate = 6604;
    pub const decided_by = 6608;
    pub const ordered = 6612;
    pub const next_decision = 6620;
    pub const say_at = 6740;
    pub const job_until = 6744;
    pub const mate_seen = 6748;
    /// whether a flag is away, as far as the bot has heard
    pub const red_away = 6952;
    pub const blue_away = 6956;
    pub const distance = 7012;
};
/// two of its jobs: Quake 3's LTG_TEAMACCOMPANY and LTG_RETURNFLAG
pub const accompany = 2;
pub const bring_back = 6;
/// the bits of entityState_t.powerups for the red, the blue and the neutral flag
pub const flag_bits = 2 | 4 | 8;

/// how many go with one who has a flag, and from how far they come
const escorts_most = 2;
const escorts_from = 2000;
const escorts_every = 500;
var escorted: c_int = 0;

fn word(comptime T: type, at: c_int) ?*align(1) T {
    return @ptrCast(c.VM_ExplicitArgPtr(c.gvm, at));
}

fn mindOf(comptime T: type, num: usize, what: c_int) ?*align(1) T {
    return word(T, mind.first + mind.size * cast(c_int, num) + what);
}

/// Alive, on a team
fn plays(num: usize) ?*const c.playerState_t {
    if (c.svs.clients[num].state != c.CS_ACTIVE) return null;
    const ps: *const c.playerState_t = c.SV_GameClientNum(cast(c_int, num));
    const team = ps.persistant[c.PERS_TEAM];
    if (team != c.TEAM_RED and team != c.TEAM_BLUE) return null;
    return if (ps.pm_type == c.PM_NORMAL and 0 < ps.stats[stat.health]) ps else null;
}

fn hasFlag(num: usize) bool {
    return c.SV_GentityNum(cast(c_int, num)).*.s.powerups & flag_bits != 0;
}

fn distance2(a: *const c.playerState_t, b: *const c.playerState_t) f32 {
    var sum: f32 = 0;
    for (a.origin, b.origin) |x, y| sum += (x - y) * (x - y);
    return sum;
}

/// The nearest of a flag carrier's team go with them.  The game's bots do that
/// by themselves only once they happen to see the carrier.
fn escorts() void {
    if (0 <= since(escorted) and since(escorted) < escorts_every) return;
    escorted = c.svs.time;
    const count = @min(cast(usize, c.svs.numClients), c.MAX_CLIENTS);
    for (0..count) |carrier| {
        const ps = plays(carrier) orelse continue;
        if (hasFlag(carrier)) escort(carrier, ps, count);
    }
}

fn escort(carrier: usize, to: *const c.playerState_t, count: usize) void {
    // (only there does the game end the job)
    if ((word(c_int, mind.game_type) orelse return).* != c.GT_CTF) return;
    const clock = word(f32, mind.clock).?.*;
    const own_away: c_int = if (to.persistant[c.PERS_TEAM] == c.TEAM_RED) mind.red_away else mind.blue_away;
    // so close they stand still: a carrier on the run would leave them behind
    const runs = 100 * 100 < to.velocity[0] * to.velocity[0] + to.velocity[1] * to.velocity[1];
    const keep: f32 = if (runs) 0 else 3.5 * 32;
    const Free = struct { num: usize, far: f32 };
    var free: [escorts_most]Free = @splat(.{ .num = 0, .far = escorts_from * escorts_from });
    var going: usize = 0;
    for (0..count) |num| {
        const ps = plays(num) orelse continue;
        if (ps.persistant[c.PERS_TEAM] != to.persistant[c.PERS_TEAM] or hasFlag(num)) continue; // (nor the carrier)
        const in_use = mindOf(c_int, num, mind.in_use) orelse return;
        // (a player's place has none)
        if (in_use.* == 0 or mindOf(c_int, num, mind.client).?.* != num) continue;
        // what a player told it to do comes first
        const ordered = mindOf(c_int, num, mind.ordered).?.* != 0;
        if (mindOf(c_int, num, mind.job).?.* == accompany) {
            if (mindOf(c_int, num, mind.mate).?.* != carrier) continue;
            going += 1;
            if (ordered) continue;
            // it would give up after ten seconds without a look at the carrier
            mindOf(f32, num, mind.mate_seen).?.* = clock;
            mindOf(f32, num, mind.distance).?.* = keep;
            continue;
        }
        if (ordered) continue;
        // without their own flag they can't score: who is after that goes on
        if (mindOf(c_int, num, mind.job).?.* == bring_back and mindOf(c_int, num, own_away).?.* != 0) continue;
        var one: Free = .{ .num = num, .far = distance2(ps, to) };
        for (&free) |*f| if (one.far < f.far) std.mem.swap(Free, f, &one);
    }
    for (free) |f| {
        if (escorts_most <= going or escorts_from * escorts_from <= f.far) return;
        going += 1;
        // as the game does it when one sees the carrier
        mindOf(c_int, f.num, mind.decided_by).?.* = cast(c_int, f.num);
        mindOf(c_int, f.num, mind.ordered).?.* = 0;
        mindOf(c_int, f.num, mind.mate).?.* = cast(c_int, carrier);
        mindOf(f32, f.num, mind.mate_seen).?.* = clock;
        mindOf(f32, f.num, mind.say_at).?.* = 0;
        mindOf(f32, f.num, mind.arrived).?.* = 1;
        mindOf(f32, f.num, mind.job_until).?.* = clock + 600;
        mindOf(f32, f.num, mind.distance).?.* = keep;
        mindOf(c_int, f.num, mind.next_decision).?.* = @intFromFloat(clock + 5);
        mindOf(c_int, f.num, mind.job).?.* = accompany;
    }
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
    escorted = 0;
    bots = @splat(.{});
}

/// Before the bots think.  `enable` is AAS_EnableRoutingArea.
pub fn frame(enable: *const fn (c_int, c_int) callconv(.c) c_int) void {
    if (flags_known and cvar != null and cvar.*.integer != 0) escorts();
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
