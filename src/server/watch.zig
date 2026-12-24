//! sv_antiWallhackLog: says in the server's console who keeps aiming at an
//! enemy they can't see.
//!
//! That is one who has been behind walls for a second and moves to the side
//! while the viewer's aim stays on them.  With sound alone that is hard to do,
//! and hard to do often; but anyone may do it by chance, so this only tells
//! an admin whom to watch.  Nobody is told or thrown out.
//!
//! With sv_antiWallhack 1 a cheat doesn't know of enemies who can't be heard
//! either, so there is less to see: only those it is sent for their sounds.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const hide = @import("hide.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

const slots_max = c.MAX_CLIENTS;

/// milliseconds without sight before it counts: until then anyone can guess
const unseen_time = 1000;
/// milliseconds the aim has to stay on them
const least_time = 1000;
/// and how far they have to go to the side meanwhile
const least_way = 120;
/// milliseconds the aim may be off in between
const slack = 100;
/// closer everyone turns to whoever is there, further away nothing is certain
const near = 200;
const far = 3000;
/// how far beside someone's middle the aim still is on them
const beside = 20;

const Track = struct {
    other: usize,
    from: c_int,
    last: c_int,
    at: [3]f32,
    way: f32 = 0,
    away: f32 = 0,

    fn isLong(t: *const Track) bool {
        return least_time <= t.last - t.from and least_way <= t.way;
    }
};
var tracks: [slots_max]?Track = @splat(null);
/// how often each has, since they connected
var counts: [slots_max]struct { n: c_int = 0, connected: c_int = 0 } = @splat(.{});

/// Whether the player is in the game and alive, as themselves
fn plays(num: usize) ?*const c.playerState_t {
    if (c.svs.clients[num].state != c.CS_ACTIVE) return null;
    const ps: *const c.playerState_t = c.SV_GameClientNum(cast(c_int, num));
    if (ps.pm_type != c.PM_NORMAL or ps.clientNum != cast(c_int, num)) return null;
    return if (ps.persistant[c.PERS_TEAM] == c.TEAM_SPECTATOR) null else ps;
}

/// How far the aim passes beside them; null if it is over or under them, or
/// away from them
fn missed(eye: [3]f32, angles: [3]f32, ent: *const c.sharedEntity_t) ?f32 {
    const at = ent.r.currentOrigin;
    const yaw = std.math.degreesToRadians(angles[1]);
    const to = [2]f32{ at[0] - eye[0], at[1] - eye[1] };
    const ahead = to[0] * @cos(yaw) + to[1] * @sin(yaw);
    if (!(near < ahead and ahead < far)) return null;
    const z = eye[2] - ahead * @tan(std.math.degreesToRadians(std.math.clamp(angles[0], -89, 89)));
    if (z < at[2] + ent.r.mins[2] - 8 or at[2] + ent.r.maxs[2] + 8 < z) return null;
    return @abs(to[1] * @cos(yaw) - to[0] * @sin(yaw));
}

/// How far someone went to the side, as seen from the eye
fn sideways(eye: [3]f32, from: [3]f32, to: [3]f32) f32 {
    const line = [2]f32{ from[0] - eye[0], from[1] - eye[1] };
    const length = @max(std.math.hypot(line[0], line[1]), 1);
    return @abs((to[1] - from[1]) * line[0] - (to[0] - from[0]) * line[1]) / length;
}

/// The client's snapshot has been made, from this eye: hide.hides() was asked
/// about everyone who could be in it
pub fn look(client: *const c.client_t, eye: *const [3]f32) void {
    const viewer = cast(usize, client - c.svs.clients);
    if (slots_max <= viewer) return;
    const now = c.sv.time;
    const me = plays(viewer) orelse return finish(viewer);
    const team = me.persistant[c.PERS_TEAM];

    var best: ?usize = null;
    var least: f32 = beside;
    for (0..cast(usize, @min(c.svs.numClients, slots_max))) |other| {
        if (other == viewer) continue;
        const them = plays(other) orelse continue;
        if (team != c.TEAM_FREE and team == them.persistant[c.PERS_TEAM]) continue;
        const ent = c.SV_GentityNum(cast(c_int, other));
        const off = missed(eye.*, me.viewangles, ent) orelse continue;
        // whom the aim is on already, before others
        const same = if (tracks[viewer]) |t| t.other == other else false;
        if (!(off <= beside) or (!same and least < off)) continue;
        if (!hide.unseen(viewer, other, unseen_time)) continue;
        best = other;
        least = if (same) -1 else off;
    }

    if (tracks[viewer]) |*t| {
        if (now < t.last) {
            tracks[viewer] = null; // another map
        } else if (best == t.other) {
            const at = c.SV_GentityNum(cast(c_int, t.other)).*.r.currentOrigin;
            t.way += sideways(eye.*, t.at, at);
            t.at = at;
            t.last = now;
            t.away = std.math.hypot(at[0] - eye[0], at[1] - eye[1]);
            return;
        } else if (now - t.last <= slack) return;
    }
    finish(viewer);
    const other = best orelse return;
    tracks[viewer] = .{ .other = other, .from = now, .last = now, .at = c.SV_GentityNum(cast(c_int, other)).*.r.currentOrigin };
}

/// The aim has left them
fn finish(viewer: usize) void {
    const t = tracks[viewer] orelse return;
    tracks[viewer] = null;
    if (!t.isLong()) return;
    const client = &c.svs.clients[viewer];
    const count = &counts[viewer];
    if (count.connected != client.lastConnectTime) count.* = .{ .connected = client.lastConnectTime }; // someone else had the slot
    count.n += 1;
    Com_Printf(
        "sv_antiWallhackLog: %s^7 (%d) aimed at %s^7 (%d) through a wall for %.1f s, who went %.0f units to the side, %.0f away; %d so far\n",
        &client.name,
        cast(c_int, viewer),
        &c.svs.clients[t.other].name,
        cast(c_int, t.other),
        cast(f64, t.last - t.from) / 1000,
        cast(f64, t.way),
        cast(f64, t.away),
        count.n,
    );
}
