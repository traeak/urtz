//! sv_antiWallhackView: shows whoever hosts a game with cheats (/devmap) which
//! enemies sv_antiWallhack sends them, and why: a box around each, through
//! walls, and how often each reason was the one (src/client/hideview.zig draws
//! them).
//!
//! The boxes come from the server in the same program, not over the network:
//! nothing here is written into a message, so nobody else can ask for it.  With
//! sv_antiWallhack 0 everyone is sent as ever, and it shows what would be.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const hide = @import("hide.zig");
const Why = hide.Why;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

const slots_max = c.MAX_CLIENTS;
const kinds = std.enums.values(Why).len;

/// null in the tests against the C, which doesn't have it
pub var cvar: [*c]c.cvar_t = null;

const Place = struct { at: [3]f32, mins: [3]f32, maxs: [3]f32 };
const Mark = struct { why: Why, now: Place, before: [3]f32 };

var whys: [slots_max]Why = @splat(.apart);
var marks: [slots_max]?Mark = @splat(null);
/// when the marks were made, and those before
var time: c_int = 0;
var time_before: c_int = 0;
var now: [kinds]c_int = @splat(0);
var totals: [kinds]c_int = @splat(0);
var was_on = false;

pub fn on() bool {
    return cvar != null and cvar.*.integer != 0;
}

/// Whether this client's view is shown: whoever plays in the server's program
pub fn shows(client: *const c.client_t) bool {
    return on() and client.netchan.remoteAddress.type == c.NA_LOOPBACK;
}

/// Before a client's snapshot is made
pub fn begin(client: *const c.client_t) void {
    if (!shows(client)) return;
    if (!was_on or c.sv.time < time) start();
    hide.exact = true;
    whys = @splat(.apart);
}

/// What was decided about an entity
pub fn note(num: c_int, why: Why) void {
    if (hide.exact and 0 <= num and num < slots_max) whys[cast(usize, num)] = why;
}

/// The snapshot has been made
pub fn end(client: *const c.client_t) void {
    if (!shows(client)) return;
    hide.exact = false;
    time_before = time;
    time = c.sv.time;
    now = @splat(0);
    const viewer = cast(usize, client - c.svs.clients);
    const me = plays(viewer);
    for (&marks, 0..) |*mark, num| {
        const old = mark.*;
        mark.* = null;
        if (me == null or num == viewer or c.svs.numClients <= num) continue;
        const them = plays(num) orelse continue;
        const team = me.?.persistant[c.PERS_TEAM];
        if (team != c.TEAM_FREE and team == them.persistant[c.PERS_TEAM]) continue;
        const why = whys[num];
        now[@backingInt(why)] += 1;
        totals[@backingInt(why)] += 1;
        const ent: *const c.sharedEntity_t = c.SV_GentityNum(cast(c_int, num));
        const at = ent.r.currentOrigin;
        mark.* = .{
            .why = why,
            .now = .{ .at = at, .mins = ent.r.mins, .maxs = ent.r.maxs },
            // (someone who is somewhere else at once didn't walk there)
            .before = if (old) |o| (if (far(o.now.at, at)) at else o.now.at) else at,
        };
    }
}

fn far(a: [3]f32, b: [3]f32) bool {
    for (a, b) |x, y| if (!(@abs(x - y) < 200)) return true;
    return false;
}

/// Once a frame: says the totals when it has been turned off
pub fn check() void {
    if (was_on and !on()) {
        report();
        was_on = false;
        marks = @splat(null);
    }
}

fn start() void {
    if (was_on) report(); // of the map before
    was_on = true;
    marks = @splat(null);
    totals = @splat(0);
    time = c.sv.time;
}

/// Whether the player is in the game and alive, as themselves
fn plays(num: usize) ?*const c.playerState_t {
    if (c.svs.clients[num].state != c.CS_ACTIVE) return null;
    const ps: *const c.playerState_t = c.SV_GameClientNum(cast(c_int, num));
    if (ps.pm_type != c.PM_NORMAL or ps.clientNum != cast(c_int, num)) return null;
    return if (ps.persistant[c.PERS_TEAM] == c.TEAM_SPECTATOR) null else ps;
}

fn name(why: Why) [*:0]const u8 {
    return switch (why) {
        .always => "sent to everyone",
        .near => "close by",
        .in_view => "in view",
        .soon => "about to appear",
        .just_seen => "just seen",
        .step => "footsteps",
        .sound => "other sounds",
        .hidden => "hidden",
        .apart => "elsewhere",
    };
}

/// Of those that walls hide and who are near enough to matter, how many a sound
/// gives away, in percent; -1 if there were none
fn givenAway(counts: *const [kinds]c_int) f32 {
    const loud = cast(f32, counts[@backingInt(Why.step)] + counts[@backingInt(Why.sound)]);
    const all = loud + cast(f32, counts[@backingInt(Why.hidden)]);
    return if (all == 0) -1 else 100 * loud / all;
}

fn report() void {
    var all: c_int = 0;
    for (totals) |n| all += n;
    if (all == 0) return;
    Com_Printf("sv_antiWallhackView: %d looks at enemies\n", all);
    for (totals, 0..) |n, i| {
        if (n == 0) continue;
        Com_Printf("  %5.1f%%  %s\n", @as(f64, 100 * cast(f32, n) / cast(f32, all)), name(@fromBackingInt(cast(u8, i))));
    }
    const given = givenAway(&totals);
    if (0 <= given) Com_Printf("  %5.1f%% of those behind walls were sent for a sound\n", @as(f64, given));
}

// ---- for src/client/hideview.zig, in the same program --------------------------

/// 0: there is nothing to show; 1: it shows what sv_antiWallhack would do; 2:
/// what it does.  How many enemies of each kind there are and have been.
pub export fn SV_HideViewCounts(kind: c_int, are: *c_int, were: *c_int) c_int {
    if (!was_on or !on() or c.sv.state != c.SS_GAME) return 0;
    if (0 <= kind and kind < kinds) {
        are.* = now[cast(usize, kind)];
        were.* = totals[cast(usize, kind)];
    }
    return if (c.sv_antiWallhack.*.integer != 0) 2 else 1;
}

/// A kind's name; null past the last
pub export fn SV_HideViewName(kind: c_int) ?[*:0]const u8 {
    return if (0 <= kind and kind < kinds) name(@fromBackingInt(cast(u8, kind))) else null;
}

/// The box of a player at the time, and its kind; -1: none
pub export fn SV_HideViewMark(num: c_int, at_time: c_int, mins: *[3]f32, maxs: *[3]f32) c_int {
    if (num < 0 or slots_max <= num) return -1;
    const mark = marks[cast(usize, num)] orelse return -1;
    const span = time -| time_before;
    const t = if (span <= 0) 1 else std.math.clamp(cast(f32, at_time -| time_before) / cast(f32, span), 0, 1);
    for (mins, maxs, mark.before, mark.now.at, mark.now.mins, mark.now.maxs) |*low, *high, a, b, from, to| {
        const at = a + (b - a) * t;
        low.* = at + from;
        high.* = at + to;
    }
    return @backingInt(mark.why);
}
