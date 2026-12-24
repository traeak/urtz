//! sv_antiWallhack: players behind walls aren't sent to those who can't see
//! them, so that a cheat that shows them through walls has nothing to show.
//!
//! It is better to send someone who can't be seen than to hide someone who
//! can.  So these are always sent:
//!  - the viewer's team, and everyone to who is dead, watches or follows
//!  - who is close by, or was seen in the last half second
//!  - who comes into view within the time it takes the viewer to know: both
//!    are looked at where they are and where they will be
//!  - who can be heard, as sounds come with the player that makes them.  A
//!    cheat still sees those, about where a good ear would have them.  With
//!    sv_antiWallhackSounds only footsteps can be heard further away than that.
//! sv_antiWallhackLead is how much earlier than has to be someone is sent.
//! src/cm/sight.zig says which walls hide.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

extern fn CM_SightLineBlocked(from: *const [3]f32, to: *const [3]f32) c_int;
extern fn CM_SightBoxHidden(eye: *const [3]f32, mins: *const [3]f32, maxs: *const [3]f32, spacing: f32) c_int;

/// milliseconds someone stays shown after they were last seen
const keep = 500;
/// milliseconds a sound's event stays with a player, and some for lost packets
const sound_time = 500;
/// a sound isn't heard from further away (src/sound/mixer.zig: 256 steps of 6
/// units, and an ear is 40 to the side), and a weapon's from twice that
const hearing = 1536 + 40;
const hearing_weapon = 2 * 1536 + 40;
/// closer than this everyone is sent
const near = 160;
/// how far to the side or up someone may look past a corner at once
const peek = 24;
/// arms and weapons, which reach out of a player's box
const reach = 18;

const slots_max = c.MAX_CLIENTS;
const never = std.math.minInt(c_int);

/// when each viewer last saw each player
var seen: [slots_max][slots_max]c_int = @splat(@splat(never));
/// each player's last event, and when the last of each kind came
var events: [slots_max]c_int = @splat(0);
var heard: [slots_max][2]c_int = @splat(@splat(never));

/// a footstep's event in Urban Terror 4.3 (a shot's is 31); Quake 3's own, 1
/// to 5, are those on the ground, on metal and in water
const footstep = 39;

const Kind = enum(usize) {
    step,
    /// it may be a weapon's
    other,

    fn of(event: c_int) Kind {
        const number = event & ~@as(c_int, 0x300); // two bits that say it is a new one
        return if (number == footstep or (1 <= number and number <= 5)) .step else .other;
    }

    fn range(kind: Kind) f32 {
        if (kind == .step) return hearing;
        return limited(hearing_weapon);
    }
};

/// How far a sound that isn't a footstep counts
fn limited(full: f32) f32 {
    const most = c.sv_antiWallhackSounds.*.value;
    return if (0 < most) @min(full, most) else full;
}

/// Whether `then` is no longer ago than `time`, and not from a map before
fn within(then: c_int, time: c_int) bool {
    const now = c.sv.time;
    return then != never and then <= now and now -| then <= time;
}

fn ahead(p: [3]f32, velocity: [3]f32, seconds: f32) [3]f32 {
    var q = p;
    for (&q, velocity) |*x, v| x.* += v * seconds;
    return q;
}

/// Keeps up with the players' sounds: once for each snapshot
pub fn listen() void {
    for (0..cast(usize, @min(c.svs.numClients, slots_max))) |i| {
        const event = c.SV_GentityNum(cast(c_int, i)).*.s.event;
        if (event == events[i]) continue;
        events[i] = event;
        if (event != 0) heard[i][@backingInt(Kind.of(event))] = c.sv.time;
    }
}

/// Whether to leave this entity out of the client's snapshot, which looks from
/// `eye`
pub fn hides(client: *const c.client_t, eye: *const [3]f32, ent: *const c.sharedEntity_t) bool {
    const viewer = cast(usize, client - c.svs.clients);
    const num = ent.s.number;
    if (num < 0 or c.svs.numClients <= num or slots_max <= num or slots_max <= viewer) return false;
    const other = cast(usize, num);
    if (c.svs.clients[other].state != c.CS_ACTIVE) return false;

    const me: *const c.playerState_t = c.SV_GameClientNum(cast(c_int, viewer));
    const them: *const c.playerState_t = c.SV_GameClientNum(num);
    if (me.pm_type != c.PM_NORMAL or me.clientNum != cast(c_int, viewer)) return false;
    const team = me.persistant[c.PERS_TEAM];
    if (team == c.TEAM_SPECTATOR or (team != c.TEAM_FREE and team == them.persistant[c.PERS_TEAM])) return false;

    if (within(seen[viewer][other], keep)) {
        // looked at again before that is over, so that nobody comes and goes
        if (!within(seen[viewer][other], keep / 2) and inSight(client, me, them, eye, ent)) seen[viewer][other] = c.sv.time;
        return false;
    }
    if (inSight(client, me, them, eye, ent)) {
        seen[viewer][other] = c.sv.time;
        return false;
    }
    return !canHear(eye, ent);
}

fn canHear(eye: *const [3]f32, ent: *const c.sharedEntity_t) bool {
    const away = distance(eye.*, ent.r.currentOrigin);
    if (ent.s.loopSound != 0 and away < limited(hearing)) return true;
    for (heard[cast(usize, ent.s.number)], 0..) |then, i| {
        const kind: Kind = if (i == 0) .step else .other;
        if (within(then, sound_time) and away < kind.range()) return true;
    }
    return false;
}

/// Whether the viewer has had no sight of the other for so many milliseconds,
/// nor was about to.  For players that hides() is asked about.
pub fn unseen(viewer: usize, other: usize, time: c_int) bool {
    return !within(seen[viewer][other], time);
}

fn distance(a: [3]f32, b: [3]f32) f32 {
    var sum: f32 = 0;
    for (a, b) |x, y| sum += (x - y) * (x - y);
    return @sqrt(sum);
}

fn inSight(client: *const c.client_t, me: *const c.playerState_t, them: *const c.playerState_t, eye: *const [3]f32, ent: *const c.sharedEntity_t) bool {
    const at = ent.r.currentOrigin;
    if (!(near < distance(eye.*, at))) return true; // (also if it isn't a number)

    // what the viewer is sent now is seen a ping and a snapshot later
    const fps = cast(f32, std.math.clamp(c.sv_fps.*.integer, 5, 125));
    const lead = c.sv_antiWallhackLead.*.value;
    const more_time: f32 = if (0 < lead) @min(lead, 500) else 0; // (0 if it isn't a number)
    const later = (cast(f32, std.math.clamp(client.ping, 0, 400)) + more_time) / 1000 + 1 / fps;

    // the box around where they are and where they will be
    const then = ahead(at, them.velocity, later);
    var mins: [3]f32 = undefined;
    var maxs: [3]f32 = undefined;
    for (&mins, &maxs, at, then, ent.r.mins, ent.r.maxs, 0..) |*low, *high, a, b, from, to, axis| {
        const more: f32 = if (axis == 2) 4 else reach;
        low.* = @min(a, b) + from - more;
        high.* = @max(a, b) + to + more;
        if (!(high.* - low.* < 1000)) return true;
    }
    if (CM_SightBoxHidden(eye, &mins, &maxs, 8) == 0) return true;

    // from where the viewer will be, and a step to each side and up, unless a
    // wall is in the way
    const to = [2]f32{ at[0] - eye[0], at[1] - eye[1] };
    const length = @max(@sqrt(to[0] * to[0] + to[1] * to[1]), 1);
    const side = [2]f32{ -to[1] / length * peek, to[0] / length * peek };
    const eyes = [_][3]f32{
        ahead(eye.*, me.velocity, later),
        .{ eye[0] + side[0], eye[1] + side[1], eye[2] },
        .{ eye[0] - side[0], eye[1] - side[1], eye[2] },
        .{ eye[0], eye[1], eye[2] + peek },
    };
    for (&eyes) |*from| {
        if (CM_SightLineBlocked(eye, from) != 0) continue;
        if (CM_SightBoxHidden(from, &mins, &maxs, 16) == 0) return true; // (just a guess, so not as close)
    }
    return false;
}
